"""Пределы чтения PCM и ресемплинга в массовом перетранскрибировании."""

import tracemalloc
from types import SimpleNamespace
from unittest.mock import Mock

import numpy as np
import pytest
import soundfile as sf

from backend import bulk_reprocess


@pytest.fixture
def reprocessor(tmp_path):
    return bulk_reprocess.BulkReprocessor(SimpleNamespace(data_dir=tmp_path), None, None)


def test_checks_and_reads_pcm_through_one_open(tmp_path, reprocessor, monkeypatch):
    path = tmp_path / "one-open.flac"
    sf.write(path, np.full(32, 0.125, dtype=np.float32), 16000)
    open_audio = Mock(wraps=sf.SoundFile)
    monkeypatch.setattr(sf, "SoundFile", open_audio)

    result = reprocessor._load_audio(str(path))

    np.testing.assert_array_equal(result, np.full(32, 0.125, dtype=np.float32))
    assert open_audio.call_count == 1


def test_oversized_flac_is_refused_before_read(tmp_path, reprocessor, monkeypatch):
    path = tmp_path / "large-pcm.flac"
    pcm = np.zeros((24000, 2), dtype=np.float32)
    sf.write(path, pcm, 48000)
    assert path.stat().st_size < pcm.nbytes // 10
    monkeypatch.setattr(bulk_reprocess, "MAX_AUDIO_FRAMES", pcm.size - 1)
    read = Mock(side_effect=AssertionError("PCM уже превысил лимит"))
    monkeypatch.setattr(sf.SoundFile, "read", read)

    with pytest.raises((ValueError, RuntimeError)) as exc:
        reprocessor._load_audio(str(path))

    assert str(pcm.size) in str(exc.value)
    read.assert_not_called()


def test_resampled_pcm_stays_within_sample_budget(tmp_path, reprocessor, monkeypatch):
    path = tmp_path / "upsample.wav"
    sf.write(path, np.ones(33, dtype=np.float32), 8000)
    monkeypatch.setattr(bulk_reprocess, "MAX_AUDIO_FRAMES", 64)

    with pytest.raises(ValueError, match="66.*64"):
        reprocessor._load_audio(str(path))


def test_resampling_has_bounded_peak_and_float32_output(tmp_path, reprocessor):
    path = tmp_path / "normal.wav"
    pcm = np.zeros(960_000, dtype=np.float32)
    sf.write(path, pcm, 48000)

    tracemalloc.start()
    try:
        result = reprocessor._load_audio(str(path))
        _, peak = tracemalloc.get_traced_memory()
    finally:
        tracemalloc.stop()

    assert peak < 3 * pcm.nbytes, f"Пик {peak} байт при {pcm.nbytes} байт PCM"
    assert result.dtype == np.float32
    assert result.shape == (320_000,)


@pytest.mark.parametrize("length,sample_rate", [(1, 8000), (2, 32000), (2, 96000), (101, 8000), (997, 44100), (713, 96000)])
@pytest.mark.parametrize("chunk_size", [1, 7, 64])
def test_chunked_resampling_matches_original_grid(length, sample_rate, chunk_size, monkeypatch):
    monkeypatch.setattr(bulk_reprocess, "_RESAMPLE_CHUNK_SAMPLES", chunk_size)
    data = np.random.default_rng(159).normal(size=length).astype(np.float32)
    target_len = int(length * 16000 / sample_rate)
    original = np.interp(np.linspace(0, length, target_len), np.arange(length), data).astype(np.float32)

    result = bulk_reprocess._resample_mono_16k(data, sample_rate)

    np.testing.assert_array_equal(result.view(np.uint32), original.view(np.uint32))


def test_stereo_audio_is_mixed_before_resampling(tmp_path, reprocessor):
    path = tmp_path / "stereo.wav"
    data = np.random.default_rng(26).uniform(-1, 1, (101, 2)).astype(np.float32)
    sf.write(path, data, 11025, subtype="FLOAT")
    mono = data.mean(axis=1)
    expected = np.interp(np.linspace(0, len(data), len(data) * 16000 // 11025), np.arange(len(data)), mono)

    result = reprocessor._load_audio(str(path))

    np.testing.assert_array_equal(result, expected.astype(np.float32))


def test_resampling_empty_input_is_rejected():
    with pytest.raises(ValueError, match="пустое аудио"):
        bulk_reprocess._resample_mono_16k(np.empty(0, dtype=np.float32), 48000)
