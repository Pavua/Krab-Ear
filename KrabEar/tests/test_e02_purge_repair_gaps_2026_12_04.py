"""Доделка E02: пути, по которым значения «до очистки» переживали privacy-purge.

Всё во временных каталогах; Keychain не трогается (проба и удаление подменяются).
"""

from __future__ import annotations

import errno
import json
import os
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import test_privacy_unknown_repair_2026_12_02 as fixtures
from backend.crypto_keystore import KeystoreUnavailable
from backend.history_service import HistoryService
from backend.plaintext_export_authorization import (
    MAX_POLICY_BYTES, POLICY_REVISION_KEY, PlaintextExportDenied, PolicyState,
)
from backend.privacy_purge_evidence import evidence_present, preserve_evidence
from backend.settings_backup import SettingsBackup
from backend.settings_service import SettingsService
from backend.state_store import (
    STARTUP_POLICY_LEFT_UNKNOWN, StateStore, StateStoreSettingsConflictError, StateStoreSettingsCorruptError,
)

_OLD = "synthetic-old-term"


class _Base(unittest.TestCase):
    setUp = fixtures.PrivacyUnknownRepairTests.setUp
    tearDown = fixtures.PrivacyUnknownRepairTests.tearDown
    _repair = fixtures.PrivacyUnknownRepairTests._repair
    _snapshot = fixtures.PrivacyUnknownRepairTests._snapshot

    def _history(self) -> HistoryService:
        history = HistoryService(store=self.store)
        history._settings_backup = self.svc._backup
        history._settings_svc = self.svc
        return history

    def _purge(self, history=None, *, legacy=False) -> dict:
        history = history or self._history()
        with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=legacy), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            return history.handle_purge_all_data({"confirm": True})

    def _purge_ok(self, history=None) -> None:
        result = self._purge(history)
        self.assertTrue(result.get("complete"), result)

    def _known_with_glossary(self, **overrides) -> None:
        self.store.save_settings(
            fixtures._real_copy(translation_glossary={_OLD: "value"}, **overrides),
            validated_repair=True)
        self.svc.invalidate_cache()

    def _files_holding_old_value(self) -> list[str]:
        needle = _OLD.encode("utf-8")
        return sorted(
            str(path.relative_to(self.data_dir))
            for path in self.data_dir.rglob("*")
            if path.is_file() and not path.is_symlink() and needle in path.read_bytes()
        )


class PristineProfileTests(unittest.TestCase):
    """Барьер очистки не должен менять решение «новый ли это профиль»."""

    def setUp(self) -> None:
        fixtures.PrivacyUnknownRepairTests.setUp(self)
        # Отдельный совсем пустой профиль: каталог создаёт само хранилище.
        self.fresh_dir = Path(self._tmp.name) / "fresh"
        self.fresh = StateStore(self.fresh_dir)
        self.fresh_svc = SettingsService(
            self.fresh, backup=SettingsBackup(self.fresh_dir / "settings_backups"))

    tearDown = fixtures.PrivacyUnknownRepairTests.tearDown

    def test_first_settings_write_on_pristine_profile_still_works(self) -> None:
        self.assertFalse(self.fresh.settings_path.exists())
        self.fresh_svc.handle_set_settings({"play_start_sound": False})
        snapshot = self.fresh.read_plaintext_policy_snapshot(timeout_sec=1.0)
        self.assertEqual(snapshot.state, PolicyState.KNOWN_OFF)

    def test_purge_of_profile_without_settings_does_not_make_it_new(self) -> None:
        history = HistoryService(store=self.fresh)
        history._settings_backup = self.fresh_svc._backup
        with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            result = history.handle_purge_all_data({"confirm": True})
        self.assertTrue(result.get("complete"), result)
        restarted = StateStore(self.fresh_dir)
        service = SettingsService(
            restarted, backup=SettingsBackup(self.fresh_dir / "settings_backups"))
        with self.assertRaises(StateStoreSettingsCorruptError):
            service.handle_set_settings({"play_start_sound": False})
        self.assertFalse(restarted.settings_path.exists())

    def test_purge_leaves_proof_that_the_profile_is_not_new(self) -> None:
        """Настройки есть, стартового маркера ещё нет: очистка обязана его оставить."""
        self.fresh.save_settings(fixtures._real_copy(), validated_repair=True)
        history = HistoryService(store=self.fresh)
        history._settings_backup = self.fresh_svc._backup
        with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            result = history.handle_purge_all_data({"confirm": True})
        self.assertTrue(result.get("complete"), result)
        self.fresh.settings_path.unlink()
        restarted = StateStore(self.fresh_dir)
        self.assertEqual(
            restarted.initialize_startup_plaintext_policy(new_profile=False), STARTUP_POLICY_LEFT_UNKNOWN)


