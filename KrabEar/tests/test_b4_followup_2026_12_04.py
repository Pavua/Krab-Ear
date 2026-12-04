"""Хвосты ревью влитого privacy-ремонта B4 (#2465): E31-02/-04/-05 и счётчик EventBus.

Инвариант владельца про звук (дословно): privacy mode and a failed transcription
must never destroy audio; explicit full purge deletes it; discarding the spill
after a confirmed history save is allowed.
"""

from __future__ import annotations

import errno
import threading
from pathlib import Path
from unittest.mock import patch

import pytest
import soundfile

from backend.event_bus import EventBus, publication_admission
from backend.history_service import HistoryService
from backend.recording_rescue import run_rescue_scan
from test_recording_rescue import _seed_part
from test_recording_spill_wiring import _FakeRecorder, _make_service as _make_spill_service
from test_transcribe_paths_dedup_W1602 import _make_service


# --- E31-05: сбой spill + privacy во время STT + сбой STT -------------------


class _SpillingRecorder(_FakeRecorder):
    """Как настоящий AudioRecorder: пишет аудио в spill и закрывает его на stop.

    ``mode``: ``ok`` — всё аудио в spill; ``disk_full`` — половина записана,
    дальше ENOSPC (writer помечается failed); ``short`` — writer здоров, но
    байт в нём меньше, чем в остановленном аудио.
    """

    def __init__(self, mode: str) -> None:
        super().__init__()
        self.mode = mode

    def stop(self, timeout_sec=3.0, trim_tail_ms=0):
        result = super().stop(timeout_sec=timeout_sec, trim_tail_ms=trim_tail_ms)
        spill = self.received_spill
        if result is None or spill is None or spill == "__unset__":
            return result
        audio = result[0]
        half = audio.size // 2
        spill.append(audio[:half])
        if self.mode == "disk_full":
            real = spill._fh

            class _FullDisk:
                def write(self, data):
                    raise OSError(errno.ENOSPC, "synthetic disk full")

                def close(self):
                    real.close()

            spill._fh = _FullDisk()
        if self.mode != "short":
            spill.append(audio[half:])
        spill.close()
        return result


def _stop_with_privacy_switched_on_during_failed_stt(tmp_path, *, mode, spill_enabled=True):
    recorder = _SpillingRecorder(mode)
    holder = {}

    class _EnablePrivacyThenCrash:
        def transcribe(self, audio, **kwargs):
            # Предусловие: privacy был выключен, спасательная копия уже на диске.
            assert list((tmp_path / "failed_recordings").glob("*.wav"))
            holder["switched"] = True
            holder["svc"]._settings_svc._overrides["privacy_mode_enabled"] = True
            raise RuntimeError("synthetic STT crash after privacy switch")

    svc = _make_spill_service(
        str(tmp_path), tmp_path / "rescue", recorder=recorder,
        transcriber=_EnablePrivacyThenCrash(),
        settings_overrides={"recording_spill_enabled": spill_enabled, "privacy_mode_enabled": False},
    )
    holder["svc"] = svc
    try:
        assert svc.handle_start_recording({}).get("status") == "recording"
        result = svc.handle_stop_recording({})
    finally:
        svc.close_background_workers()
    assert result.get("status") == "stt_failed", result
    # Без этого контрольный случай прошёл бы впустую.
    assert holder.get("switched"), "STT не дошёл до переключения privacy"
    return result


@pytest.mark.parametrize(
    "mode, spill_enabled",
    [("disk_full", True), ("short", True), ("ok", False)],
    ids=["spill_write_failed", "spill_shorter_than_audio", "spill_disabled"],
)
def test_unconfirmed_spill_keeps_the_only_audio_copy_under_late_privacy(tmp_path, mode, spill_enabled):
    result = _stop_with_privacy_switched_on_during_failed_stt(
        tmp_path, mode=mode, spill_enabled=spill_enabled,
    )
    wavs = list((tmp_path / "failed_recordings").glob("*.wav"))
    assert len(wavs) == 1, "единственная полная копия звука удалена"
    data, _rate = soundfile.read(wavs[0], dtype="float32")
    assert data.size == 16000
    # Файл реально лежит на диске — путь отдаётся честно, как при сбое unlink.
    assert result.get("audio_recovery_path") == f"failed_recordings/{wavs[0].name}"


def test_confirmed_spill_still_lets_privacy_remove_the_extra_copy(tmp_path):
    """Контроль: spill доказанно держит всё аудио — прежнее поведение privacy."""
    result = _stop_with_privacy_switched_on_during_failed_stt(tmp_path, mode="ok")
    assert list((tmp_path / "failed_recordings").glob("*.wav")) == []
    assert result.get("audio_recovery_path") is None
    parts = list((tmp_path / "rescue").glob("*.f32.part"))
    assert len(parts) == 1 and parts[0].stat().st_size >= 16000 * 4


# --- E31-02: поколение сверяется перед каждым push-листенером ---------------


def test_listener_after_purge_epoch_change_does_not_get_stale_publication(tmp_path):
    core = _make_service(tmp_path, dedup_enabled=False)
    events = EventBus()
    received = []

    def first(kind, payload):
        received.append("first")
        core.clear_terminal_cache()

    events.add_listener(first)
    events.add_listener(lambda kind, payload: received.append("second"))
    try:
        admit = core._purge_generation_admit(core._terminal_cache_epoch_snapshot())
        with publication_admission(admit):
            events.emit("app.status", {"current_file": "synthetic-old.wav"})
        assert received == ["first"], received
        assert events.pending_admitted_publications() == 0
        # Контроль: новая публикация доходит до обоих листенеров.
        received.clear()
        events.emit("app.status", {})
        assert received == ["first", "second"], received
    finally:
        core.close_background_workers()


