"""Privacy посреди встречи: запись останавливается, звук остаётся (F04).

Решение владельца 02.12.2026 («оставить звук», вариант Б, как решение
27.11 для сбоя STT): если privacy включили во время встречи, Core-запись
останавливается по token+revision встречи, уже записанное аудио остаётся
в spill (``rescue/<token>.f32.part``) БЕЗ транскрипции, ``discard()`` не
вызывается. Остаток удаляет только ``purge_all_data``.

Раньше meeting-обёртка под privacy снимала только live-сессию, а Core-
запись продолжала писать микрофон до потолка 4 ч. Обычный stop_recording
под privacy при этом запускал полный STT встречи.

Тексты не обещают «звук не остаётся на диске»: тест ниже прямо
закрепляет, что он остаётся.
"""
from __future__ import annotations

import importlib.util
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from typing import Any
from unittest.mock import MagicMock

import numpy as np

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend.history_service import HistoryService  # noqa: E402
from backend.meeting_session_service import (  # noqa: E402
    MeetingJob,
    MeetingSessionService,
)
from backend.recording_core_service import RecordingCoreService  # noqa: E402
from backend.state_store import StateStore  # noqa: E402

_SR = 16000


def _tone(seconds: float = 1.0) -> np.ndarray:
    timeline = np.linspace(
        0.0, seconds, int(_SR * seconds), endpoint=False, dtype=np.float32,
    )
    return (np.sin(2.0 * np.pi * 440.0 * timeline) * 0.3).astype(np.float32)


def _load_purge_fake_store():
    """FakeStore из соседнего purge-теста (тот же контракт StateStore)."""
    path = Path(__file__).with_name("test_purge_rescue_forensics_r1.py")
    spec = importlib.util.spec_from_file_location("_f04_purge_fixture", path)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module.FakeStore


class _SpillingRecorder:
    """Рекордер без потоков: на старте пишет тон в spill, как воркер R1."""

    sample_rate = _SR
    channels = 1

    def __init__(self) -> None:
        self.is_recording = False
        self.audio = _tone()

    def start(self, spill=None, max_recording_samples=None):
        if self.is_recording:
            return False
        self.is_recording = True
        if spill is not None:
            spill.append(self.audio)
        return True

    def stop(self, timeout_sec=3.0, trim_tail_ms=0):
        if not self.is_recording:
            return None
        self.is_recording = False
        return self.audio, float(self.audio.size) / _SR

    @property
    def is_worker_thread_alive(self) -> bool:
        return self.is_recording

    @property
    def is_stop_timed_out(self) -> bool:
        return False

    def snapshot_rms(self):
        return 0.05

    def snapshot_audio(self):
        return None


class _CountingTranscriber:
    def __init__(self) -> None:
        self.calls = 0

    def transcribe(self, audio, **kwargs):
        self.calls += 1
        return {"text": "текст встречи", "confidence": 0.9, "engine": "fake"}


class _FakeTranslator:
    def translate(self, text, **kwargs):
        from backend.translator import TranslationResult

        return TranslationResult(
            text=text, status="skipped", source_lang="auto",
            target_lang="ru", mode="auto", engine="fake",
        )


class _MutableSettings:
    def __init__(self) -> None:
        self.values: dict[str, Any] = {
            "privacy_mode_enabled": False,
            "silence_guard_enabled": False,
            "background_guard_enabled": False,
            "realtime_preview_enabled": False,
            "realtime_partial_enabled": False,
            "realtime_silence_filter_enabled": False,
            "llm_brain_unload_on_recording": False,
            "llm_brain_lease_enabled": False,
            "recording_spill_enabled": True,
        }

    def cached_settings(self):
        return dict(self.values)

    def invalidate_cache(self):
        pass


class _NoSemanticSearch:
    is_enabled = False

    def index_item(self, item_id, text):
        pass


