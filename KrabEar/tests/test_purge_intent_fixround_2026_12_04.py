"""Intent очистки и копии настроек: без вечного запрета и без ложного «всё удалено».

- недописанный ``.purge-pending`` не запирает приложение;
- ссылка на месте ``settings_backups`` снимается только после долговечной пометки,
  и следующие очистки продолжают предупреждать о цели за ней;
- авто-бэкапы до очистки только замораживаются: ``backups/`` — свидетельство.

Всё во временных каталогах; Keychain не трогается.
"""

from __future__ import annotations

import errno
import json
import os
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import test_privacy_unknown_repair_2026_12_02 as fixtures
from backend.auto_backup import AutoBackupManager
from backend.privacy_purge_evidence import evidence_present
from backend.service import BackendService
from backend.settings_backup import SettingsBackup
from backend.timeline_purge_guard import timeline_guard
from test_e02_purge_repair_gaps_2026_12_04 import _OLD, _Base

_PENDING = ".purge-pending"
_LINK_MARKER = ".purge-settings-backups-link"
_REMOVED = "settings_backups_symlink_removed_target_untouched"
_REMAINS = "settings_backups_link_target_may_remain"
_COMPLETE = {"ok": True, "complete": True, "errors": []}


class _Profile(_Base):
    def setUp(self) -> None:
        super().setUp()
        self.store.history_path.write_text(
            json.dumps({"id": "a1", "text": _OLD}) + "\n", encoding="utf-8")
        outside = tempfile.TemporaryDirectory()
        self.addCleanup(outside.cleanup)
        self.target = Path(outside.name) / "settings.json"
        self.target.write_text(json.dumps(fixtures._real_copy(translation_glossary={_OLD: "value"})),
                               encoding="utf-8")
        self.target_bytes = self.target.read_bytes()
        self.backups = self.data_dir / "settings_backups"
        self.pending = self.data_dir / _PENDING

    def _link_backups(self) -> None:
        self.backups.symlink_to(self.target.parent, target_is_directory=True)

    def _assert_target_untouched(self) -> None:
        self.assertEqual(self.target.read_bytes(), self.target_bytes)


class PendingIntentWriteTests(_Profile):
    def test_failed_intent_write_does_not_lock_the_profile(self) -> None:
        guard = timeline_guard(self.store)
        with guard.snapshot():
            pass
        with mock.patch("backend.timeline_purge_guard.os.write",
                        side_effect=OSError(errno.ENOSPC, "synthetic")):
            with self.assertRaises(OSError):
                guard.run_purge(lambda: dict(_COMPLETE))
        self.assertFalse(os.path.lexists(self.pending))
        self.assertEqual(guard.run_purge(lambda: dict(_COMPLETE)), _COMPLETE)
        self.assertFalse(os.path.lexists(self.pending))
        self.assertEqual(list(self.data_dir.glob(".purge-pending*")), [])

    def test_existing_empty_or_foreign_intent_is_still_refused(self) -> None:
        guard = timeline_guard(self.store)
        for content in (b"", b"KEP1:" + b"0" * 64):
            with self.subTest(content=content[:6]):
                self.pending.write_bytes(content)
                with self.assertRaises(RuntimeError):
                    guard.run_purge(lambda: dict(_COMPLETE))
                self.assertEqual(self.pending.read_bytes(), content)

    def test_lexical_identity_without_link_marker_is_refused(self) -> None:
        guard = timeline_guard(self.store)
        guard.run_purge(lambda: {"ok": True, "complete": False, "errors": ["x"]})
        self._link_backups()  # теперь реальный путь копий другой, а пометки о ссылке нет
        with self.assertRaises(RuntimeError):
            guard.run_purge(lambda: dict(_COMPLETE))


