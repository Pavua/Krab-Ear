"""K17-1: privacy/stop-гейты ПОСЛЕ тяжёлых вызовов live-встречи и внутри тика.

Находки M01/M02/M03/M05 (триаж K17). Все гонки воспроизводятся детерминированно:
«включение privacy посреди вызова» — это сам фейк (extract/transcribe/diarize),
который переключает флаг. Без sleep, без живых сервисов, без тредов воркера.
"""
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

import numpy as np

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

import backend.meeting_session_service as mss  # noqa: E402
from backend.meeting_session_service import (  # noqa: E402
    LiveSpeakerTracker,
    MeetingJob,
    MeetingSessionService,
)

_PRIVACY_KEY = "privacy_mode_enabled"


class _FakeRecorder:
    def __init__(self, duration: float = 100.0) -> None:
        self.sample_rate = 16000
        self.is_recording = True
        self._duration = duration

    def get_duration_sec(self) -> float:
        return self._duration

    def snapshot_range(self, from_sec: float, to_sec: float) -> np.ndarray:
        n = max(0, int((to_sec - from_sec) * self.sample_rate))
        return np.ones(n, dtype=np.float32)


class _FakeTranscriber:
    """transcribe_preview может выполнить хук (флип privacy/stop «посреди STT»)."""

    def __init__(self, on_call=None) -> None:
        self.calls = 0
        self.on_call = on_call

    def transcribe_preview(self, audio_data, quality_profile="balanced"):
        self.calls += 1
        if self.on_call is not None:
            self.on_call()
        return {"text": "слово " * 60}


class _FakeExtractorResult:
    def __init__(self) -> None:
        self.ok = True
        self.action_items: list = []
        self.decisions = ["решение"]
        self.questions: list = []
        self.fallback_reason = None
        self.latency_ms = 5


class _FakeExtractor:
    def __init__(self, on_call=None) -> None:
        self.texts: list[str] = []
        self.on_call = on_call

    def extract(self, transcript: str, language: str = "ru"):
        self.texts.append(transcript)
        if self.on_call is not None:
            self.on_call()
        return _FakeExtractorResult()


class _FakeRecordingCore:
    def __init__(self) -> None:
        self.paused = 0
        self.resumed = 0
        self.aborts: list[str] = []
        self.abort_results: list[bool] = [True]
        self.recorder: _FakeRecorder | None = None

    def capturing_generation_token(self):
        return 'g-1' if self.recorder is not None and self.recorder.is_recording else None

    def meeting_capture_snapshot(self, token, revision, *, start_sec=0.0,
                                 window_sec=None, minimum_sec=0.0,
                                 include_minimum=False):
        if token != self.capturing_generation_token() or revision != 1:
            return None
        upto = self.recorder.get_duration_sec()
        start = max(0.0, upto - window_sec) if window_sec is not None else start_sec
        if upto - start < minimum_sec or (not include_minimum and upto - start == minimum_sec):
            return None
        return upto, self.recorder.snapshot_range(start, upto)

    def handle_start_recording(self, params):
        return {
            "status": "recording",
            "is_recording": True,
            "generation_token": "g-1",
            "owner_revision": 1,
        }

    def handle_stop_recording(self, params):
        return {"status": "ok", "history_id": "hist-1"}

    def abort_recording_if_owner(self, owner: str) -> bool:
        self.aborts.append(owner)
        result = self.abort_results.pop(0) if self.abort_results else True
        if result and self.recorder is not None:
            self.recorder.is_recording = False
        return result

    def pause_realtime_partials(self) -> None:
        self.paused += 1

    def resume_realtime_partials(self) -> None:
        self.resumed += 1


class _SpyBus:
    def __init__(self) -> None:
        self.events: list[tuple[str, dict]] = []

    def emit(self, event_type: str, payload: dict) -> None:
        self.events.append((event_type, payload))

    def types(self) -> list[str]:
        return [t for t, _ in self.events]


class _FakeWavModule:
    """Подмена soundfile (на ubuntu-CI libsndfile нет): создаёт файл-пустышку."""

    def __init__(self) -> None:
        self.writes = 0

    def write(self, path, data, samplerate):
        Path(path).write_bytes(b"RIFFfake")
        self.writes += 1


class _MeetingBase(unittest.TestCase):
    def _make(self, *, extractor=None, transcriber=None, diarize=None,
              data_dir: str | None = None, recorder=None, core=None):
        self.box: dict[str, Any] = {_PRIVACY_KEY: False}
        static = {
            "meeting_live_speakers_enabled": diarize is not None,
            "meeting_chunk_stt_interval_sec": 25.0,
            "meeting_items_interval_sec": 60.0,
            "meeting_diar_interval_sec": 90.0,
            "meeting_diar_window_sec": 90.0,
            "meeting_speaker_match_threshold": 0.72,
            "meeting_items_language": "ru",
            "llm_brain_lease_enabled": False,
        }
        self.bus = _SpyBus()
        self.rec = recorder or _FakeRecorder()
        self.core = core or _FakeRecordingCore()
        self.core.recorder = self.rec
        self.svc = MeetingSessionService(
            recorder=self.rec,
            transcriber=transcriber or _FakeTranscriber(),
            recording_core=self.core,
            action_items_extractor=extractor,
            settings_get=lambda k, d=None: self.box.get(k, static.get(k, d)),
            event_bus=self.bus,
            diarize_window=diarize,
            data_dir=Path(data_dir) if data_dir else None,
        )
        self.addCleanup(self.svc.close)
        return self.svc

    def _flip_privacy(self) -> None:
        self.box[_PRIVACY_KEY] = True


