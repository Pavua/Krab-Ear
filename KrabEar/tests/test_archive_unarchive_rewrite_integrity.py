"""K13-A: unarchive_items не теряет архив при усечённом/битом чтении и сбое перезаписи.

Находки: P0-01 (усечение _MAX_ARCHIVE_LOAD → хвост пропадал при перезаписи), P0-02 (битые/нечитаемые
строки и ошибка чтения → пустой список → архив затирался), R-06 (сбой перезаписи после успешного
восстановления → повтор создавал дубль), R-04 (индексация продолжалась после purge).

Все деструктивные проверки идут на копиях во временном каталоге; без sleep и сети.
"""

from __future__ import annotations

import ast
import json
import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

import backend.archive_manager as archive_mod  # noqa: E402
from backend.archive_manager import ArchiveManager  # noqa: E402
from test_archive_manager import FakeStore  # noqa: E402


class _ProdLikeStore:
    """Как боевой StateStore: нет restore_history_item_raw, add_history_item даёт НОВЫЙ id."""

    def __init__(self, data_dir: str) -> None:
        self.data_dir = Path(data_dir)
        self.added: list[str] = []

    def add_history_item(self, text: str, **kwargs):  # noqa: ANN001, ANN201
        new_id = f"new-{len(self.added)}"
        self.added.append(text)
        return type("Item", (), {"id": new_id})()


class _Base(unittest.TestCase):
    def _make(self, store_cls=FakeStore, semantic=None) -> ArchiveManager:
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp, True)
        self.store = store_cls(tmp)
        mgr = ArchiveManager(store=self.store, semantic_searcher=semantic)
        self.path = mgr._archive_path
        return mgr

    def _put(self, mgr: ArchiveManager, ids: list[str]) -> None:
        for i in ids:
            mgr._append_ndjson(mgr._archive_path, {"id": i, "text": f"t-{i}"})

    def _ids_on_disk(self) -> list[str]:
        out = []
        for line in self.path.read_bytes().splitlines():
            try:
                out.append(json.loads(line)["id"])
            except Exception:  # noqa: BLE001
                continue
        return out


class TruncationDoesNotLoseTailTest(_Base):
    """P0-01: записи сверх _MAX_ARCHIVE_LOAD остаются в файле после unarchive."""

    def test_records_beyond_read_limit_survive_unarchive(self) -> None:
        mgr = self._make()
        self._put(mgr, [f"x{i}" for i in range(30)])
        with patch.object(archive_mod, "_MAX_ARCHIVE_LOAD", 10):
            res = mgr.unarchive_items(["x0"])
        self.assertEqual(res["restored_ids"], ["x0"])
        self.assertEqual(self._ids_on_disk(), [f"x{i}" for i in range(1, 30)])

    def test_id_beyond_read_limit_is_still_found(self) -> None:
        """Запись за пределом усечения восстанавливается, а не объявляется not_found."""
        mgr = self._make()
        self._put(mgr, [f"x{i}" for i in range(30)])
        with patch.object(archive_mod, "_MAX_ARCHIVE_LOAD", 10):
            res = mgr.unarchive_items(["x25"])
        self.assertEqual(res["restored_ids"], ["x25"])
        self.assertEqual(res["not_found"], [])
        self.assertNotIn("x25", self._ids_on_disk())
        self.assertEqual(len(self._ids_on_disk()), 29)