class BackupLinkTests(_Profile):
    def _assert_removing_run(self, result: dict) -> None:
        self.assertFalse(result.get("complete"), result)
        self.assertIn("settings_backups_profile", result.get("errors", []))
        self.assertIn(_REMOVED, result.get("warnings", []))
        self.assertFalse(os.path.lexists(self.backups))

    def _assert_later_run(self, result: dict) -> None:
        self.assertTrue(result.get("complete"), result)
        self.assertIn(_REMAINS, result.get("warnings", []))
        self.assertNotIn(_REMOVED, result.get("warnings", []))
        self.assertFalse(os.path.lexists(self.pending))

    def test_every_later_purge_keeps_warning_about_the_target(self) -> None:
        self._link_backups()
        self._assert_removing_run(self._purge())
        marker = self.data_dir / _LINK_MARKER
        self.assertNotIn(str(self.target.parent).encode(), marker.read_bytes())
        self._assert_later_run(self._purge())
        self._assert_later_run(self._purge())
        self.assertEqual(self.target.read_bytes(), self.target_bytes)

    def _assert_link_kept_run(self, result: dict) -> None:
        self.assertFalse(result.get("complete"), result)
        self.assertIn("settings_backups_profile", result.get("errors", []))
        self.assertTrue(self.backups.is_symlink(), "ссылка снята без долговечной пометки")
        self._assert_target_untouched()

    def _recovers(self) -> None:
        self._assert_removing_run(self._purge())
        self._assert_later_run(self._purge())
        self._assert_target_untouched()

    def _failing_replace(self, destination: str, *, only_existing: bool):
        real = os.replace

        def replace(src, dst, *args, **kwargs):
            if os.fspath(dst).endswith(destination) and (not only_existing or os.path.lexists(dst)):
                raise OSError(errno.ENOSPC, "synthetic")
            return real(src, dst, *args, **kwargs)

        return mock.patch("os.replace", side_effect=replace)

    def test_link_stays_when_marker_cannot_be_written(self) -> None:
        self._link_backups()
        with self._failing_replace(_LINK_MARKER, only_existing=False):
            self._assert_link_kept_run(self._purge())
        self._recovers()

    def test_failed_rebind_keeps_the_link_and_the_retry_works(self) -> None:
        self._link_backups()
        with self._failing_replace(_PENDING, only_existing=True):
            self._assert_link_kept_run(self._purge())
        self._recovers()

    def test_interrupted_between_rebind_and_unlink_is_not_locked_out(self) -> None:
        self._link_backups()
        real = os.unlink
        link = os.fspath(self.backups)

        def unlink(path, *args, **kwargs):
            if os.path.realpath(os.path.dirname(os.fspath(path))) == os.path.realpath(self.data_dir) \
                    and os.fspath(path).endswith(os.path.basename(link)):
                raise OSError(errno.EIO, "synthetic")
            return real(path, *args, **kwargs)

        with mock.patch("os.unlink", side_effect=unlink):
            self._assert_link_kept_run(self._purge())
        self._recovers()


class BackendPurgeKeepsBackupEvidenceTests(_Profile):
    """Через настоящую обёртку ``BackendService._handle_purge_all_data``."""

    def _backend(self, history=None):
        self.auto = AutoBackupManager(self.store, enabled=False)
        return SimpleNamespace(
            store=self.store, _auto_backup=self.auto, _history=history or self._history(),
            _hotword_detector=mock.MagicMock(), _transcription_queue=mock.MagicMock(),
            _usage_tracker=mock.MagicMock())

    def _call(self, backend) -> dict:
        with mock.patch.object(SettingsBackup, "legacy_ownership_ambiguous", return_value=False), \
             mock.patch("backend.crypto_keystore.delete_history_key", return_value=True):
            return BackendService._handle_purge_all_data(backend, {"confirm": True})

    def test_snapshot_directory_is_seen_before_backups_are_removed(self) -> None:
        backups = self.data_dir / "backups"
        (backups / "snapshot_x").mkdir(parents=True)
        (backups / "migration_backup_x").mkdir()
        history = self._history()
        frozen: list[bool] = []
        original = history.handle_purge_all_data

        def observed(params):
            frozen.append(self.auto.is_purged())
            return original(params)

        history.handle_purge_all_data = observed
        result = self._call(self._backend(history))
        self.assertEqual(frozen, [True], "авто-бэкап обязан быть заморожен до очистки")
        self.assertTrue(result.get("complete"), result)
        self.assertEqual(result.get("encryption_evidence"), "preserved", result)
        self.assertEqual(result.get("backups_deleted"), 2, result)  # оба каталога
        self.assertTrue(evidence_present(self.data_dir))
        self.assertFalse(os.path.lexists(backups))
        self.assertFalse(self.auto.is_purged())

    def test_backups_are_removed_when_the_purge_fails(self) -> None:
        backups = self.data_dir / "backups"
        (backups / "snapshot_x").mkdir(parents=True)
        history = SimpleNamespace(
            handle_purge_all_data=mock.Mock(side_effect=OSError(errno.EIO, "synthetic")))
        with self.assertRaises(OSError):
            self._call(self._backend(history))
        self.assertFalse(os.path.lexists(backups))
        self.assertTrue(self.auto.is_purged(), "после неудачной очистки бэкапы остаются замороженными")
        self.assertTrue(os.path.lexists(self.pending))
        # Повтор видит незавершённую очистку и оставляет консервативный признак.
        retry = self._call(self._backend())
        self.assertEqual(retry.get("encryption_evidence"), "preserved", retry)


if __name__ == "__main__":
    unittest.main()
