"""Проверки восстановления приватности при неполных признаках шифрования."""

import json
import os
import unittest
from unittest import mock
import test_privacy_unknown_repair_2026_12_02 as repair_fixture
from test_privacy_unknown_repair_2026_12_02 import SettingsBackup, _real_copy, StateStore, SENTINEL


class PrivacyRepairEncryptionEvidenceTests(unittest.TestCase):
    setUp = repair_fixture.PrivacyUnknownRepairTests.setUp
    tearDown = repair_fixture.PrivacyUnknownRepairTests.tearDown
    _repair = repair_fixture.PrivacyUnknownRepairTests._repair
    _repair_with_crypto = repair_fixture.PrivacyUnknownRepairTests._repair_with_crypto

    def test_fifo_backup_is_rejected_without_metadata_read(self):
        backup_dir = self.data_dir / 'settings_backups'
        backup_dir.mkdir(exist_ok=True)
        os.mkfifo(backup_dir / '20261203T000000Z_test.json')
        with mock.patch.object(SettingsBackup, '_parse_file_info', side_effect=AssertionError('unsafe metadata read')):
            result = self._repair()
        self.assertEqual(result['reason'], 'backups_unreadable')
        self.assertFalse(self.store.settings_path.exists())
        self.assertEqual(self.audit.events, [])

    def test_manual_rotation_cannot_evict_encryption_evidence_when_unknown(self):
        backup_dir = self.data_dir / 'settings_backups'
        backup_id = SettingsBackup(backup_dir).create_backup(
            _real_copy(history_encryption_enabled=True), reason='evidence')
        path = backup_dir / (backup_id + '.json')
        original = path.read_bytes()
        for _ in range(10):
            with self.assertRaises(ValueError):
                self.svc.handle_create_manual_settings_backup({})
        self.assertEqual(path.read_bytes(), original)
        with mock.patch.object(StateStore, '_acquire_history_crypto_unlocked', return_value=None):
            self.assertFalse(self._repair()['ok'])

    def test_recommended_setup_cannot_create_backup_when_unknown(self):
        with mock.patch.object(self.svc._backup, 'create_backup') as create:
            with self.assertRaises(ValueError):
                self.svc.handle_apply_recommended_setup(
                    {'dry_run': False}, probe_llm_fn=lambda: {}, sensevoice_cached_fn=lambda: False)
        create.assert_not_called()

    def test_restore_does_not_create_backup_when_unknown(self):
        backup_id = self.svc._backup.create_backup(_real_copy(), reason='source')
        with mock.patch.object(self.svc._backup, 'create_backup') as create:
            with mock.patch.object(self.svc, '_save_validated_settings') as save:
                with self.assertRaises(ValueError) as refused:
                    self.svc.handle_restore_settings_backup({'backup_id': backup_id})
        self.assertEqual(refused.exception.code, 'privacy_policy_unknown')
        create.assert_not_called()
        save.assert_not_called()

    def test_manual_backup_still_works_when_policy_known(self):
        self.assertTrue(self._repair()['ok'])
        result = self.svc.handle_create_manual_settings_backup({})
        self.assertTrue((self.data_dir / 'settings_backups' / (result['backup_id'] + '.json')).exists())

    def test_backup_scan_limit_refuses_incomplete_encryption_search(self):
        backup_dir = self.data_dir / 'settings_backups'
        backup_dir.mkdir(exist_ok=True)
        old = backup_dir / '0000000000000000_old.json'
        old.write_text(json.dumps(_real_copy(history_encryption_enabled=True)))
        original = old.read_bytes()
        for index in range(50):
            (backup_dir / f'{index + 1:016d}_new.json').write_text(json.dumps(_real_copy()))
        result = self._repair()
        assert not result.get('ok'), result
        assert not self.store.settings_path.exists()
        assert old.read_bytes() == original
        assert self.audit.events == []

    def test_backup_scan_exact_limit_still_repairs(self):
        backup_dir = self.data_dir / 'settings_backups'
        backup_dir.mkdir(exist_ok=True)
        for index in range(50):
            (backup_dir / f'{index:016d}_new.json').write_text(json.dumps(_real_copy()))
        result = self._repair()
        assert result.get('ok'), result
        assert result['history_encryption_enabled'] is False

    def test_partial_current_encryption_on_key_unavailable(self):
        raw = json.dumps({'history_encryption_enabled': True}).encode()
        self.store.settings_path.write_bytes(raw)
        with mock.patch.object(StateStore, '_acquire_history_crypto_unlocked', return_value=None):
            result = self._repair()
        assert result == {'ok': False, 'reason': 'encryption_unavailable'}, result
        assert self.store.settings_path.read_bytes() == raw
        assert self.audit.events == []

    def test_incomplete_backup_encryption_on_key_unavailable(self):
        backup = _real_copy(history_encryption_enabled=True)
        backup.pop('privacy_mode_enabled')
        SettingsBackup(self.data_dir / 'settings_backups').create_backup(backup, reason='partial')
        backup_files = list((self.data_dir / 'settings_backups').glob('*.json'))
        assert len(backup_files) == 1
        original_backup = backup_files[0].read_bytes()
        with mock.patch.object(StateStore, '_acquire_history_crypto_unlocked', return_value=None):
            result = self._repair()
        assert result == {'ok': False, 'reason': 'encryption_unavailable'}, result
        assert not self.store.settings_path.exists()
        assert backup_files[0].read_bytes() == original_backup
        assert self.audit.events == []

    def test_incomplete_backup_with_key_does_not_restore_other_settings(self):
        backup = _real_copy(history_encryption_enabled=True)
        backup.pop('privacy_mode_enabled')
        SettingsBackup(self.data_dir / 'settings_backups').create_backup(backup, reason='partial')
        result = self._repair_with_crypto()
        assert result['ok'] is True
        assert result['source'] == 'defaults'
        assert result['history_encryption_enabled'] is True
        assert 'older_backup_flag' in result['encryption_evidence']

    def test_non_boolean_backup_flag_is_not_encryption_evidence(self):
        backup = _real_copy()
        backup.pop('privacy_mode_enabled')
        backup['history_encryption_enabled'] = 'true'
        SettingsBackup(self.data_dir / 'settings_backups').create_backup(backup, reason='invalid')
        result = self._repair()
        assert result['ok'] is True
        assert result['source'] == 'defaults'
        assert result['history_encryption_enabled'] is False

    def test_existing_encrypted_history_disallows_creating_a_new_key(self):
        raw = json.dumps({'history_encryption_enabled': True}).encode()
        self.store.settings_path.write_bytes(raw)
        history = f'{SENTINEL}AAAA\n'.encode()
        self.store.history_path.write_bytes(history)
        with mock.patch('backend.history_crypto.build_history_crypto', return_value=None) as provider:
            result = self._repair()
        assert result == {'ok': False, 'reason': 'encryption_unavailable'}, result
        provider.assert_called_once_with(allow_create=False)
        assert self.store.settings_path.read_bytes() == raw
        assert self.store.history_path.read_bytes() == history

    def test_encrypted_snapshot_without_key_never_creates_replacement_key(self):
        (self.data_dir / 'backups' / 'auto_snapshot_20261201T000000Z').mkdir(parents=True)

        def fake_provider(*, allow_create=True):
            return object() if allow_create else None
        with mock.patch('backend.history_crypto.build_history_crypto', side_effect=fake_provider) as provider:
            result = self._repair()
        assert result == {'ok': False, 'reason': 'encryption_unavailable'}, result
        assert not self.store.settings_path.exists()
        assert all(call.kwargs.get('allow_create') is False for call in provider.call_args_list)