class CorruptLinesArePreservedTest(_Base):
    """P0-02: нераспознанные/битые строки и ошибка чтения не приводят к потере архива."""

    def test_invalid_utf8_tail_keeps_all_valid_records_when_nothing_found(self) -> None:
        mgr = self._make()
        self._put(mgr, ["a1", "a2", "a3"])
        with self.path.open("ab") as fh:
            fh.write(b"\xff\xfe\n")
        before = self.path.read_bytes()
        res = mgr.unarchive_items(["ghost"])
        self.assertEqual(res["not_found"], ["ghost"])
        self.assertEqual(self.path.read_bytes(), before)

    def test_invalid_utf8_line_preserved_after_successful_restore(self) -> None:
        mgr = self._make()
        self._put(mgr, ["a1", "a2", "a3"])
        with self.path.open("ab") as fh:
            fh.write(b"\xff\xfe\n")
        res = mgr.unarchive_items(["a1"])
        self.assertEqual(res["restored_ids"], ["a1"])
        data = self.path.read_bytes()
        self.assertIn(b"\xff\xfe\n", data)
        self.assertEqual(self._ids_on_disk(), ["a2", "a3"])

    def test_broken_json_line_preserved_verbatim(self) -> None:
        mgr = self._make()
        self._put(mgr, ["a1", "a2", "a3"])
        raw = b'{"id": "bad", \n'
        with self.path.open("ab") as fh:
            fh.write(raw)
        mgr.unarchive_items(["a1"])
        data = self.path.read_bytes()
        self.assertIn(raw, data)
        self.assertEqual(self._ids_on_disk(), ["a2", "a3"])

    def test_torn_last_line_without_newline_is_kept_and_terminated(self) -> None:
        """Рваный хвост без \\n сохраняется, но получает перевод строки (иначе следующий append склеится)."""
        mgr = self._make()
        self._put(mgr, ["a1", "a2"])
        with self.path.open("ab") as fh:
            fh.write(b'{"id": "torn", "te')
        mgr.unarchive_items(["a1"])
        data = self.path.read_bytes()
        self.assertTrue(data.endswith(b'{"id": "torn", "te\n'))
        self.assertEqual(self._ids_on_disk(), ["a2"])

    def test_nothing_restored_means_no_rewrite(self) -> None:
        mgr = self._make()
        self._put(mgr, ["a1", "a2"])
        ino_before = os.stat(self.path).st_ino
        res = mgr.unarchive_items(["ghost"])
        self.assertEqual(res["unarchived_count"], 0)
        self.assertEqual(os.stat(self.path).st_ino, ino_before)

    @unittest.skipIf(os.geteuid() == 0, "root читает файл с режимом 0")
    def test_read_error_is_explicit_and_leaves_archive_untouched(self) -> None:
        mgr = self._make()
        self._put(mgr, ["a1", "a2"])
        before = self.path.read_bytes()
        os.chmod(self.path, 0)
        self.addCleanup(os.chmod, self.path, 0o600)
        with patch.object(mgr, "_rewrite_archive") as rewrite:
            res = mgr.unarchive_items(["a1"])
        self.assertEqual(res, {"ok": False, "reason": "archive_read_failed"})
        rewrite.assert_not_called()
        self.assertEqual(self.store._raw_restored, [])
        os.chmod(self.path, 0o600)
        self.assertEqual(self.path.read_bytes(), before)

    def test_non_string_and_missing_ids_do_not_break_scan(self) -> None:
        mgr = self._make()
        self._put(mgr, ["a1"])
        with self.path.open("ab") as fh:
            fh.write(b'{"id": ["unhashable"]}\n{"no_id": 1}\n[1, 2]\n')
        res = mgr.unarchive_items(["a1"])
        self.assertEqual(res["restored_ids"], ["a1"])
        data = self.path.read_bytes()
        self.assertIn(b'{"id": ["unhashable"]}\n', data)
        self.assertIn(b'{"no_id": 1}\n', data)
        self.assertIn(b"[1, 2]\n", data)