class StaleReadWriterTests(_Base):
    """Прочитано до очистки — не записано после неё."""

    def test_glossary_csv_import_read_before_purge_is_refused(self) -> None:
        from backend.service import BackendService

        self._known_with_glossary()
        history = self._history()
        original = self.svc.cached_settings
        done: list[bool] = []

        def read_then_purge(*args, **kwargs):
            snapshot = original(*args, **kwargs)
            if not done:
                done.append(True)
                self._purge_ok(history)
            return snapshot

        stub = SimpleNamespace(_settings_svc=self.svc)
        with mock.patch.object(self.svc, "cached_settings", side_effect=read_then_purge):
            with self.assertRaises(PlaintextExportDenied):
                BackendService._handle_import_glossary_csv(
                    stub, {"csv": "source,target\nnew,entry\n", "mode": "merge"})
        self.assertEqual(done, [True])
        self.assertEqual(self._files_holding_old_value(), [])

    def test_recommended_setup_does_not_back_up_settings_read_before_purge(self) -> None:
        self._known_with_glossary()
        history = self._history()

        def probe_then_purge():
            self._purge_ok(history)
            return {"reachable": False}

        refusal = None
        with mock.patch.object(SettingsService, "_detect_tier_for_recommended_setup", return_value="low"):
            try:
                self.svc.handle_apply_recommended_setup(
                    {"dry_run": False, "keys": ["llm_rewrite_enabled", "smart_silence_skip_enabled"]},
                    probe_llm_fn=probe_then_purge, sensevoice_cached_fn=lambda: False)
            except (PlaintextExportDenied, StateStoreSettingsConflictError) as exc:
                refusal = exc
        # Главное — ни настройки, ни копия «до изменения» не получили прочитанное до очистки.
        self.assertEqual(self._files_holding_old_value(), [])
        self.assertIsInstance(refusal, PlaintextExportDenied)

    def test_manual_backup_does_not_keep_settings_read_before_purge(self) -> None:
        self._known_with_glossary()
        history = self._history()
        original = self.svc.cached_settings
        done: list[bool] = []

        def read_then_purge(*args, **kwargs):
            snapshot = original(*args, **kwargs)
            if not done:
                done.append(True)
                self._purge_ok(history)
            return snapshot

        with mock.patch.object(self.svc, "cached_settings", side_effect=read_then_purge):
            with self.assertRaises(PlaintextExportDenied):
                self.svc.handle_create_manual_settings_backup({"reason": "manual"})
        self.assertEqual(done, [True])
        self.assertEqual(self._files_holding_old_value(), [])

    def test_read_that_raced_with_purge_does_not_refill_settings_cache(self) -> None:
        self._known_with_glossary()
        history = self._history()
        original = self.store.load_settings
        raced: list[bool] = []

        def load_then_purge(*args, **kwargs):
            payload = original(*args, **kwargs)
            if not raced:
                raced.append(True)
                self._purge_ok(history)
            return payload

        with mock.patch.object(self.store, "load_settings", side_effect=load_then_purge):
            in_flight = self.svc.cached_settings()
        # Начатое до очистки чтение вправе вернуть старое своему вызывающему…
        self.assertIn(_OLD, in_flight["translation_glossary"])
        # …но не вправе оставить его в кэше для всех следующих.
        self.assertEqual(self.svc.cached_settings()["translation_glossary"], {})


