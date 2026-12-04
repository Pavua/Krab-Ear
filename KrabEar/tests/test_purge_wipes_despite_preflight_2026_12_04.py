"""Решение владельца 04.12: явная полная очистка удаляет данные и при непрошедшей проверке.

Перед удалением остаётся только консервативный признак «шифрование могло быть
включено» без пользовательских данных. Всё во временных каталогах; Keychain не
трогается (проба, чтение, создание и удаление ключа подменяются).
"""

from __future__ import annotations

import errno
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import test_privacy_unknown_repair_2026_12_02 as fixtures
from backend import privacy_purge_evidence
from backend.crypto_keystore import HistoryKeyMissing
from backend.plaintext_export_authorization import MAX_POLICY_BYTES, PolicyState
from backend.privacy_purge_evidence import evidence_present
from backend.state_store import StateStore
from test_e02_purge_repair_gaps_2026_12_04 import _OLD, _Base
from test_plaintext_export_integration import IsolatedBackend

_PENDING = ".purge-pending"


class _Forced(_Base):
    def setUp(self) -> None:
        super().setUp()
        self.store.history_path.write_text(
            json.dumps({"id": "a1", "text": _OLD}) + "\n", encoding="utf-8")
        self.backups = self.data_dir / "settings_backups"
        outside = tempfile.TemporaryDirectory()
        self.addCleanup(outside.cleanup)
        self.outside = Path(outside.name)

    def _copy(self, name: str = "20261203T000000Z_settings.json", **overrides) -> Path:
        self.backups.mkdir(exist_ok=True)
        path = self.backups / name
        path.write_text(json.dumps(fixtures._real_copy(
            translation_glossary={_OLD: "value"}, **overrides)), encoding="utf-8")
        return path

    def _outside_file(self) -> tuple[Path, bytes]:
        target = self.outside / "settings.json"
        target.write_text(json.dumps(fixtures._real_copy(translation_glossary={_OLD: "value"})),
                          encoding="utf-8")
        return target, target.read_bytes()

    def _assert_wiped(self, result: dict) -> None:
        self.assertTrue(result.get("ok"), result)
        self.assertTrue(result.get("complete"), result)
        self.assertEqual(result.get("errors"), [])
        self.assertFalse((self.data_dir / _PENDING).exists(), "приложение осталось запертым")
        self.assertFalse(os.path.lexists(self.backups))
        self.assertEqual(self._files_holding_old_value(), [])

    def _assert_marker_kept(self, result: dict) -> None:
        """Признак без пользовательских данных плюс подтверждённое уничтожение ключа."""
        self.assertEqual(result.get("encryption_evidence"), "preserved", result)
        self.assertTrue(evidence_present(self.data_dir))
        self.assertEqual(
            (self.data_dir / ".purge-encryption-evidence").read_bytes(), b"ENC1 KEY_DESTROYED\n")

    def _repair_with_empty_keystore(self):
        with mock.patch("backend.crypto_keystore.history_key_present", return_value=False), \
             mock.patch("backend.crypto_keystore.get_history_key",
                        side_effect=HistoryKeyMissing("synthetic")), \
             mock.patch("backend.crypto_keystore.get_or_create_history_key",
                        return_value=bytes(32)) as create_key:
            result = self._repair()
        return result, create_key

    def _assert_repair_never_off_and_replaces_the_destroyed_key(self) -> None:
        """Решение владельца: после подтверждённого уничтожения ремонт заводит новый ключ."""
        result, create_key = self._repair_with_empty_keystore()
        create_key.assert_called_once_with()
        self.assertTrue(result.get("ok"), result)
        self.assertIs(result.get("history_encryption_enabled"), True, result)
        self.assertEqual(self._snapshot().state, PolicyState.KNOWN_ON)


