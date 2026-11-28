"""Tests for BulkReprocessor W21 security guards.

Finding 1 (MED-1): size cap — header gate rejects files whose frames*channels
  exceed MAX_AUDIO_FRAMES before any PCM decode. С 28.11 проверка и чтение идут на
  одном дескрипторе (`read_audio_capped`); TOCTOU и ресемпл —
  test_bulk_reprocess_pcm_toctou_2026_11_28.py.
Finding 2 (MED-2): path containment — audio_path resolved through allowlist
  (home / /tmp / tempdir / data_dir) before any open; out-of-allowlist paths skipped.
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
from core.audio_decode_guard import read_audio_capped  # noqa: E402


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
#
# С 28.11 заголовок проверяется и PCM читается на ОДНОМ дескрипторе
# (`core.audio_decode_guard.read_audio_capped`); `sf.info`/`sf.read` больше не
# вызываются, поэтому тесты работают на настоящих малых WAV и малом пределе
# (патч `backend.bulk_reprocess.MAX_AUDIO_FRAMES`), а «PCM не декодировался»
# проверяется шпионом на `soundfile.SoundFile.read`.

_REAL_SF_READ = sf.SoundFile.read
_REAL_CAPPED = read_audio_capped


@contextlib.contextmanager
def _spy_pcm_reads():
    """Считает вызовы `SoundFile.read` (декод PCM), не меняя поведения."""
    calls: list[int] = []

    def _spy(self_, *args, **kwargs):
        calls.append(1)
        return _REAL_SF_READ(self_, *args, **kwargs)

    with patch.object(sf.SoundFile, "read", _spy):
        yield calls


def _write_wav(path: str, frames: int, channels: int = 1, sr: int = 16000) -> str:
    shape = (frames,) if channels == 1 else (frames, channels)
    sf.write(path, np.zeros(shape, dtype=np.float32), sr, format="WAV", subtype="PCM_16")
    return path


class TestSizeCap(unittest.TestCase):
    """Header gate: oversized files are skipped without decoding PCM."""

    LIMIT = 1000

    def test_oversized_file_is_skipped_no_pcm_decode(self):
        """frames*channels > MAX_AUDIO_FRAMES: PCM не читается, transcribe не зовётся."""
        with tempfile.TemporaryDirectory() as tmpdir:
            audio_file = _write_wav(os.path.join(tmpdir, "big.wav"), self.LIMIT + 1)

            items = [_make_item_dict("item1", audio_path=audio_file)]
            reprocessor, store, _ = _make_reprocessor(items)

            with patch("backend.bulk_reprocess.Path.home", return_value=Path(tmpdir)), \
                    patch("backend.bulk_reprocess.MAX_AUDIO_FRAMES", self.LIMIT), \
                    _spy_pcm_reads() as reads:
                result = reprocessor.reprocess(
                    only_low_confidence=False,
                    dry_run=False,
                )

            self.assertEqual(reads, [], "PCM декодирован до отказа по пределу")
            reprocessor.transcriber.transcribe.assert_not_called()
            # Item counted as error (ValueError from header gate).
            self.assertEqual(result["reprocessed"], 0)
            self.assertEqual(len(result["errors"]), 1)
            self.assertIn("item1", result["errors"][0])

    def test_oversized_file_stereo_skipped(self):
        """frames*channels check: 501 стерео-кадр = 1002 сэмпла > предела 1000."""
        with tempfile.TemporaryDirectory() as tmpdir:
            audio_file = _write_wav(
                os.path.join(tmpdir, "stereo.wav"), self.LIMIT // 2 + 1, channels=2
            )

            items = [_make_item_dict("item_stereo", audio_path=audio_file)]
            reprocessor, _, _ = _make_reprocessor(items)

            with patch("backend.bulk_reprocess.Path.home", return_value=Path(tmpdir)), \
                    patch("backend.bulk_reprocess.MAX_AUDIO_FRAMES", self.LIMIT), \
                    _spy_pcm_reads() as reads:
                result = reprocessor.reprocess(
                    only_low_confidence=False,
                    dry_run=False,
                )

            self.assertEqual(reads, [])
            self.assertEqual(result["reprocessed"], 0)

    def test_exactly_at_limit_is_allowed(self):
        """frames*channels == MAX_AUDIO_FRAMES is within the cap and allowed."""
        with tempfile.TemporaryDirectory() as tmpdir:
            audio_file = _write_wav(os.path.join(tmpdir, "exact.wav"), self.LIMIT)

            items = [_make_item_dict("item_exact", audio_path=audio_file, confidence=0.3)]
            reprocessor, _, _ = _make_reprocessor(items)

            with patch("backend.bulk_reprocess.Path.home", return_value=Path(tmpdir)), \
                    patch("backend.bulk_reprocess.MAX_AUDIO_FRAMES", self.LIMIT), \
                    patch("core.audio_decode_guard.read_audio_capped",
                          wraps=_REAL_CAPPED) as mock_capped, \
                    _spy_pcm_reads() as reads:
                result = reprocessor.reprocess(
                    only_low_confidence=False,
                    dry_run=False,
                )

            # Предел передан явно и PCM прочитан, потому что frames*channels == limit.
            mock_capped.assert_called_once()
            self.assertEqual(mock_capped.call_args.kwargs.get("max_samples"), self.LIMIT)
            self.assertEqual(len(reads), 1)
            self.assertEqual(result["reprocessed"], 1)

    def test_small_file_proceeds(self):
        """Small file (frames < MAX_AUDIO_FRAMES) is decoded and transcribed normally."""
        with tempfile.TemporaryDirectory() as tmpdir:
            audio_file = _write_wav(os.path.join(tmpdir, "small.wav"), 1000)

            items = [_make_item_dict("item_small", audio_path=audio_file, confidence=0.3)]
            reprocessor, _, _ = _make_reprocessor(items)

            with patch("backend.bulk_reprocess.Path.home", return_value=Path(tmpdir)), \
                    _spy_pcm_reads() as reads:
                result = reprocessor.reprocess(
                    only_low_confidence=False,
                    dry_run=False,
                )

            self.assertEqual(len(reads), 1)
            audio = reprocessor.transcriber.transcribe.call_args.args[0]
            self.assertEqual((len(audio), audio.dtype), (1000, np.float32))
            self.assertEqual(result["reprocessed"], 1)
            self.assertEqual(result["errors"], [])


# ---------------------------------------------------------------------------
# W21 MED-2: path containment tests
# ---------------------------------------------------------------------------

class TestPathContainment(unittest.TestCase):
    """audio_path outside allowlist is rejected before any file open."""

    def _assert_rejected_without_io(self, item_id: str, audio_path: str) -> dict:
        items = [_make_item_dict(item_id, audio_path=audio_path)]
        # data_dir=None → allowed roots are home/tmp/tempdir only.
        reprocessor, _, _ = _make_reprocessor(items, data_dir=None)

        with patch("os.path.isfile", return_value=True), \
                patch("core.audio_decode_guard.read_audio_capped") as mock_capped, \
                patch("soundfile.SoundFile") as mock_sf_open:
            result = reprocessor.reprocess(
                only_low_confidence=False,
                dry_run=False,
            )

        mock_capped.assert_not_called()
        mock_sf_open.assert_not_called()
        self.assertEqual(result["reprocessed"], 0)
        return result

    def test_etc_passwd_is_rejected(self):
        """/etc/passwd must be rejected without reading."""
        result = self._assert_rejected_without_io("item_etc", "/etc/passwd")
        self.assertEqual(len(result["errors"]), 1)
        self.assertIn("item_etc", result["errors"][0])

    def test_path_traversal_rejected(self):
        """/var/root/secret.wav is outside allowlist and must be rejected."""
        self._assert_rejected_without_io("item_traverse", "/var/root/secret.wav")

    def test_tmp_path_allowed(self):
        """A path inside the tempdir is within the allowlist and proceeds normally."""
        with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as f:
            tmp_path = f.name
        try:
            _write_wav(tmp_path, 500)
            items = [_make_item_dict("item_tmp", audio_path=tmp_path, confidence=0.3)]
            reprocessor, _, _ = _make_reprocessor(items, data_dir=None)

            with patch("core.audio_decode_guard.read_audio_capped",
                       wraps=_REAL_CAPPED) as mock_capped:
                result = reprocessor.reprocess(
                    only_low_confidence=False,
                    dry_run=False,
                )

            mock_capped.assert_called_once()
            self.assertEqual(result["reprocessed"], 1)
        finally:
            os.unlink(tmp_path)

    def test_home_subpath_allowed(self):
        """A path inside the user home dir is within the allowlist."""
        with tempfile.TemporaryDirectory() as tmpdir:
            audio_file = _write_wav(os.path.join(tmpdir, "recording.wav"), 200)

            items = [_make_item_dict("item_home", audio_path=audio_file, confidence=0.3)]
            reprocessor, _, _ = _make_reprocessor(items, data_dir=None)

            # Patch Path.home() to return our tmpdir so test is hermetic.
            with patch("backend.bulk_reprocess.Path.home", return_value=Path(tmpdir)), \
                    patch("core.audio_decode_guard.read_audio_capped",
                          wraps=_REAL_CAPPED) as mock_capped:
                result = reprocessor.reprocess(
                    only_low_confidence=False,
                    dry_run=False,
                )

            mock_capped.assert_called_once()
            self.assertEqual(result["reprocessed"], 1)

    def test_data_dir_subpath_allowed(self):
        """A path inside data_dir is within the allowlist when data_dir is provided."""
        with tempfile.TemporaryDirectory() as data_dir:
            audio_file = os.path.join(data_dir, "audio", "rec.wav")
            os.makedirs(os.path.dirname(audio_file), exist_ok=True)
            _write_wav(audio_file, 300)

            items = [_make_item_dict("item_datadir", audio_path=audio_file, confidence=0.3)]
            store = _make_store_mock(items, data_dir=data_dir)
            transcriber = MagicMock()
            transcriber.transcribe = MagicMock(
                return_value={"text": "Новый текст", "confidence": 0.9}
            )
            version_manager = MagicMock()
            reprocessor = BulkReprocessor(store, transcriber, version_manager)

            with patch("core.audio_decode_guard.read_audio_capped",
                       wraps=_REAL_CAPPED) as mock_capped:
                result = reprocessor.reprocess(
                    only_low_confidence=False,
                    dry_run=False,
                )

            mock_capped.assert_called_once()
            self.assertEqual(result["reprocessed"], 1)

    def test_out_of_allowlist_path_skipped_batch_continues(self):
        """Multiple items: bad-path item is skipped+logged; subsequent items proceed."""
        with tempfile.TemporaryDirectory() as tmpdir:
            good_file = _write_wav(os.path.join(tmpdir, "good.wav"), 100)

            items = [
                _make_item_dict("item_bad", audio_path="/etc/shadow", confidence=0.3),
                _make_item_dict("item_good", audio_path=good_file, confidence=0.3),
            ]
            reprocessor, _, _ = _make_reprocessor(items, data_dir=None)

            with patch("os.path.isfile", return_value=True), \
                    patch("backend.bulk_reprocess.Path.home", return_value=Path(tmpdir)), \
                    patch("core.audio_decode_guard.read_audio_capped",
                          wraps=_REAL_CAPPED) as mock_capped:
                result = reprocessor.reprocess(
                    only_low_confidence=False,
                    dry_run=False,
                )

            # One error (bad path, no read), one success (good file, one read).
            mock_capped.assert_called_once()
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