class EvidenceDurabilityTests(_Base):
    def test_failed_evidence_write_leaves_no_half_record(self) -> None:
        with mock.patch("backend.privacy_purge_evidence.os.write",
                        side_effect=OSError(errno.ENOSPC, "no space")):
            with self.assertRaises(OSError):
                preserve_evidence(self.data_dir)
        # Оборванная запись не должна навсегда запирать и очистку, и ремонт.
        self.assertFalse(evidence_present(self.data_dir))
        preserve_evidence(self.data_dir)
        self.assertTrue(evidence_present(self.data_dir))

    def test_short_evidence_write_leaves_no_half_record(self) -> None:
        with mock.patch("backend.privacy_purge_evidence.os.write", return_value=1):
            with self.assertRaises(OSError):
                preserve_evidence(self.data_dir)
        self.assertFalse(evidence_present(self.data_dir))
        self.assertEqual(list(self.data_dir.glob(".purge-encryption-evidence*")), [])


class RepairKeyTests(_Base):
    def test_repair_after_unconfirmed_destruction_never_creates_replacement_key(self) -> None:
        """Журналов с ENC1 после очистки нет; без подтверждённого уничтожения ключ не заводится."""
        directory = self.data_dir / "settings_backups"
        directory.mkdir(exist_ok=True)
        payload = fixtures._real_copy(history_encryption_enabled=True)
        payload.pop("privacy_mode_enabled")
        (directory / "20261203T000000Z_settings.json").write_text(
            json.dumps(payload), encoding="utf-8")
        # Платформа без keystore: очистка полна, но уничтожение ключа ничем не подтверждено.
        with mock.patch("sys.platform", "linux"), \
             mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key",
                        side_effect=KeystoreUnavailable("synthetic")):
            result = self._history().handle_purge_all_data({"confirm": True})
        self.assertTrue(result.get("complete"), result)
        with mock.patch("backend.crypto_keystore.history_key_present", return_value=False), \
             mock.patch("backend.crypto_keystore.get_history_key",
                        side_effect=KeyError("no key")) as read_key, \
             mock.patch("backend.crypto_keystore.get_or_create_history_key") as create_key:
            result = self._repair()
        create_key.assert_not_called()
        read_key.assert_called()
        self.assertEqual(result, {"ok": False, "reason": "encryption_unavailable"})
        self.assertFalse(self.store.settings_path.exists())


class OversizeBackupTests(_Base):
    """Копия сверх предела не прочитана: отсутствие признака шифрования в ней не доказано."""

    def _oversize_copy(self) -> Path:
        directory = self.data_dir / "settings_backups"
        directory.mkdir(exist_ok=True)
        path = directory / "20261203T000000Z_settings.json"
        path.write_text(json.dumps(fixtures._real_copy(history_encryption_enabled=True)),
                        encoding="utf-8")
        os.truncate(path, MAX_POLICY_BYTES + 1)  # разреженный хвост: читатель отвергает по размеру
        return path

    def _older_off_copy(self) -> None:
        (self.data_dir / "settings_backups" / "20261201T000000Z_settings.json").write_text(
            json.dumps(fixtures._real_copy(history_encryption_enabled=False)), encoding="utf-8")

    def test_repair_does_not_confirm_encryption_off_past_an_oversize_copy(self) -> None:
        self._oversize_copy()
        self._older_off_copy()
        with mock.patch("backend.crypto_keystore.history_key_present", return_value=False), \
             mock.patch("backend.crypto_keystore.get_history_key", side_effect=KeyError("no key")), \
             mock.patch("backend.crypto_keystore.get_or_create_history_key") as create_key:
            result = self._repair()
        self.assertEqual(result, {"ok": False, "reason": "encryption_unavailable"})
        create_key.assert_not_called()
        self.assertFalse(self.store.settings_path.exists())

    def test_repair_with_oversize_copy_keeps_encryption_on_when_key_is_there(self) -> None:
        self._oversize_copy()
        self._older_off_copy()
        with mock.patch("backend.crypto_keystore.history_key_present", return_value=False), \
             mock.patch("backend.crypto_keystore.get_history_key", return_value=b"k" * 32):
            result = self._repair()
        self.assertTrue(result.get("ok"), result)
        self.assertTrue(result.get("history_encryption_enabled"), result)

    def test_purge_keeps_evidence_when_a_copy_is_oversize(self) -> None:
        """Очистка не отказывает из-за такой копии, но удаляя её, не забывает о ней."""
        path = self._oversize_copy()
        with mock.patch("backend.crypto_keystore.history_key_present", return_value=False):
            result = self._purge()
            self.assertTrue(result.get("complete"), result)
            self.assertFalse(path.exists())
            self.assertTrue(evidence_present(self.data_dir))


