"""K13-B: полнота и честные ошибки авто-экспорта (R-02, P1-04).

R-02: StateStore режет страницу до 500 записей и отдаёт курсор; экспорт обязан
пройти ВСЕ страницы, а не молча выгрузить первые 500 как «итог».
P1-04: сбой чтения истории не должен превращаться в «успешный» пустой экспорт,
обновляющий last_export_ts и запускающий retention.
"""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path
from unittest.mock import MagicMock

PROJECT_ROOT = Path(__file__).resolve().parents[2]
PACKAGE_ROOT = Path(__file__).resolve().parents[1]
for _p in (str(PROJECT_ROOT), str(PACKAGE_ROOT)):
    if _p not in sys.path:
        sys.path.insert(0, _p)

from _plaintext_export_test_helpers import off_authorizer  # noqa: E402
from backend import export_scheduler as export_scheduler_mod  # noqa: E402
from backend.export_scheduler import ExportScheduler  # noqa: E402
from backend.state_store import StateStore  # noqa: E402


class _PagedStore:
    """Фейковый store с курсором-смещением, как у StateStore (newest-first)."""

    def __init__(self, items: list[dict], page_size: int = 500) -> None:
        self.items = items
        self.page_size = page_size
        self.calls: list[tuple[str | None, int]] = []

    def get_history_page_filtered(self, cursor, limit, paste_status, translation_mode, **_kw):
        self.calls.append((cursor, limit))
        start = int(cursor) if cursor else 0
        size = max(1, min(limit, self.page_size))
        end = start + size
        nxt = str(end) if end < len(self.items) else None
        return list(self.items[start:end]), nxt


class _SnapshotItem:
    def __init__(self, d: dict) -> None:
        self._d = d

    def to_dict(self) -> dict:
        return dict(self._d)


class _SnapshotStore:
    """Фейк с методом StateStore для единого снимка; постраничное чтение запрещено."""

    def __init__(self, chronological: list[dict], fail: Exception | None = None) -> None:
        self.chronological = chronological
        self.fail = fail
        self.snapshot_calls = 0

    def _load_active_items_with_lock(self):
        self.snapshot_calls += 1
        if self.fail is not None:
            raise self.fail
        return [_SnapshotItem(d) for d in self.chronological]

    def get_history_page_filtered(self, *a, **kw):  # pragma: no cover - не должен вызываться
        raise AssertionError("постраничный путь при наличии снимка недопустим")


def _items(n: int) -> list[dict]:
    return [{"id": f"i{k}", "ts": "2026-01-01T12:00:00+00:00", "text": f"t{k}"} for k in range(n)]


