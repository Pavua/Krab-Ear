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
  делают профиль «не новым»; маркер первого старта backend переживает purge, и
  пропажа ``settings.json`` после purge остаётся UNKNOWN, а не чистой установкой;
- копии для ремонта — только настоящие (с валидной ревизией); при UNKNOWN снимок
  ``before_set`` не создаётся;
- шифрование ON при любом доказательстве (ENC1/нерегулярный журнал/snapshot/флаг
  в копии/ключ), неизвестность ключа без доказательств → отказ.

Всё во временных каталогах; Keychain не трогается (крипто подменяется).
"""

from __future__ import annotations

import json
import os
import stat
import sys
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest import mock

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend.history_crypto import SENTINEL  # noqa: E402
from backend.models import DEFAULT_SETTINGS  # noqa: E402
from backend.history_service import HistoryService  # noqa: E402
from backend.plaintext_export_authorization import (  # noqa: E402
    POLICY_REVISION_KEY,
    REASON_UNKNOWN_MISSING_SETTINGS,
    PolicyState,
)
from backend.settings_backup import MAX_BACKUPS, SettingsBackup  # noqa: E402
from backend.settings_service import SettingsService  # noqa: E402
from backend.state_store import (  # noqa: E402
    MAX_CORRUPT_SETTINGS_COPIES,
    PROFILE_INITIALIZED_MARKER,
    REST_FIRST_INSTALL_MARKER,
    STARTUP_POLICY_INITIALIZED,
    STARTUP_POLICY_LEFT_UNKNOWN,
    StateStore,
    StateStoreSettingsCorruptError,
)

FLIPPED_KEY = "play_start_sound"
INTENT = ("privacy", "privacy_policy_repair_intent")
DONE = ("privacy", "privacy_policy_repaired")


def _real_copy(**overrides):
    """Настоящая копия: явная пара флагов и действительная ревизия policy."""
    data = dict(DEFAULT_SETTINGS)
    data["privacy_mode_enabled"] = False
    data["history_encryption_enabled"] = False
    data[POLICY_REVISION_KEY] = uuid.uuid4().hex
    data.update(overrides)
    return data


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
        # Keychain не трогаем: read-only проба ключа подменяется («ключа нет»).
        self._key_patch = mock.patch(
            "backend.crypto_keystore.history_key_present", return_value=False)
        self.key_probe = self._key_patch.start()

    def tearDown(self) -> None:
        # Сначала вернуть права (chmod 0 в тестах нечитаемых копий), иначе каталог не удалить.
        self.doCleanups()
        self._key_patch.stop()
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
        self.assertEqual([(c, a) for c, a, _ in self.audit.events], [INTENT, DONE])
        self.assertEqual(self.audit.events[0][2]["previous_reason"], REASON_UNKNOWN_MISSING_SETTINGS)
        self.assertIs(result["completion_audit"], True)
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
        self.assertEqual(len(self.audit.events), 2)

    def test_unconfirmed_audit_blocks_write(self) -> None:
        for outcome in ("not_written", "unknown"):
            self.audit.outcome = outcome
            result = self._repair()
            self.assertEqual(result, {"ok": False, "reason": "audit_unconfirmed"})
            self.assertFalse(self.store.settings_path.exists())
            self.assertEqual(self._snapshot().state, PolicyState.UNKNOWN)
        self.assertEqual({a for _, a, _ in self.audit.events}, {INTENT[1]})

    def test_unconfirmed_audit_does_not_spawn_corrupt_copies(self) -> None:
        self.store.settings_path.write_bytes(b'{"privacy_mode_enabled": tru')
        self.audit.outcome = "not_written"
        for _ in range(3):
            self.assertEqual(self._repair()["reason"], "audit_unconfirmed")
        self.assertEqual(sorted(self.data_dir.glob("settings.json.corrupt-*")), [])

    def test_corrupt_copies_are_capped(self) -> None:
        with self.store._lock():
            for i in range(MAX_CORRUPT_SETTINGS_COPIES + 3):
                self.store._preserve_corrupt_settings_unlocked(f"broken {i}".encode())
        kept = sorted(self.data_dir.glob("settings.json.corrupt-*"))
        self.assertEqual(len(kept), MAX_CORRUPT_SETTINGS_COPIES)
        self.assertEqual(kept[-1].read_bytes(), f"broken {MAX_CORRUPT_SETTINGS_COPIES + 2}".encode())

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

    def _repair_with_crypto(self):
        with mock.patch.object(StateStore, "_acquire_history_crypto_unlocked", return_value=object()):
            return self._repair()

    def test_backup_flag_on_with_plaintext_history_keeps_encryption_on(self) -> None:
        SettingsBackup(self.data_dir / "settings_backups").create_backup(
            _real_copy(history_encryption_enabled=True), reason="enc_on")
        result = self._repair_with_crypto()
        self.assertTrue(result["ok"], result)
        self.assertIs(result["history_encryption_enabled"], True)
        self.assertIn("backup_flag", result["encryption_evidence"])

    def test_older_backup_flag_on_is_evidence_even_if_newest_copy_is_off(self) -> None:
        backups = SettingsBackup(self.data_dir / "settings_backups")
        backups.create_backup(_real_copy(history_encryption_enabled=True), reason="older_on")
        backups.create_backup(_real_copy(), reason="newer_off")
        result = self._repair_with_crypto()
        self.assertTrue(result["source"].endswith("newer_off"), result)
        self.assertIs(result["history_encryption_enabled"], True)
        self.assertIn("older_backup_flag", result["encryption_evidence"])

    def test_existing_key_with_plaintext_history_keeps_encryption_on(self) -> None:
        self.key_probe.return_value = True
        result = self._repair_with_crypto()
        self.assertTrue(result["ok"], result)
        self.assertIs(result["history_encryption_enabled"], True)
        self.assertEqual(result["encryption_evidence"], ["keystore_key"])

    def test_unknown_key_without_other_evidence_refuses(self) -> None:
        self.key_probe.return_value = None
        self.assertEqual(self._repair(), {"ok": False, "reason": "encryption_state_unknown"})
        self.assertFalse(self.store.settings_path.exists())
        self.assertEqual(self.audit.events, [])

    def test_key_probe_failure_counts_as_unknown(self) -> None:
        self.key_probe.side_effect = RuntimeError("keychain locked")
        self.assertEqual(self._repair()["reason"], "encryption_state_unknown")

    def test_symlinked_journal_is_encryption_evidence(self) -> None:
        target = Path(self._tmp.name) / "elsewhere.ndjson"
        target.write_text(f"{SENTINEL}AAAA\n", encoding="utf-8")
        self.store.history_path.unlink()
        self.store.history_path.symlink_to(target)
        result = self._repair_with_crypto()
        self.assertTrue(result["ok"], result)
        self.assertIs(result["history_encryption_enabled"], True)
        self.assertIn("history_enc1_or_unverifiable", result["encryption_evidence"])

    def test_encrypted_snapshot_dir_is_encryption_evidence(self) -> None:
        (self.data_dir / "backups" / "auto_snapshot_20261201T000000Z").mkdir(parents=True)
        result = self._repair_with_crypto()
        self.assertTrue(result["ok"], result)
        self.assertIn("encrypted_snapshot", result["encryption_evidence"])

    # --- копии настроек ---

    def test_other_settings_from_latest_valid_backup_privacy_forced_on(self) -> None:
        backups = SettingsBackup(self.data_dir / "settings_backups")
        good = _real_copy()
        good[FLIPPED_KEY] = not DEFAULT_SETTINGS[FLIPPED_KEY]
        backups.create_backup(good, reason="older_valid")
        no_pair = _real_copy()
        no_pair.pop("privacy_mode_enabled", None)
        backups.create_backup(no_pair, reason="newer_without_pair")

        result = self._repair()
        self.assertTrue(result["ok"], result)
        self.assertTrue(result["source"].endswith("older_valid"), result)
        raw = json.loads(self.store.settings_path.read_text(encoding="utf-8"))
        self.assertEqual(raw[FLIPPED_KEY], good[FLIPPED_KEY])
        self.assertIs(raw["privacy_mode_enabled"], True, "итог ремонта всегда privacy ON")

    def test_synthetic_copies_without_revision_are_never_chosen(self) -> None:
        backups = SettingsBackup(self.data_dir / "settings_backups")
        real = _real_copy()
        real[FLIPPED_KEY] = not DEFAULT_SETTINGS[FLIPPED_KEY]
        backups.create_backup(real, reason="real")
        # Меньше MAX_BACKUPS: вытеснение ротацией закрывает запрет before_set при UNKNOWN.
        for i in range(MAX_BACKUPS - 1):
            synthetic = dict(DEFAULT_SETTINGS)
            synthetic["privacy_mode_enabled"] = True
            synthetic["history_encryption_enabled"] = False
            backups.create_backup(synthetic, reason=f"before_set_{i}")
        result = self._repair()
        self.assertTrue(result["source"].endswith("real"), result)

    def test_rejected_set_settings_under_unknown_creates_no_backup(self) -> None:
        backup_dir = self.data_dir / "settings_backups"
        for _ in range(3):
            with self.assertRaises(StateStoreSettingsCorruptError):
                self.svc.handle_set_settings({FLIPPED_KEY: not DEFAULT_SETTINGS[FLIPPED_KEY]})
        self.assertEqual(sorted(backup_dir.glob("*.json")) if backup_dir.exists() else [], [])

    def test_env_pinned_setting_not_taken_from_backup(self) -> None:
        base = {"ipc_signing_enabled": True, FLIPPED_KEY: True}
        with mock.patch.dict(os.environ, {"KRAB_EAR_IPC_SIGNING_ENABLED": "0"}):
            self.assertEqual(self.svc._without_env_pinned(base), {FLIPPED_KEY: True})
        self.assertEqual(self.svc._without_env_pinned(base), base)

    # --- ревью 05P: шифрование из битого файла, нечитаемые копии, сохранность копии ---

    def test_encryption_flag_in_corrupt_settings_is_evidence(self) -> None:
        """Битый файл без privacy, но с шифрованием ON: ремонт не выключает шифрование."""
        for raw in (
            b'{"history_encryption_enabled": true}',  # нет ключа privacy
            b'{"history_encryption_enabled": true, "privacy_mode_enabled": tr',  # обрезан
        ):
            with self.subTest(raw=raw):
                self.store.settings_path.write_bytes(raw)
                self.assertEqual(self._snapshot().state, PolicyState.UNKNOWN)
                result = self._repair_with_crypto()
                self.assertTrue(result["ok"], result)
                self.assertIs(result["history_encryption_enabled"], True, result)
                self.assertIn("corrupt_settings_flag", result["encryption_evidence"])
                self.store.settings_path.unlink()

    def test_encryption_off_or_absent_in_corrupt_settings_is_not_evidence(self) -> None:
        self.store.settings_path.write_bytes(b'{"history_encryption_enabled": false}')
        result = self._repair()
        self.assertTrue(result["ok"], result)
        self.assertIs(result["history_encryption_enabled"], False)

    def _make_unreadable(self, path: Path) -> None:
        mode = stat.S_IMODE(path.stat().st_mode)
        path.chmod(0)
        self.addCleanup(path.chmod, mode)

    def test_unreadable_backup_dir_refuses_instead_of_defaults(self) -> None:
        backup_dir = self.data_dir / "settings_backups"
        SettingsBackup(backup_dir).create_backup(_real_copy(history_encryption_enabled=True), reason="enc_on")
        self._make_unreadable(backup_dir)
        self.assertEqual(self._repair(), {"ok": False, "reason": "backups_unreadable"})
        self.assertFalse(self.store.settings_path.exists())
        self.assertEqual(self.audit.events, [])

    def test_unreadable_newest_backup_refuses_instead_of_older_copy(self) -> None:
        backups = SettingsBackup(self.data_dir / "settings_backups")
        backups.create_backup(_real_copy(), reason="older_ok")
        backups.create_backup(_real_copy(history_encryption_enabled=True), reason="newest")
        newest = sorted((self.data_dir / "settings_backups").glob("*.json"))[-1]
        self._make_unreadable(newest)
        self.assertEqual(self._repair(), {"ok": False, "reason": "backups_unreadable"})
        self.assertFalse(self.store.settings_path.exists())

    def test_corrupt_content_backup_is_skipped_for_older_intact_copy(self) -> None:
        backups = SettingsBackup(self.data_dir / "settings_backups")
        backups.create_backup(_real_copy(), reason="older_ok")
        backups.create_backup(_real_copy(), reason="newest")
        newest = sorted((self.data_dir / "settings_backups").glob("*.json"))[-1]
        newest.write_bytes(b'{"privacy_mode_enabled": fal')
        result = self._repair()
        self.assertTrue(result["ok"], result)
        self.assertTrue(result["source"].endswith("older_ok"), result)

    def _fill_corrupt_copies(self) -> list[Path]:
        with self.store._lock():
            for i in range(MAX_CORRUPT_SETTINGS_COPIES):
                self.store._preserve_corrupt_settings_unlocked(f"old {i}".encode())
        return sorted(self.data_dir.glob("settings.json.corrupt-*"))

    def test_failed_commit_does_not_prune_older_corrupt_copies(self) -> None:
        older = self._fill_corrupt_copies()
        self.store.settings_path.write_bytes(b'{"privacy_mode_enabled": tru')
        with mock.patch("core.atomic_io.atomic_write_text", side_effect=OSError("disk full")):
            with self.assertRaises(OSError):
                self._repair()
        kept = sorted(self.data_dir.glob("settings.json.corrupt-*"))
        for path in older:
            self.assertIn(path, kept, "старая копия удалена до подтверждённой записи")
        self.assertEqual(len(kept), MAX_CORRUPT_SETTINGS_COPIES + 1)
        self.assertEqual(
            [event[1] for event in self.audit.events],
            ["privacy_policy_repair_intent", "privacy_policy_repair_failed"],
        )

    def test_successful_commit_still_caps_corrupt_copies(self) -> None:
        self._fill_corrupt_copies()
        self.store.settings_path.write_bytes(b'{"privacy_mode_enabled": tru')
        self.assertTrue(self._repair()["ok"])
        self.assertEqual(len(list(self.data_dir.glob("settings.json.corrupt-*"))), MAX_CORRUPT_SETTINGS_COPIES)

    def _record_fsync_and_replace(self, *, fail_dir_fsync_after_replace: bool = False):
        events: list[str] = []
        real_fsync, real_replace = os.fsync, os.replace

        def fsync(fd):
            is_dir = stat.S_ISDIR(os.fstat(fd).st_mode)
            if is_dir and fail_dir_fsync_after_replace and "replace" in events:
                events.append("fsync_dir_failed")
                raise OSError("dir fsync failed")
            events.append("fsync_dir" if is_dir else "fsync_file")
            return real_fsync(fd)

        def replace(src, dst, *args, **kwargs):
            if Path(dst).name == "settings.json":
                events.append("replace")
            return real_replace(src, dst, *args, **kwargs)

        return events, mock.patch("os.fsync", fsync), mock.patch("os.replace", replace)

    def test_corrupt_copy_directory_entry_is_synced_before_replace(self) -> None:
        self.store.settings_path.write_bytes(b'{"privacy_mode_enabled": tru')
        events, fsync_patch, replace_patch = self._record_fsync_and_replace()
        with fsync_patch, replace_patch:
            self.assertTrue(self._repair()["ok"])
        self.assertIn("replace", events)
        self.assertIn("fsync_dir", events[:events.index("replace")],
                      f"запись о копии битого файла не синхронизирована до замены: {events}")

    def test_dir_fsync_failure_after_replace_is_audited_as_unknown_not_failed(self) -> None:
        self.store.settings_path.write_bytes(b'{"privacy_mode_enabled": tru')
        events, fsync_patch, replace_patch = self._record_fsync_and_replace(fail_dir_fsync_after_replace=True)
        with fsync_patch, replace_patch:
            with self.assertRaises(OSError):
                self._repair()
        self.assertIn("fsync_dir_failed", events)
        actions = [event[1] for event in self.audit.events]
        self.assertEqual(actions, ["privacy_policy_repair_intent", "privacy_policy_repair_commit_unknown"])
        # Новые настройки уже видимы: повторный ремонт не пишет второй раз.
        self.assertTrue(self._repair().get("already_known"))


class _PurgeFakeStore:
    """Минимальный store для HistoryService.handle_purge_all_data на реальном каталоге."""

    def __init__(self, data_dir: str) -> None:
        import threading

        self.data_dir = data_dir
        self._lock_obj = threading.Lock()
        self._settings: dict = {}

    def _lock(self, timeout_sec=None, nowait=False, shared=False):
        return self._lock_obj

    def _load_active_items_unlocked(self):
        return []

    def _append_ndjson(self, path, payload) -> None:
        pass

    def _append_ndjson_raw(self, path, line) -> None:
        pass

    @property
    def tombstones_path(self) -> str:
        return "fake_tombstones.ndjson"

    def compact_with_stats(self) -> dict:
        return {"before_active_count": 0, "after_active_count": 0}

    def load_settings(self, lock_timeout_sec=None, nowait=False) -> dict:
        return dict(self._settings)

    def save_settings(self, settings: dict, **_kwargs) -> dict:
        self._settings = dict(settings)
        return dict(settings)


class RestApiKeyServiceFilesTests(unittest.TestCase):
    @staticmethod
    def _rest_traces(data_dir: Path) -> None:
        (data_dir / "rest_api_key").write_text("k" * 32, encoding="utf-8")
        (data_dir / ".rest_api_key.lock").write_bytes(b"")
        (data_dir / "temp_uploads").mkdir()

    def test_rest_first_on_pristine_dir_stays_new(self) -> None:
        """REST стартовал первым на пустом каталоге: маркер до следов REST, профиль новый."""
        with tempfile.TemporaryDirectory() as tmp:
            data_dir = Path(tmp)
            rest_store = StateStore(data_dir)
            self.assertTrue(rest_store.mark_rest_first_install_if_pristine())
            self.assertTrue((data_dir / REST_FIRST_INSTALL_MARKER).is_file())
            self._rest_traces(data_dir)
            self.assertTrue(rest_store.mark_rest_first_install_if_pristine(), "повторный старт REST")
            store = StateStore(data_dir)
            self.assertEqual(store.initialize_startup_plaintext_policy(new_profile=False),
                             STARTUP_POLICY_INITIALIZED)
            self.assertEqual(store.read_plaintext_policy_snapshot(timeout_sec=1.0).state, PolicyState.KNOWN_OFF)

    def test_probe_e_old_profile_purged_without_markers_stays_unknown(self) -> None:
        """Проба E: профиль старой версии без маркеров, purge, settings.json пропал до
        первого старта новой версии — ни backend, ни отдельный REST не читают OFF."""
        with tempfile.TemporaryDirectory() as tmp:
            data_dir = Path(tmp)
            StateStore(data_dir)  # пустые журналы, как после purge
            self._rest_traces(data_dir)
            (data_dir / "settings.json").unlink(missing_ok=True)

            rest_store = StateStore(data_dir)
            self.assertFalse(rest_store.mark_rest_first_install_if_pristine(),
                             "следы REST уже есть: каталог не пустой, маркер не пишется")
            self.assertFalse((data_dir / REST_FIRST_INSTALL_MARKER).exists())
            rest_store.forget_profile_novelty()
            self.assertTrue(rest_store.call_privacy_mode(), "REST: privacy неизвестна = ON")
            self.assertTrue(rest_store.load_settings()["privacy_mode_enabled"])

            store = StateStore(data_dir)
            self.assertEqual(store.initialize_startup_plaintext_policy(new_profile=False),
                             STARTUP_POLICY_LEFT_UNKNOWN)
            snap = store.read_plaintext_policy_snapshot(timeout_sec=1.0)
            self.assertEqual(snap.state, PolicyState.UNKNOWN)
            self.assertIsNot(snap.privacy_mode_enabled, False)

    def test_rest_first_marker_not_written_over_settings_or_backend_marker(self) -> None:
        for existing in ("settings.json", PROFILE_INITIALIZED_MARKER):
            with self.subTest(existing), tempfile.TemporaryDirectory() as tmp:
                data_dir = Path(tmp)
                store = StateStore(data_dir)
                (data_dir / existing).write_text("{}" if existing == "settings.json" else "1\n",
                                                 encoding="utf-8")
                with mock.patch.object(StateStore, "_lock", side_effect=AssertionError("лок не нужен")):
                    self.assertFalse(store.mark_rest_first_install_if_pristine())
                self.assertFalse((data_dir / REST_FIRST_INSTALL_MARKER).exists())

    def test_rest_key_written_before_backend_keeps_profile_new(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data_dir = Path(tmp)
            (data_dir / REST_FIRST_INSTALL_MARKER).write_bytes(b"1\n")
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


class ProfileMarkerSurvivesPurgeTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.data_dir = Path(self._tmp.name) / "profile"
        self.data_dir.mkdir()

    def test_lost_settings_after_purge_stays_unknown(self) -> None:
        store = StateStore(self.data_dir)
        self.assertEqual(store.initialize_startup_plaintext_policy(new_profile=True), STARTUP_POLICY_INITIALIZED)
        self.assertTrue((self.data_dir / PROFILE_INITIALIZED_MARKER).is_file())
        (self.data_dir / "rest_api_key").write_text("k" * 32, encoding="utf-8")
        (self.data_dir / ".rest_api_key.lock").write_bytes(b"")
        (self.data_dir / "temp_uploads").mkdir()
        corrupt = self.data_dir / "settings.json.corrupt-20261202T000000_000000Z"
        corrupt.write_bytes(b'{"hf_token": "secret"')

        fake_store = _PurgeFakeStore(str(self.data_dir))
        fake_store._lock = store._lock
        fake_store._read_plaintext_policy_snapshot_unlocked = store._read_plaintext_policy_snapshot_unlocked
        fake_store.require_profile_marker_unlocked = store.require_profile_marker_unlocked
        result = HistoryService(store=fake_store).handle_purge_all_data({"confirm": True})
        self.assertTrue(result.get("ok"), result)
        self.assertFalse(corrupt.exists(), "копии битого settings.json удаляются purge")
        self.assertTrue((self.data_dir / PROFILE_INITIALIZED_MARKER).exists(), "маркер переживает purge")

        store.settings_path.unlink()
        restarted = StateStore(self.data_dir)
        self.assertEqual(
            restarted.initialize_startup_plaintext_policy(new_profile=False), STARTUP_POLICY_LEFT_UNKNOWN)
        snap = restarted.read_plaintext_policy_snapshot(timeout_sec=1.0)
        self.assertEqual(snap.state, PolicyState.UNKNOWN)
        self.assertIsNot(snap.privacy_mode_enabled, False)

    def test_marker_alone_makes_profile_not_new(self) -> None:
        (self.data_dir / PROFILE_INITIALIZED_MARKER).write_bytes(b"1\n")
        store = StateStore(self.data_dir)
        store.settings_path.unlink(missing_ok=True)
        self.assertEqual(store.initialize_startup_plaintext_policy(new_profile=False), STARTUP_POLICY_LEFT_UNKNOWN)


if __name__ == "__main__":
    unittest.main()
