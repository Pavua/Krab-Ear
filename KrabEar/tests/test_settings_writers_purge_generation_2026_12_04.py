"""Прочитанное до очистки после неё не пишется: остальные писатели настроек.

Каждый писатель читает настройки, затем (хуком) проходит настоящая полная
очистка с пустым глоссарием — ревизия policy не меняется, поэтому CAS не
помогает. Запись обязана быть отклонена по поколению очистки.

Всё во временных каталогах; Keychain не трогается.
"""

from __future__ import annotations

import json
import unittest
from pathlib import Path
from unittest import mock

import test_privacy_unknown_repair_2026_12_02 as fixtures
from backend.call_assist_service import CallAssistService
from backend.config_presets_library import ConfigPresetsLibrary
from backend.default_hotwords import seed_hotwords
from backend.glossary_auto_learn import GlossaryAutoLearnService
from backend.llm_ops_service import LLMOpsService
from backend.plaintext_export_authorization import PlaintextExportDenied
from backend.stt_management_service import STTManagementService
from test_e02_purge_repair_gaps_2026_12_04 import _Base

_STALE = "synthetic-stale-word"


class _Writers(_Base):
    def setUp(self) -> None:
        super().setUp()
        self.store.save_settings(
            fixtures._real_copy(translation_glossary={}, auto_learn_corrections_enabled=True),
            validated_repair=True)
        self.svc.invalidate_cache()
        self.purged_bytes: bytes | None = None

    def _purge_after(self, read):
        """Обёртка чтения: сразу после первого чтения проходит полная очистка."""

        def wrapped(*args, **kwargs):
            value = read(*args, **kwargs)
            if self.purged_bytes is None:
                self.purged_bytes = b""  # защита от повторного входа из самой очистки
                self._purge_ok()
                self.svc.invalidate_cache()
                self.purged_bytes = self.store.settings_path.read_bytes()
            return value

        return wrapped

    def _hook_cached_settings(self):
        return mock.patch.object(
            self.svc, "cached_settings", side_effect=self._purge_after(self.svc.cached_settings))

    def _assert_nothing_written_after_purge(self) -> None:
        self.assertTrue(self.purged_bytes, "очистка в хуке не выполнялась")
        self.assertEqual(self.store.settings_path.read_bytes(), self.purged_bytes)

    def _assert_refused(self, call) -> None:
        with self.assertRaises(PlaintextExportDenied):
            call()
        self._assert_nothing_written_after_purge()


class DirectStoreWriterTests(_Writers):
    def test_apply_glossary_suggestions(self) -> None:
        service = GlossaryAutoLearnService(
            store=self.store, cached_settings=self._purge_after(self.svc.cached_settings),
            invalidate_settings_cache=self.svc.invalidate_cache)
        self._assert_refused(lambda: service.handle_apply_glossary_suggestions({
            "selected_ids": [_STALE],
            "suggestions": [{"source_term": _STALE, "target_term": "value"}],
        }))

    def _call_assist(self) -> CallAssistService:
        return CallAssistService(
            store=self.store, recorder=mock.MagicMock(), transcriber=mock.MagicMock(),
            gateway=mock.MagicMock())

    def _hook_load_settings(self):
        return mock.patch.object(
            self.store, "load_settings", side_effect=self._purge_after(self.store.load_settings))

    def test_add_template(self) -> None:
        service = self._call_assist()
        with self._hook_load_settings():
            self._assert_refused(
                lambda: service.handle_add_template({"name": _STALE, "text": _STALE}))

    def test_remove_template(self) -> None:
        service = self._call_assist()
        service.handle_add_template({"name": _STALE, "text": _STALE})
        service.handle_add_template({"name": "other", "text": "other"})
        self.svc.invalidate_cache()
        with self._hook_load_settings():
            self._assert_refused(lambda: service.handle_remove_template({"name": "other"}))


class SettingsServiceCallerTests(_Writers):
    def test_add_stt_hotword(self) -> None:
        service = STTManagementService(settings_svc=self.svc, transcriber=None)
        with self._hook_cached_settings():
            self._assert_refused(lambda: service.handle_add_stt_hotword({"word": _STALE}))

    def test_remove_stt_hotword(self) -> None:
        self.svc.handle_set_settings({"stt_hotwords": [_STALE, "other"]})
        service = STTManagementService(settings_svc=self.svc, transcriber=None)
        with self._hook_cached_settings():
            self._assert_refused(lambda: service.handle_remove_stt_hotword({"word": "other"}))

    def test_auto_learned_correction_is_dropped(self) -> None:
        service = LLMOpsService(store=self.store, settings_svc=self.svc, transcriber=None)
        with self._hook_cached_settings():
            self.assertFalse(service._maybe_auto_learn_word(_STALE, "old"))
        self._assert_nothing_written_after_purge()

    def test_seed_default_hotwords(self) -> None:
        with self._hook_cached_settings():
            self._assert_refused(lambda: seed_hotwords(self.svc, only_if_empty=False))

    def test_apply_config_preset(self) -> None:
        library = ConfigPresetsLibrary(data_dir=self.data_dir, settings_svc=self.svc)
        library.create_preset(
            name="synthetic", description="", settings_patch={"stt_hotwords": [_STALE]})
        with mock.patch.object(
                library, "apply_preset", side_effect=self._purge_after(library.apply_preset)):
            self._assert_refused(lambda: library.handle_apply_config_preset({"name": "synthetic"}))


class SettingsServiceOwnWriterTests(_Writers):
    def test_apply_profile_preset(self) -> None:
        with self._hook_cached_settings():
            self._assert_refused(
                lambda: self.svc.handle_apply_profile_preset({"profile": "default"}))

    def test_set_notification_preferences(self) -> None:
        with self._hook_cached_settings():
            self._assert_refused(lambda: self.svc.handle_set_notification_preferences(
                {"notify_sound_enabled": False}))

    def test_import_settings(self) -> None:
        source = Path(self._tmp.name) / "import.json"
        source.write_text(json.dumps({"play_start_sound": False}), encoding="utf-8")
        with mock.patch("backend.settings_service._SETTINGS_IO_ALLOWED_ROOTS",
                        (str(source.parent),)), self._hook_cached_settings():
            self._assert_refused(lambda: self.svc.handle_import_settings({"file": str(source)}))


if __name__ == "__main__":
    unittest.main()
