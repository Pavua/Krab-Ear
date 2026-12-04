"""K13-A follow-up: операции архива в окне privacy-purge и после него.

Находки (проверены на настоящих StateStore/ArchiveManager/SemanticSearcher):
  * unarchive_items, начатый ПОСЛЕ begin_purge, берёт уже новый purge-epoch и проходит проверку:
    пишет записи обратно в историю, а между semantic purge_all и archive clear_all — ещё и
    воскрешает эмбеддинги;
  * archive_items после clear_all, но до конца purge, оставляет запись в «очищенном» архиве;
  * index_item грузит модель лениво (секунды): purge успевает пройти целиком между проверкой
    epoch и записью эмбеддинга;
  * повторная архивация id, ждущего дочистки (_restored_pending_removal), теряла новую строку.

Всё только во временных каталогах; Keychain и privacy_audit подменены.
"""

from __future__ import annotations

import json
import os
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import numpy as np

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend import crypto_keystore, privacy_audit  # noqa: E402
from backend.archive_manager import ArchiveManager  # noqa: E402
from backend.history_service import HistoryService  # noqa: E402
from backend.semantic_search import SemanticSearcher  # noqa: E402
from backend.state_store import StateStore  # noqa: E402

SECRET = "СЕКРЕТНАЯ-АРХИВНАЯ-ЗАПИСЬ"


class _Model:
    def encode(self, texts, **_kwargs):  # noqa: ANN001, ANN201
        if isinstance(texts, str):
            return np.ones(4, dtype=np.float32)
        return np.ones((len(texts), 4), dtype=np.float32)


def _forbidden_keychain(*_args, **_kwargs):
    raise AssertionError("тест не должен трогать Keychain")


