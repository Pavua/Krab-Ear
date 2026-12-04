"""Решение владельца 04.12: при неизвестной приватности нельзя подставить сохранённые настройки.

Запрет распространён с ``restore_settings_backup`` на импорт настроек и на
``restore_history`` с ``restore_settings=true``. Отказ ничего не пишет и не имеет
побочных эффектов; выход — ремонт. ``set_settings`` с явной парой не затронут.
Всё во временных каталогах; Keychain не трогается.
"""

from __future__ import annotations

import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import test_privacy_unknown_repair_2026_12_02 as fixtures
from backend.plaintext_export_authorization import POLICY_REVISION_KEY, PolicyState
from backend.privacy_purge_evidence import preserve_evidence
from backend.state_store import StateStore
from test_plaintext_export_integration import IsolatedBackend
from test_restore_refused_when_unknown_2026_12_04 import _CODE, _Restore, _without

_UNKNOWN = {
    "broken_json": lambda path: path.write_text("{broken", encoding="utf-8"),
    "missing_privacy_flag": _without("privacy_mode_enabled"),
    "missing_revision": _without(POLICY_REVISION_KEY),
    "missing_settings": lambda path: path.unlink(),
    "only_encryption_flag": lambda path: path.write_text(
        json.dumps({"history_encryption_enabled": False}), encoding="utf-8"),
}
# Состояния, где флаг шифрования читается и история восстанавливается legacy-путём.
_UNKNOWN_READABLE = ("missing_privacy_flag", "missing_revision", "only_encryption_flag")


class _Substitution(_Restore):
    def _make_unknown(self, name: str, *, marker: bool = False) -> None:
        self._known()
        (self.data_dir / ".purge-encryption-evidence").unlink(missing_ok=True)
        _UNKNOWN[name](self.store.settings_path)
        if marker:
            preserve_evidence(self.data_dir)
        self.svc.invalidate_cache()
        self.assertEqual(self._snapshot().state, PolicyState.UNKNOWN)

    def _tree(self) -> dict:
        return {
            str(path.relative_to(self.data_dir)): path.read_bytes()
            for path in sorted(self.data_dir.rglob("*"))
            if path.is_file() and not path.name.endswith(".lock")
        }

    def _assert_code(self, call) -> None:
        with self.assertRaises(ValueError) as caught:
            call()
        self.assertEqual(getattr(caught.exception, "code", None), _CODE, caught.exception)


class ImportRefusedTests(_Substitution):
    def setUp(self) -> None:
        super().setUp()
        self.source = self.data_dir / "incoming.json"
        allow = mock.patch("backend.settings_service._validate_settings_path")
        allow.start()
        self.addCleanup(allow.stop)

    def _import(self) -> dict:
        return self.svc.handle_import_settings({"file": str(self.source)})

    def _write_source(self, **flags) -> None:
        self.source.write_text(json.dumps({"play_start_sound": False, **flags}), encoding="utf-8")

    def test_refused_for_every_unknown_policy_without_side_effects(self) -> None:
        payloads = {
            "off_pair": {"privacy_mode_enabled": False, "history_encryption_enabled": False},
            "on_pair": {"privacy_mode_enabled": True, "history_encryption_enabled": True},
            "no_pair": {},
        }
        read = StateStore.read_settings_import
        for state in _UNKNOWN:
            for payload, flags in payloads.items():
                for marker in (False, True):
                    with self.subTest(state=state, payload=payload, marker=marker):
                        self._write_source(**flags)
                        self._make_unknown(state, marker=marker)
                        before = self._tree()
                        reads: list[Path] = []

                        def spy(path, reads=reads):
                            reads.append(Path(path))
                            return read(path)

                        with mock.patch.object(StateStore, "read_settings_import", side_effect=spy), \
                             mock.patch.object(self.store, "_prepare_settings_commit_unlocked",
                                               wraps=self.store._prepare_settings_commit_unlocked) as prepare:
                            self._assert_code(self._import)
                        self.assertNotIn(self.source.resolve(), reads, "файл прочитан до отказа")
                        prepare.assert_not_called()
                        self.assertEqual(self._tree(), before)
                        self.assertEqual(self._snapshot().state, PolicyState.UNKNOWN)

    def test_policy_is_checked_again_at_the_write(self) -> None:
        self._write_source(privacy_mode_enabled=False, history_encryption_enabled=False)
        validate = self.svc._validator.validate
        seen: list[dict] = []

        def validate_then_break(payload):
            result = validate(payload)
            self.store.settings_path.write_text("{broken", encoding="utf-8")
            seen.append(self._tree())
            return result

        with mock.patch.object(self.svc._validator, "validate", side_effect=validate_then_break):
            self._assert_code(self._import)
        self.assertEqual(self._tree(), seen[0])

    def test_repair_stays_the_way_out_and_import_works_afterwards(self) -> None:
        self._write_source()
        self._make_unknown("broken_json")
        self._assert_code(self._import)
        repair = self._repair()
        self.assertTrue(repair.get("ok"), repair)
        result = self._import()
        self.assertEqual(result["imported"], 1, result)
        self.assertIs(self.store.load_settings()["play_start_sound"], False)


