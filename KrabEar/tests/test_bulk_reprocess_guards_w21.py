"""Tests for BulkReprocessor W21 security guards.

MED-1: предел кадров × каналов проверяется до декодирования.
MED-2: пути вне home, /tmp, tempdir и data_dir отклоняются до открытия аудио.
"""
from __future__ import annotations

import contextlib
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

import numpy as np
import soundfile as sf

PROJECT_ROOT = Path(__file__).parent.parent
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend.bulk_reprocess import BulkReprocessor, _validate_audio_read_path  # noqa: E402


# ---------------------------------------------------------------------------
# Shared helpers
# ---------------------------------------------------------------------------

def _make_item_dict(
    item_id: str,
    audio_path: str,
    confidence: float = 0.5,
    ts: str | None = None,
) -> dict:
    from datetime import datetime, timezone, timedelta
    if ts is None:
        ts = (datetime.now(timezone.utc) - timedelta(hours=2)).isoformat()
    return {
        "id": item_id,
        "ts": ts,
        "text": "Привет мир",
        "paste_status": "ok",
        "source_text": "",
        "translated_text": "",
        "translation_mode": "off",
        "source_lang": "ru",
        "target_lang": "",
        "translation_status": "not_requested",
        "translation_engine": "",
        "chat_id": "",
        "message_id": "",
        "cleaned_text": "",
        "llm_applied": False,
        "llm_latency_ms": 0,
        "diarization": None,
        "audio_duration_sec": None,
        "confidence": confidence,
        "tags": [],
        "favorite": False,
        "emotion": None,
        "word_timestamps": None,
        "speaker_turns": None,
        "reasoning": None,
        "audio_path": audio_path,
        "is_protected": False,
    }


def _make_store_mock(items: list[dict], data_dir: str | None = None) -> MagicMock:
    from backend.models import HistoryItem
    store = MagicMock()
    store.data_dir = data_dir
    history_items = [HistoryItem.from_dict(d) for d in items]
    store._load_active_items_unlocked = MagicMock(return_value=history_items)
    store._lock = MagicMock(return_value=contextlib.nullcontext())
    store.update_history_item_text = MagicMock(return_value=True)
    return store


def _make_reprocessor(
    items: list[dict],
    data_dir: str | None = None,
) -> tuple[BulkReprocessor, MagicMock, MagicMock]:
    """Returns (reprocessor, store_mock, version_manager_mock)."""
    store = _make_store_mock(items, data_dir=data_dir)
    transcriber = MagicMock()
    transcriber.transcribe = MagicMock(return_value={"text": "Новый текст", "confidence": 0.9})
    version_manager = MagicMock()
    reprocessor = BulkReprocessor(store, transcriber, version_manager)
    return reprocessor, store, version_manager


# ---------------------------------------------------------------------------
# W21 MED-1: size cap tests
# ---------------------------------------------------------------------------

def _write_wav(path: Path, frames: int, channels: int = 1) -> None:
    sf.write(path, np.zeros((frames, channels), dtype=np.float32), 16000)


class TestSizeCap(unittest.TestCase):
    def _assert_oversized_refused(self, frames: int, channels: int) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            audio_file = Path(tmpdir) / "large.wav"
            _write_wav(audio_file, frames, channels)
            reprocessor, store, _ = _make_reprocessor([
                _make_item_dict("item1", audio_path=str(audio_file))
            ])

            with patch("backend.bulk_reprocess.MAX_AUDIO_FRAMES", 100):
                with patch.object(sf.SoundFile, "read") as read:
                    result = reprocessor.reprocess(only_low_confidence=False)

            read.assert_not_called()
            store.update_history_item_text.assert_not_called()
            self.assertEqual(result["reprocessed"], 0)
            self.assertEqual(len(result["errors"]), 1)
            self.assertIn("item1", result["errors"][0])

    def test_oversized_mono_is_refused_before_read(self):
        self._assert_oversized_refused(101, 1)

    def test_oversized_stereo_is_refused_before_read(self):
        self._assert_oversized_refused(51, 2)

    def _assert_within_limit_processed(self, frames: int, channels: int) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            audio_file = Path(tmpdir) / "allowed.wav"
            _write_wav(audio_file, frames, channels)
            reprocessor, _, _ = _make_reprocessor([
                _make_item_dict("item1", audio_path=str(audio_file))
            ])

            with patch("backend.bulk_reprocess.MAX_AUDIO_FRAMES", 100):
                result = reprocessor.reprocess(only_low_confidence=False)

            self.assertEqual(result["reprocessed"], 1)
            self.assertEqual(result["errors"], [])

    def test_exactly_at_limit_is_allowed(self):
        self._assert_within_limit_processed(100, 1)

    def test_small_file_proceeds(self):
        self._assert_within_limit_processed(25, 2)


