"""Докатка legacy-restore не отменяет настройки, изменённые после краха.

Между крахом и докаткой процесс работает: staged ``settings.json`` пишется,
только если живой файл побайтно равен копии до restore или staging (его никто
не менял) и политика известна. Иначе живые настройки остаются, журналы
докатываются, в вердикте ``settings_not_rolled_forward``. Plaintext из-за
удержанных настроек не пишется.

Всё во временных каталогах; Keychain не трогается.
"""
from __future__ import annotations

import json
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend.encrypted_snapshot import has_pending_restore, restore_staging_dirs  # noqa: E402
from backend.history_crypto import HistoryCrypto  # noqa: E402
from backend.settings_backup import SettingsBackup  # noqa: E402
from backend.settings_service import SettingsService  # noqa: E402
import tests.test_legacy_restore_txn_m04_05 as base  # noqa: E402  (модуль, не класс)

_WARNING = "settings_not_rolled_forward"


class SettingsWindowTest(unittest.TestCase):
    setUp = base.LegacyRestoreTxnTest.setUp
    _backup = base.LegacyRestoreTxnTest._backup
    _live = base.LegacyRestoreTxnTest._live
    _restore = base.LegacyRestoreTxnTest._restore
    _fail_on_live = base.LegacyRestoreTxnTest._fail_on_live

    def _pending_with_settings(self) -> Path:
        """Restore с настройками (privacy OFF, ui_language=es) упал на замене settings."""
        self.store.initialize_startup_plaintext_policy(new_profile=True)
        self.settings_svc = SettingsService(
            self.store, backup=SettingsBackup(self.data_dir / "settings_backups"))
        self.store.add_history_item(text="живая запись", paste_status="ok")
        backup = self._backup([base._line("n1")])
        wanted = dict(self.store.load_settings())
        wanted.update(history_encryption_enabled=False, privacy_mode_enabled=False, ui_language="es")
        (backup / "settings.json").write_text(json.dumps(wanted), encoding="utf-8")
        p_os, p_sh = self._fail_on_live("settings.json")
        with p_os, p_sh:
            verdict = self._restore(backup, restore_settings=True)
        self.assertTrue(verdict.get("pending"), verdict)
        return backup

    def _recover(self) -> dict:
        return self.svc._recover_pending_restore()

    def _live_settings(self) -> dict:
        return json.loads((self.data_dir / "settings.json").read_text(encoding="utf-8"))

    def _history_ids(self) -> list[str]:
        return base._ids(self._live("history.ndjson"))

    def _rewrite_live_settings(self, **changes) -> bytes:
        settings = self._live_settings()
        settings.update(changes)
        path = self.data_dir / "settings.json"
        path.write_text(json.dumps(settings), encoding="utf-8")
        return path.read_bytes()

    def test_privacy_enabled_after_the_crash_stays_on(self) -> None:
        self._pending_with_settings()
        self.settings_svc.handle_set_settings({"privacy_mode_enabled": True})
        live = (self.data_dir / "settings.json").read_bytes()

        verdict = self._recover()

        self.assertTrue(verdict["ok"], verdict)
        self.assertIn(_WARNING, verdict["warnings"])
        self.assertEqual((self.data_dir / "settings.json").read_bytes(), live)
        self.assertIs(self._live_settings()["privacy_mode_enabled"], True)
        self.assertIn("n1", self._history_ids(), "журналы обязаны докатиться")
        self.assertFalse(has_pending_restore(self.data_dir))

    def test_unchanged_window_still_applies_staged_settings(self) -> None:
        self._pending_with_settings()
        verdict = self._recover()
        self.assertTrue(verdict["ok"], verdict)
        self.assertNotIn(_WARNING, verdict["warnings"])
        self.assertEqual(self._live_settings()["ui_language"], "es")

    def test_encryption_enabled_after_the_crash_writes_no_plaintext(self) -> None:
        self._pending_with_settings()
        live = self._rewrite_live_settings(history_encryption_enabled=True)
        history = self._live("history.ndjson").read_bytes()

        verdict = self._recover()

        self.assertFalse(verdict["ok"], verdict)
        self.assertEqual(verdict["reason"], "snapshot_policy_mismatch")
        self.assertEqual((self.data_dir / "settings.json").read_bytes(), live)
        self.assertEqual(self._live("history.ndjson").read_bytes(), history)
        self.assertTrue(has_pending_restore(self.data_dir))
        # Не тупик: после выключения шифрования докатка проходит, настройки не трогая.
        live = self._rewrite_live_settings(history_encryption_enabled=False)
        verdict = self._recover()
        self.assertTrue(verdict["ok"], verdict)
        self.assertIn(_WARNING, verdict["warnings"])
        self.assertEqual((self.data_dir / "settings.json").read_bytes(), live)

    def test_policy_unknown_after_the_crash_changes_nothing(self) -> None:
        self._pending_with_settings()
        path = self.data_dir / "settings.json"
        path.write_text("{broken", encoding="utf-8")
        history = self._live("history.ndjson").read_bytes()

        verdict = self._recover()

        self.assertFalse(verdict["ok"], verdict)
        self.assertEqual(path.read_text(encoding="utf-8"), "{broken")
        self.assertEqual(self._live("history.ndjson").read_bytes(), history)
        self.assertTrue(has_pending_restore(self.data_dir))

    def test_pending_restore_does_not_block_dictation_settings_or_purge(self) -> None:
        """Владелец включил шифрование: докатка ждёт, но приложение работает."""
        backup = self._pending_with_settings()
        self._rewrite_live_settings(history_encryption_enabled=True)
        crypto = HistoryCrypto(os.urandom(32))
        with mock.patch("backend.history_crypto.build_history_crypto", return_value=crypto):
            self.assertFalse(self._recover()["ok"])
            added = self.store.add_history_item(text="диктовка во время ожидания", paste_status="ok")
            self.assertIsNotNone(self.store.get_history_item_by_id(added.id))
            self.settings_svc.handle_set_settings({"play_start_sound": False})
            self.assertIs(self._live_settings()["play_start_sound"], False)
            self.assertFalse(self._restore(backup).get("ok"), "новый restore ждёт прежний")
            self.assertTrue(has_pending_restore(self.data_dir))
            with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
                 mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
                result = self.svc.handle_purge_all_data({"confirm": True})
        self.assertTrue(result.get("complete"), result)
        self.assertEqual(restore_staging_dirs(self.data_dir), [])
        self.assertFalse(has_pending_restore(self.data_dir))


if __name__ == "__main__":
    unittest.main()