class FailedVerificationStillWipesTests(_Forced):
    def test_unreadable_backup(self) -> None:
        path = self._copy()
        path.chmod(0)
        os.mkfifo(self.backups / "20261204T000000Z_pipe.json")
        result = self._purge()
        self._assert_wiped(result)
        self._assert_marker_kept(result)
        self.assertIn("encryption_evidence_unverified", result.get("warnings", []))
        self._assert_repair_never_off_and_replaces_the_destroyed_key()

    def test_more_than_fifty_backups(self) -> None:
        for index in range(51):
            self._copy(f"20261203T000000_{index:06d}Z_settings.json")
        result = self._purge()
        self._assert_wiped(result)
        self._assert_marker_kept(result)
        self._assert_repair_never_off_and_replaces_the_destroyed_key()

    def test_symlinked_settings_removes_only_the_link(self) -> None:
        target, before = self._outside_file()
        self.store.settings_path.symlink_to(target)
        result = self._purge()
        self._assert_wiped(result)
        self._assert_marker_kept(result)
        self.assertFalse(os.path.lexists(self.store.settings_path))
        self.assertEqual(target.read_bytes(), before, "цель ссылки вне профиля тронута")
        self.assertIn("settings_symlink_removed_target_untouched", result.get("warnings", []))
        self._assert_repair_never_off_and_replaces_the_destroyed_key()

    def test_symlinked_backup_directory_removes_only_the_link(self) -> None:
        """Копии за ссылкой не удалены: этот прогон честно неполный, повтор завершается."""
        target, before = self._outside_file()
        self.backups.symlink_to(self.outside, target_is_directory=True)
        result = self._purge()
        self.assertFalse(result.get("complete"), result)
        self.assertEqual(result.get("errors"), ["settings_backups_profile"])
        self.assertTrue((self.data_dir / _PENDING).exists())
        self.assertFalse(os.path.lexists(self.backups))
        self.assertEqual(target.read_bytes(), before)
        self.assertIn("settings_backups_symlink_removed_target_untouched", result.get("warnings", []))
        self.assertEqual(self.store.history_path.read_text(encoding="utf-8")
                         if self.store.history_path.exists() else "", "")
        self._assert_marker_kept(result)
        retry = self._purge()
        self._assert_wiped(retry)
        self._assert_marker_kept(retry)
        self.assertEqual(target.read_bytes(), before)
        self._assert_repair_never_off_and_replaces_the_destroyed_key()

    def test_removed_backup_link_does_not_lock_out_retries_when_another_step_fails(self) -> None:
        """Снятая ссылка меняет путь копий: повторы не должны отвергаться по marker'у навсегда."""
        target, before = self._outside_file()
        self.backups.symlink_to(self.outside, target_is_directory=True)
        self.store.settings_path.mkdir()
        first = self._purge()
        self.assertFalse(first.get("complete"), first)
        second = self._purge()
        self.assertFalse(second.get("complete"), second)
        self.assertIn("translation_glossary", second.get("errors", []))
        self.store.settings_path.rmdir()
        third = self._purge()
        self._assert_wiped(third)
        self.assertEqual(target.read_bytes(), before)

    def test_symlinked_backup_file_removes_only_the_link(self) -> None:
        target, before = self._outside_file()
        self.backups.mkdir()
        (self.backups / "20261203T000000Z_link.json").symlink_to(target)
        result = self._purge()
        self.assertTrue(result.get("complete"), result)
        self.assertFalse(os.path.lexists(self.backups))
        self.assertEqual(target.read_bytes(), before)
        self.assertIn("settings_backups_symlink_entries_target_untouched", result.get("warnings", []))
        self._assert_marker_kept(result)

    def test_unknown_key_status_on_macos(self) -> None:
        with mock.patch("sys.platform", "darwin"), \
             mock.patch("backend.crypto_keystore.history_key_present", return_value=None):
            result = self._purge()
        self._assert_wiped(result)
        self._assert_marker_kept(result)
        self.assertIn("encryption_evidence_unverified", result.get("warnings", []))
        self._assert_repair_never_off_and_replaces_the_destroyed_key()

    def test_unreadable_settings_file(self) -> None:
        self.store.settings_path.write_text(
            json.dumps(fixtures._real_copy(translation_glossary={_OLD: "value"})), encoding="utf-8")
        self.store.settings_path.chmod(0)
        result = self._purge()
        self._assert_wiped(result)
        self._assert_marker_kept(result)
        self.assertIn("settings_unreadable_emptied", result.get("warnings", []))
        self._assert_repair_never_off_and_replaces_the_destroyed_key()

    def test_oversize_settings_file(self) -> None:
        self.store.settings_path.write_text(
            json.dumps(fixtures._real_copy(translation_glossary={_OLD: "value"})), encoding="utf-8")
        os.truncate(self.store.settings_path, MAX_POLICY_BYTES + 1)
        result = self._purge()
        self._assert_wiped(result)
        self._assert_marker_kept(result)
        self._assert_repair_never_off_and_replaces_the_destroyed_key()

    def test_fifo_in_place_of_settings(self) -> None:
        os.mkfifo(self.store.settings_path)
        result = self._purge()
        self._assert_wiped(result)
        self._assert_marker_kept(result)
        self.assertIn("settings_non_regular_removed", result.get("warnings", []))
        self._assert_repair_never_off_and_replaces_the_destroyed_key()


