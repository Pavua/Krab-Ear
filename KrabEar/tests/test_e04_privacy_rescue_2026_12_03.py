from unittest.mock import Mock

import pytest

from backend.recording_rescue import run_rescue_scan
from test_meeting_privacy_keep_spill_2026_12_02 import CorePrivacyHoldTest, _tone


@pytest.mark.parametrize("seconds", [0.25, 1.0])
def test_held_meeting_survives_private_pass_and_is_rediscovered(seconds):
    case = CorePrivacyHoldTest("test_meeting_stop_under_privacy_keeps_spill_without_transcription")
    case.setUp()
    try:
        case.recorder.audio = _tone(seconds)
        started, response = case._stop_meeting_under_privacy()
        assert response["status"] == "privacy_held" and response["audio_kept"]
        part, meta = case._spill_paths(started["generation_token"])
        original = (part.read_bytes(), meta.read_bytes())
        core, bus = Mock(), Mock()
        core.handle_transcribe_paths.return_value = {
            "processed": 1, "items": [{"history_id": "synthetic"}], "errors": []
        }
        directory = case.data_dir / "rescue"
        run_rescue_scan(directory, core, bus, lambda _key, _default: True, None)
        core.handle_transcribe_paths.assert_not_called()
        bus.push.assert_not_called()
        assert (part.read_bytes(), meta.read_bytes()) == original

        result = run_rescue_scan(directory, core, bus, lambda _key, _default: False, None)
        if seconds < 0.5:
            assert (part.read_bytes(), meta.read_bytes()) == original
            core.handle_transcribe_paths.assert_not_called()
        else:
            assert result["transcribed"] == 1
            core.handle_transcribe_paths.assert_called_once()
    finally:
        case.doCleanups()
