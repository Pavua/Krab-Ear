"""purge_all_data и открытый файл аудита IPC (audit_*.ndjson).

Находка гейта: purge удалял (unlink) сегодняшний audit_*.ndjson, пока AuditLogger держал его
открытым. Все записи до конца дня уходили в удалённый inode — молча терялись, get_audit_log
отдавал пустой список (в том числе без записи о самом purge).

Всё во временных каталогах; Keychain и privacy_audit подменены.
"""

from __future__ import annotations

import ast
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
from backend.audit_logger import AuditLogger  # noqa: E402
from backend.history_service import HistoryService  # noqa: E402
from backend.state_store import StateStore  # noqa: E402


def _forbidden_keychain(*_args, **_kwargs):
    raise AssertionError("тест не должен трогать Keychain")


def _log(logger: AuditLogger, method: str) -> None:
    logger.log_request(method, {}, {"ok": True}, 1.0)


class _Env(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        audit = SimpleNamespace(log_event_strict=lambda **_kw: "confirmed", log_event=lambda **_kw: None)
        for patcher in (
            patch.dict(os.environ, {
                "KRAB_EAR_PRIVACY_AUDIT_DIR": str(self.root / "audit"),
                "KRAB_EAR_SETTINGS_BACKUP_DIR": str(self.root / "settings-backups"),
            }),
            patch.object(crypto_keystore, "_run_security", _forbidden_keychain),
            patch.object(crypto_keystore, "delete_history_key", lambda: True),
            # E02: профиль без settings.json = неизвестная политика, и purge спрашивает,
            # есть ли ключ; неотвеченная проба = отказ. Модель теста: ключа нет.
            patch.object(crypto_keystore, "history_key_present", lambda: False),
            patch.object(privacy_audit, "get_privacy_audit_logger", lambda: audit),
        ):
            patcher.start()
            self.addCleanup(patcher.stop)


class AuditLoggerPurgeAllTest(_Env):
    def test_purge_all_removes_files_and_next_write_lands_in_visible_file(self) -> None:
        logger = AuditLogger(self.root / "data")
        self.addCleanup(logger.close)
        _log(logger, "before_purge")
        (self.root / "data" / "audit_2000-01-01.ndjson").write_text('{"method": "old"}\n')

        result = logger.purge_all()

        self.assertEqual(result, {"deleted": 2, "failed": 0})
        self.assertEqual(list((self.root / "data").glob("audit_*.ndjson")), [])
        _log(logger, "after_purge")
        self.assertEqual([e["method"] for e in logger.get_audit_log()], ["after_purge"])

    def test_unlink_failure_is_counted(self) -> None:
        logger = AuditLogger(self.root / "data")
        self.addCleanup(logger.close)
        _log(logger, "before_purge")

        with patch.object(Path, "unlink", side_effect=PermissionError("нет прав")):
            result = logger.purge_all()

        self.assertEqual(result, {"deleted": 0, "failed": 1})


class HistoryPurgeUsesAuditLoggerTest(_Env):
    def test_audit_written_after_purge_is_not_lost(self) -> None:
        store = StateStore(self.root / "profile")
        logger = AuditLogger(store.data_dir)
        self.addCleanup(logger.close)
        history = HistoryService(store)
        history._audit_logger = logger
        _log(logger, "before_purge")

        result = history.handle_purge_all_data({"confirm": True})

        self.assertNotIn("audit_logs", result.get("errors", []), result)
        _log(logger, "purge_all_data")
        self.assertEqual([e["method"] for e in logger.get_audit_log()], ["purge_all_data"])

    def test_audit_unlink_failure_is_reported_as_purge_error(self) -> None:
        store = StateStore(self.root / "profile")
        history = HistoryService(store)
        history._audit_logger = SimpleNamespace(purge_all=lambda: {"deleted": 0, "failed": 1})

        result = history.handle_purge_all_data({"confirm": True})

        self.assertIs(result["complete"], False, result)


class ServiceWiresAuditLoggerTest(unittest.TestCase):
    """BackendService передаёт свой AuditLogger в HistoryService (иначе purge идёт fallback-путём)."""

    def test_service_assigns_history_audit_logger(self) -> None:
        tree = ast.parse((PROJECT_ROOT / "backend" / "service.py").read_text(encoding="utf-8"))
        found = False
        for node in ast.walk(tree):
            if not isinstance(node, ast.Assign) or len(node.targets) != 1:
                continue
            target, value = node.targets[0], node.value
            if (
                isinstance(target, ast.Attribute) and target.attr == "_audit_logger"
                and isinstance(target.value, ast.Attribute) and target.value.attr == "_history"
                and isinstance(value, ast.Attribute) and value.attr == "_audit_logger"
            ):
                found = True
        self.assertTrue(found, "service.py не присваивает self._history._audit_logger = self._audit_logger")


if __name__ == "__main__":
    unittest.main()
