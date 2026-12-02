"""Ремонт профиля с privacy UNKNOWN — одно явное действие владельца.

Состояние UNKNOWN (нет/битый ``settings.json`` у профиля с историей) раньше не
имело штатного выхода: ``get_settings`` показывал «приватность ВКЛ» без причины,
частичный ``set_settings`` из UI отклонялся, ремонт требовал ручной правки файла.

Контракт (дизайн Q4 + решения владельца 02.12):
- ``get_settings`` сообщает ``privacy_policy_state/reason/repairable``;
- ``repair_privacy_policy {confirm: true}``: цель всегда privacy ON; шифрование —
  по доказательствам (ENC1 в журналах → ON, ключ обязан быть доступен), иначе OFF;
  прочие настройки — из последней целой копии ``settings_backups/`` с явной парой
  флагов, иначе дефолты;
- без подтверждённого строгого аудита записи нет;
- битый ``settings.json`` сохраняется как ``settings.json.corrupt-<UTC>`` (0600);
- уже известная policy — без записи; ввод-вывод (симлинк) ремонтом не лечится.
- ``rest_api_key``/``.rest_api_key.lock`` REST-юнита до первого старта backend не
  делают профиль «не новым».

Всё во временных каталогах; Keychain не трогается (крипто подменяется).
"""

from __future__ import annotations

import json
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend.history_crypto import SENTINEL  # noqa: E402
from backend.models import DEFAULT_SETTINGS  # noqa: E402
from backend.plaintext_export_authorization import (  # noqa: E402
    POLICY_REVISION_KEY,
    REASON_UNKNOWN_MISSING_SETTINGS,
    PolicyState,
)
from backend.settings_backup import SettingsBackup  # noqa: E402
from backend.settings_service import SettingsService  # noqa: E402
from backend.state_store import (  # noqa: E402
    STARTUP_POLICY_INITIALIZED,
    StateStore,
)

FLIPPED_KEY = "play_start_sound"


class _Audit:
    def __init__(self, outcome: str = "confirmed") -> None:
        self.outcome = outcome
        self.events: list[tuple[str, str, dict]] = []

    def log_event_strict(self, category, action, details=None):
        self.events.append((category, action, dict(details or {})))
        return self.outcome


class PrivacyUnknownRepairTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.data_dir = Path(self._tmp.name) / "profile"
        self.data_dir.mkdir()
        self._env = mock.patch.dict(os.environ, {"KRAB_EAR_SETTINGS_BACKUP_DIR": ""})
        self._env.start()
        self.store = StateStore(self.data_dir)
        # Профиль с историей: не новый, без settings.json → UNKNOWN/missing_settings.
        self.store.settings_path.unlink(missing_ok=True)
        self.store.history_path.write_text('{"id": "a1", "text": "x"}\n', encoding="utf-8")
        self.svc = SettingsService(self.store, backup=SettingsBackup(self.data_dir / "settings_backups"))
        self.audit = _Audit()
        self._audit_patch = mock.patch(
            "backend.privacy_audit.get_privacy_audit_logger", return_value=self.audit)
        self._audit_patch.start()

    def tearDown(self) -> None:
        self._audit_patch.stop()
        self._env.stop()
        self._tmp.cleanup()

    def _snapshot(self):
        return self.store.read_plaintext_policy_snapshot(timeout_sec=1.0)

    def _repair(self):
        return self.svc.handle_repair_privacy_policy({"confirm": True})

    # --- видимость состояния ---

    def test_get_settings_reports_unknown_reason_and_repairable(self) -> None:
        self.assertEqual(self._snapshot().state, PolicyState.UNKNOWN)
        settings = self.svc.handle_get_settings({})
        self.assertIs(settings["privacy_mode_enabled"], True)
        self.assertEqual(settings["privacy_policy_state"], "unknown")
        self.assertEqual(settings["privacy_policy_reason"], REASON_UNKNOWN_MISSING_SETTINGS)
        self.assertIs(settings["privacy_policy_repairable"], True)

    # --- ремонт ---

    def test_repair_sets_known_on_then_ui_toggle_works(self) -> None:
        result = self._repair()
        self.assertEqual(result["ok"], True, result)
        self.assertEqual(result["source"], "defaults")
        self.assertIs(result["history_encryption_enabled"], False)
        snap = self._snapshot()
        # state — известность policy шифрования (OFF: журналы plaintext); privacy — отдельно.
        self.assertEqual(snap.state, PolicyState.KNOWN_OFF)
        self.assertIs(snap.privacy_mode_enabled, True)
        raw = json.loads(self.store.settings_path.read_text(encoding="utf-8"))
        self.assertTrue(raw[POLICY_REVISION_KEY])
        self.assertEqual(
            [(c, a) for c, a, _ in self.audit.events], [("privacy", "privacy_policy_repaired")])
        self.assertEqual(self.audit.events[0][2]["previous_reason"], REASON_UNKNOWN_MISSING_SETTINGS)
        after = self.svc.handle_get_settings({})
        self.assertEqual(after["privacy_policy_state"], "known")
        self.assertIsNone(after["privacy_policy_reason"])
        # Дальше — штатный частичный переключатель UI.
        self.svc.handle_set_settings({"privacy_mode_enabled": False})
        self.assertIs(self._snapshot().privacy_mode_enabled, False)

    def test_repeat_repair_is_idempotent_without_write(self) -> None:
        self.assertTrue(self._repair()["ok"])
        before = self.store.settings_path.read_bytes()
        second = self._repair()
        self.assertEqual(second, {"ok": True, "already_known": True})
        self.assertEqual(self.store.settings_path.read_bytes(), before)
        self.assertEqual(len(self.audit.events), 1)

    def test_unconfirmed_audit_blocks_write(self) -> None:
        for outcome in ("not_written", "unknown"):
            self.audit.outcome = outcome
            result = self._repair()
            self.assertEqual(result, {"ok": False, "reason": "audit_unconfirmed"})
            self.assertFalse(self.store.settings_path.exists())
            self.assertEqual(self._snapshot().state, PolicyState.UNKNOWN)

    def test_requires_explicit_confirm(self) -> None:
        for params in ({}, {"confirm": "true"}, {"confirm": 1}):
            with self.assertRaises(ValueError):
                self.svc.handle_repair_privacy_policy(params)
        self.assertFalse(self.store.settings_path.exists())
        self.assertEqual(self.audit.events, [])

    def test_corrupt_settings_preserved_before_repair(self) -> None:
        broken = b'{"privacy_mode_enabled": tru'
        self.store.settings_path.write_bytes(broken)
        self.assertTrue(self.svc.handle_get_settings({})["privacy_policy_repairable"])
        result = self._repair()
        self.assertTrue(result["ok"], result)
        kept = sorted(self.data_dir.glob("settings.json.corrupt-*"))
        self.assertEqual(len(kept), 1)
        self.assertEqual(kept[0].read_bytes(), broken)
        self.assertEqual(stat.S_IMODE(kept[0].stat().st_mode), 0o600)
        self.assertIs(self._snapshot().privacy_mode_enabled, True)
        self.assertNotEqual(self._snapshot().state, PolicyState.UNKNOWN)

    def test_symlinked_settings_not_repairable(self) -> None:
        target = Path(self._tmp.name) / "elsewhere.json"
        target.write_text("{}", encoding="utf-8")
        self.store.settings_path.symlink_to(target)
        result = self._repair()
        self.assertEqual(result["ok"], False)
        self.assertEqual(result["reason"], "not_repairable")
        self.assertTrue(self.store.settings_path.is_symlink())
        self.assertEqual(self.audit.events, [])

    def test_encrypted_history_requires_encryption_on(self) -> None:
        self.store.history_path.write_text(f"{SENTINEL}AAAA\n", encoding="utf-8")
        with mock.patch.object(StateStore, "_acquire_history_crypto_unlocked", return_value=None):
            result = self._repair()
        self.assertEqual(result, {"ok": False, "reason": "encryption_unavailable"})
        self.assertFalse(self.store.settings_path.exists())
        self.assertEqual(self.audit.events, [], "без доступного ключа аудит ремонта не пишется")

        with mock.patch.object(StateStore, "_acquire_history_crypto_unlocked", return_value=object()):
            result = self._repair()
        self.assertTrue(result["ok"], result)
        self.assertIs(result["history_encryption_enabled"], True)
        raw = json.loads(self.store.settings_path.read_text(encoding="utf-8"))
        self.assertIs(raw["history_encryption_enabled"], True)
        self.assertIs(raw["privacy_mode_enabled"], True)

    def test_other_settings_from_latest_valid_backup_privacy_forced_on(self) -> None:
        backups = SettingsBackup(self.data_dir / "settings_backups")
        good = dict(DEFAULT_SETTINGS)
        good[FLIPPED_KEY] = not DEFAULT_SETTINGS[FLIPPED_KEY]
        good["privacy_mode_enabled"] = False
        good["history_encryption_enabled"] = False
        backups.create_backup(good, reason="older_valid")
        no_pair = dict(DEFAULT_SETTINGS)
        no_pair.pop("privacy_mode_enabled", None)
        backups.create_backup(no_pair, reason="newer_without_pair")

        result = self._repair()
        self.assertTrue(result["ok"], result)
        self.assertTrue(result["source"].endswith("older_valid"), result)
        raw = json.loads(self.store.settings_path.read_text(encoding="utf-8"))
        self.assertEqual(raw[FLIPPED_KEY], good[FLIPPED_KEY])
        self.assertIs(raw["privacy_mode_enabled"], True, "итог ремонта всегда privacy ON")


class RestApiKeyServiceFilesTests(unittest.TestCase):
    def test_rest_key_written_before_backend_keeps_profile_new(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data_dir = Path(tmp)
            (data_dir / "rest_api_key").write_text("k" * 32, encoding="utf-8")
            (data_dir / ".rest_api_key.lock").write_bytes(b"")
            # standalone REST создаёт temp_uploads/ на импорте модуля.
            (data_dir / "temp_uploads").mkdir()
            store = StateStore(data_dir)
            store.settings_path.unlink(missing_ok=True)
            self.assertEqual(
                store.initialize_startup_plaintext_policy(new_profile=False),
                STARTUP_POLICY_INITIALIZED,
            )
            self.assertEqual(
                store.read_plaintext_policy_snapshot(timeout_sec=1.0).state, PolicyState.KNOWN_OFF)

    def test_non_empty_temp_uploads_is_inherited_state(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data_dir = Path(tmp)
            (data_dir / "temp_uploads").mkdir()
            (data_dir / "temp_uploads" / "orphan.wav").write_bytes(b"RIFF")
            store = StateStore(data_dir)
            store.settings_path.unlink(missing_ok=True)
            self.assertNotEqual(
                store.initialize_startup_plaintext_policy(new_profile=False),
                STARTUP_POLICY_INITIALIZED,
            )
            self.assertEqual(
                store.read_plaintext_policy_snapshot(timeout_sec=1.0).state, PolicyState.UNKNOWN)


if __name__ == "__main__":
    unittest.main()
