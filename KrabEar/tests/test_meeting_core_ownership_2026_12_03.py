"""Worker встречи проверяет владение записью по token Core, а не по is_recording.

Было (замечание гейта #2445–#2447): после самоостановки рекордера встречи
следующий start диктовки забирает тот же рекордер (N1: осиротевшее поколение
встречи финализируется, слот свободен). Worker встречи смотрел только на
``recorder.is_recording`` — снова True, но уже от диктовки — и продолжал
слать её звук в live-STT встречи: диктовка попадала в транскрипт встречи,
а сама встреча не финализировалась.

Контракт: тик worker'а встречи считает запись своей, только если активное
поколение Core — с token этой сессии. Чужое поколение (диктовка) или его
отсутствие — встреча остановилась: финализация через Core stop со своим
token, без чтения чужого звука; диктовка при этом продолжает идти.

Синтетический звук, временный каталог, без микрофона и сети.
"""
from __future__ import annotations

import importlib.util
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import MagicMock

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

# Фейки рекордера и зависимостей Core — из соседнего теста N1/F05 (один источник).
_spec = importlib.util.spec_from_file_location(
    "_orphan_fakes", Path(__file__).with_name("test_recording_orphan_generation_2026_12_02.py")
)
_orphan = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_orphan)


class _SharedRecorder(_orphan._SelfStoppingRecorder):
    """Рекордер, которым пользуются и встреча, и диктовка."""

    def get_duration_sec(self) -> float:
        return 60.0

    def snapshot_range(self, from_sec: float, to_sec: float) -> np.ndarray:
        n = max(0, int((to_sec - from_sec) * self.sample_rate))
        return np.full(n, 0.2, dtype=np.float32)

    def capture_meeting_chunks(self):
        return (60.0, None) if self.is_recording else None

    def materialize_captured_range(self, chunks, from_sec, to_sec):
        return self.snapshot_range(from_sec, to_sec)


class MeetingWorkerOwnershipTest(unittest.TestCase):
    def setUp(self) -> None:
        tmp_ctx = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        self.addCleanup(tmp_ctx.cleanup)
        tmp = Path(tmp_ctx.name)
        self.recorder = _SharedRecorder()
        vocabulary = MagicMock()
        vocabulary.get_words.return_value = []
        session_tracker = MagicMock()
        session_tracker._active_session = None
        self.core = RecordingCoreService(
            recorder=self.recorder,
            transcriber=_orphan._FakeTranscriber(),
            translator=_orphan._FakeTranslator(),
            store=StateStore(data_dir=tmp),
            vocabulary=vocabulary,
            settings_svc=_orphan._FakeSettingsService(),
            llm_rewriter=None,
            auto_glossary=None,
            semantic_searcher=_orphan._FakeSemanticSearcher(),
            context_memory=None,
            clipboard_history=[],
            auto_backup=MagicMock(),
            session_tracker=session_tracker,
            action_items_extractor=None,
            transcription_counter_ref=[0],
            last_stt_engine_ref=[None],
            rescue_dir=tmp / "rescue",
        )
        self.addCleanup(self.core.close_background_workers)
        settings = {
            "privacy_mode_enabled": False,
            "meeting_chunk_stt_interval_sec": 25.0,
            "meeting_items_interval_sec": 60.0,
            "meeting_items_language": "ru",
            "llm_brain_lease_enabled": False,
        }
        self.meeting_stt = MagicMock()
        self.meeting_stt.transcribe_preview.return_value = {"text": "фраза"}
        self.bus = _orphan_bus()
        self.meeting = MeetingSessionService(
            recorder=self.recorder,
            transcriber=self.meeting_stt,
            recording_core=self.core,
            action_items_extractor=None,
            settings_get=lambda k, d=None: settings.get(k, d),
            event_bus=self.bus,
        )
        self.addCleanup(self.meeting.close)

    def _tick(self) -> None:
        self.meeting._run_due_job_once(
            now=self.meeting._next_due[MeetingJob.CHUNK_STT] + 0.1
        )

    def _start_meeting(self) -> str:
        started = self.meeting.handle_meeting_start({})
        self.assertTrue(started.get("ok"), started)
        token = self.meeting._session.generation_token
        self.assertTrue(token)
        return token

    def test_dictation_after_meeting_self_stop_never_feeds_meeting_stt(self) -> None:
        meeting_token = self._start_meeting()
        self.recorder.self_stop(_orphan._tone(), 1.0)  # 4 ч или пропали кадры
        dictation = self.core.handle_start_recording({"source": "dictation"})
        self.assertEqual(dictation.get("status"), "recording", dictation)
        self.assertNotEqual(dictation.get("generation_token"), meeting_token)

        self._tick()

        self.meeting_stt.transcribe_preview.assert_not_called()
        # Worker признал остановку встречи: Core stop по её token уже отправлен.
        # Хвост осиротевшего поколения идёт в фоне, поэтому ответ может быть
        # нетерминальным — тогда сессия ждёт повтора (как в F05), а не live-STT.
        session = self.meeting._session
        self.assertTrue(
            session is None or session.stop_retry_pending,
            "worker принял запись диктовки за свою и не начал финализацию встречи",
        )
        deadline = time.monotonic() + 5.0
        while self.meeting._session is not None and time.monotonic() < deadline:
            self.meeting.handle_meeting_stop({"generation_token": meeting_token})
            time.sleep(0.02)
        self.assertIsNone(self.meeting._session, "встреча не финализировалась")
        self.meeting_stt.transcribe_preview.assert_not_called()
        # Финализация встречи не трогает чужую запись.
        self.assertTrue(self.recorder.is_recording, "диктовку остановили")
        state = self.core.handle_get_recording_state({})
        self.assertEqual(state.get("generation_token"), dictation["generation_token"])

    def test_control_own_meeting_generation_keeps_live_stt(self) -> None:
        self._start_meeting()

        self._tick()

        self.meeting_stt.transcribe_preview.assert_called()
        self.assertTrue(self.meeting.handle_get_meeting_live_state({})["active"])


def _orphan_bus():
    bus = MagicMock()
    bus.emit = MagicMock()
    return bus


if __name__ == "__main__":
    unittest.main()