class HistoryRestoreRefusedTests(_Substitution):
    def setUp(self) -> None:
        super().setUp()
        self.live = b'{"id":"live","text":"live"}\n'
        self.store.history_path.write_bytes(self.live)
        self.source = self.data_dir / "backups" / "backup_20261204_000000"
        self.source.mkdir(parents=True)
        (self.source / "history.ndjson").write_bytes(b'{"id":"old","text":"old"}\n')
        (self.source / "settings.json").write_text(json.dumps(fixtures._real_copy()), encoding="utf-8")

    def _restore_history(self, *, settings: bool, history=None) -> dict:
        history = history or self._history()
        return history.handle_restore_history(
            {"backup_path": str(self.source), "restore_settings": settings})

    def test_settings_restore_refused_before_any_write(self) -> None:
        for state in _UNKNOWN:
            for marker in (False, True):
                with self.subTest(state=state, marker=marker):
                    self.store.history_path.write_bytes(self.live)
                    self._make_unknown(state, marker=marker)
                    before = self._tree()
                    history = self._history()
                    with mock.patch.object(history, "_recover_pending_restore") as recover, \
                         mock.patch.object(self.store, "_prepare_settings_commit_unlocked",
                                           wraps=self.store._prepare_settings_commit_unlocked) as prepare:
                        self._assert_code(lambda: self._restore_history(settings=True, history=history))
                    recover.assert_not_called()
                    prepare.assert_not_called()
                    self.assertEqual(self._tree(), before)

    def test_policy_is_checked_again_under_the_write_lock(self) -> None:
        """Политика стала неизвестной после раннего гейта, но до store-lock записи."""
        from backend import history_service

        classify = history_service.classify_backup_dir
        seen: list[dict] = []

        def classify_then_break(path):
            kind = classify(path)
            _UNKNOWN["only_encryption_flag"](self.store.settings_path)
            seen.append(self._tree())
            return kind

        with mock.patch.object(history_service, "classify_backup_dir", side_effect=classify_then_break):
            self._assert_code(lambda: self._restore_history(settings=True))
        self.assertEqual(self._tree(), seen[0])

    def test_history_only_restore_keeps_working_and_leaves_policy_alone(self) -> None:
        for state in _UNKNOWN_READABLE:
            for marker in (False, True):
                with self.subTest(state=state, marker=marker):
                    self.store.history_path.write_bytes(self.live)
                    self._make_unknown(state, marker=marker)
                    snapshot = self._snapshot()
                    before = self._disk()
                    result = self._restore_history(settings=False)
                    self.assertTrue(result.get("ok"), result)
                    self.assertIn(b'"old"', self.store.history_path.read_bytes())
                    self.assertEqual(self._disk()["settings"], before["settings"])
                    self.assertEqual(self._disk()["marker"], before["marker"])
                    self.assertEqual(self._snapshot().state, snapshot.state)
                    self.assertEqual(self._snapshot().reason, snapshot.reason)

    def test_repair_stays_the_way_out_and_settings_restore_works_afterwards(self) -> None:
        self._make_unknown("broken_json")
        self._assert_code(lambda: self._restore_history(settings=True))
        repair = self._repair()
        self.assertTrue(repair.get("ok"), repair)
        result = self._restore_history(settings=True)
        self.assertTrue(result.get("ok"), result)
        self.assertEqual(self._snapshot().state, PolicyState.KNOWN_OFF)

    def test_missing_revision_leaves_unknown_by_startup_migration_not_by_repair(self) -> None:
        """Обе bool на месте, нет ревизии: ремонт отказывает, лечит стартовая миграция."""
        self._make_unknown("missing_revision")
        self._assert_code(lambda: self._restore_history(settings=True))
        self.assertEqual(self._repair().get("reason"), "not_repairable")
        self.store.initialize_startup_plaintext_policy(new_profile=False)
        self.svc.invalidate_cache()
        self.assertEqual(self._snapshot().state, PolicyState.KNOWN_OFF)
        self.assertTrue(self._restore_history(settings=True).get("ok"))


class SubstitutionRefusedOverIpcTests(unittest.TestCase):
    def test_import_and_history_restore_reply_with_the_stable_code(self) -> None:
        with tempfile.TemporaryDirectory(prefix="ear-subst-", dir="/tmp") as directory:
            root = Path(directory).resolve()
            backend = IsolatedBackend(root, crypto_key=os.urandom(32)).start()
            try:
                settings = root / "profile" / "settings.json"
                settings.write_text("{broken", encoding="utf-8")
                source = root / "incoming.json"
                source.write_text("{}", encoding="utf-8")
                replies = (
                    backend.call("import_settings", file=str(source)),
                    # Без файла (так зовёт кнопка панели) причина та же, а не «нет параметра».
                    backend.call("import_settings"),
                    backend.call("restore_history", backup_path=str(root / "profile" / "backups"),
                                 restore_settings=True),
                )
                for reply in replies:
                    self.assertFalse(reply["ok"], reply)
                    self.assertEqual(reply["error"]["code"], _CODE, reply)
                self.assertEqual(settings.read_text(encoding="utf-8"), "{broken")
            finally:
                backend.close()


if __name__ == "__main__":
    unittest.main()
