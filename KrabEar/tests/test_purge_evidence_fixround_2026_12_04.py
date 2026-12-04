"""Признак шифрования после очистки: выход из тупика и отказоустойчивость.

- новый ключ истории ремонт создаёт только после очистки, подтвердившей
  уничтожение прежнего, и только когда шифртекста нигде не осталось;
- непроверяемый узел на месте признака считается признаком и не ломает запись
  настроек, ремонт и очистку;
- не записавшийся признак оставляет очистку незавершённой.

Всё во временных каталогах; Keychain не трогается.
"""

from __future__ import annotations

import errno
import json
import os
import unittest
from unittest import mock

import test_privacy_unknown_repair_2026_12_02 as fixtures
from backend import privacy_purge_evidence
from backend.crypto_keystore import HistoryKeyMissing, KeystoreUnavailable
from backend.history_crypto import SENTINEL
from backend.plaintext_export_authorization import PolicyState
from backend.privacy_purge_evidence import evidence_present, preserve_evidence
from backend.settings_backup import SettingsBackup
from backend.state_store import StateStore
from test_e02_purge_repair_gaps_2026_12_04 import _OLD, _Base

_PENDING = ".purge-pending"
_EVIDENCE = ".purge-encryption-evidence"
_PLAIN = b"ENC1\n"
_DESTROYED = b"ENC1 KEY_DESTROYED\n"
_REFUSED = {"ok": False, "reason": "encryption_unavailable"}


class _Profile(_Base):
    """Профиль с UNKNOWN-политикой, у которого шифрование было включено."""

    def setUp(self) -> None:
        super().setUp()
        self.store.history_path.write_text(
            json.dumps({"id": "a1", "text": _OLD}) + "\n", encoding="utf-8")
        self.evidence = self.data_dir / _EVIDENCE

    def _purge_with_key(self, *, delete=True, history=None) -> dict:
        """Очистка профиля, у которого в keystore лежит ключ."""
        kwargs = {"side_effect": delete} if isinstance(delete, BaseException) else {"return_value": delete}
        history = history or self._history()
        with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.history_key_present", return_value=True), \
             mock.patch("backend.crypto_keystore.delete_history_key", **kwargs):
            return history.handle_purge_all_data({"confirm": True})

    def _repair_events(self) -> list[str]:
        return [action for _, action, _ in self.audit.events if action.startswith("privacy_policy_repair")]

    def _repair_keystore(self, *, key_present=False):
        """Ремонт с пустым keystore; возвращает (ответ, mock создания ключа, события на момент создания)."""
        seen: list[list[str]] = []

        def create():
            seen.append(self._repair_events())
            return bytes(32)

        with mock.patch("backend.crypto_keystore.history_key_present", return_value=key_present), \
             mock.patch("backend.crypto_keystore.get_history_key",
                        side_effect=HistoryKeyMissing("synthetic")), \
             mock.patch("backend.crypto_keystore.get_or_create_history_key",
                        side_effect=create) as created:
            result = self._repair()
        return result, created, seen


