"""Три случая потери аудио на остановке записи (гейт PR #2467, 04.12.2026).

Инвариант владельца: privacy mode and failed transcription must never destroy
audio. Explicit full purge deletes. Discarding the spill after a confirmed
history save is allowed.

Решение владельца 04.12.2026: под privacy (включён или неизвестен), когда spill
не подтверждён как полный, держим копию ТОЛЬКО звука
``failed_recordings/*.wav`` (0600). После успешной диктовки под privacy копия
удаляется; после сбоя STT и после встречи под privacy остаётся до full purge.

Только синтетический звук, временный каталог, без микрофона и сети.
"""

from __future__ import annotations

import errno
import stat
from pathlib import Path
from unittest.mock import patch

import pytest
import soundfile

from backend.history_service import HistoryService
from backend.state_store import StateStoreLockTimeout
from test_b4_followup_2026_12_04 import _SpillingRecorder
from test_recording_spill_wiring import _make_service as _make_spill_service

_SAMPLES = 16000

# (режим рекордера, включён ли spill): во всех трёх spill не держит всё аудио.
_UNCONFIRMED = pytest.mark.parametrize(
    "mode, spill_enabled",
    [("disk_full", True), ("short", True), ("ok", False)],
    ids=["spill_write_failed", "spill_shorter_than_audio", "spill_disabled"],
)


class _Transcriber:
    """STT-заглушка: считает вызовы и видит, какие копии лежат на диске."""

    def __init__(self, data_dir: Path, *, text: str = "синтетическая фраза",
                 fail: bool = False, on_call=None) -> None:
        self.data_dir = data_dir
        self.text = text
        self.fail = fail
        self.on_call = on_call
        self.calls = 0
        self.seen: list[Path] = []

    def transcribe(self, audio, **kwargs):
        self.calls += 1
        self.seen = _wavs(self.data_dir)
        if self.on_call is not None:
            self.on_call()
        if self.fail:
            raise RuntimeError("synthetic STT crash")
        return {"text": self.text, "confidence": 0.9, "engine": "fake"}


@pytest.fixture
def make_core(tmp_path):
    services = []

    def build(*, mode="ok", spill_enabled=True, privacy=False, overrides=None, **stt):
        transcriber = _Transcriber(tmp_path, **stt)
        settings = {"recording_spill_enabled": spill_enabled, "privacy_mode_enabled": privacy}
        settings.update(overrides or {})
        svc = _make_spill_service(
            str(tmp_path), tmp_path / "rescue", recorder=_SpillingRecorder(mode),
            transcriber=transcriber, settings_overrides=settings,
        )
        svc.vocabulary.load.return_value = []
        services.append(svc)
        return svc, transcriber

    yield build
    for svc in services:
        svc.close_background_workers()


def _wavs(data_dir: Path, folder: str = "failed_recordings") -> list[Path]:
    return sorted((data_dir / folder).glob("*.wav"))


def _parts(data_dir: Path) -> list[Path]:
    return sorted((data_dir / "rescue").glob("*.f32.part"))


def _assert_full_copy(data_dir: Path, folder: str = "failed_recordings") -> Path:
    wavs = _wavs(data_dir, folder)
    assert len(wavs) == 1, f"ожидали одну копию аудио в {folder}/: {wavs}"
    data, _rate = soundfile.read(wavs[0], dtype="float32")
    assert data.size == _SAMPLES, "копия неполная"
    assert stat.S_IMODE(wavs[0].stat().st_mode) == 0o600
    return wavs[0]


def _dictate(svc) -> dict:
    assert svc.handle_start_recording({}).get("status") == "recording"
    return svc.handle_stop_recording({})


def _stop_meeting_under_privacy(svc) -> dict:
    started = svc.handle_start_recording({"source": "meeting"})
    assert started.get("status") == "recording", started
    svc._settings_svc._overrides["privacy_mode_enabled"] = True
    result = svc.handle_stop_recording({
        "source": "meeting",
        "generation_token": started["generation_token"],
        "expected_owner_revision": started["owner_revision"],
    })
    assert result.get("status") == "privacy_held", result
    return result


def _purge(svc) -> dict:
    history = HistoryService(store=svc.store, recording_core=svc)
    with patch("backend.crypto_keystore.delete_history_key", return_value=True):
        return history.handle_purge_all_data({"confirm": True})


# --- a) privacy уже включён на стопе -----------------------------------------


@_UNCONFIRMED
def test_privacy_at_stop_failed_stt_keeps_audio_copy(tmp_path, make_core, mode, spill_enabled):
    svc, stt = make_core(mode=mode, spill_enabled=spill_enabled, privacy=True, fail=True)
    result = _dictate(svc)
    assert result.get("status") == "stt_failed", result
    copy = _assert_full_copy(tmp_path)
    assert result.get("audio_recovery_path") == f"failed_recordings/{copy.name}"