class ItemsLlmPrivacyPostcheckTests(_MeetingBase):
    """M01: privacy включили за время LLM-вызова — результат не сохраняем/не шлём."""

    def test_privacy_flipped_during_llm_discards_result(self) -> None:
        extractor = _FakeExtractor(on_call=self._flip_privacy)
        svc = self._make(extractor=extractor)
        self.assertTrue(svc.handle_meeting_start({})["ok"])
        s = svc._session
        s.chunks = ["слово " * 60]
        s.last_extract_len = 0

        svc._job_items_llm(s)

        self.assertEqual(len(extractor.texts), 1, "LLM должен был вызваться до флипа")
        self.assertNotIn("meeting.items_updated", self.bus.types())
        self.assertEqual(s.decisions, [])
        self.assertEqual(s.last_extract_len, 0, "курсор не двигаем: результат отброшен")

    def test_without_privacy_result_is_published(self) -> None:
        """Контроль: гейт не глушит штатный путь."""
        extractor = _FakeExtractor()
        svc = self._make(extractor=extractor)
        svc.handle_meeting_start({})
        s = svc._session
        s.chunks = ["слово " * 60]

        svc._job_items_llm(s)

        self.assertIn("meeting.items_updated", self.bus.types())
        self.assertEqual(s.decisions, ["решение"])


class DiarPrivacyPostcheckTests(_MeetingBase):
    """M02: диаризация не пишет WAV и не публикует спикеров после включения privacy."""

    def setUp(self) -> None:
        super().setUp()
        self.fake_sf = _FakeWavModule()
        orig = mss._sf
        mss._sf = self.fake_sf
        self.addCleanup(lambda: setattr(mss, "_sf", orig))
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)

    def _diar(self, path):
        self.diarize_calls += 1
        self._flip_privacy()
        return {
            "segments": [{"speaker": "S0", "start": 0.0, "end": 3.0}],
            "speaker_embeddings": {"S0": [1.0, 0.0, 0.0]},
        }

    def test_privacy_flipped_during_diarization_publishes_nothing(self) -> None:
        self.diarize_calls = 0
        svc = self._make(diarize=self._diar, data_dir=self._tmp.name)
        svc.handle_meeting_start({})
        s = svc._session
        s.tracker = LiveSpeakerTracker(0.72)

        svc._job_diar_window(s)

        self.assertEqual(self.diarize_calls, 1, "диаризация стартовала до флипа")
        self.assertNotIn("meeting.speakers_updated", self.bus.types())
        self.assertEqual(s.speakers, [])
        # Эмбеддинги голосов не попали в трекер.
        self.assertEqual(s.tracker.snapshot(), [])
        # WAV всегда удалён.
        self.assertEqual(list((Path(self._tmp.name) / "tmp_meeting").glob("*.wav")), [])

    def test_privacy_on_before_tick_writes_no_audio_and_skips_diarization(self) -> None:
        self.diarize_calls = 0
        svc = self._make(diarize=self._diar, data_dir=self._tmp.name)
        svc.handle_meeting_start({})
        s = svc._session
        s.tracker = LiveSpeakerTracker(0.72)
        self._flip_privacy()

        svc._job_diar_window(s)

        self.assertEqual(self.diarize_calls, 0)
        self.assertEqual(self.fake_sf.writes, 0, "аудио встречи не пишем на диск")
        self.assertNotIn("meeting.speakers_updated", self.bus.types())
        tmp_meeting = Path(self._tmp.name) / "tmp_meeting"
        self.assertFalse(tmp_meeting.exists() and any(tmp_meeting.iterdir()))