class NewKeyAfterConfirmedDestructionTests(_Profile):
    def test_repair_after_confirmed_destruction_creates_a_new_key(self) -> None:
        result = self._purge_with_key()
        self.assertTrue(result.get("complete"), result)
        self.assertEqual(self.evidence.read_bytes(), _DESTROYED)
        repaired, created, seen = self._repair_keystore()
        self.assertTrue(repaired.get("ok"), repaired)
        self.assertIs(repaired["history_encryption_enabled"], True)
        created.assert_called_once_with()
        self.assertEqual(seen, [["privacy_policy_repair_intent"]],
                         "намерение обязано быть записано до создания ключа")
        self.assertEqual(self._snapshot().state, PolicyState.KNOWN_ON)
        self.assertFalse(os.path.lexists(self.evidence))

    def test_unconfirmed_audit_creates_no_key(self) -> None:
        self._purge_with_key()
        self.audit.outcome = "not_written"
        repaired, created, _ = self._repair_keystore()
        self.assertEqual(repaired, {"ok": False, "reason": "audit_unconfirmed"})
        created.assert_not_called()
        self.assertEqual(self.evidence.read_bytes(), _DESTROYED)

    def test_second_purge_keeps_the_record(self) -> None:
        self._purge_with_key()
        self.assertTrue(self._purge_with_key().get("complete"))
        self.assertEqual(self.evidence.read_bytes(), _DESTROYED)

    def test_unconfirmed_destruction_records_nothing(self) -> None:
        result = self._purge_with_key(delete=False)
        self.assertFalse(result.get("complete"), result)
        self.assertEqual(self.evidence.read_bytes(), _PLAIN)
        # Очистка не завершена (intent на диске): ремонт отказывает и ключ не создаёт.
        repaired, created, _ = self._repair_keystore()
        self.assertFalse(repaired.get("ok"), repaired)
        created.assert_not_called()

    def test_platform_without_keystore_is_not_a_confirmation(self) -> None:
        with mock.patch("sys.platform", "linux"):
            result = self._purge_with_key(delete=KeystoreUnavailable("synthetic"))
        self.assertTrue(result.get("complete"), result)
        self.assertEqual(self.evidence.read_bytes(), _PLAIN)

    def test_plain_evidence_never_creates_a_key(self) -> None:
        preserve_evidence(self.data_dir)
        repaired, created, _ = self._repair_keystore()
        self.assertEqual(repaired, _REFUSED)
        created.assert_not_called()

    def _assert_no_key_after(self, plant) -> None:
        self.assertTrue(self._purge_with_key().get("complete"))
        plant()
        repaired, created, _ = self._repair_keystore()
        self.assertEqual(repaired, _REFUSED)
        created.assert_not_called()
        self.assertEqual(self._snapshot().state, PolicyState.UNKNOWN)

    def test_encrypted_journal_blocks_a_new_key(self) -> None:
        self._assert_no_key_after(lambda: self.store.history_path.write_text(
            SENTINEL + "AAAA\n", encoding="utf-8"))

    def test_encrypted_copy_in_backups_blocks_a_new_key(self) -> None:
        def plant() -> None:
            copy = self.data_dir / "backups" / "manual"
            copy.mkdir(parents=True)
            (copy / "history.ndjson").write_text(SENTINEL + "AAAA\n", encoding="utf-8")

        self._assert_no_key_after(plant)

    def test_encrypted_snapshot_directory_blocks_a_new_key(self) -> None:
        self._assert_no_key_after(
            lambda: (self.data_dir / "backups" / "snapshot_x").mkdir(parents=True))

    def test_unverifiable_backup_entry_blocks_a_new_key(self) -> None:
        def plant() -> None:
            copy = self.data_dir / "backups" / "manual"
            copy.mkdir(parents=True)
            (copy / "blob.bin").write_bytes(b"\xff\xfe\x00")

        self._assert_no_key_after(plant)

    def test_symlink_in_backups_blocks_a_new_key(self) -> None:
        def plant() -> None:
            backups = self.data_dir / "backups"
            backups.mkdir(exist_ok=True)
            (backups / "link").symlink_to(self.data_dir / "nowhere")

        self._assert_no_key_after(plant)

    def test_leftover_restore_staging_blocks_a_new_key(self) -> None:
        self._assert_no_key_after(lambda: (self.data_dir / ".a52b2-restore-x").mkdir())

    def test_unknown_keystore_state_blocks_a_new_key(self) -> None:
        self._purge_with_key()
        repaired, created, _ = self._repair_keystore(key_present=None)
        self.assertEqual(repaired, _REFUSED)
        created.assert_not_called()

    def test_plaintext_backup_does_not_block_a_new_key(self) -> None:
        self._purge_with_key()
        copy = self.data_dir / "backups" / "manual"
        copy.mkdir(parents=True)
        (copy / "history.ndjson").write_text('{"id": "n1"}\n', encoding="utf-8")
        repaired, created, _ = self._repair_keystore()
        self.assertTrue(repaired.get("ok"), repaired)
        created.assert_called_once_with()

    def test_failed_key_creation_is_reported_and_policy_stays_unknown(self) -> None:
        self._purge_with_key()
        with mock.patch("backend.crypto_keystore.history_key_present", return_value=False), \
             mock.patch("backend.crypto_keystore.get_history_key",
                        side_effect=HistoryKeyMissing("synthetic")), \
             mock.patch("backend.crypto_keystore.get_or_create_history_key",
                        side_effect=KeystoreUnavailable("synthetic")):
            result = self._repair()
        self.assertEqual(result, _REFUSED)
        self.assertEqual(self._snapshot().state, PolicyState.UNKNOWN)
        self.assertEqual(self._repair_events(),
                         ["privacy_policy_repair_intent", "privacy_policy_repair_failed"])