class CorePrivacyHoldTest(unittest.TestCase):
    """Core: stop встречи под privacy — без STT, spill на диске."""

    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        self.addCleanup(tmp.cleanup)
        self.data_dir = Path(tmp.name)
        self.recorder = _SpillingRecorder()
        self.transcriber = _CountingTranscriber()
        self.settings = _MutableSettings()
        self.store = StateStore(data_dir=self.data_dir)
        vocabulary = MagicMock()
        vocabulary.get_words.return_value = []
        session_tracker = MagicMock()
        session_tracker._active_session = None
        self.core = RecordingCoreService(
            recorder=self.recorder,
            transcriber=self.transcriber,
            translator=_FakeTranslator(),
            store=self.store,
            vocabulary=vocabulary,
            settings_svc=self.settings,
            llm_rewriter=None,
            auto_glossary=None,
            semantic_searcher=_NoSemanticSearch(),
            context_memory=None,
            clipboard_history=[],
            auto_backup=MagicMock(),
            session_tracker=session_tracker,
            action_items_extractor=None,
            transcription_counter_ref=[0],
            last_stt_engine_ref=[None],
            rescue_dir=self.data_dir / "rescue",
        )
        self.addCleanup(self.core.close_background_workers)

    def _start(self, source: str) -> dict:
        started = self.core.handle_start_recording({"source": source})
        self.assertEqual(started["status"], "recording", started)
        return started

    def _stop_meeting_under_privacy(self) -> tuple[dict, dict]:
        started = self._start("meeting")
        self.settings.values["privacy_mode_enabled"] = True
        response = self.core.handle_stop_recording({
            "source": "meeting",
            "generation_token": started["generation_token"],
            "expected_owner_revision": started["owner_revision"],
        })
        return started, response

    def _spill_paths(self, token: str) -> tuple[Path, Path]:
        rescue = self.data_dir / "rescue"
        return rescue / f"{token}.f32.part", rescue / f"{token}.meta.json"

    def test_meeting_stop_under_privacy_keeps_spill_without_transcription(
        self,
    ) -> None:
        started, response = self._stop_meeting_under_privacy()
        token = started["generation_token"]

        self.assertEqual(response.get("status"), "privacy_held", response)
        self.assertFalse(response.get("is_recording"))
        self.assertEqual(response.get("generation_token"), token)
        self.assertTrue(response.get("audio_kept"), response)
        self.assertFalse(response.get("text"))
        self.assertIsNone(response.get("history_id"))
        self.assertEqual(self.transcriber.calls, 0, "STT запущен под privacy")
        self.assertFalse(self.recorder.is_recording)

        part, meta = self._spill_paths(token)
        self.assertTrue(part.is_file(), "spill удалён, а должен остаться")
        self.assertTrue(meta.is_file(), "сайдкар spill удалён")
        self.assertEqual(part.stat().st_size, self.recorder.audio.size * 4)
        items, _ = self.store.get_history_page(None, 10)
        self.assertEqual(items, [], "встреча попала в history")

    def test_privacy_hold_frees_recorder_for_next_dictation(self) -> None:
        self._stop_meeting_under_privacy()
        self.settings.values["privacy_mode_enabled"] = False

        nxt = self.core.handle_start_recording({"source": "dictation"})

        self.assertEqual(nxt["status"], "recording", nxt)

    def test_dictation_under_privacy_is_still_transcribed(self) -> None:
        """Контроль: правило только для встречи, диктовка не меняется."""
        started = self._start("dictation")
        self.settings.values["privacy_mode_enabled"] = True

        response = self.core.handle_stop_recording({
            "generation_token": started["generation_token"],
        })

        self.assertNotEqual(response.get("status"), "privacy_held", response)
        self.assertEqual(self.transcriber.calls, 1)

    def test_purge_all_data_removes_privacy_held_spill(self) -> None:
        started, response = self._stop_meeting_under_privacy()
        self.assertEqual(response.get("status"), "privacy_held", response)
        part, meta = self._spill_paths(started["generation_token"])
        self.assertTrue(part.is_file())

        fake_store = _load_purge_fake_store()(data_dir=str(self.data_dir))
        result = HistoryService(store=fake_store).handle_purge_all_data(
            {"confirm": True}
        )

        self.assertTrue(result.get("ok"), result)
        self.assertNotIn("rescue", result.get("errors", []))
        self.assertFalse(part.exists(), "purge не удалил аудио встречи")
        self.assertFalse(meta.exists(), "purge не удалил сайдкар")


# --------------------------------------------------------------------------
# Обёртка встречи
# --------------------------------------------------------------------------


class _MeetingRecorder:
    def __init__(self) -> None:
        self.sample_rate = _SR
        self.is_recording = True

    def get_duration_sec(self) -> float:
        return 100.0

    def snapshot_range(self, from_sec: float, to_sec: float) -> np.ndarray:
        n = max(0, int((to_sec - from_sec) * self.sample_rate))
        return np.ones(n, dtype=np.float32)