# ---------------------------------------------------------------------------
# W21 MED-2: path containment tests
# ---------------------------------------------------------------------------

class TestPathContainment(unittest.TestCase):
    def _assert_disallowed_before_open(self, path: str) -> None:
        reprocessor, _, _ = _make_reprocessor([
            _make_item_dict("item_bad", audio_path=path)
        ])

        with patch("os.path.isfile", return_value=True):
            with patch.object(sf, "SoundFile") as open_audio:
                result = reprocessor.reprocess(only_low_confidence=False)

        open_audio.assert_not_called()
        self.assertEqual(result["reprocessed"], 0)
        self.assertEqual(len(result["errors"]), 1)
        self.assertIn("item_bad", result["errors"][0])

    def test_etc_passwd_is_rejected(self):
        self._assert_disallowed_before_open("/etc/passwd")

    def test_path_traversal_rejected(self):
        self._assert_disallowed_before_open("/var/root/secret.wav")

    def test_tmp_path_allowed(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            audio_file = Path(tmpdir) / "recording.wav"
            _write_wav(audio_file, 50)
            reprocessor, _, _ = _make_reprocessor([
                _make_item_dict("item_tmp", audio_path=str(audio_file))
            ])
            result = reprocessor.reprocess(only_low_confidence=False)

        self.assertEqual(result["reprocessed"], 1)

    def test_home_subpath_allowed(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            audio_file = Path(tmpdir) / "home" / "recording.wav"
            audio_file.parent.mkdir()
            _write_wav(audio_file, 50)
            reprocessor, _, _ = _make_reprocessor([
                _make_item_dict("item_home", audio_path=str(audio_file))
            ])
            with patch("backend.bulk_reprocess.Path.home", return_value=audio_file.parent):
                with patch("tempfile.gettempdir", return_value=Path("/tmp")):
                    result = reprocessor.reprocess(only_low_confidence=False)

        self.assertEqual(result["reprocessed"], 1)

    def test_data_dir_subpath_allowed(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            audio_file = Path(tmpdir) / "profile" / "recording.wav"
            audio_file.parent.mkdir()
            _write_wav(audio_file, 50)
            reprocessor, _, _ = _make_reprocessor([
                _make_item_dict("item_datadir", audio_path=str(audio_file))
            ], data_dir=str(audio_file.parent))
            result = reprocessor.reprocess(only_low_confidence=False)

        self.assertEqual(result["reprocessed"], 1)

    def test_out_of_allowlist_path_skipped_batch_continues(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            good_file = Path(tmpdir) / "good.wav"
            _write_wav(good_file, 50)
            reprocessor, _, _ = _make_reprocessor([
                _make_item_dict("item_bad", audio_path="/etc/shadow"),
                _make_item_dict("item_good", audio_path=str(good_file)),
            ])

            with patch("os.path.isfile", return_value=True):
                result = reprocessor.reprocess(only_low_confidence=False)

        self.assertEqual(result["reprocessed"], 1)
        self.assertEqual(len(result["errors"]), 1)
        self.assertIn("item_bad", result["errors"][0])


# ---------------------------------------------------------------------------
# _validate_audio_read_path unit tests (module-level helper)
# ---------------------------------------------------------------------------

class TestValidateAudioReadPath(unittest.TestCase):
    """Direct unit tests of the module-level allowlist helper."""

    def test_tmp_always_allowed(self):
        with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as f:
            tmp_path = f.name
        try:
            result = _validate_audio_read_path(tmp_path, data_dir=None)
            self.assertEqual(result, Path(tmp_path).expanduser().resolve())
        finally:
            os.unlink(tmp_path)

    def test_home_subpath_allowed(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            audio = os.path.join(tmpdir, "audio.wav")
            with patch("backend.bulk_reprocess.Path.home", return_value=Path(tmpdir)):
                result = _validate_audio_read_path(audio, data_dir=None)
            self.assertEqual(result, Path(audio).expanduser().resolve())

    def test_root_etc_rejected(self):
        with self.assertRaises(ValueError) as ctx:
            _validate_audio_read_path("/etc/passwd", data_dir=None)
        self.assertIn("разрешённых директорий", str(ctx.exception))

    def test_data_dir_subpath_allowed(self):
        with tempfile.TemporaryDirectory() as data_dir:
            audio = os.path.join(data_dir, "a", "b.wav")
            result = _validate_audio_read_path(audio, data_dir=Path(data_dir))
            self.assertEqual(result, Path(audio).expanduser().resolve())

    def test_etc_rejected_even_with_data_dir(self):
        """Paths in /etc are rejected even when data_dir is provided."""
        with tempfile.TemporaryDirectory() as data_dir:
            with self.assertRaises(ValueError):
                _validate_audio_read_path("/etc/shadow", data_dir=Path(data_dir))


if __name__ == "__main__":
    unittest.main()