class InvalidEvidenceNodeTests(_Profile):
    """Мусор на месте признака читается как признак и ничего не запирает."""

    def _plant(self, kind: str):
        if kind == "garbage":
            self.evidence.write_bytes(b"garbage")
            return None
        if kind == "fifo":
            os.mkfifo(self.evidence)
            return None
        if kind == "directory":
            self.evidence.mkdir()
            (self.evidence / "foreign").write_text("keep", encoding="utf-8")
            return None
        target = self.data_dir / "target"
        target.write_bytes(b"keep")
        self.evidence.symlink_to(target)
        return target

    def _each_kind(self, body) -> None:
        for kind in ("garbage", "fifo", "directory", "symlink"):
            with self.subTest(kind=kind):
                if kind != "garbage":
                    self.tearDown()
                    self.setUp()
                body(kind, self._plant(kind))

    def _assert_foreign_kept(self, kind: str, target) -> None:
        if target is not None:
            self.assertEqual(target.read_bytes(), b"keep")
        if kind == "directory":
            self.assertEqual(
                [p.read_text(encoding="utf-8") for p in self.data_dir.rglob("foreign")], ["keep"])

    def test_node_counts_as_evidence_and_repair_answers(self) -> None:
        def body(kind, target) -> None:
            self.assertTrue(evidence_present(self.data_dir))
            repaired, created, _ = self._repair_keystore()
            self.assertEqual(repaired, _REFUSED)
            created.assert_not_called()
            self._assert_foreign_kept(kind, target)

        self._each_kind(body)

    def test_known_settings_write_retires_the_node(self) -> None:
        def body(kind, target) -> None:
            self.store.save_settings(fixtures._real_copy(), validated_repair=True)
            self.svc.invalidate_cache()
            self.svc.handle_set_settings({"play_start_sound": False})
            self.assertFalse(os.path.lexists(self.evidence))
            self._assert_foreign_kept(kind, target)

        self._each_kind(body)

    def test_purge_replaces_the_node_with_a_valid_marker(self) -> None:
        def body(kind, target) -> None:
            result = self._purge_with_key()
            self.assertTrue(result.get("complete"), result)
            self.assertEqual(result.get("encryption_evidence"), "preserved", result)
            self.assertTrue(self.evidence.is_file() and not self.evidence.is_symlink())
            self.assertEqual(self.evidence.read_bytes(), _DESTROYED)
            self._assert_foreign_kept(kind, target)

        self._each_kind(body)


class EvidenceWriteFailureTests(_Profile):
    def _broken_writes(self):
        return mock.patch.object(privacy_purge_evidence, "preserve_evidence",
                                 side_effect=OSError(errno.ENOSPC, "synthetic"))

    def test_purge_stays_pending_and_the_retry_leaves_the_marker(self) -> None:
        with self._broken_writes():
            first = self._purge_with_key()
        self.assertFalse(first.get("complete"), first)
        self.assertEqual(first.get("errors"), ["encryption_evidence"])
        self.assertEqual(first.get("encryption_evidence"), "not_preserved")
        self.assertTrue((self.data_dir / _PENDING).exists())
        self.assertEqual(self._files_holding_old_value(), [])
        # Повтор уже после рестарта: ни памяти процесса, ни файловых свидетельств.
        self.store = StateStore(self.data_dir)
        self.svc.store = self.store
        retry = self._purge()
        self.assertTrue(retry.get("complete"), retry)
        self.assertEqual(retry.get("encryption_evidence"), "preserved", retry)
        self.assertFalse((self.data_dir / _PENDING).exists())
        self.assertTrue(evidence_present(self.data_dir))

    def test_resumed_purge_of_a_known_profile_needs_no_marker(self) -> None:
        self._known_with_glossary()
        self.store.history_path.write_text("", encoding="utf-8")
        with mock.patch("backend.history_service._purge_wipe_managed_journals",
                        side_effect=OSError(errno.EIO, "synthetic")):
            with self.assertRaises(OSError):
                self._purge()
        self.assertTrue((self.data_dir / _PENDING).exists())
        retry = self._purge()
        self.assertTrue(retry.get("complete"), retry)
        self.assertEqual(retry.get("encryption_evidence"), "not_needed", retry)

    def test_first_purge_without_any_evidence_needs_no_marker(self) -> None:
        result = self._purge()
        self.assertTrue(result.get("complete"), result)
        self.assertEqual(result.get("encryption_evidence"), "not_needed", result)


if __name__ == "__main__":
    unittest.main()