class PurgeStillWipesTests(_Base):
    def test_ambiguous_legacy_backups_do_not_stop_the_wipe(self) -> None:
        directory = self.data_dir / "settings_backups"
        directory.mkdir(exist_ok=True)
        payload = fixtures._real_copy(history_encryption_enabled=True)
        payload.pop("privacy_mode_enabled")
        (directory / "20261203T000000Z_settings.json").write_text(
            json.dumps(payload), encoding="utf-8")
        result = self._purge(legacy=True)
        self.assertFalse(result.get("complete"), result)
        self.assertEqual(result.get("errors"), ["settings_backups_legacy_ambiguous"])
        self.assertFalse(directory.exists(), "копии профиля обязаны удаляться")
        self.assertFalse(
            self.store.history_path.exists() and self.store.history_path.read_text(encoding="utf-8"),
            "история обязана быть стёрта")
        self.assertTrue(evidence_present(self.data_dir))

    def test_unparseable_settings_do_not_keep_glossary_through_purge_and_repair(self) -> None:
        glossary = '"translation_glossary": {"%s": "value"}' % _OLD
        cases = {
            "truncated": '{"history_encryption_enabled": false, %s' % glossary,
            "not_object": '[{%s}]' % glossary,
            "duplicate_keys": '{%s, %s}' % (glossary, glossary),
        }
        for name, text in cases.items():
            with self.subTest(name):
                self.store.settings_path.write_text(text, encoding="utf-8")
                self.svc.invalidate_cache()
                self._purge_ok()
                # Очистка политику не выбирает: файл остаётся «неизвестным».
                self.assertEqual(self._snapshot().state, PolicyState.UNKNOWN)
                self.assertEqual(self._files_holding_old_value(), [])
                repaired = self._repair()
                self.assertTrue(repaired.get("ok"), repaired)
                self.assertEqual(self._files_holding_old_value(), [])

    def test_parseable_unknown_settings_lose_glossary_and_keep_policy(self) -> None:
        """Разбираемый файл, не задающий политику: обычная запись его не принимает,
        и без адресной зачистки очистка не завершилась бы никогда.
        """
        cases = {
            "missing_key": {"history_encryption_enabled": False},
            "non_bool": {"privacy_mode_enabled": "yes", "history_encryption_enabled": False},
            "invalid_revision": {
                "privacy_mode_enabled": True, "history_encryption_enabled": False,
                POLICY_REVISION_KEY: "bad",
            },
        }
        for name, flags in cases.items():
            with self.subTest(name):
                self.store.settings_path.write_text(
                    json.dumps({**flags, "owner_note": "kept", "translation_glossary": {_OLD: "value"}}),
                    encoding="utf-8")
                self.svc.invalidate_cache()
                before = self._snapshot()
                self.assertEqual(before.state, PolicyState.UNKNOWN)
                self._purge_ok()
                # Снят только глоссарий: политику и прочие поля очистка не трогает.
                left = json.loads(self.store.settings_path.read_text(encoding="utf-8"))
                self.assertEqual(left, {**flags, "owner_note": "kept", "translation_glossary": {}})
                after = self._snapshot()
                self.assertEqual((after.state, after.reason), (before.state, before.reason))
                self.assertEqual(self._files_holding_old_value(), [])
                repaired = self._repair()
                self.assertTrue(repaired.get("ok"), repaired)
                self.assertEqual(self._files_holding_old_value(), [])

    def test_host_without_keychain_does_not_block_the_wipe(self) -> None:
        """Не-macOS: ключу негде лежать (шаг удаления ключа считает так же)."""
        with mock.patch("sys.platform", "linux"), \
             mock.patch("backend.crypto_keystore.history_key_present", return_value=None):
            result = self._purge()
        self.assertTrue(result.get("complete"), result)


if __name__ == "__main__":
    unittest.main()