class _Base(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        audit = SimpleNamespace(log_event_strict=lambda **_kw: "confirmed", log_event=lambda **_kw: None)
        for patcher in (
            patch.dict(os.environ, {
                "KRAB_EAR_PRIVACY_AUDIT_DIR": str(root / "audit"),
                "KRAB_EAR_SETTINGS_BACKUP_DIR": str(root / "settings-backups"),
            }),
            patch.object(crypto_keystore, "_run_security", _forbidden_keychain),
            patch.object(crypto_keystore, "delete_history_key", lambda: True),
            # E02: профиль без settings.json — purge заранее спрашивает, есть ли ключ.
            patch.object(crypto_keystore, "history_key_present", lambda: False),
            patch.object(privacy_audit, "get_privacy_audit_logger", lambda: audit),
        ):
            patcher.start()
            self.addCleanup(patcher.stop)
        self.store = StateStore(root / "profile")
        self.semantic = SemanticSearcher(self.store.data_dir, enabled=True)
        self.semantic._get_model = lambda: _Model()
        self.mgr = ArchiveManager(self.store, semantic_searcher=self.semantic)
        self.history = HistoryService(self.store)
        self.history._archive_manager = self.mgr
        self.history._semantic_searcher = self.semantic

    # -- helpers ---------------------------------------------------------

    def _archived(self, text: str = SECRET) -> str:
        item = self.store.add_history_item(text=text)
        self.assertEqual(self.mgr.archive_items([item.id]).archived_count, 1)
        return item.id

    def _purge(self) -> dict:
        return self.history.handle_purge_all_data({"confirm": True})

    def _in_thread(self, fn):  # noqa: ANN001, ANN202
        """Как соседний IPC-поток: отдельный поток, ожидание с таймаутом."""
        box: dict = {}

        def run() -> None:
            try:
                box["result"] = fn()
            except BaseException as exc:  # noqa: BLE001
                box["error"] = exc

        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        thread.join(30)
        self.assertFalse(thread.is_alive(), "операция архива зависла внутри purge")
        if "error" in box:
            raise box["error"]
        return box["result"]

    def _hook_step_before_semantic(self, fn) -> None:  # noqa: ANN001
        """Шаг 2 purge: после begin_purge и томбстонов, до semantic purge_all и clear_all."""
        self.history._transcript_versions = SimpleNamespace(clear_all=lambda: (fn(), 0)[1])

    def _hook_step_after_archive_clear(self, fn) -> None:  # noqa: ANN001
        """Шаг 6 purge: архив уже очищен, purge ещё идёт."""
        self.history._bookmarks = SimpleNamespace(delete_all=lambda: (fn(), 0)[1])

    def _semantic_residue(self) -> list[str]:
        ids = list(self.semantic._index)
        snapshot = Path(self.store.data_dir) / "embeddings_snapshot.npz"
        if snapshot.exists():
            with np.load(snapshot) as data:
                ids += [str(i) for i in data["ids"]]
        return ids

    def _history_texts(self) -> list[str]:
        return [item["text"] for item in self.store.get_history_page(None, 50)[0]]

    def _archive_bytes(self) -> bytes:
        return self.mgr._archive_path.read_bytes()


class UnarchiveInsidePurgeWindowTest(_Base):
    def test_unarchive_started_after_begin_purge_is_refused_and_writes_nothing(self) -> None:
        item_id = self._archived()
        seen: dict = {}

        def attempt() -> None:
            seen["result"] = self._in_thread(lambda: self.mgr.unarchive_items([item_id]))
            seen["history"] = self._history_texts()

        self._hook_step_before_semantic(attempt)
        result = self._purge()

        self.assertEqual(seen["result"], {"ok": False, "reason": "purge_in_progress"})
        self.assertEqual(seen["history"], [], "запись вернулась в историю посреди purge")
        self.assertTrue(result["complete"], result.get("errors"))

    def test_unarchive_between_semantic_purge_and_archive_clear_leaves_no_embedding(self) -> None:
        item_id = self._archived()
        original_clear = self.mgr.clear_all

        def clear_all() -> int:
            self._in_thread(lambda: self.mgr.unarchive_items([item_id]))
            return original_clear()

        self.mgr.clear_all = clear_all
        result = self._purge()

        self.assertEqual(self._semantic_residue(), [])
        self.assertTrue(result["complete"], result.get("errors"))

    def test_unconfirmed_purge_call_does_not_reopen_the_window(self) -> None:
        item_id = self._archived()
        seen: dict = {}

        def attempt() -> None:
            self._in_thread(lambda: self.history.handle_purge_all_data({}))
            seen["result"] = self._in_thread(lambda: self.mgr.unarchive_items([item_id]))

        self._hook_step_before_semantic(attempt)
        self._purge()

        self.assertEqual(seen["result"], {"ok": False, "reason": "purge_in_progress"})


class ArchiveInsidePurgeWindowTest(_Base):
    def test_archive_after_clear_all_is_refused_and_archive_stays_empty(self) -> None:
        seen: dict = {}

        def attempt() -> None:
            late = self.store.add_history_item(text=SECRET)
            seen["result"] = self._in_thread(lambda: self.mgr.archive_items([late.id]))

        self._hook_step_after_archive_clear(attempt)
        result = self._purge()

        self.assertEqual(seen["result"], {"ok": False, "reason": "purge_in_progress"})
        self.assertEqual(self._archive_bytes(), b"")
        self.assertTrue(result["complete"], result.get("errors"))

    def test_operation_that_started_inside_window_is_refused_even_after_purge_ended(self) -> None:
        """Снимок epoch взят внутри окна, а locks получены уже после end_purge — всё равно отказ."""
        item = self.store.add_history_item(text="после purge")
        snapshot_taken = threading.Event()
        original = self.mgr._current_epoch
        box: dict = {}

        def observed_epoch() -> int:
            value = original()
            snapshot_taken.set()
            return value

        self.mgr.begin_purge()
        with patch.object(self.mgr, "_current_epoch", observed_epoch):
            with self.mgr._lock:
                thread = threading.Thread(
                    target=lambda: box.update(result=self.mgr.archive_items([item.id])), daemon=True
                )
                thread.start()
                self.assertTrue(snapshot_taken.wait(10))
                self.mgr.end_purge()
            thread.join(10)

        self.assertEqual(box["result"], {"ok": False, "reason": "purge_in_progress"})


class PurgeWindowIsAlwaysReleasedTest(_Base):
    def _assert_archive_works(self) -> None:
        item = self.store.add_history_item(text="новая запись")
        self.assertEqual(self.mgr.archive_items([item.id]).archived_count, 1)
        self.assertEqual(self.mgr.unarchive_items([item.id])["restored_ids"], [item.id])

    def test_released_after_successful_purge(self) -> None:
        self.assertTrue(self._purge()["complete"])
        self._assert_archive_works()

    def test_released_when_purge_raises(self) -> None:
        with patch.object(self.history, "_purge_early_disk_artifacts", side_effect=OSError("boom")):
            with self.assertRaises(OSError):
                self._purge()
        self._assert_archive_works()

    def test_released_when_purge_is_incomplete(self) -> None:
        def broken() -> int:
            raise OSError("disk")

        self.history._bookmarks = SimpleNamespace(delete_all=broken)
        self.assertFalse(self._purge()["complete"])
        self._assert_archive_works()


class IndexingOutlivingPurgeTest(_Base):
    """index_item грузит модель лениво: purge проходит целиком между проверкой epoch и записью."""

    def test_embedding_written_after_complete_purge_is_removed(self) -> None:
        item_id = self._archived()
        in_model, resume = threading.Event(), threading.Event()

        def slow_model() -> _Model:
            in_model.set()
            resume.wait(30)
            return _Model()

        self.semantic._get_model = slow_model
        thread = threading.Thread(target=lambda: self.mgr.unarchive_items([item_id]), daemon=True)
        thread.start()
        self.addCleanup(resume.set)
        self.assertTrue(in_model.wait(10), "индексация не началась")
        result = self._purge()
        resume.set()
        thread.join(30)

        self.assertFalse(thread.is_alive())
        self.assertTrue(result["complete"], result.get("errors"))
        self.assertEqual(self._semantic_residue(), [])


class ReArchivedPendingIdTest(_Base):
    """P3: id ждёт дочистки архива и архивируется снова — новую строку нельзя выбросить молча."""

    def test_new_archive_line_is_restored_not_dropped(self) -> None:
        item = self.store.add_history_item(text="старая версия")
        # Сбой №1: строка в архив записана, tombstone — нет; запись осталась активной.
        with patch.object(self.store, "_append_ndjson", side_effect=OSError("disk full")):
            with self.assertRaises(OSError):
                self.mgr.archive_items([item.id])
        # Сбой №2: восстановление прошло, перезапись архива — нет: id ждёт дочистки.
        with patch.object(self.mgr, "_rewrite_archive", side_effect=OSError("disk full")):
            self.assertEqual(self.mgr.unarchive_items([item.id])["reason"], "archive_rewrite_failed")
        self.assertTrue(self.store.update_history_item_text(item.id, "новая версия"))
        self.assertEqual(self.mgr.archive_items([item.id]).archived_count, 1)
        self.assertNotIn("новая версия", self._history_texts())

        self.assertTrue(self.mgr.unarchive_items([item.id])["complete"])

        self.assertIn("новая версия", self._history_texts())
        ids_left = [json.loads(line)["id"] for line in self._archive_bytes().splitlines()]
        self.assertNotIn(item.id, ids_left)


if __name__ == "__main__":
    unittest.main()
