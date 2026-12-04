"""После очистки с неизвестной политикой новые записи истории ждут ремонта.

Решение владельца 04.12: пока политика приватности неизвестна, остался признак
очистки «шифрование могло быть включено», а явного флага шифрования в настройках
нет, новая запись не пишется (ни открыто, ни с новым ключом). Строки из одного
id (удаления, ledger) пишутся. Диктовка отдаёт текст успешным ответом без
``history_id``, звук остаётся.

Всё во временных каталогах; Keychain заменён заглушками.
"""

from __future__ import annotations

import contextlib
import json
import os
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

from backend.crypto_keystore import HistoryKeyMissing
from backend.history_crypto import SENTINEL
from backend.history_service import HistoryService
from backend.privacy_purge_evidence import preserve_evidence
from backend.state_store import HistoryWriteRefusedUntilRepair, StateStore
from test_plaintext_export_integration import IsolatedBackend
from test_recording_spill_wiring import _make_service
from test_b4_followup_2026_12_04 import _SpillingRecorder
from test_stop_audio_copy_2026_12_04 import _Transcriber

_CODE = "privacy_repair_required"
_SECRET = "синтетическая фраза после очистки"
_PENDING = ".purge-pending"


@contextlib.contextmanager
def _empty_keystore():
    """Keystore без ключа; отдаёт mock создания ключа."""
    with mock.patch("backend.crypto_keystore.history_key_present", return_value=False), \
         mock.patch("backend.crypto_keystore.get_history_key",
                    side_effect=HistoryKeyMissing("synthetic")), \
         mock.patch("backend.crypto_keystore.get_or_create_history_key",
                    return_value=bytes(32)) as created:
        yield created


class _Profile(unittest.TestCase):
    def setUp(self) -> None:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.data_dir = Path(directory.name).resolve() / "profile"
        self.data_dir.mkdir()
        self.store = StateStore(data_dir=self.data_dir)
        self.pushed: list[str] = []
        patcher = mock.patch.object(
            self.store, "_push_error", side_effect=lambda code, *a, **k: self.pushed.append(code))
        patcher.start()
        self.addCleanup(patcher.stop)
        keystore = _empty_keystore()
        self.created = keystore.__enter__()
        self.addCleanup(keystore.__exit__, None, None, None)

    def _settings(self, text: str | None) -> None:
        if text is None:
            self.store.settings_path.unlink(missing_ok=True)
        else:
            self.store.settings_path.write_text(text, encoding="utf-8")

    def _history_bytes(self) -> bytes:
        path = self.store.history_path
        return path.read_bytes() if path.exists() else b""

    def _assert_refused(self) -> None:
        before = self._history_bytes()
        with self.assertRaises(HistoryWriteRefusedUntilRepair) as caught:
            self.store.add_history_item(text=_SECRET, paste_status="ok")
        self.assertEqual(caught.exception.code, _CODE)
        self.assertEqual(self._history_bytes(), before)
        self.created.assert_not_called()
        self.assertNotIn("history.write_fail", self.pushed)


class WriteGateTests(_Profile):
    def test_missing_settings_with_evidence_writes_nothing(self) -> None:
        preserve_evidence(self.data_dir)
        self._assert_refused()

    def test_unpersisted_evidence_counts(self) -> None:
        self.store._unpersisted_purge_evidence = True
        self._assert_refused()

    def test_pending_purge_intent_counts(self) -> None:
        (self.data_dir / _PENDING).write_bytes(b"synthetic")
        self._assert_refused()

    def test_unreadable_flag_creates_no_key(self) -> None:
        preserve_evidence(self.data_dir)
        for text in ("{broken", "[]", json.dumps({"privacy_mode_enabled": True}),
                     json.dumps({"history_encryption_enabled": "true"}),
                     '{"history_encryption_enabled": false, "history_encryption_enabled": true}'):
            with self.subTest(settings=text):
                self._settings(text)
                self._assert_refused()

    def test_explicit_encryption_on_keeps_writing_encrypted(self) -> None:
        # Явное «включено» — не догадка: обычные правила, включая создание ключа.
        preserve_evidence(self.data_dir)
        self._settings(json.dumps({"history_encryption_enabled": True}))
        self.store.add_history_item(text=_SECRET, paste_status="ok")
        self.assertTrue(self._history_bytes().decode().startswith(SENTINEL))

    def test_explicit_encryption_off_keeps_writing(self) -> None:
        preserve_evidence(self.data_dir)
        self._settings(json.dumps({"history_encryption_enabled": False}))
        self.store.add_history_item(text=_SECRET, paste_status="ok")
        self.assertIn(_SECRET, self._history_bytes().decode())

    def test_profile_without_evidence_keeps_writing(self) -> None:
        self.store.add_history_item(text=_SECRET, paste_status="ok")
        self.assertIn(_SECRET, self._history_bytes().decode())

    def test_known_policy_ignores_a_leftover_evidence(self) -> None:
        self.store.initialize_startup_plaintext_policy(new_profile=True)
        preserve_evidence(self.data_dir)
        self.store.add_history_item(text=_SECRET, paste_status="ok")
        self.assertIn(_SECRET, self._history_bytes().decode())

    def test_deletion_and_ledger_stay_writable(self) -> None:
        item = self.store.add_history_item(text=_SECRET, paste_status="ok")
        preserve_evidence(self.data_dir)
        self.assertTrue(self.store.delete_history_item(item.id))
        self.store.compact()
        self.assertIn(item.id, self.store.purged_ids_path.read_text(encoding="utf-8"))
        self.assertNotIn(_SECRET, self._history_bytes().decode())
        self.created.assert_not_called()

    def test_migration_creates_no_key(self) -> None:
        preserve_evidence(self.data_dir)
        self._settings("{broken")
        result = self.store.migrate_history_encryption()
        self.assertEqual(result, {"ok": False, "reason": _CODE})
        self.created.assert_not_called()

    def test_restore_history_writes_nothing(self) -> None:
        preserve_evidence(self.data_dir)
        backup = self.data_dir / "backups" / "backup_20261204_000000"
        backup.mkdir(parents=True)
        (backup / "history.ndjson").write_text(
            json.dumps({"id": "b1", "ts": "2026-12-04T00:00:00", "text": _SECRET}) + "\n",
            encoding="utf-8")
        service = HistoryService(store=self.store)
        with self.assertRaises(HistoryWriteRefusedUntilRepair):
            service.handle_restore_history({"backup_path": str(backup)})
        self.assertEqual(self._history_bytes(), b"")
        self.created.assert_not_called()


