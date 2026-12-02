"""unarchive_items: сбой удаления эмбеддинга после purge не может давать ``complete: true``.

Сценарий (хвост гейта K13-A): purge проходит целиком, пока unarchive индексирует восстановленную
запись; unarchive замечает смену epoch и убирает только что записанный эмбеддинг через
``remove_item``. Если ``remove_item`` упал, эмбеддинг очищенной записи остался в индексе —
раньше ответ при этом всё равно был ``complete: true``.

Всё во временных каталогах; Keychain и privacy_audit подменены.
"""

from __future__ import annotations

import os
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend import crypto_keystore, privacy_audit  # noqa: E402
from backend.archive_manager import ArchiveManager  # noqa: E402
from backend.state_store import StateStore  # noqa: E402


def _forbidden_keychain(*_args, **_kwargs):
    raise AssertionError("тест не должен трогать Keychain")


class _PurgeDuringIndexSemantic:
    """Индексация «длится», пока purge проходит целиком; удаление эмбеддинга настраивается."""

    def __init__(self, mgr_box: dict, remove_fails: bool) -> None:
        self._mgr_box = mgr_box
        self._remove_fails = remove_fails
        self.indexed: list[str] = []
        self.removed: list[str] = []

    def index_item(self, item_id: str, _text: str) -> None:
        self.indexed.append(item_id)
        mgr = self._mgr_box["mgr"]
        mgr.begin_purge()
        mgr.end_purge()

    def remove_item(self, item_id: str) -> None:
        if self._remove_fails:
            raise OSError("индекс недоступен для записи")
        self.removed.append(item_id)


class UnarchiveSemanticCleanupCompleteTest(unittest.TestCase):
    def _setup(self, remove_fails: bool) -> tuple[ArchiveManager, _PurgeDuringIndexSemantic, str]:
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
            patch.object(privacy_audit, "get_privacy_audit_logger", lambda: audit),
        ):
            patcher.start()
            self.addCleanup(patcher.stop)
        store = StateStore(root / "profile")
        box: dict = {}
        semantic = _PurgeDuringIndexSemantic(box, remove_fails=remove_fails)
        mgr = ArchiveManager(store, semantic_searcher=semantic)
        box["mgr"] = mgr
        item = store.add_history_item(text="архивная запись")
        semantic._remove_fails = False  # архивация сама убирает эмбеддинг — её не ломаем
        self.assertEqual(mgr.archive_items([item.id]).archived_count, 1)
        semantic._remove_fails = remove_fails
        semantic.removed.clear()
        return mgr, semantic, item.id

    def test_failed_embedding_removal_after_purge_is_not_complete(self) -> None:
        mgr, semantic, item_id = self._setup(remove_fails=True)

        result = mgr.unarchive_items([item_id])

        self.assertEqual(len(semantic.indexed), 1, "сценарий не дошёл до индексации")
        self.assertIs(result["complete"], False, result)
        self.assertEqual(result["reason"], "semantic_cleanup_failed")
        self.assertEqual(result["semantic_cleanup_failed_ids"], semantic.indexed)

    def test_successful_embedding_removal_after_purge_stays_complete(self) -> None:
        mgr, semantic, item_id = self._setup(remove_fails=False)

        result = mgr.unarchive_items([item_id])

        self.assertEqual(semantic.removed, semantic.indexed)
        self.assertIs(result["complete"], True, result)
        self.assertNotIn("reason", result)
        self.assertEqual(result["semantic_cleanup_failed_ids"], [])


if __name__ == "__main__":
    unittest.main()
