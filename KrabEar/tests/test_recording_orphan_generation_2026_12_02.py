"""Самоостановка рекордера не блокирует следующую запись (N1 + F22 + F05).

Рекордер сам сбрасывает ``is_recording``: потолок длительности, пропавшие
кадры (StreamStarved) или исключение воркера при открытии потока. Раньше
Core-поколение оставалось ``capturing`` навсегда: Swift видел «запись уже
остановлена» и stop не слал, а каждый следующий start получал
``recorder_stopping`` до рестарта backend; аудио висело в RAM рекордера.

Контракт после исправления:
- следующий start сам финализирует осиротевшее поколение (тот же конвейер,
  что stop_recording: история + terminal-replay по его token) и сразу
  запускает новую запись;
- без ДОКАЗАТЕЛЬСТВА смерти воркера (жив, таймаут stop, нет сигнала) start
  по-прежнему отвечает ``recorder_stopping`` — retry-handle не трогаем;
- worker встречи при самоостановке вызывает Core stop со своим token и
  revision и отдаёт meeting.finished с id отчёта, а не teardown без отчёта.
"""
from __future__ import annotations

import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from typing import Any
from unittest.mock import MagicMock, patch

import numpy as np

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend.meeting_session_service import (  # noqa: E402
    MeetingJob,
    MeetingSessionService,
)
from backend.recording_core_service import RecordingCoreService  # noqa: E402
from backend.state_store import StateStore  # noqa: E402


def _tone(seconds: float = 1.0, sample_rate: int = 16000) -> np.ndarray:
    timeline = np.linspace(
        0.0, seconds, int(sample_rate * seconds), endpoint=False,
        dtype=np.float32,
    )
    return (np.sin(2.0 * np.pi * 440.0 * timeline) * 0.3).astype(np.float32)


class _SelfStoppingRecorder:
    """Повторяет контракт AudioRecorder для самоостановки без потоков.

    ``self_stop`` — то, что делает настоящий воркер на потолке или при
    StreamStarved: снимает is_recording и кладёт аудио в pending_result.
    ``crash_worker`` — исключение воркера: is_recording снят, аудио нет.
    """

    sample_rate = 16000
    channels = 1

    def __init__(self) -> None:
        self.is_recording = False
        self.start_calls = 0
        self.stop_calls = 0
        self.worker_alive = False
        self.stop_timed_out = False
        self._pending: tuple[np.ndarray, float] | None = None

    def start(self, spill=None, max_recording_samples=None):
        self.start_calls += 1
        if self.is_recording:
            return False
        self.is_recording = True
        self.worker_alive = True
        self._pending = None
        return True

    def self_stop(self, audio: np.ndarray, duration: float) -> None:
        self.is_recording = False
        self.worker_alive = False
        self._pending = (audio, duration)

    def crash_worker(self) -> None:
        self.is_recording = False
        self.worker_alive = False
        self._pending = None

    def stop(self, timeout_sec=3.0, trim_tail_ms=0):
        self.stop_calls += 1
        if self.is_recording:
            self.is_recording = False
            self.worker_alive = False
            return _tone(), 1.0
        pending, self._pending = self._pending, None
        return pending

    @property
    def is_worker_thread_alive(self) -> bool:
        return self.worker_alive

    @property
    def is_stop_timed_out(self) -> bool:
        return self.stop_timed_out

    def snapshot_rms(self):
        return 0.05

    def snapshot_audio(self):
        return None


class _FakeTranscriber:
    def __init__(self) -> None:
        self.calls = 0

    def transcribe(self, audio, **kwargs):
        self.calls += 1
        return {"text": "осиротевшая диктовка", "confidence": 0.9,
                "engine": "fake"}


class _FakeTranslator:
    def translate(self, text, **kwargs):
        from backend.translator import TranslationResult

        return TranslationResult(
            text=text, status="skipped", source_lang="auto",
            target_lang="ru", mode="auto", engine="fake",
        )


class _FakeSettingsService:
    def cached_settings(self):
        return {
            "silence_guard_enabled": False,
            "background_guard_enabled": False,
            "realtime_preview_enabled": False,
            "realtime_partial_enabled": False,
            "realtime_silence_filter_enabled": False,
            "llm_brain_unload_on_recording": False,
            "llm_brain_lease_enabled": False,
            "recording_spill_enabled": False,
        }

    def invalidate_cache(self):
        pass


class _FakeSemanticSearcher:
    is_enabled = False

    def index_item(self, item_id, text):
        pass


class OrphanGenerationCoreTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp_ctx = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        self.addCleanup(self._tmp_ctx.cleanup)
        self._tmp = Path(self._tmp_ctx.name)
        self.recorder = _SelfStoppingRecorder()
        self.transcriber = _FakeTranscriber()
        self.store = StateStore(data_dir=self._tmp)
        vocabulary = MagicMock()
        vocabulary.get_words.return_value = []
        session_tracker = MagicMock()
        session_tracker._active_session = None
        self.service = RecordingCoreService(
            recorder=self.recorder,
            transcriber=self.transcriber,
            translator=_FakeTranslator(),
            store=self.store,
            vocabulary=vocabulary,
            settings_svc=_FakeSettingsService(),
            llm_rewriter=None,
            auto_glossary=None,
            semantic_searcher=_FakeSemanticSearcher(),
            context_memory=None,
            clipboard_history=[],
            auto_backup=MagicMock(),
            session_tracker=session_tracker,
            action_items_extractor=None,
            transcription_counter_ref=[0],
            last_stt_engine_ref=[None],
            rescue_dir=self._tmp / "rescue",
        )
        self.addCleanup(self.service.close_background_workers)

    def _wait_terminal(self, token: str, timeout: float = 5.0) -> dict:
        """Дождаться фонового хвоста осиротевшего поколения и вернуть replay."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            replay = self.service.handle_stop_recording(
                {"generation_token": token}
            )
            if replay.get("status") != "stop_in_progress":
                return replay
            time.sleep(0.02)
        self.fail(f"поколение {token} не финализировалось за {timeout} с")

    def test_self_stopped_dictation_does_not_block_next_start(self) -> None:
        first = self.service.handle_start_recording({"source": "dictation"})
        self.assertEqual(first["status"], "recording")
        g1 = first["generation_token"]

        self.recorder.self_stop(_tone(), 1.0)  # потолок / StreamStarved

        second = self.service.handle_start_recording({"source": "dictation"})

        self.assertEqual(second["status"], "recording", second)
        self.assertTrue(second["is_recording"])
        self.assertNotEqual(second["generation_token"], g1)
        self.assertEqual(self.recorder.start_calls, 2)
        self.assertEqual(
            self.service._active_generation["token"],
            second["generation_token"],
        )

        replay = self._wait_terminal(g1)
        self.assertEqual(replay["status"], "ok", replay)
        # Постобработка конвейера делает заглавную букву.
        self.assertEqual(replay["text"], "Осиротевшая диктовка")
        self.assertTrue(replay.get("history_id"))
        self.assertEqual(self.transcriber.calls, 1)
        items, _ = self.store.get_history_page(None, 10)
        self.assertIn(
            "Осиротевшая диктовка", [item.get("text") for item in items]
        )

    def test_worker_crash_without_audio_unblocks_start(self) -> None:
        """F22: исключение воркера при открытии потока, аудио нет."""
        first = self.service.handle_start_recording({"source": "dictation"})
        g1 = first["generation_token"]

        self.recorder.crash_worker()

        second = self.service.handle_start_recording({"source": "dictation"})

        self.assertEqual(second["status"], "recording", second)
        self.assertNotEqual(second["generation_token"], g1)
        replay = self._wait_terminal(g1)
        self.assertEqual(replay["status"], "already_stopped", replay)
        self.assertEqual(self.transcriber.calls, 0)

    def test_live_worker_keeps_recorder_stopping(self) -> None:
        """Воркер жив (штатное окно join) — G1 не трогаем."""
        first = self.service.handle_start_recording({"source": "dictation"})
        self.recorder.is_recording = False  # воркер ещё дособирает аудио

        blocked = self.service.handle_start_recording({"source": "dictation"})

        self.assertEqual(blocked["status"], "recorder_stopping")
        self.assertEqual(blocked["generation_token"], first["generation_token"])
        self.assertEqual(self.recorder.start_calls, 1)
        self.assertEqual(self.recorder.stop_calls, 0)

    def test_timed_out_stop_keeps_retry_handle(self) -> None:
        """После recorder_timeout G1 принадлежит повтору stop клиента."""
        first = self.service.handle_start_recording({"source": "dictation"})
        self.recorder.self_stop(_tone(), 1.0)
        self.recorder.stop_timed_out = True

        blocked = self.service.handle_start_recording({"source": "dictation"})

        self.assertEqual(blocked["status"], "recorder_stopping")
        self.assertEqual(blocked["generation_token"], first["generation_token"])
        self.assertEqual(self.recorder.stop_calls, 0)

    def test_recorder_without_liveness_signal_is_not_reaped(self) -> None:
        """Нет доказательства смерти воркера — прежний fail-closed ответ."""
        first = self.service.handle_start_recording({"source": "dictation"})
        self.recorder.self_stop(_tone(), 1.0)

        # Duck-typed рекордер без сигнала живости воркера.
        with patch.object(
            _SelfStoppingRecorder, "is_worker_thread_alive", new=None
        ):
            blocked = self.service.handle_start_recording(
                {"source": "dictation"}
            )

        self.assertEqual(blocked["status"], "recorder_stopping")
        self.assertEqual(blocked["generation_token"], first["generation_token"])
        self.assertEqual(self.recorder.stop_calls, 0)

    def test_self_stopped_meeting_generation_unblocks_dictation(self) -> None:
        """F05 на уровне Core: хоткей после самоостановки встречи не залипает."""
        first = self.service.handle_start_recording({"source": "meeting"})
        g1 = first["generation_token"]
        self.recorder.self_stop(_tone(), 1.0)

        second = self.service.handle_start_recording({"source": "dictation"})

        self.assertEqual(second["status"], "recording", second)
        replay = self._wait_terminal(g1)
        self.assertEqual(replay["status"], "ok", replay)


class _MeetingRecorder:
    def __init__(self) -> None:
        self.sample_rate = 16000
        self.is_recording = True

    def get_duration_sec(self) -> float:
        return 100.0

    def snapshot_range(self, from_sec: float, to_sec: float) -> np.ndarray:
        n = max(0, int((to_sec - from_sec) * self.sample_rate))
        return np.ones(n, dtype=np.float32)


class _MeetingCore:
    def __init__(self, stop_status: str = "ok") -> None:
        self.started: list[dict] = []
        self.stopped: list[dict] = []
        self.stop_status = stop_status

    def handle_start_recording(self, params):
        self.started.append(params)
        return {
            "status": "recording",
            "is_recording": True,
            "generation_token": "meeting-G1",
            "owner": "meeting",
            "owner_revision": 7,
        }

    def handle_stop_recording(self, params):
        self.stopped.append(params)
        if self.stop_status != "ok":
            return {"status": self.stop_status,
                    "generation_token": params.get("generation_token")}
        return {"status": "ok", "history_id": "meeting-report-1",
                "text": "отчёт встречи"}

    # #2460: ядро без снимка владельца — «неизвестно», тик пропускается.
    # Фейк повторяет контракт настоящего Core: владелец — активное поколение
    # встречи с этим token/revision и физически идущая запись.
    recorder = None

    def capturing_generation_token(self):
        if self.recorder is None or not getattr(self.recorder, "is_recording", False):
            return None
        return "meeting-G1"

    def meeting_capture_owned(self, token, revision):
        return self.capturing_generation_token() == token and revision in (None, 7)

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


def _make_meeting(core: _MeetingCore, recorder: _MeetingRecorder):
    settings: dict[str, Any] = {
        "privacy_mode_enabled": False,
        "meeting_chunk_stt_interval_sec": 25.0,
        "meeting_items_interval_sec": 60.0,
        "meeting_items_language": "ru",
        "llm_brain_lease_enabled": False,
    }
    transcriber = MagicMock()
    transcriber.transcribe_preview.return_value = {"text": ""}
    bus = _SpyBus()
    core.recorder = recorder
    svc = MeetingSessionService(
        recorder=recorder,
        transcriber=transcriber,
        recording_core=core,
        action_items_extractor=None,
        settings_get=lambda k, d=None: settings.get(k, d),
        event_bus=bus,
    )
    return svc, bus


class MeetingSelfStopFinalizesThroughCoreTest(unittest.TestCase):
    def test_self_stopped_meeting_calls_core_stop_with_token_and_revision(
        self,
    ) -> None:
        core = _MeetingCore()
        recorder = _MeetingRecorder()
        svc, bus = _make_meeting(core, recorder)
        self.addCleanup(svc.close)
        svc.handle_meeting_start({})

        recorder.is_recording = False  # 4 ч или пропали кадры
        svc._run_due_job_once(now=svc._next_due[MeetingJob.CHUNK_STT] + 0.1)

        self.assertEqual(
            core.stopped,
            [{
                "source": "meeting",
                "generation_token": "meeting-G1",
                "expected_owner_revision": 7,
            }],
        )
        finished = [p for t, p in bus.events if t == "meeting.finished"]
        self.assertEqual(len(finished), 1)
        self.assertEqual(finished[0].get("item_id"), "meeting-report-1")
        self.assertFalse(svc.handle_get_meeting_live_state({})["active"])

    def test_core_stop_in_progress_keeps_session_for_retry(self) -> None:
        """Core ещё не отдал terminal — сессия остаётся повторяемой."""
        core = _MeetingCore(stop_status="stop_in_progress")
        recorder = _MeetingRecorder()
        svc, bus = _make_meeting(core, recorder)
        self.addCleanup(svc.close)
        svc.handle_meeting_start({})

        recorder.is_recording = False
        svc._run_due_job_once(now=svc._next_due[MeetingJob.CHUNK_STT] + 0.1)

        self.assertEqual(len(core.stopped), 1)
        self.assertNotIn("meeting.finished", [t for t, _ in bus.events])
        self.assertIsNotNone(svc._session)
        self.assertTrue(svc._session.stop_retry_pending)

        # Повтор пользователя доходит до Core и получает terminal.
        core.stop_status = "ok"
        response = svc.handle_meeting_stop({"generation_token": "meeting-G1"})
        self.assertEqual(response["status"], "ok")
        self.assertEqual(len(core.stopped), 2)


if __name__ == "__main__":
    unittest.main()