class _Base(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.data_dir = Path(self._tmp.name) / "data"
        self.sched = ExportScheduler(
            data_dir=self.data_dir, plaintext_export_authorizer=off_authorizer(), max_exports=10,
        )
        self.sched.configure(fmt="json", enabled=True)

    def _export_files(self) -> list[Path]:
        d = self.sched.exports_dir
        return sorted(d.glob("auto_export_*")) if d.exists() else []

    def _assert_honest_failure(self, res) -> None:
        self.assertIsNotNone(res)
        self.assertIs(res.get("exported"), False, res)
        self.assertEqual(res.get("reason"), "export_read_failed", res)
        self.assertEqual(self._export_files(), [])
        status = self.sched.get_schedule_status()
        self.assertIsNone(status["last_export_ts"])
        self.assertEqual(status["total_exports"], 0)


class TestExportCompleteness(_Base):
    def test_real_state_store_exports_all_records(self) -> None:
        """R-02 на реальном StateStore: потолок страницы 500 не обрезает экспорт."""
        store = StateStore(data_dir=self.data_dir.parent / "profile")
        for i in range(650):
            store.add_history_item(text=f"t{i}")
        entry = self.sched.check_and_export(store)
        data = json.loads(Path(entry["path"]).read_text(encoding="utf-8"))
        self.assertEqual(data["total"], 650)
        self.assertEqual(len(data["items"]), 650)
        self.assertEqual(len({it["id"] for it in data["items"]}), 650)

    def test_paged_store_walks_every_page_via_cursor(self) -> None:
        store = _PagedStore(_items(1203))
        entry = self.sched.check_and_export(store)
        data = json.loads(Path(entry["path"]).read_text(encoding="utf-8"))
        self.assertEqual(data["total"], 1203)
        # Порядок newest-first сохранён.
        self.assertEqual([it["id"] for it in data["items"]], [f"i{k}" for k in range(1203)])
        # Запрос страницы не выше реального потолка стора.
        self.assertTrue(all(lim <= 500 for _, lim in store.calls), store.calls)
        self.assertEqual(len(store.calls), 3)

    def test_duplicates_from_shifting_cursor_are_deduplicated(self) -> None:
        """Конкурентная запись сдвигает смещения: запись на границе приходит дважды."""
        base = _items(1000)
        newcomer = [{"id": "new", "ts": "2026-01-02T00:00:00+00:00", "text": "n"}]

        class _Shifting(_PagedStore):
            def get_history_page_filtered(self, cursor, limit, paste_status, translation_mode, **kw):
                res = super().get_history_page_filtered(cursor, limit, paste_status, translation_mode, **kw)
                if len(self.calls) == 1:
                    # После первой страницы в начало добавилась новая запись.
                    self.items = newcomer + self.items
                return res

        store = _Shifting(base)
        entry = self.sched.check_and_export(store)
        data = json.loads(Path(entry["path"]).read_text(encoding="utf-8"))
        ids = [it["id"] for it in data["items"]]
        self.assertEqual(len(ids), len(set(ids)))
        self.assertEqual(data["total"], len(ids))
        self.assertTrue(set(f"i{k}" for k in range(1000)).issubset(set(ids)))

    def test_nonadvancing_cursor_is_honest_failure(self) -> None:
        """Курсор, не двигающийся вперёд, не должен зациклить экспорт."""
        store = MagicMock()
        store.get_history_page_filtered.return_value = (_items(3), "500")
        res = self.sched.check_and_export(store)
        self._assert_honest_failure(res)
        self.assertLess(store.get_history_page_filtered.call_count, 10)

    def test_empty_page_with_cursor_is_honest_failure(self) -> None:
        store = MagicMock()
        store.get_history_page_filtered.return_value = ([], "500")
        self._assert_honest_failure(self.sched.check_and_export(store))

    def test_page_budget_exhaustion_is_honest_failure(self) -> None:
        """Предохранитель по числу страниц: усечённый экспорт не выдаём за полный."""
        old = export_scheduler_mod.MAX_EXPORT_PAGES
        export_scheduler_mod.MAX_EXPORT_PAGES = 2
        self.addCleanup(setattr, export_scheduler_mod, "MAX_EXPORT_PAGES", old)
        store = _PagedStore(_items(2000))
        self._assert_honest_failure(self.sched.check_and_export(store))


class TestSnapshotPath(_Base):
    """Основной путь: один консистентный снимок вместо N эксклюзивных разборов."""

    def test_single_snapshot_returns_all_newest_first(self) -> None:
        chrono = list(reversed(_items(1300)))  # хронологически: старые первыми
        store = _SnapshotStore(chrono)
        entry = self.sched.check_and_export(store)
        data = json.loads(Path(entry["path"]).read_text(encoding="utf-8"))
        self.assertEqual(store.snapshot_calls, 1)
        self.assertEqual(data["total"], 1300)
        # Порядок как у постраничного чтения: от новых к старым.
        self.assertEqual([it["id"] for it in data["items"]], [f"i{k}" for k in range(1300)])

    def test_snapshot_failure_is_honest_failure(self) -> None:
        store = _SnapshotStore([], fail=OSError("lock timeout"))
        self._assert_honest_failure(self.sched.check_and_export(store))
        self.assertEqual(store.snapshot_calls, 1)

    def test_real_state_store_one_full_parse_and_same_order_as_paging(self) -> None:
        store = StateStore(data_dir=self.data_dir.parent / "profile")
        for i in range(650):
            store.add_history_item(text=f"t{i}")
        paged_ids = []
        cursor = None
        while True:
            page, cursor = store.get_history_page_filtered(
                cursor=cursor, limit=500, paste_status=None, translation_mode=None,
            )
            paged_ids.extend(it["id"] for it in page)
            if cursor is None:
                break

        parses = 0
        orig = StateStore._load_active_items_unlocked

        def counting(self_):
            nonlocal parses
            parses += 1
            return orig(self_)

        with unittest.mock.patch.object(StateStore, "_load_active_items_unlocked", counting), \
                unittest.mock.patch.object(
                    StateStore, "get_history_page_filtered",
                    side_effect=AssertionError("постраничное чтение не нужно"),
                ):
            entry = self.sched.check_and_export(store)
        data = json.loads(Path(entry["path"]).read_text(encoding="utf-8"))
        self.assertEqual(parses, 1)
        self.assertEqual(data["total"], 650)
        self.assertEqual([it["id"] for it in data["items"]], paged_ids)

    def test_magicmock_store_uses_paged_fallback(self) -> None:
        """У MagicMock атрибут снимка «есть» на экземпляре, но не на типе: запасной путь."""
        store = MagicMock()
        store.get_history_page_filtered.return_value = (_items(4), None)
        entry = self.sched.check_and_export(store)
        self.assertEqual(json.loads(Path(entry["path"]).read_text(encoding="utf-8"))["total"], 4)
        store._load_active_items_with_lock.assert_not_called()


class TestReadFailureLogThrottle(_Base):
    def test_warning_not_repeated_within_period(self) -> None:
        bad = MagicMock()
        bad.get_history_page_filtered.side_effect = RuntimeError("boom")
        with self.assertLogs("KrabEar.Backend.ExportScheduler", level="WARNING") as cm:
            for _ in range(3):
                self.sched.check_and_export(bad)
        warnings = [r for r in cm.records if r.levelname == "WARNING"]
        self.assertEqual(len(warnings), 1)


class TestStoreFailureIsHonest(_Base):
    def test_first_page_failure(self) -> None:
        store = MagicMock()
        store.get_history_page_filtered.side_effect = RuntimeError("store unavailable")
        self._assert_honest_failure(self.sched.check_and_export(store))

    def test_failure_on_later_page_leaves_no_partial_export(self) -> None:
        inner = _PagedStore(_items(1200))

        class _Flaky:
            def get_history_page_filtered(self, cursor, limit, paste_status, translation_mode, **kw):
                if cursor is not None:
                    raise OSError("EMFILE")
                return inner.get_history_page_filtered(cursor, limit, paste_status, translation_mode, **kw)

        self._assert_honest_failure(self.sched.check_and_export(_Flaky()))

    def test_failure_does_not_block_next_attempt(self) -> None:
        """Без last_export_ts следующий тик повторит экспорт, а не ждёт interval_hours."""
        bad = MagicMock()
        bad.get_history_page_filtered.side_effect = RuntimeError("boom")
        self._assert_honest_failure(self.sched.check_and_export(bad))
        entry = self.sched.check_and_export(_PagedStore(_items(3)))
        self.assertEqual(json.loads(Path(entry["path"]).read_text(encoding="utf-8"))["total"], 3)

    def test_existing_exports_survive_failure(self) -> None:
        """Сбой не запускает retention: прежние копии на месте."""
        entry = self.sched.check_and_export(_PagedStore(_items(2)))
        first = Path(entry["path"])
        # Форсируем «срок подошёл».
        sched_file = self.sched._schedule_path
        raw = json.loads(sched_file.read_text(encoding="utf-8"))
        raw["last_export_ts"] = "2000-01-01T00:00:00+00:00"
        sched_file.write_text(json.dumps(raw), encoding="utf-8")
        bad = MagicMock()
        bad.get_history_page_filtered.side_effect = RuntimeError("boom")
        res = self.sched.check_and_export(bad)
        self.assertIs(res.get("exported"), False)
        self.assertTrue(first.exists())
        self.assertEqual(self.sched.get_schedule_status()["total_exports"], 1)
        self.assertEqual(self.sched.get_schedule_status()["last_export_ts"], "2000-01-01T00:00:00+00:00")


if __name__ == "__main__":
    unittest.main()
