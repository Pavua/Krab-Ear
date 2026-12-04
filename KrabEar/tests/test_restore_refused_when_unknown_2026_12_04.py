"""Решение владельца 04.12: пока политика приватности неизвестна, копию настроек не восстановить.

Отказ ничего не пишет (в том числе копию «до восстановления»), имеет стабильный
код, а выходом остаётся ремонт. Всё во временных каталогах; Keychain не трогается.
"""

from __future__ import annotations

import json
import os
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

import test_privacy_unknown_repair_2026_12_02 as fixtures
from backend.plaintext_export_authorization import POLICY_REVISION_KEY, PolicyState
from backend.state_store import StateStore
from test_e02_purge_repair_gaps_2026_12_04 import _Base
from test_plaintext_export_integration import IsolatedBackend

_CODE = "privacy_policy_unknown"


class _Restore(_Base):
    def setUp(self) -> None:
        super().setUp()
        self.backups = self.data_dir / "settings_backups"
        self._known()
        # Копия с явной парой флагов: прежде именно она выводила профиль из UNKNOWN.
        self.backup_id = self.svc._backup.create_backup(
            fixtures._real_copy(play_start_sound=False), reason="source")

    def _known(self) -> None:
        self.store.save_settings(fixtures._real_copy(), validated_repair=True)
        self.svc.invalidate_cache()

    def _disk(self) -> dict:
        settings = self.store.settings_path
        files = {"settings": settings.read_bytes() if settings.exists() else None}
        if self.backups.exists():
            files.update({p.name: p.read_bytes() for p in sorted(self.backups.iterdir())})
        marker = self.data_dir / ".purge-encryption-evidence"
        files["marker"] = marker.read_bytes() if marker.exists() else None
        return files

    def _restore(self) -> dict:
        return self.svc.handle_restore_settings_backup({"backup_id": self.backup_id})

    def _assert_refused(self) -> None:
        with self.assertRaises(ValueError) as caught:
            self._restore()
        self.assertEqual(getattr(caught.exception, "code", None), _CODE, caught.exception)


def _without(key: str):
    def write(path: Path) -> None:
        data = fixtures._real_copy()
        data.pop(key)
        path.write_text(json.dumps(data), encoding="utf-8")
    return write


class RestoreRefusedTests(_Restore):
    def test_refused_for_every_unknown_policy_and_nothing_is_written(self) -> None:
        states = {
            "broken_json": lambda path: path.write_text("{broken", encoding="utf-8"),
            "missing_privacy_flag": _without("privacy_mode_enabled"),
            "missing_revision": _without(POLICY_REVISION_KEY),
            "missing_settings": lambda path: path.unlink(),
        }
        for name, make_unknown in states.items():
            with self.subTest(state=name):
                self._known()
                make_unknown(self.store.settings_path)
                self.svc.invalidate_cache()
                self.assertEqual(self._snapshot().state, PolicyState.UNKNOWN)
                before = self._disk()
                self._assert_refused()
                self.assertEqual(self._disk(), before)
                self.assertEqual(self._snapshot().state, PolicyState.UNKNOWN)

    def test_policy_is_checked_again_at_the_write(self) -> None:
        """Политика стала неизвестной уже после чтения копии: ни записи, ни копии."""
        read = self.svc._backup.restore_backup
        seen: list[dict] = []

        def read_then_break(backup_id):
            data = read(backup_id)
            self.store.settings_path.write_text("{broken", encoding="utf-8")
            seen.append(self._disk())
            return data

        with mock.patch.object(self.svc._backup, "restore_backup", side_effect=read_then_break):
            self._assert_refused()
        self.assertEqual(self._disk(), seen[0])

    def test_check_pre_restore_backup_and_write_share_one_store_lock(self) -> None:
        """Между проверкой, копией «до» и записью чужой писатель не вклинится."""
        other = StateStore(self.data_dir)

        def probe_from_another_thread() -> PolicyState:
            states: list[PolicyState] = []
            worker = threading.Thread(
                target=lambda: states.append(
                    other.read_plaintext_policy_snapshot(timeout_sec=0.2).state),
                daemon=True)
            worker.start()
            worker.join(10)
            return states[0]

        self.assertEqual(probe_from_another_thread(), PolicyState.KNOWN_OFF)  # контроль пробы
        create = self.svc._backup.create_backup
        during: list[PolicyState] = []

        def create_while_probing(*args, **kwargs):
            during.append(probe_from_another_thread())
            return create(*args, **kwargs)

        with mock.patch.object(self.svc._backup, "create_backup", side_effect=create_while_probing):
            self._restore()
        self.assertEqual(during, [PolicyState.UNKNOWN], "store-lock не удерживается")

    def test_repair_stays_the_way_out_and_restore_works_afterwards(self) -> None:
        self.store.settings_path.write_text("{broken", encoding="utf-8")
        self.svc.invalidate_cache()
        self._assert_refused()
        repair = self._repair()
        self.assertTrue(repair.get("ok"), repair)
        count = len(list(self.backups.glob("*_before_restore.json")))
        result = self._restore()
        self.assertEqual(result.get("backup_id"), self.backup_id)
        self.assertIs(result["restored_settings"]["play_start_sound"], False)
        self.assertEqual(len(list(self.backups.glob("*_before_restore.json"))), count + 1)


class RestoreReplyOverIpcTests(unittest.TestCase):
    def test_refusal_has_a_stable_error_code(self) -> None:
        with tempfile.TemporaryDirectory(prefix="ear-restore-", dir="/tmp") as directory:
            root = Path(directory).resolve()
            backend = IsolatedBackend(root, crypto_key=os.urandom(32)).start()
            try:
                created = backend.call("create_manual_settings_backup")
                self.assertTrue(created["ok"], created)
                backup_id = created["result"]["backup_id"]
                settings = root / "profile" / "settings.json"
                settings.write_text("{broken", encoding="utf-8")
                (stored,) = root.rglob(f"{backup_id}.json")
                backups = stored.parent
                names = sorted(p.name for p in backups.iterdir())
                reply = backend.call("restore_settings_backup", backup_id=backup_id)
                self.assertFalse(reply["ok"], reply)
                self.assertEqual(reply["error"]["code"], _CODE, reply)
                self.assertEqual(settings.read_text(encoding="utf-8"), "{broken")
                self.assertEqual(sorted(p.name for p in backups.iterdir()), names)
            finally:
                backend.close()


if __name__ == "__main__":
    unittest.main()