def test_privacy_at_stop_with_confirmed_spill_makes_no_copy(tmp_path, make_core):
    svc, stt = make_core(privacy=True, fail=True)
    result = _dictate(svc)
    assert result.get("status") == "stt_failed", result
    assert stt.calls == 1 and stt.seen == []
    assert not (tmp_path / "failed_recordings").exists()
    assert result.get("audio_recovery_path") is None
    assert len(_parts(tmp_path)) == 1


@_UNCONFIRMED
def test_successful_dictation_under_privacy_removes_the_copy(tmp_path, make_core, mode, spill_enabled):
    svc, stt = make_core(mode=mode, spill_enabled=spill_enabled, privacy=True)
    result = _dictate(svc)
    assert result.get("history_id"), result
    assert len(stt.seen) == 1, "копия должна лежать на диске, пока идёт STT"
    assert _wavs(tmp_path) == []
    assert "audio_recovery_path" not in result


# --- b) копия живёт до подтверждённого сохранения ----------------------------


@pytest.mark.parametrize("privacy", ["off", "on", "enabled_during_stt"])
@pytest.mark.parametrize("mode, spill_enabled", [("short", True), ("ok", False)], ids=["short", "disabled"])
def test_failed_history_save_keeps_copy_and_reports_path(tmp_path, make_core, privacy, mode, spill_enabled):
    holder = {}

    def enable_privacy():
        if privacy == "enabled_during_stt":
            holder["svc"]._settings_svc._overrides["privacy_mode_enabled"] = True

    svc, _stt = make_core(mode=mode, spill_enabled=spill_enabled, privacy=privacy == "on",
                          on_call=enable_privacy)
    holder["svc"] = svc
    with patch.object(svc.store, "add_history_item", side_effect=OSError(errno.ENOSPC, "synthetic")):
        result = _dictate(svc)
    assert result.get("status") == "persist_failed", result
    copy = _assert_full_copy(tmp_path)
    assert result.get("audio_recovery_path") == f"failed_recordings/{copy.name}"


def test_failed_history_save_with_confirmed_spill_leaves_no_extra_copy(tmp_path, make_core):
    svc, _stt = make_core()
    with patch.object(svc.store, "add_history_item", side_effect=OSError(errno.ENOSPC, "synthetic")):
        result = _dictate(svc)
    assert result.get("status") == "persist_failed", result
    assert _wavs(tmp_path) == []
    assert "audio_recovery_path" not in result
    assert len(_parts(tmp_path)) == 1, "spill остаётся для rescue"


@pytest.mark.parametrize("spill_enabled", [False, True], ids=["unconfirmed", "confirmed"])
def test_tail_exception_after_stt_keeps_only_the_needed_copy(tmp_path, make_core, spill_enabled):
    svc, _stt = make_core(spill_enabled=spill_enabled)
    with patch.object(svc.store, "add_history_item", side_effect=StateStoreLockTimeout("synthetic")):
        result = _dictate(svc)
    assert result.get("status") == "finalization_failed", result
    if spill_enabled:
        assert _wavs(tmp_path) == []
        assert "audio_recovery_path" not in result
        assert len(_parts(tmp_path)) == 1
    else:
        copy = _assert_full_copy(tmp_path)
        assert result.get("audio_recovery_path") == f"failed_recordings/{copy.name}"


@pytest.mark.parametrize("spill_enabled", [False, True], ids=["unconfirmed", "confirmed"])
def test_empty_text_keeps_only_the_needed_copy(tmp_path, make_core, spill_enabled):
    svc, _stt = make_core(spill_enabled=spill_enabled, text="")
    result = _dictate(svc)
    assert result.get("status") == "empty_text", result
    if spill_enabled:
        assert _wavs(tmp_path) == []
        assert "audio_recovery_path" not in result
    else:
        copy = _assert_full_copy(tmp_path)
        assert result.get("audio_recovery_path") == f"failed_recordings/{copy.name}"


def test_copy_is_still_on_disk_while_history_is_being_saved(tmp_path, make_core):
    svc, _stt = make_core(spill_enabled=False)
    save = svc.store.add_history_item
    seen = []

    def observing_save(*args, **kwargs):
        seen.extend(_wavs(tmp_path))
        return save(*args, **kwargs)

    with patch.object(svc.store, "add_history_item", side_effect=observing_save):
        result = _dictate(svc)
    assert result.get("history_id"), result
    assert len(seen) == 1, "копия удалена до подтверждения history"
    assert _wavs(tmp_path) == []
    assert "audio_recovery_path" not in result


def test_duplicate_skip_still_drops_the_copy(tmp_path, make_core):
    """Прежнее поведение (отдельный открытый вопрос владельцу) не меняется."""
    svc, _stt = make_core(spill_enabled=False)
    duplicate = {"status": "ok", "skipped": "duplicate", "history_id": None}
    with patch.object(svc, "_stop_recording_phase_e", return_value=dict(duplicate)):
        result = _dictate(svc)
    assert result == duplicate
    assert _wavs(tmp_path) == []


