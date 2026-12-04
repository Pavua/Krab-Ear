import json
import threading
import unittest
from unittest import mock

from backend.history_service import HistoryService
from backend.settings_backup import SettingsBackup
from backend.settings_service import SettingsService
from backend.state_store import StateStore
from backend.privacy_purge_evidence import evidence_present, preserve_evidence
import test_privacy_unknown_repair_2026_12_02 as fixtures


class VanishedBackupTests(unittest.TestCase):
    setUp = fixtures.PrivacyUnknownRepairTests.setUp
    tearDown = fixtures.PrivacyUnknownRepairTests.tearDown
    _repair = fixtures.PrivacyUnknownRepairTests._repair

    def test_listed_backup_disappears_repair_refuses(self):
        directory = self.data_dir / "settings_backups"
        directory.mkdir(exist_ok=True)
        path = directory / "20261203T000000Z_evidence.json"
        payload = fixtures._real_copy(history_encryption_enabled=True)
        payload.pop("privacy_mode_enabled")
        path.write_text(json.dumps(payload), encoding="utf-8")
        self.assertFalse(self.store.settings_path.exists())
        original = self.svc._backup.list_backups_strict

        def list_then_remove(*args, **kwargs):
            entries = original(*args, **kwargs)
            self.assertEqual(len(entries), 1)
            path.unlink()
            return entries

        with mock.patch.object(self.svc._backup, "list_backups_strict", side_effect=list_then_remove), \
             mock.patch.object(StateStore, "_acquire_history_crypto_unlocked", return_value=None):
            result = self._repair()
        self.assertFalse(result.get("ok"), result)
        self.assertEqual(result.get("reason"), "backups_unreadable")
        self.assertFalse(self.store.settings_path.exists())

    def test_purge_does_not_restore_old_glossary_from_loaded_backup(self):
        directory = self.data_dir / "settings_backups"
        directory.mkdir(exist_ok=True)
        path = directory / "20261203T000000Z_settings.json"
        payload = fixtures._real_copy(translation_glossary={"old-secret": "old-value"})
        path.write_text(json.dumps(payload), encoding="utf-8")
        history = HistoryService(store=self.store)
        history._settings_backup = self.svc._backup
        original_repair = self.store.repair_privacy_policy
        purge_result = []
        purge_done = threading.Event()
        worker = None

        def purge():
            try:
                purge_result.append(history.handle_purge_all_data({"confirm": True}))
            finally:
                purge_done.set()

        def repair_after_purge_started(*args, **kwargs):
            nonlocal worker
            worker = threading.Thread(target=purge, daemon=True)
            worker.start()
            # При допустимой сериализации очистка может ждать ремонт.
            purge_done.wait(1)
            return original_repair(*args, **kwargs)

        with mock.patch.object(self.store, "repair_privacy_policy", side_effect=repair_after_purge_started), \
             mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            try:
                result = self._repair()
            finally:
                if worker is not None:
                    worker.join(8)
        self.assertTrue(purge_done.is_set(), "purge не завершился")
        self.assertTrue(purge_result and purge_result[0].get("ok"), purge_result)
        self.assertTrue(purge_result[0].get("complete"), purge_result[0].get("errors"))
        settings = json.loads(self.store.settings_path.read_text()) if self.store.settings_path.exists() else {}
        self.assertNotIn("old-secret", settings.get("translation_glossary", {}), result)

    def test_completed_purge_invalidates_already_read_backup(self):
        directory = self.data_dir / "settings_backups"
        directory.mkdir(exist_ok=True)
        (directory / "20261203T000000Z_settings.json").write_text(
            json.dumps(fixtures._real_copy(translation_glossary={"old-secret": "old-value"})),
            encoding="utf-8",
        )
        history = HistoryService(store=self.store)
        history._settings_backup = self.svc._backup
        original = self.svc._latest_valid_backup_for_repair
        purge_results = []

        def read_then_purge():
            backup = original()
            purge_results.append(history.handle_purge_all_data({"confirm": True}))
            return backup

        with mock.patch.object(self.svc, "_latest_valid_backup_for_repair", side_effect=read_then_purge), \
             mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            result = self._repair()
        self.assertTrue(purge_results[0].get("complete"), purge_results[0].get("errors"))
        self.assertFalse(result.get("ok"), result)
        self.assertEqual(result.get("reason"), "timeline_purge_in_progress")
        self.assertFalse(self.store.settings_path.exists())

    def test_completed_purge_invalidates_explicit_restore(self):
        from backend.plaintext_export_authorization import PlaintextExportDenied

        # Восстановление возможно только при известной политике (решение 04.12).
        self.store.save_settings(fixtures._real_copy(), validated_repair=True)
        self.svc.invalidate_cache()
        history = HistoryService(store=self.store)
        history._settings_backup = self.svc._backup
        stale = fixtures._real_copy(translation_glossary={"old-secret": "old-value"})
        purge_results = []

        after_purge: list[bytes] = []

        def read_then_purge(_backup_id):
            purge_results.append(history.handle_purge_all_data({"confirm": True}))
            self.assertTrue(purge_results[-1].get("complete"), purge_results[-1].get("errors"))
            after_purge.append(self.store.settings_path.read_bytes())
            return stale

        with mock.patch.object(self.svc._backup, "restore_backup", side_effect=read_then_purge), \
             mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            with self.assertRaises(PlaintextExportDenied):
                self.svc.handle_restore_settings_backup({"backup_id": "synthetic"})
        self.assertTrue(purge_results[0].get("complete"), purge_results[0].get("errors"))
        self.assertEqual(self.store.settings_path.read_bytes(), after_purge[0])
        self.assertNotIn(b"old-secret", after_purge[0])

    def test_completed_purge_does_not_create_pre_restore_backup(self):
        from backend.plaintext_export_authorization import PlaintextExportDenied

        self.store.save_settings(fixtures._real_copy(
            translation_glossary={"old-secret": "old-value"}), validated_repair=True)
        history = HistoryService(store=self.store)
        history._settings_backup = self.svc._backup
        stale = fixtures._real_copy()

        def read_then_purge(_backup_id):
            result = history.handle_purge_all_data({"confirm": True})
            self.assertTrue(result.get("complete"), result.get("errors"))
            return stale

        with mock.patch.object(self.svc._backup, "restore_backup", side_effect=read_then_purge), \
             mock.patch.object(self.svc._backup, "create_backup") as create_backup, \
             mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            with self.assertRaises(PlaintextExportDenied):
                self.svc.handle_restore_settings_backup({"backup_id": "synthetic"})
        create_backup.assert_not_called()

    def test_completed_purge_does_not_create_pre_set_backup(self):
        from backend.plaintext_export_authorization import PlaintextExportDenied
        from backend.state_store import StateStoreSettingsConflictError

        self.store.save_settings(fixtures._real_copy(
            translation_glossary={"old-secret": "old-value"}), validated_repair=True)
        history = HistoryService(store=self.store)
        history._settings_backup = self.svc._backup

        def purge_after_read(_params):
            result = history.handle_purge_all_data({"confirm": True})
            self.assertTrue(result.get("complete"), result.get("errors"))

        with mock.patch.object(self.svc, "_check_env_pinned", side_effect=purge_after_read), \
             mock.patch.object(self.svc._backup, "create_backup") as create_backup, \
             mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            with self.assertRaises((PlaintextExportDenied, StateStoreSettingsConflictError)):
                self.svc.handle_set_settings({"play_start_sound": False})
        self.assertEqual(create_backup.call_count, 0)

    def test_purge_invalidates_glossary_read_before_set(self):
        from backend.plaintext_export_authorization import PlaintextExportDenied
        from backend.translation_service import TranslationService

        self.store.save_settings(fixtures._real_copy(
            translation_glossary={"old-secret": "old-value"}), validated_repair=True)
        history = HistoryService(store=self.store)
        history._settings_backup = self.svc._backup
        translation = TranslationService(None, self.store, self.svc.cached_settings,
                                         self.svc.invalidate_cache, settings_svc=self.svc)
        original = self.svc._handle_set_settings_locked

        def purge_then_save(*args, **kwargs):
            result = history.handle_purge_all_data({"confirm": True})
            self.assertTrue(result.get("complete"), result.get("errors"))
            self.svc.invalidate_cache()
            return original(*args, **kwargs)

        with mock.patch.object(self.svc, "_handle_set_settings_locked", side_effect=purge_then_save), \
             mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            with self.assertRaises(PlaintextExportDenied):
                translation._locked_set_glossary_item("new", "entry")
        settings = json.loads(self.store.settings_path.read_text())
        self.assertNotIn("old-secret", settings.get("translation_glossary", {}))

    def test_purge_invalidates_glossary_read_in_all_write_paths(self):
        from backend.plaintext_export_authorization import PlaintextExportDenied
        from backend.translation_service import TranslationService

        for connected in (False, True):
            for operation in ("set", "remove"):
                with self.subTest(connected=connected, operation=operation):
                    self.store.save_settings(fixtures._real_copy(
                        translation_glossary={"old-secret": "old-value", "remove-me": "value"}),
                        validated_repair=True)
                    self.svc.invalidate_cache()
                    history = HistoryService(store=self.store)
                    history._settings_backup = self.svc._backup
                    original_read = self.svc.cached_settings

                    def read_then_purge():
                        snapshot = original_read()
                        result = history.handle_purge_all_data({"confirm": True})
                        self.assertTrue(result.get("complete"), result.get("errors"))
                        self.svc.invalidate_cache()
                        return snapshot

                    translation = TranslationService(
                        None, self.store, read_then_purge,
                        self.svc.invalidate_cache, settings_svc=self.svc if connected else None)
                    target = self.svc if connected else translation
                    attribute = "cached_settings" if connected else "_cached_settings"
                    with mock.patch.object(target, attribute, side_effect=read_then_purge), \
                         mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
                         mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
                        with self.assertRaises(PlaintextExportDenied):
                            if operation == "set":
                                translation._locked_set_glossary_item("new", "entry")
                            else:
                                translation._locked_remove_glossary_item("remove-me")
                    settings = json.loads(self.store.settings_path.read_text())
                    self.assertNotIn("old-secret", settings.get("translation_glossary", {}))

    def test_purge_then_repair_does_not_forget_encryption_evidence(self):
        directory = self.data_dir / "settings_backups"
        directory.mkdir(exist_ok=True)
        evidence = fixtures._real_copy(history_encryption_enabled=True)
        evidence.pop("privacy_mode_enabled")
        (directory / "20261203T000000Z_settings.json").write_text(
            json.dumps(evidence), encoding="utf-8"
        )
        history = HistoryService(store=self.store)
        history._settings_backup = self.svc._backup
        with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            purge = history.handle_purge_all_data({"confirm": True})
            self.assertTrue(purge.get("complete"), purge.get("errors"))
            result = self._repair()
        self.assertFalse(result.get("ok") and result.get("history_encryption_enabled") is False, result)

    def test_evidence_write_failure_is_reported_and_data_is_still_wiped(self):
        directory = self.data_dir / "settings_backups"
        directory.mkdir(exist_ok=True)
        path = directory / "20261203T000000Z_settings.json"
        evidence = fixtures._real_copy(history_encryption_enabled=True)
        evidence.pop("privacy_mode_enabled")
        path.write_text(json.dumps(evidence), encoding="utf-8")
        history = HistoryService(store=self.store)
        history._settings_backup = self.svc._backup
        # Решение владельца 04.12: удаляем всё равно, но не выдаём признак за записанный.
        with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.privacy_purge_evidence.preserve_evidence", side_effect=OSError("sync failed")), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True) as delete_key:
            result = history.handle_purge_all_data({"confirm": True})
        # Без записанного признака очистка не объявляет себя завершённой.
        self.assertFalse(result.get("complete"), result)
        self.assertEqual(result.get("errors"), ["encryption_evidence"], result)
        self.assertEqual(result.get("encryption_evidence"), "not_preserved", result)
        self.assertIn("encryption_evidence_not_preserved", result.get("warnings", []))
        self.assertTrue((self.data_dir / ".purge-pending").exists())
        self.assertFalse(path.exists())
        self.assertFalse(evidence_present(self.data_dir))
        delete_key.assert_called()
        repair = self._repair()
        self.assertFalse(repair.get("ok"), repair)
        self.assertFalse(self.store.settings_path.exists())
        with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            retry = history.handle_purge_all_data({"confirm": True})
        self.assertTrue(retry.get("complete"), retry)
        self.assertEqual(retry.get("encryption_evidence"), "preserved", retry)
        self.assertTrue(evidence_present(self.data_dir))

    def test_purge_encryption_evidence_survives_new_service(self):
        directory = self.data_dir / "settings_backups"
        directory.mkdir(exist_ok=True)
        evidence = fixtures._real_copy(history_encryption_enabled=True)
        evidence.pop("privacy_mode_enabled")
        (directory / "20261203T000000Z_settings.json").write_text(json.dumps(evidence), encoding="utf-8")
        history = HistoryService(store=self.store)
        history._settings_backup = self.svc._backup
        with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            purge = history.handle_purge_all_data({"confirm": True})
            self.assertTrue(purge.get("complete"), purge.get("errors"))
            restarted_store = StateStore(self.data_dir)
            restarted = SettingsService(restarted_store, backup=SettingsBackup(directory))
            result = restarted.handle_repair_privacy_policy({"confirm": True})
        self.assertFalse(result.get("ok") and result.get("history_encryption_enabled") is False, result)

    def test_purge_preserves_evidence_in_profile_with_custom_backup_directory(self):
        directory = self.data_dir / "settings_backups"
        directory.mkdir(exist_ok=True)
        payload = fixtures._real_copy(history_encryption_enabled=True)
        payload.pop("privacy_mode_enabled")
        (directory / "20261203T000000Z_settings.json").write_text(json.dumps(payload), encoding="utf-8")
        custom = self.data_dir / "custom_backups"
        custom.mkdir()
        history = HistoryService(store=self.store)
        history._settings_backup = SettingsBackup(custom)
        with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            result = history.handle_purge_all_data({"confirm": True})
        self.assertTrue(result.get("complete"), result)
        self.assertTrue(evidence_present(self.data_dir))

    def test_unknown_key_status_keeps_evidence_when_no_other_exists(self):
        history = HistoryService(store=self.store)
        history._settings_backup = self.svc._backup
        # Случай «ключ есть где спросить, но ответа нет» — это macOS с Keychain.
        with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("sys.platform", "darwin"), \
             mock.patch.object(SettingsService, "_probe_history_key_present", return_value=None), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True) as delete_key:
            result = history.handle_purge_all_data({"confirm": True})
        self.assertTrue(result.get("complete"), result)
        self.assertEqual(result.get("encryption_evidence"), "preserved", result)
        self.assertIn("encryption_evidence_unverified", result.get("warnings", []))
        self.assertTrue(evidence_present(self.data_dir))
        delete_key.assert_called()

    def test_known_unencrypted_policy_purge_clears_glossary(self):
        settings = fixtures._real_copy(translation_glossary={"synthetic": "value"})
        self.store.settings_path.write_text(json.dumps(settings), encoding="utf-8")
        history = HistoryService(store=self.store)
        history._settings_backup = self.svc._backup
        with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            result = history.handle_purge_all_data({"confirm": True})
        self.assertTrue(result.get("complete"), result)
        saved = json.loads(self.store.settings_path.read_text(encoding="utf-8"))
        self.assertEqual(saved["translation_glossary"], {})
        self.assertFalse(saved["history_encryption_enabled"])
        self.assertFalse(evidence_present(self.data_dir))

    def test_known_encrypted_policy_purge_clears_glossary(self):
        settings = fixtures._real_copy(
            history_encryption_enabled=True, translation_glossary={"synthetic": "value"}
        )
        self.store.settings_path.write_text(json.dumps(settings), encoding="utf-8")
        history = HistoryService(store=self.store)
        history._settings_backup = self.svc._backup
        with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            result = history.handle_purge_all_data({"confirm": True})
        self.assertTrue(result.get("complete"), result)
        saved = json.loads(self.store.settings_path.read_text(encoding="utf-8"))
        self.assertEqual(saved["translation_glossary"], {})
        self.assertTrue(saved["history_encryption_enabled"])

    def test_partial_settings_write_during_unknown_purge_cannot_retire_evidence(self):
        directory = self.data_dir / "settings_backups"
        directory.mkdir(exist_ok=True)
        payload = fixtures._real_copy(history_encryption_enabled=True)
        payload.pop("privacy_mode_enabled")
        (directory / "20261203T000000Z_settings.json").write_text(json.dumps(payload), encoding="utf-8")
        history = HistoryService(store=self.store)
        history._settings_backup = self.svc._backup
        from backend.privacy_purge_evidence import preserve_before_purge
        write_errors = []

        def preflight_then_write(store, backup):
            plan = preserve_before_purge(store, backup)
            try:
                store.save_settings({"play_start_sound": False})
            except Exception as exc:
                write_errors.append(exc)
            return plan

        with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.privacy_purge_evidence.preserve_before_purge", side_effect=preflight_then_write), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            result = history.handle_purge_all_data({"confirm": True})
        self.assertTrue(result.get("complete"), result)
        self.assertEqual(len(write_errors), 1)
        self.assertIsInstance(write_errors[0], fixtures.StateStoreSettingsCorruptError)
        self.assertTrue(evidence_present(self.data_dir))

    def test_purge_does_not_forget_encrypted_snapshot_evidence(self):
        snapshot = self.data_dir / "backups" / "snapshot_20261203"
        snapshot.mkdir(parents=True)
        (snapshot / "synthetic.enc").write_bytes(b"synthetic")
        history = HistoryService(store=self.store)
        history._settings_backup = self.svc._backup
        with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            purge = history.handle_purge_all_data({"confirm": True})
            self.assertTrue(purge.get("complete"), purge.get("errors"))
            self.assertFalse(snapshot.exists())
            result = self._repair()
        self.assertFalse(result.get("ok") and result.get("history_encryption_enabled") is False, result)

    def test_pending_purge_refuses_repair_without_writing_settings(self):
        (self.data_dir / ".purge-pending").write_bytes(b"pending")
        result = self._repair()
        self.assertFalse(result.get("ok"), result)
        self.assertFalse(self.store.settings_path.exists())
        self.assertEqual(self.audit.events, [])

    def test_preserved_evidence_requires_key_during_repair(self):
        preserve_evidence(self.data_dir)
        with mock.patch.object(StateStore, "_acquire_history_crypto_unlocked", return_value=None):
            result = self._repair()
        self.assertEqual(result, {"ok": False, "reason": "encryption_unavailable"})
        self.assertFalse(self.store.settings_path.exists())
        self.assertEqual(self.audit.events, [])

    def test_successful_repair_retires_preserved_evidence(self):
        preserve_evidence(self.data_dir)
        with mock.patch.object(StateStore, "_acquire_history_crypto_unlocked", return_value=object()):
            result = self._repair()
        self.assertTrue(result.get("ok"), result)
        self.assertTrue(result.get("history_encryption_enabled"), result)
        self.assertFalse(evidence_present(self.data_dir))