class TickGuardTests(_MeetingBase):
    """M03: между задачами тика перепроверяем privacy и запрос остановки."""

    def _prime(self, svc, *, with_llm: bool) -> Any:
        svc.handle_meeting_start({})
        s = svc._session
        s.chunks = ["слово " * 60]  # >= порога роста для LLM
        s.last_extract_len = 0
        svc._next_due[MeetingJob.CHUNK_STT] = 0.0
        if with_llm:
            svc._next_due[MeetingJob.ITEMS_LLM] = 0.0
        return s

    def test_privacy_flipped_during_stt_does_not_start_llm(self) -> None:
        extractor = _FakeExtractor()
        transcriber = _FakeTranscriber(on_call=self._flip_privacy)
        svc = self._make(extractor=extractor, transcriber=transcriber)
        s = self._prime(svc, with_llm=True)

        svc._run_due_job_once(now=1e9)

        self.assertEqual(transcriber.calls, 1)
        self.assertEqual(extractor.texts, [], "транскрипт ушёл в LLM после privacy ON")
        self.assertNotIn("meeting.items_updated", self.bus.types())
        # Живое состояние погашено сразу, а не на следующем тике.
        self.assertTrue(s.privacy_stopped)
        self.assertEqual(s.chunks, [])
        self.assertEqual(s.transcript_len, 0)

    def test_privacy_flipped_during_stt_does_not_start_diarization(self) -> None:
        diar_calls = []
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        fake_sf = _FakeWavModule()
        orig = mss._sf
        mss._sf = fake_sf
        self.addCleanup(lambda: setattr(mss, "_sf", orig))
        transcriber = _FakeTranscriber(on_call=self._flip_privacy)
        svc = self._make(
            transcriber=transcriber,
            diarize=lambda p: diar_calls.append(p) or {},
            data_dir=tmp.name,
        )
        s = self._prime(svc, with_llm=False)
        s.tracker = LiveSpeakerTracker(0.72)
        svc._next_due[MeetingJob.DIAR_WINDOW] = 0.0

        svc._run_due_job_once(now=1e9)

        self.assertEqual(diar_calls, [])
        self.assertEqual(fake_sf.writes, 0)

    def test_stop_requested_during_stt_does_not_start_next_job(self) -> None:
        extractor = _FakeExtractor()
        transcriber = _FakeTranscriber()
        svc = self._make(extractor=extractor, transcriber=transcriber)
        transcriber.on_call = svc._stop_event.set
        self._prime(svc, with_llm=True)

        svc._run_due_job_once(now=1e9)

        self.assertEqual(transcriber.calls, 1)
        self.assertEqual(extractor.texts, [], "после запроса stop стартовала новая тяжёлая задача")

    def test_close_requested_during_stt_does_not_start_next_job(self) -> None:
        extractor = _FakeExtractor()
        transcriber = _FakeTranscriber()
        svc = self._make(extractor=extractor, transcriber=transcriber)
        transcriber.on_call = svc._closed_event.set
        self._prime(svc, with_llm=True)

        svc._run_due_job_once(now=1e9)

        self.assertEqual(extractor.texts, [])

    def test_all_due_jobs_still_run_without_flips(self) -> None:
        """Контроль: без privacy/stop тик исполняет все созревшие задачи по порядку."""
        extractor = _FakeExtractor()
        transcriber = _FakeTranscriber()
        svc = self._make(extractor=extractor, transcriber=transcriber)
        self._prime(svc, with_llm=True)

        ran = svc._run_due_job_once(now=1e9)

        self.assertEqual(transcriber.calls, 1)
        self.assertEqual(len(extractor.texts), 1)
        self.assertIs(ran, MeetingJob.ITEMS_LLM)

    def test_privacy_stop_also_drops_speaker_state(self) -> None:
        """M02(в): центроиды голосов и чипы спикеров не переживают privacy."""
        svc = self._make(extractor=_FakeExtractor())
        s = self._prime(svc, with_llm=False)
        s.tracker = LiveSpeakerTracker(0.72)
        s.speakers = [{"label": "Спикер 1", "talk_sec": 3.0, "last_active_ts": 1.0}]
        self._flip_privacy()

        self.assertIsNone(svc._run_due_job_once(now=1e9))

        self.assertTrue(s.privacy_stopped)
        self.assertEqual(s.speakers, [])
        self.assertIsNone(s.tracker)


class RecoveryPendingStartTests(_MeetingBase):
    """M05: повторный start при незавершённом recovery не выдаётся за активную встречу."""

    def _fail_first_start(self):
        core = _FakeRecordingCore()
        core.abort_results = [False, True]
        svc = self._make(core=core)
        svc._arm_worker = lambda: (_ for _ in ()).throw(RuntimeError("arm failed"))
        with self.assertRaises(RuntimeError):
            svc.handle_meeting_start({})
        self.assertTrue(svc._recovery_pending)
        return svc

    def test_second_start_reports_recovery_pending_not_already_active(self) -> None:
        svc = self._fail_first_start()

        resp = svc.handle_meeting_start({})

        self.assertFalse(resp["ok"])
        self.assertEqual(resp.get("error"), "meeting_recovery_pending")
        self.assertNotIn("already_active", resp)

    def test_live_state_exposes_recovery_pending_additively(self) -> None:
        svc = self._fail_first_start()

        state = svc.handle_get_meeting_live_state({})

        self.assertTrue(state["recovery_pending"])
        # active не меняем: Swift-панель ещё не читает recovery_pending, и без active
        # пользователь потерял бы кнопку stop (самолечение идёт через meeting_stop).
        self.assertTrue(state["active"])

    def test_healthy_session_has_recovery_pending_false(self) -> None:
        svc = self._make()
        svc.handle_meeting_start({})

        self.assertFalse(svc.handle_get_meeting_live_state({})["recovery_pending"])
        resp = svc.handle_meeting_start({})
        self.assertTrue(resp["ok"])
        self.assertTrue(resp.get("already_active"))


if __name__ == "__main__":
    unittest.main()