def test_debug_keep_survives_failed_history_save(tmp_path, make_core):
    svc, _stt = make_core(spill_enabled=False, overrides={"debug_keep_dictation_wav": True})
    with patch.object(svc.store, "add_history_item", side_effect=OSError(errno.ENOSPC, "synthetic")):
        result = _dictate(svc)
    assert _wavs(tmp_path) == []
    kept = _assert_full_copy(tmp_path, "debug_duration_wav")
    assert result.get("audio_recovery_path") == f"debug_duration_wav/{kept.name}"


def test_debug_keep_does_not_retain_audio_of_a_private_successful_dictation(tmp_path, make_core):
    holder = {}
    svc, _stt = make_core(
        spill_enabled=False, overrides={"debug_keep_dictation_wav": True},
        on_call=lambda: holder["svc"]._settings_svc._overrides.update(privacy_mode_enabled=True),
    )
    holder["svc"] = svc
    result = _dictate(svc)
    assert result.get("history_id"), result
    assert _wavs(tmp_path) == []
    assert _wavs(tmp_path, "debug_duration_wav") == []


# --- c) встреча, остановленная под privacy ------------------------------------


@_UNCONFIRMED
def test_private_meeting_without_confirmed_spill_writes_backup(tmp_path, make_core, mode, spill_enabled):
    svc, stt = make_core(mode=mode, spill_enabled=spill_enabled)
    result = _stop_meeting_under_privacy(svc)
    assert result["audio_kept"] is True, result
    _assert_full_copy(tmp_path)
    assert stt.calls == 0, "STT запущен под privacy"
    assert len(_parts(tmp_path)) == (1 if spill_enabled else 0), "обрывок spill не удаляется"
    assert svc.store.get_history_page(None, 10)[0] == []


def test_private_meeting_with_confirmed_spill_makes_no_backup(tmp_path, make_core):
    svc, _stt = make_core()
    result = _stop_meeting_under_privacy(svc)
    assert result["audio_kept"] is True, result
    assert not (tmp_path / "failed_recordings").exists()
    assert len(_parts(tmp_path)) == 1


@pytest.mark.parametrize("failure", ["raises", "swallowed"])
def test_private_meeting_never_reports_a_partial_backup_as_kept(tmp_path, make_core, failure):
    """Диск полон: и с исключением, и когда libsndfile проглотил ошибку записи."""
    svc, _stt = make_core(mode="short")
    attempts = []

    def broken_write(handle, *args, **kwargs):
        attempts.append(True)
        handle.write(b"RIFF")
        if failure == "raises":
            raise OSError(errno.ENOSPC, "synthetic disk full")

    with patch.object(soundfile, "write", side_effect=broken_write):
        result = _stop_meeting_under_privacy(svc)
    assert attempts, "копия не писалась"
    assert result["audio_kept"] is False, result
    assert len(_parts(tmp_path)) == 1, "обрывок spill не удаляется"


def test_private_meeting_backup_does_not_follow_symlink(tmp_path, make_core):
    outside = tmp_path / "outside"
    outside.mkdir()
    svc, _stt = make_core(spill_enabled=False)
    (tmp_path / "failed_recordings").symlink_to(outside, target_is_directory=True)
    result = _stop_meeting_under_privacy(svc)
    assert result["audio_kept"] is False, result
    assert list(outside.iterdir()) == []


def test_full_purge_removes_private_meeting_backup(tmp_path, make_core):
    svc, _stt = make_core(mode="short")
    _stop_meeting_under_privacy(svc)
    _assert_full_copy(tmp_path)
    purged = _purge(svc)
    assert purged.get("ok"), purged
    assert _wavs(tmp_path) == []
    assert _parts(tmp_path) == []


# --- purge во время записи копии ----------------------------------------------


def _write_with_purge_inside(svc, purges):
    real_write = soundfile.write

    def write(*args, **kwargs):
        purges.append(_purge(svc))
        return real_write(*args, **kwargs)

    return patch.object(soundfile, "write", side_effect=write)


def test_purge_during_meeting_backup_write_leaves_nothing(tmp_path, make_core):
    svc, _stt = make_core(spill_enabled=False)
    purges = []
    with _write_with_purge_inside(svc, purges):
        result = _stop_meeting_under_privacy(svc)
    assert len(purges) == 1 and purges[0].get("ok"), purges
    assert result["audio_kept"] is False, result
    assert _wavs(tmp_path) == []


@pytest.mark.parametrize("privacy", [False, True], ids=["privacy_off", "privacy_on"])
def test_purge_during_dictation_copy_write_leaves_nothing(tmp_path, make_core, privacy):
    svc, _stt = make_core(spill_enabled=False, privacy=privacy, fail=True)
    purges = []
    with _write_with_purge_inside(svc, purges):
        result = _dictate(svc)
    assert len(purges) == 1 and purges[0].get("ok"), purges
    assert result.get("audio_recovery_path") is None, result
    assert _wavs(tmp_path) == []