class RewriteFailureIsHonestAndIdempotentTest(_Base):
    """R-06: сбой перезаписи архива после восстановления: честный ответ и без дубля на повторе."""

    def test_rewrite_failure_reports_restored_ids_and_does_not_raise(self) -> None:
        mgr = self._make()
        self._put(mgr, ["a1", "a2"])
        with patch.object(mgr, "_rewrite_archive", side_effect=OSError("disk full")):
            res = mgr.unarchive_items(["a1"])
        self.assertEqual(res["restored_ids"], ["a1"])
        self.assertIs(res["complete"], False)
        self.assertEqual(res["reason"], "archive_rewrite_failed")

    def test_retry_after_rewrite_failure_does_not_duplicate_history_record(self) -> None:
        mgr = self._make(_ProdLikeStore)
        self._put(mgr, ["a1", "a2"])
        with patch.object(mgr, "_rewrite_archive", side_effect=OSError("disk full")):
            mgr.unarchive_items(["a1"])
        self.assertEqual(len(self.store.added), 1)
        res = mgr.unarchive_items(["a1"])
        self.assertEqual(len(self.store.added), 1, "повтор создал дубль записи в истории")
        self.assertEqual(res["restored_ids"], ["a1"])
        self.assertIs(res["complete"], True)
        self.assertEqual(self._ids_on_disk(), ["a2"])

    def test_rewrite_failure_still_indexes_restored_records(self) -> None:
        indexed: list[str] = []

        class _Sem:
            def index_item(self, item_id: str, text: str) -> None:
                indexed.append(item_id)

        mgr = self._make(semantic=_Sem())
        self._put(mgr, ["a1"])
        with patch.object(mgr, "_rewrite_archive", side_effect=OSError("disk full")):
            mgr.unarchive_items(["a1"])
        self.assertEqual(indexed, ["a1"])

    def test_clear_all_forgets_pending_removal(self) -> None:
        mgr = self._make(_ProdLikeStore)
        self._put(mgr, ["a1"])
        with patch.object(mgr, "_rewrite_archive", side_effect=OSError("disk full")):
            mgr.unarchive_items(["a1"])
        mgr.clear_all()
        self.assertEqual(self.path.read_bytes(), b"")
        self._put(mgr, ["a1"])  # новая запись с тем же id: это уже другая запись архива
        mgr.unarchive_items(["a1"])
        self.assertEqual(len(self.store.added), 2)


class PurgeRaceDuringIndexingTest(_Base):
    """R-04: purge посреди индексации останавливает её для остальных записей."""

    def test_second_record_not_indexed_after_clear_all_in_first(self) -> None:
        calls: list[str] = []
        holder: dict[str, ArchiveManager] = {}

        class _Sem:
            def index_item(self, item_id: str, text: str) -> None:
                calls.append(item_id)
                if len(calls) == 1:
                    holder["mgr"].clear_all()

        mgr = self._make(semantic=_Sem())
        holder["mgr"] = mgr
        self._put(mgr, ["a1", "a2"])
        mgr.unarchive_items(["a1", "a2"])
        self.assertEqual(len(calls), 1)

    def test_begin_purge_bumps_epoch_so_indexing_stops(self) -> None:
        calls: list[str] = []
        holder: dict[str, ArchiveManager] = {}

        class _Sem:
            def index_item(self, item_id: str, text: str) -> None:
                calls.append(item_id)
                if len(calls) == 1:
                    holder["mgr"].begin_purge()

        mgr = self._make(semantic=_Sem())
        holder["mgr"] = mgr
        self._put(mgr, ["a1", "a2"])
        mgr.unarchive_items(["a1", "a2"])
        self.assertEqual(len(calls), 1)

    def test_purge_handler_arms_the_epoch_before_first_destructive_step(self) -> None:
        src = (PROJECT_ROOT / "backend" / "history_service.py").read_text(encoding="utf-8")
        tree = ast.parse(src)
        fn = next(
            n for n in ast.walk(tree)
            if isinstance(n, ast.FunctionDef) and n.name == "handle_purge_all_data"
        )
        begin_line = tombstone_line = None
        for node in ast.walk(fn):
            if not (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)):
                continue
            if node.func.attr == "begin_purge":
                begin_line = min(begin_line or node.lineno, node.lineno)
            elif node.func.attr == "_purge_tombstone_history":
                tombstone_line = node.lineno
        self.assertIsNotNone(begin_line, "handle_purge_all_data не вызывает begin_purge")
        self.assertIsNotNone(tombstone_line)
        self.assertLess(begin_line, tombstone_line)


if __name__ == "__main__":
    unittest.main()