# --- E31-04: последняя проверка privacy — под тем же _persist_lock ----------


class _PrivacyOnWhileWaitingForLock:
    """Обёртка ``_persist_lock``: после взвода privacy включается на входе в лок."""

    def __init__(self, lock, state):
        self._lock = lock
        self._state = state
        self.armed = False
        self.fired = False

    def __enter__(self):
        entered = self._lock.__enter__()
        if self.armed:
            self.armed = False
            self.fired = True
            self._state["privacy"] = True
        return entered

    def __exit__(self, *exc_info):
        return self._lock.__exit__(*exc_info)

    def __getattr__(self, name):
        return getattr(self._lock, name)


def test_privacy_on_while_waiting_for_persist_lock_skips_rescue_markdown(tmp_path):
    core = _make_service(tmp_path, dedup_enabled=False)
    rescue = Path(core.store.data_dir) / "rescue"
    part = _seed_part(rescue, source="meeting")
    meta = part.with_name(part.name.replace(".f32.part", ".meta.json"))
    original = (part.read_bytes(), meta.read_bytes())
    state = {"privacy": False}
    core._privacy_mode_enabled = lambda: state["privacy"]
    lock = _PrivacyOnWhileWaitingForLock(core._persist_lock, state)
    core._persist_lock = lock
    should_write = core._should_write_plaintext_md

    def decide_then_arm(*args, **kwargs):
        decision = should_write(*args, **kwargs)
        assert decision is True
        lock.armed = True  # следующий захват лока — блок записи Markdown
        return decision

    try:
        with patch.object(core, "_should_write_plaintext_md", side_effect=decide_then_arm):
            result = run_rescue_scan(
                rescue, core, None,
                lambda key, default=None: state["privacy"] if key == "privacy_mode_enabled" else False,
                None,
            )
        assert lock.fired, "тест не дошёл до блока записи Markdown"
        transcripts = Path(core.store.data_dir) / "transcripts"
        assert not transcripts.exists() or list(transcripts.iterdir()) == []
        assert result["transcribed"] == 0
        assert (part.read_bytes(), meta.read_bytes()) == original
        assert list(rescue.glob("*.rescued.wav"))
    finally:
        core.close_background_workers()


# --- Счётчик публикаций EventBus в полёте -----------------------------------


def test_failed_enqueue_does_not_leak_inflight_publication():
    events = EventBus()
    subscriber = events.subscribe()
    state = {"current": True}

    def broken_put(item):
        raise RuntimeError("synthetic enqueue failure")

    subscriber.put_nowait = broken_put
    try:
        with publication_admission(lambda: state["current"]):
            with pytest.raises(RuntimeError, match="synthetic enqueue failure"):
                events.emit("app.status", {})
        state["current"] = False
        assert events.pending_admitted_publications() == 0
    finally:
        events.unsubscribe(subscriber)


def _purge(history):
    with patch("backend.crypto_keystore.delete_history_key", return_value=True):
        return history.handle_purge_all_data({"confirm": True})


def _blocking_listener(marker):
    entered, release = threading.Event(), threading.Event()

    def listener(kind, payload):
        # Только своя публикация: отчёт самого purge тоже идёт через шину.
        if payload.get("current_file") != marker:
            return
        entered.set()
        if not release.wait(10):
            raise TimeoutError("synthetic listener was not released")

    return listener, entered, release


def test_old_generation_publication_in_flight_makes_purge_incomplete(tmp_path):
    """Путь «в полёте старая публикация» → complete=false; после доставки повтор проходит."""
    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    events = EventBus()
    history._event_bus = events
    listener, entered, release = _blocking_listener("synthetic-old.wav")
    events.add_listener(listener)
    admit = core._purge_generation_admit(core._terminal_cache_epoch_snapshot())

    def publish():
        with publication_admission(admit):
            events.emit("app.status", {"current_file": "synthetic-old.wav"})

    worker = threading.Thread(target=publish, daemon=True)
    try:
        worker.start()
        assert entered.wait(5)
        result = _purge(history)
        assert result.get("ok"), result
        assert not result.get("complete"), result
        assert "event_bus" in result["errors"], result
        release.set()
        worker.join(5)
        assert not worker.is_alive()
        assert events.pending_admitted_publications() == 0
        retry = _purge(history)
        assert retry.get("complete"), retry
    finally:
        release.set()
        worker.join(5)
        core.close_background_workers()


def test_new_generation_publication_in_flight_does_not_make_purge_incomplete(tmp_path):
    core = _make_service(tmp_path, dedup_enabled=False)
    history = HistoryService(store=core.store, recording_core=core)
    events = EventBus()
    history._event_bus = events
    listener, entered, release = _blocking_listener("synthetic-new.wav")
    events.add_listener(listener)
    workers = []
    verify = history._purge_verify_cleanup

    def verify_then_publish_new(*args, **kwargs):
        value = verify(*args, **kwargs)
        # Epoch уже поднят: это работа нового поколения, принятая во время purge.
        admit = core._purge_generation_admit(core._terminal_cache_epoch_snapshot())

        def publish():
            with publication_admission(admit):
                events.emit("app.status", {"current_file": "synthetic-new.wav"})

        worker = threading.Thread(target=publish, daemon=True)
        workers.append(worker)
        worker.start()
        assert entered.wait(5)
        return value

    try:
        with patch.object(history, "_purge_verify_cleanup", side_effect=verify_then_publish_new):
            result = _purge(history)
        assert workers and workers[0].is_alive(), "публикация должна быть ещё в полёте"
        assert result.get("ok"), result
        assert "event_bus" not in result.get("errors", []), result
        assert result.get("complete"), result
    finally:
        release.set()
        for worker in workers:
            worker.join(5)
        core.close_background_workers()