class DictationDeliveryTests(unittest.TestCase):
    def setUp(self) -> None:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.data_dir = Path(directory.name).resolve()
        keystore = _empty_keystore()
        self.created = keystore.__enter__()
        self.addCleanup(keystore.__exit__, None, None, None)

    def _service(self, *, mode: str, spill_enabled: bool):
        transcriber = _Transcriber(self.data_dir, text=_SECRET)
        service = _make_service(
            str(self.data_dir), self.data_dir / "rescue", recorder=_SpillingRecorder(mode),
            transcriber=transcriber,
            settings_overrides={"recording_spill_enabled": spill_enabled,
                                "privacy_mode_enabled": False},
        )
        service.vocabulary.load.return_value = []
        service._auto_glossary = mock.Mock()
        service._auto_glossary.build.return_value = []
        self.addCleanup(service.close_background_workers)
        preserve_evidence(self.data_dir)
        return service

    def _dictate(self, service):
        pushed: list[tuple[str, bool, bool]] = []

        def push(err, *, admit=None):
            lock_free: list[bool] = []

            def probe():
                taken = service._persist_lock.acquire(timeout=2)
                lock_free.append(taken)
                if taken:
                    service._persist_lock.release()

            worker = threading.Thread(target=probe)
            worker.start()
            worker.join(5)
            pushed.append((err.code, admit is not None and admit(), lock_free == [True]))
            return True

        service._error_bus = mock.Mock()
        service._error_bus.push.side_effect = push
        with mock.patch("backend.recording_core_service.event_bus") as bus:
            self.assertEqual(service.handle_start_recording({}).get("status"), "recording")
            result = service.handle_stop_recording({})
        return result, pushed, bus

    def test_transcript_is_delivered_and_audio_is_kept(self) -> None:
        service = self._service(mode="ok", spill_enabled=False)
        result, pushed, bus = self._dictate(service)
        self.assertEqual(result.get("status"), "ok", result)
        self.assertIsNone(result["history_id"])
        self.assertIsNone(result["ts"])
        self.assertNotIn("skipped", result)
        self.assertIn(_SECRET, result["text"].lower())
        self.assertEqual(result.get("warning"), _CODE)
        self.assertEqual(pushed, [("history.privacy_repair_required", True, True)])
        # STT_FINAL несёт history_id: без записи в истории его не публикуем.
        from backend.recording_core_service import EventType

        self.assertNotIn(EventType.STT_FINAL, [c.args[0] for c in bus.emit_typed.call_args_list])
        service._auto_glossary.invalidate.assert_not_called()
        self.assertFalse(service.store.history_path.exists()
                         and service.store.history_path.stat().st_size)
        copies = list((self.data_dir / "failed_recordings").glob("*.wav"))
        self.assertEqual(len(copies), 1, copies)
        self.assertEqual(result.get("audio_recovery_path"), f"failed_recordings/{copies[0].name}")
        self.created.assert_not_called()

    def test_confirmed_spill_is_kept(self) -> None:
        service = self._service(mode="ok", spill_enabled=True)
        result, _pushed, _bus = self._dictate(service)
        self.assertEqual(result.get("status"), "ok", result)
        self.assertEqual(len(list((self.data_dir / "rescue").glob("*.f32.part"))), 1)


class RefusalOverIpcTests(unittest.TestCase):
    def test_history_writers_answer_with_a_stable_code(self) -> None:
        with tempfile.TemporaryDirectory(prefix="ear-wait-", dir="/tmp") as directory:
            root = Path(directory).resolve()
            backend = IsolatedBackend(root, crypto_key=os.urandom(32)).start()
            try:
                profile = root / "profile"
                (profile / "settings.json").unlink()
                preserve_evidence(profile)
                reply = backend.call("add_history_item", text=_SECRET, paste_status="failed")
                self.assertFalse(reply["ok"], reply)
                self.assertEqual(reply["error"]["code"], _CODE, reply)
                (profile / "settings.json").write_text("{broken", encoding="utf-8")
                reply = backend.call("migrate_history_encryption")
                self.assertFalse(reply["ok"], reply)
                self.assertEqual(reply["error"]["code"], _CODE, reply)
            finally:
                backend.close()


class RegistryTests(unittest.TestCase):
    def test_error_code_points_to_the_repair_button(self) -> None:
        from backend.error_codes import ERROR_REGISTRY

        entry = ERROR_REGISTRY["history.privacy_repair_required"]
        # Название кнопки — то же, что в IPCWire.swift и разделе приватности.
        self.assertIn("«Восстановить (приватность ВКЛ)»", entry["user_msg_ru"])
        self.assertIs(entry["actionable"], False)


if __name__ == "__main__":
    unittest.main()
