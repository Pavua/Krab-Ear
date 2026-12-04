import tempfile
import threading
import time
from pathlib import Path
from unittest.mock import MagicMock, patch

import numpy as np

from test_meeting_core_ownership_2026_12_03 import MeetingWorkerOwnershipTest, _orphan
from backend.meeting_session_service import MeetingJob
from backend.recorder import AudioRecorder


class TestGenerationSwitch(MeetingWorkerOwnershipTest):
    def test_stop_during_snapshot_skips_stt(self):
        self._start_meeting()
        session = self.meeting._session
        original = self.meeting._meeting_audio_snapshot

        def capture_then_stop(*args, **kwargs):
            result = original(*args, **kwargs)
            self.meeting._stop_event.set()
            return result

        self.meeting._meeting_audio_snapshot = capture_then_stop
        self.meeting._job_chunk_stt(session)
        self.meeting_stt.transcribe_preview.assert_not_called()

    def test_stop_during_snapshot_skips_diar_wav(self):
        self._start_meeting()
        session = self.meeting._session
        session.tracker = MagicMock()
        self.meeting._data_dir = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.meeting._diarize_window = MagicMock(return_value={})
        original = self.meeting._meeting_audio_snapshot

        def capture_then_stop(*args, **kwargs):
            result = original(*args, **kwargs)
            self.meeting._stop_event.set()
            return result

        self.meeting._meeting_audio_snapshot = capture_then_stop
        with patch('backend.meeting_session_service._sf') as soundfile:
            self.meeting._job_diar_window(session)
        soundfile.write.assert_not_called()
        self.meeting._diarize_window.assert_not_called()

    def test_privacy_enabled_while_snapshot_prepared_skips_stt(self):
        self._start_meeting()
        session = self.meeting._session
        original_settings = self.meeting._settings_get
        privacy = [False]
        self.meeting._settings_get = lambda key, default=None: (
            privacy[0] if key == 'privacy_mode_enabled' else original_settings(key, default)
        )
        original_snapshot = self.meeting._meeting_audio_snapshot

        def capture_then_enable(*args, **kwargs):
            result = original_snapshot(*args, **kwargs)
            privacy[0] = True
            return result

        self.meeting._meeting_audio_snapshot = capture_then_enable
        self.meeting._job_chunk_stt(session)
        self.meeting_stt.transcribe_preview.assert_not_called()

    def test_privacy_enabled_while_snapshot_prepared_skips_diar_wav(self):
        self._start_meeting()
        session = self.meeting._session
        session.tracker = MagicMock()
        self.meeting._data_dir = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.meeting._diarize_window = MagicMock(return_value={})
        original_settings = self.meeting._settings_get
        privacy = [False]
        self.meeting._settings_get = lambda key, default=None: (
            privacy[0] if key == 'privacy_mode_enabled' else original_settings(key, default)
        )
        original_snapshot = self.meeting._meeting_audio_snapshot

        def capture_then_enable(*args, **kwargs):
            result = original_snapshot(*args, **kwargs)
            privacy[0] = True
            return result

        self.meeting._meeting_audio_snapshot = capture_then_enable
        with patch('backend.meeting_session_service._sf') as soundfile:
            self.meeting._job_diar_window(session)
        soundfile.write.assert_not_called()
        self.meeting._diarize_window.assert_not_called()

    def test_owner_can_change_while_real_recorder_materializes_old_snapshot(self):
        token = self._start_meeting()
        revision = self.meeting._session.owner_revision
        recorder = AudioRecorder(sample_rate=4)
        recorder._is_recording = True
        recorder._started_at = time.monotonic() - 2
        recorder._chunks = [np.full((4, 1), 0.2, dtype=np.float32)]
        self.core.recorder = recorder
        entered = threading.Event()
        release = threading.Event()
        switched = threading.Event()
        results = []
        original = recorder.materialize_captured_range

        def delayed(*args):
            entered.set()
            if not release.wait(5):
                raise TimeoutError('snapshot fixture timed out')
            return original(*args)

        recorder.materialize_captured_range = delayed
        reader = threading.Thread(target=lambda: results.append(
            self.core.meeting_capture_snapshot(token, revision)))

        def change_owner():
            results.append(self.core.rollback_owner_transition(
                expected_revision=revision, expected_owner='meeting',
                restore_owner='dictation'))
            with recorder._lock:
                recorder._chunks = [np.full((4, 1), 0.9, dtype=np.float32)]
            switched.set()
        writer = threading.Thread(target=change_owner)
        reader.start()
        try:
            self.assertTrue(entered.wait(5))
            writer.start()
            self.assertTrue(switched.wait(2), 'audio materialization holds lifecycle lock')
        finally:
            release.set()
            reader.join(5)
            if writer.ident is not None:
                writer.join(5)
        captured = next(value for value in results if isinstance(value, tuple))
        np.testing.assert_array_equal(captured[1], np.full(4, 0.2, dtype=np.float32))
        self.assertIsNone(self.core.meeting_capture_snapshot(token, revision))

    def test_owner_transition_waits_for_matching_audio_snapshot(self):
        token = self._start_meeting()
        revision = self.meeting._session.owner_revision
        entered = threading.Event()
        release = threading.Event()
        transition_attempted = threading.Event()
        switched = threading.Event()
        snapshot_done = threading.Event()
        original_snapshot = self.recorder.capture_meeting_chunks
        result = []

        def delayed_snapshot():
            entered.set()
            if not release.wait(5):
                raise TimeoutError("snapshot fixture timed out")
            return original_snapshot()

        def read():
            try:
                result.append(self.core.meeting_capture_snapshot(token, revision))
            finally:
                snapshot_done.set()

        def switch():
            try:
                transition_attempted.set()
                result.append(self.core.rollback_owner_transition(
                    expected_revision=revision, expected_owner="meeting",
                    restore_owner="dictation"))
            finally:
                switched.set()

        self.recorder.capture_meeting_chunks = delayed_snapshot
        reader = threading.Thread(target=read)
        writer = threading.Thread(target=switch)
        reader.start()
        try:
            self.assertTrue(entered.wait(5))
            writer.start()
            self.assertTrue(transition_attempted.wait(5))
            self.assertFalse(switched.wait(0.1))
        finally:
            release.set()
            reader.join(5)
            if writer.ident is not None:
                writer.join(5)
        self.assertTrue(snapshot_done.is_set())
        self.assertTrue(switched.is_set())
        self.assertTrue(any(value is True for value in result))
        self.assertIsNone(self.core.meeting_capture_snapshot(token, revision))

    def test_same_token_with_new_owner_revision_is_not_meeting_audio(self):
        token = self._start_meeting()
        session = self.meeting._session
        self.assertTrue(self.core.rollback_owner_transition(
            expected_revision=session.owner_revision,
            expected_owner="meeting",
            restore_owner="dictation",
        ))
        state = self.core.handle_get_recording_state({})
        self.assertEqual(state["generation_token"], token)
        self.assertNotEqual(state["owner_revision"], session.owner_revision)
        self.assertEqual(state["owner"], "dictation")
        self._tick()
        self.meeting_stt.transcribe_preview.assert_not_called()
        self.assertIs(self.meeting._session, session)
        self.assertTrue(session.stop_retry_pending)
        self.assertTrue(self.recorder.is_recording)
        self.assertEqual(self.core.handle_get_recording_state({})['owner'], 'dictation')

    def test_missing_safe_capture_does_not_read_audio(self):
        token = self._start_meeting()
        revision = self.meeting._session.owner_revision
        self.recorder.capture_meeting_chunks = None
        self.recorder.snapshot_range = MagicMock(wraps=self.recorder.snapshot_range)
        self.assertIsNone(self.core.meeting_capture_snapshot(token, revision))
        self.recorder.snapshot_range.assert_not_called()

    def test_missing_core_owner_protocol_does_not_read_or_finalize(self):
        self._start_meeting()
        session = self.meeting._session
        self.core.capturing_generation_token = None
        self.core.meeting_capture_snapshot = None
        self.recorder.snapshot_range = MagicMock(wraps=self.recorder.snapshot_range)
        self._tick()
        self.recorder.snapshot_range.assert_not_called()
        self.meeting_stt.transcribe_preview.assert_not_called()
        self.assertIs(self.meeting._session, session)

    def test_new_generation_is_not_read_by_prior_meeting(self):
        token = self._start_meeting()
        original_snapshot = self.recorder.snapshot_range
        self.recorder.snapshot_range = MagicMock(wraps=original_snapshot)
        self.meeting._data_dir = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.meeting._diarize_window = MagicMock(return_value={"segments": [], "embeddings": []})
        next_generation = []
        finalized = threading.Event()
        finish = self.core._finish_orphan_generation

        def finish_and_signal(*args):
            try:
                finish(*args)
            finally:
                finalized.set()

        self.core._finish_orphan_generation = finish_and_signal

        def switch_generation(session):
            self.recorder.self_stop(_orphan._tone(), 1.0)
            result = self.core.handle_start_recording({'source': 'dictation'})
            self.assertEqual(result.get('status'), 'recording')
            self.assertNotEqual(result.get('generation_token'), token)
            next_generation.append(result['generation_token'])
            self.assertTrue(finalized.wait(5), 'orphan worker did not finish')

        self.meeting._job_chunk_stt = MagicMock(side_effect=switch_generation)
        now = time.monotonic()
        self.meeting._next_due[MeetingJob.CHUNK_STT] = now - 1
        self.meeting._next_due[MeetingJob.ITEMS_LLM] = now + 100
        self.meeting._next_due[MeetingJob.DIAR_WINDOW] = now - 1
        with patch('backend.meeting_session_service._sf') as soundfile:
            self.meeting._run_due_job_once(now=now)
        self.assertTrue(next_generation)
        self.assertTrue(self.recorder.is_recording)
        self.recorder.snapshot_range.assert_not_called()
        soundfile.write.assert_not_called()