class _MeetingCore:
    def __init__(self, stop_status: str = "privacy_held") -> None:
        self.stopped: list[dict] = []
        self.stop_status = stop_status

    def handle_start_recording(self, params):
        return {
            "status": "recording",
            "is_recording": True,
            "generation_token": "meeting-G1",
            "owner": "meeting",
            "owner_revision": 7,
        }

    def handle_stop_recording(self, params):
        self.stopped.append(dict(params))
        return {
            "ok": True,
            "status": self.stop_status,
            "is_recording": self.stop_status != "stop_in_progress",
            "generation_token": params.get("generation_token"),
        }

    def pause_realtime_partials(self) -> None:
        pass

    def resume_realtime_partials(self) -> None:
        pass


class _SpyBus:
    def __init__(self) -> None:
        self.events: list[tuple[str, dict]] = []
        self._lock = threading.Lock()

    def emit(self, event_type: str, payload: dict) -> None:
        with self._lock:
            self.events.append((event_type, payload))

    def types(self) -> list[str]:
        with self._lock:
            return [t for t, _ in self.events]


_EXPECTED_STOP = {
    "source": "meeting",
    "generation_token": "meeting-G1",
    "expected_owner_revision": 7,
}


class MeetingPrivacyStopsCoreTest(unittest.TestCase):
    def setUp(self) -> None:
        self.settings: dict[str, Any] = {
            "privacy_mode_enabled": False,
            "meeting_chunk_stt_interval_sec": 25.0,
            "meeting_items_interval_sec": 60.0,
            "meeting_items_language": "ru",
            "llm_brain_lease_enabled": False,
        }
        self.core = _MeetingCore()
        self.recorder = _MeetingRecorder()
        transcriber = MagicMock()
        transcriber.transcribe_preview.return_value = {"text": ""}
        self.bus = _SpyBus()
        self.svc = MeetingSessionService(
            recorder=self.recorder,
            transcriber=transcriber,
            recording_core=self.core,
            action_items_extractor=None,
            settings_get=lambda k, d=None: self.settings.get(k, d),
            event_bus=self.bus,
        )
        self.addCleanup(self.svc.close)
        self.svc.handle_meeting_start({})

    def _tick(self) -> None:
        self.svc._run_due_job_once(
            now=self.svc._next_due[MeetingJob.CHUNK_STT] + 0.1
        )

    def _assert_no_report_events(self) -> None:
        types = self.bus.types()
        self.assertNotIn("meeting.finalizing", types)
        self.assertNotIn("meeting.finished", types)

    def test_worker_privacy_tick_stops_core_by_token_and_revision(self) -> None:
        self.settings["privacy_mode_enabled"] = True

        self._tick()

        self.assertEqual(self.core.stopped, [_EXPECTED_STOP])
        self.assertTrue(self.svc._session.privacy_stopped)
        self._assert_no_report_events()

    def test_meeting_stop_under_privacy_stops_core_once(self) -> None:
        self.settings["privacy_mode_enabled"] = True

        response = self.svc.handle_meeting_stop(
            {"generation_token": "meeting-G1"}
        )

        self.assertEqual(response["status"], "privacy_mode", response)
        self.assertFalse(response["active"])
        self.assertEqual(self.core.stopped, [_EXPECTED_STOP])
        self.assertIsNone(self.svc._session)
        self._assert_no_report_events()

    def test_meeting_stop_after_worker_privacy_stop_does_not_repeat_core(
        self,
    ) -> None:
        self.settings["privacy_mode_enabled"] = True
        self._tick()

        response = self.svc.handle_meeting_stop(
            {"generation_token": "meeting-G1"}
        )

        self.assertEqual(response["status"], "privacy_mode", response)
        self.assertEqual(self.core.stopped, [_EXPECTED_STOP])
        self.assertIsNone(self.svc._session)

    def test_unfinished_core_stop_keeps_session_retryable(self) -> None:
        self.core.stop_status = "stop_in_progress"
        self.settings["privacy_mode_enabled"] = True

        pending = self.svc.handle_meeting_stop(
            {"generation_token": "meeting-G1"}
        )

        self.assertEqual(pending["status"], "stop_in_progress", pending)
        self.assertTrue(pending["active"])
        self.assertTrue(pending["privacy_mode_active"])
        self.assertIsNotNone(self.svc._session)
        self.assertTrue(self.svc._session.stop_retry_pending)

        self.core.stop_status = "privacy_held"
        done = self.svc.handle_meeting_stop({"generation_token": "meeting-G1"})

        self.assertEqual(done["status"], "privacy_mode", done)
        self.assertEqual(self.core.stopped, [_EXPECTED_STOP, _EXPECTED_STOP])
        self.assertIsNone(self.svc._session)
        self._assert_no_report_events()


if __name__ == "__main__":
    unittest.main()