class MarkerWriteFailureTests(_Forced):
    def test_marker_written_after_the_wipe_when_first_attempt_fails(self) -> None:
        self._copy()
        real = privacy_purge_evidence.preserve_evidence
        attempts: list[bool] = []

        def fail_before_the_wipe(directory):
            attempts.append(self.backups.exists())
            if len(attempts) == 1:
                raise OSError(errno.ENOSPC, "no space")
            real(directory)

        with mock.patch.object(privacy_purge_evidence, "preserve_evidence",
                               side_effect=fail_before_the_wipe), \
             mock.patch("backend.crypto_keystore.history_key_present", return_value=True):
            result = self._purge()
        self._assert_wiped(result)
        self._assert_marker_kept(result)
        self.assertEqual(attempts, [True, False], "повтор обязан идти после стирания")
        self.assertNotIn("encryption_evidence_not_preserved", result.get("warnings", []))

    def test_marker_that_cannot_be_written_is_reported_and_data_still_wiped(self) -> None:
        self._copy(history_encryption_enabled=True)
        with mock.patch.object(privacy_purge_evidence, "preserve_evidence",
                               side_effect=OSError(errno.EIO, "disk")):
            result = self._purge()
        self.assertFalse(result.get("complete"), result)
        self.assertEqual(result.get("errors"), ["encryption_evidence"])
        self.assertEqual(result.get("encryption_evidence"), "not_preserved", result)
        self.assertIn("encryption_evidence_not_preserved", result.get("warnings", []))
        self.assertFalse(evidence_present(self.data_dir))
        # Признаком остаётся сам intent; данные при этом уже стёрты.
        self.assertTrue((self.data_dir / _PENDING).exists())
        self.assertFalse(os.path.lexists(self.backups))
        self.assertEqual(self._files_holding_old_value(), [])
        repair, create_key = self._repair_with_empty_keystore()
        create_key.assert_not_called()
        self.assertFalse(repair.get("ok"), repair)
        retry = self._purge()
        self._assert_wiped(retry)
        self._assert_marker_kept(retry)

    def test_profile_marker_failure_does_not_refuse_and_is_reported(self) -> None:
        self._copy()
        with mock.patch.object(StateStore, "require_profile_marker_unlocked",
                               side_effect=OSError(errno.EIO, "disk")):
            result = self._purge()
        self._assert_wiped(result)
        self.assertIn("profile_marker_not_written", result.get("warnings", []))


class HonestIncompleteTests(_Forced):
    def test_deletion_that_really_fails_still_keeps_the_pending_marker(self) -> None:
        """Каталог на месте settings.json не удаляется вслепую: очистка не завершена и это видно."""
        self.store.settings_path.mkdir()
        (self.store.settings_path / "foreign").write_text("keep", encoding="utf-8")
        result = self._purge()
        self.assertFalse(result.get("complete"), result)
        self.assertIn("translation_glossary", result.get("errors", []))
        self.assertTrue((self.data_dir / _PENDING).exists())
        self.assertEqual((self.store.settings_path / "foreign").read_text(encoding="utf-8"), "keep")
        self.assertEqual(self.store.history_path.read_text(encoding="utf-8")
                         if self.store.history_path.exists() else "", "")
        self._assert_marker_kept(result)

    def test_known_policy_purge_reports_that_no_marker_was_needed(self) -> None:
        self._known_with_glossary()
        result = self._purge()
        self.assertTrue(result.get("complete"), result)
        self.assertEqual(result.get("encryption_evidence"), "not_needed", result)
        self.assertEqual(result.get("warnings"), [])
        self.assertFalse(evidence_present(self.data_dir))


class RunningBackendTests(unittest.TestCase):
    """Тот же исход через настоящий изолированный backend и сокет: приложение не заперто."""

    def _purge_through_backend(self, plant) -> None:
        with tempfile.TemporaryDirectory(prefix="ear-forced-", dir="/tmp") as directory:
            root = Path(directory).resolve()
            backend = IsolatedBackend(root, crypto_key=os.urandom(32)).start()
            try:
                self.assertTrue(backend.call("add_history_item", text="synthetic-record")["ok"])
                profile = root / "profile"
                target = root / "foreign-settings.json"
                target.write_text('{"synthetic":true}', encoding="utf-8")
                plant(profile, target)
                result = backend.call("purge_all_data", confirm=True)["result"]
                self.assertTrue(result.get("complete"), result)
                self.assertEqual(result.get("encryption_evidence"), "preserved", result)
                self.assertFalse((profile / _PENDING).exists())
                self.assertEqual(target.read_text(encoding="utf-8"), '{"synthetic":true}')
                self.assertTrue(backend.call("get_history_page")["ok"], "приложение заперто")
                repair = backend.call("repair_privacy_policy", confirm=True)
                outcome = repair.get("result") or {}
                self.assertFalse(
                    outcome.get("ok") and outcome.get("history_encryption_enabled") is False, repair)
            finally:
                backend.close()

    def test_symlinked_settings_and_unreadable_backup(self) -> None:
        def plant(profile: Path, target: Path) -> None:
            settings = profile / "settings.json"
            settings.unlink(missing_ok=True)
            settings.symlink_to(target)
            backups = profile / "settings_backups"
            backups.mkdir(exist_ok=True)
            os.mkfifo(backups / "20261204T000000Z_pipe.json")

        self._purge_through_backend(plant)

    def test_fifo_in_place_of_settings(self) -> None:
        def plant(profile: Path, target: Path) -> None:
            settings = profile / "settings.json"
            settings.unlink(missing_ok=True)
            os.mkfifo(settings)

        self._purge_through_backend(plant)


if __name__ == "__main__":
    unittest.main()
