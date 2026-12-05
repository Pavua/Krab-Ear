"""Самоостановка рекордера финализирует диктовку сразу (F-A1, 05.12.2026).

Живой случай: через 3 с после старта диктовки микрофонный поток перестал
отдавать кадры, рекордер остановил захват сам, а поколение Core осталось
активным: ``get_recording_state`` отвечал «занято», безопасный рестарт
отказывал, оверлей агента висел на 00:00 — до ручного ``stop_recording``.
Прежняя финализация осиротевшего поколения запускалась только следующим start.

Контракт:
- рекордер сообщает о конце захвата без stop()/abort() из отдельного потока и
  только после фактического выхода worker-а;
- Core запускает ТОТ ЖЕ reap, что и start, под lifecycle-lock, только для
  диктовки и только при доказанно выключенной privacy (неизвестное состояние =
  включена): под privacy replay закрыт, поэтому G1 остаётся ждать stop;
- ответ такой финализации закреплён за token до первого получившего его stop
  или следующего поколения, но не дольше 30 минут;
- встреча (её worker сам вызывает Core stop) и быстрая заметка (клиент шлёт
  stop напрямую по token и ждёт текст) не меняются;
- чужое/новое поколение, таймаут stop и shutdown не трогаются.
"""
from __future__ import annotations

import sys
import tempfile
import threading
import time
import unittest
from contextlib import contextmanager
from pathlib import Path
from unittest.mock import MagicMock, patch

import numpy as np

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend.recorder import AudioRecorder  # noqa: E402
from backend.recording_core_service import RecordingCoreService  # noqa: E402
from backend.state_store import StateStore  # noqa: E402

_SELF_STOP_THREAD = "recorder-self-stop"


class _FakeStream:
    """Поддельный InputStream: отдаёт ``reads`` блоков, затем голодает/падает.

    ``read_available`` — настоящее int, как у sounddevice: guarded read и дренаж
    рекордера работают по своему боевому пути.
    """

    def __init__(self, reads: int, *, then: str = "starve", available: int = 1600):
        self._left = reads
        self._then = then
        self._available = available
        self.go = threading.Event()
        self.go.set()

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    @property
    def read_available(self) -> int:
        if not self.go.is_set():
            return 0
        if self._left > 0 or self._then == "raise":
            return self._available
        return 0

    def read(self, frames: int):
        if self._left <= 0:
            raise RuntimeError("поток микрофона оборвался")
        self._left -= 1
        # Настоящий read блокируется на длину блока; без паузы «живой» поддельный
        # поток набил бы память за секунды.
        time.sleep(0.002)
        return np.full((frames, 1), 0.2, dtype=np.float32), False


class _FakeSd:
    def __init__(self, stream: "_FakeStream | None") -> None:
        self.stream = stream

    def InputStream(self, **kwargs):  # noqa: N802 - имя API sounddevice
        if self.stream is None:
            raise RuntimeError("не удалось открыть устройство ввода")
        return self.stream


class _FakeTranscriber:
    def __init__(self, *, fail: bool = False) -> None:
        self.calls = 0
        self.samples: list[int] = []
        self.fail = fail
        # Тест может задержать хвост финализации: gate.clear() до уведомления.
        self.gate = threading.Event()
        self.gate.set()
        self.entered = threading.Event()

    def transcribe(self, audio, **kwargs):
        self.entered.set()
        self.gate.wait(10.0)
        self.calls += 1
        self.samples.append(int(np.asarray(audio).size))
        if self.fail:
            raise RuntimeError("STT недоступен")
        return {"text": "самоостановка диктовки", "confidence": 0.9,
                "engine": "fake"}


class _FakeTranslator:
    def translate(self, text, **kwargs):
        from backend.translator import TranslationResult

        return TranslationResult(
            text=text, status="skipped", source_lang="auto",
            target_lang="ru", mode="auto", engine="fake",
        )


class _FakeSettingsService:
    def __init__(self) -> None:
        self.values = {
            "silence_guard_enabled": False,
            "background_guard_enabled": False,
            "realtime_preview_enabled": False,
            "realtime_partial_enabled": False,
            "realtime_silence_filter_enabled": False,
            "llm_brain_unload_on_recording": False,
            "llm_brain_lease_enabled": False,
            "recording_spill_enabled": True,
            "privacy_mode_enabled": False,
        }
        self.fail = False

    def cached_settings(self):
        if self.fail:
            raise OSError("настройки не читаются")
        return dict(self.values)

    def invalidate_cache(self):
        pass


class _FakeSemanticSearcher:
    is_enabled = False

    def index_item(self, item_id, text):
        pass


def _wait_until(predicate, timeout: float = 5.0) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(0.01)
    return bool(predicate())


@contextmanager
def _later(seconds: float):
    """Сдвинуть монотонные часы Core на ``seconds`` вперёд."""
    real = time.monotonic
    with patch(
        "backend.recording_core_service.time.monotonic",
        side_effect=lambda: real() + seconds,
    ):
        yield


def _join_background(timeout: float = 5.0) -> None:
    """Дождаться служебных потоков самоостановки и хвоста финализации."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        # Поток уведомления сам порождает хвост финализации, поэтому одного
        # снимка списка потоков мало: перечитываем, пока не останется никого.
        pending = [
            thread
            for thread in threading.enumerate()
            if thread.name == _SELF_STOP_THREAD
            or thread.name.startswith("orphan-finalize-")
        ]
        if not pending:
            return
        for thread in pending:
            thread.join(max(0.0, deadline - time.monotonic()))


class _CoreCase(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp_ctx = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        self.addCleanup(self._tmp_ctx.cleanup)
        self._tmp = Path(self._tmp_ctx.name)
        self.transcriber = _FakeTranscriber()
        self.store = StateStore(data_dir=self._tmp)
        self.settings = _FakeSettingsService()

    def make_service(self, recorder) -> RecordingCoreService:
        vocabulary = MagicMock()
        vocabulary.get_words.return_value = []
        session_tracker = MagicMock()
        session_tracker._active_session = None
        service = RecordingCoreService(
            recorder=recorder,
            transcriber=self.transcriber,
            translator=_FakeTranslator(),
            store=self.store,
            vocabulary=vocabulary,
            settings_svc=self.settings,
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
        # LIFO: сначала дожидаемся фоновых потоков, затем закрываем сервис.
        self.addCleanup(service.close_background_workers)
        self.addCleanup(_join_background)
        return service

    def history_texts(self) -> list:
        items, _ = self.store.get_history_page(None, 10)
        return [item.get("text") for item in items]

    def rescue_files(self) -> list:
        rescue = self._tmp / "rescue"
        return sorted(p.name for p in rescue.rglob("*") if p.is_file()) if rescue.exists() else []


class _RealRecorderCase(_CoreCase):
    """Настоящий AudioRecorder с поддельным sounddevice + настоящий Core."""

    def make_real(self, stream, **settings):
        values = {"audio_stream_starve_sec": 0.15, "audio_read_poll_sec": 0.01}
        values.update(settings)
        recorder = AudioRecorder(
            sample_rate=16000, settings_get=lambda k, d=None: values.get(k, d),
        )
        recorder._error_bus = MagicMock()
        sd_patch = patch("backend.recorder.sd", _FakeSd(stream))
        sd_patch.start()
        self.addCleanup(sd_patch.stop)
        self.addCleanup(recorder.abort)
        return recorder, self.make_service(recorder)

    def assert_released(self, service: RecordingCoreService) -> None:
        """Только чтение состояния: ни start, ни stop здесь не зовутся."""
        def idle() -> bool:
            state = service.handle_get_recording_state({})
            return (
                state["generation_token"] is None
                and not state["is_recording"]
                and not state["is_finalizing"]
            )

        self.assertTrue(
            _wait_until(idle),
            f"поколение не освобождено: {service.handle_get_recording_state({})}",
        )

    def _spy_delivery(self, service: RecordingCoreService) -> threading.Event:
        """Дождаться, что Core действительно получил уведомление и отработал."""
        delivered = threading.Event()
        original = service._finalize_self_stopped_capture

        def spy(token):
            try:
                original(token)
            finally:
                delivered.set()

        service._finalize_self_stopped_capture = spy
        return delivered

    def _assert_untouched_then_stop(self, service, token, source) -> dict:
        state = service.handle_get_recording_state({})
        self.assertEqual(state["generation_token"], token, state)
        self.assertFalse(state["is_finalizing"])
        self.assertEqual(self.transcriber.calls, 0)
        response = service.handle_stop_recording(
            {"generation_token": token, "source": source}
        )
        self.assertEqual(response["status"], "ok", response)
        self.assertEqual(self.transcriber.calls, 1)
        return response


class SelfStoppedDictationFinalizesImmediatelyTest(_RealRecorderCase):
    def test_starved_stream_releases_generation_without_start_or_stop(self) -> None:
        recorder, service = self.make_real(_FakeStream(reads=6))
        started = service.handle_start_recording({"source": "dictation"})
        self.assertEqual(started["status"], "recording")
        token = started["generation_token"]

        self.assert_released(service)

        self.assertEqual(self.transcriber.calls, 1)
        self.assertIn("Самоостановка диктовки", self.history_texts())
        # Поздний stop того же клиента получает тот же terminal-ответ.
        replay = service.handle_stop_recording(
            {"generation_token": token, "source": "dictation"}
        )
        self.assertEqual(replay["status"], "ok", replay)
        self.assertEqual(replay["text"], "Самоостановка диктовки")
        self.assertTrue(replay["history_id"])
        self.assertEqual(
            replay,
            service.handle_stop_recording({"generation_token": token}),
        )
        self.assertEqual(self.transcriber.calls, 1)
        # Аудио уже в history — spill снят так же, как при обычном stop.
        self.assertEqual(self.rescue_files(), [])

    def test_starved_from_birth_zero_frames(self) -> None:
        """Инцидент: ни одного кадра. Core освобождается, STT не зовётся."""
        recorder, service = self.make_real(_FakeStream(reads=0))
        token = service.handle_start_recording({"source": "dictation"})["generation_token"]

        self.assert_released(service)

        self.assertEqual(self.transcriber.calls, 0)
        replay = service.handle_stop_recording({"generation_token": token})
        self.assertEqual(replay["status"], "empty_audio", replay)
        # Следующий старт обычный.
        again = service.handle_start_recording({"source": "dictation"})
        self.assertEqual(again["status"], "recording", again)

    def test_stream_open_failure_releases_generation(self) -> None:
        recorder, service = self.make_real(None)
        token = service.handle_start_recording({"source": "dictation"})["generation_token"]

        self.assert_released(service)

        replay = service.handle_stop_recording({"generation_token": token})
        self.assertEqual(replay["status"], "already_stopped", replay)
        self.assertEqual(self.transcriber.calls, 0)

    def test_mid_stream_exception_keeps_captured_audio(self) -> None:
        recorder, service = self.make_real(_FakeStream(reads=6, then="raise"))
        token = service.handle_start_recording({"source": "dictation"})["generation_token"]

        self.assert_released(service)

        replay = service.handle_stop_recording({"generation_token": token})
        self.assertEqual(replay["status"], "ok", replay)
        self.assertEqual(self.transcriber.calls, 1)
        self.assertGreater(self.transcriber.samples[0], 0)

    def test_max_duration_releases_generation(self) -> None:
        # Дренаж забирает больше потолка диктовки за один квант.
        from core.config import settings as cfg

        cap = int(max(60.0, float(cfg.MAX_DICTATION_DURATION_SEC)) * 16000)
        recorder, service = self.make_real(_FakeStream(reads=4, available=cap))
        token = service.handle_start_recording({"source": "dictation"})["generation_token"]

        self.assert_released(service)

        replay = service.handle_stop_recording({"generation_token": token})
        self.assertEqual(replay["status"], "ok", replay)
        self.assertEqual(self.transcriber.calls, 1)
        codes = [c.args[0].code for c in recorder._error_bus.push.call_args_list]
        self.assertIn("audio.max_duration_reached", codes)

    def test_stt_failure_keeps_audio_in_rescue(self) -> None:
        self.transcriber.fail = True
        recorder, service = self.make_real(_FakeStream(reads=6))
        service.handle_start_recording({"source": "dictation"})

        self.assert_released(service)

        self.assertEqual(self.transcriber.calls, 1)
        self.assertTrue(
            [name for name in self.rescue_files() if not name.endswith(".json")],
            f"аудио не сохранено: {self.rescue_files()}",
        )


class SelfStopUnderPrivacyKeepsAgentStopTest(_RealRecorderCase):
    """Под privacy replay закрыт, поэтому G1 ждёт stop клиента, как прежде."""

    def test_privacy_mode_keeps_generation_for_agent_stop(self) -> None:
        self.settings.values["privacy_mode_enabled"] = True
        recorder, service = self.make_real(_FakeStream(reads=6))
        delivered = self._spy_delivery(service)
        token = service.handle_start_recording({"source": "dictation"})["generation_token"]

        self.assertTrue(delivered.wait(5.0), "уведомление о самоостановке не пришло")
        _join_background()

        with _later(3600.0):
            response = self._assert_untouched_then_stop(service, token, "dictation")
        self.assertEqual(response["text"], "Самоостановка диктовки")
        items, _ = self.store.get_history_page(None, 10)
        self.assertEqual([item.get("privacy_mode") for item in items], [True])

    def test_non_bool_privacy_value_behaves_like_on(self) -> None:
        self.settings.values["privacy_mode_enabled"] = None
        recorder, service = self.make_real(_FakeStream(reads=6))
        delivered = self._spy_delivery(service)
        token = service.handle_start_recording({"source": "dictation"})["generation_token"]

        self.assertTrue(delivered.wait(5.0), "уведомление о самоостановке не пришло")
        _join_background()

        response = self._assert_untouched_then_stop(service, token, "dictation")
        self.assertEqual(response["text"], "Самоостановка диктовки")

    def test_unreadable_privacy_state_behaves_like_on(self) -> None:
        stream = _FakeStream(reads=6)
        stream.go.clear()
        recorder, service = self.make_real(stream, audio_stream_starve_sec=0.5)
        delivered = self._spy_delivery(service)
        token = service.handle_start_recording({"source": "dictation"})["generation_token"]
        self.settings.fail = True
        stream.go.set()

        self.assertTrue(delivered.wait(5.0), "уведомление о самоостановке не пришло")
        _join_background()
        self.settings.fail = False

        response = self._assert_untouched_then_stop(service, token, "dictation")
        self.assertEqual(response["text"], "Самоостановка диктовки")


class SelfStopLeavesOtherOwnersAloneTest(_RealRecorderCase):
    def test_meeting_generation_stays_for_meeting_worker(self) -> None:
        recorder, service = self.make_real(_FakeStream(reads=6))
        delivered = self._spy_delivery(service)
        token = service.handle_start_recording({"source": "meeting"})["generation_token"]

        self.assertTrue(delivered.wait(5.0), "уведомление о самоостановке не пришло")

        self._assert_untouched_then_stop(service, token, "meeting")

    def test_dictation_promoted_to_meeting_is_left_alone(self) -> None:
        stream = _FakeStream(reads=6)
        stream.go.clear()
        recorder, service = self.make_real(stream, audio_stream_starve_sec=0.5)
        delivered = self._spy_delivery(service)
        token = service.handle_start_recording({"source": "dictation"})["generation_token"]
        promoted = service.handle_start_recording({"source": "meeting"})
        self.assertTrue(promoted.get("promoted"), promoted)
        stream.go.set()

        self.assertTrue(delivered.wait(5.0), "уведомление о самоостановке не пришло")

        self._assert_untouched_then_stop(service, token, "meeting")

    def test_quick_capture_keeps_result_for_direct_stop(self) -> None:
        recorder, service = self.make_real(_FakeStream(reads=6))
        delivered = self._spy_delivery(service)
        token = service.handle_start_recording({"source": "quick_capture"})["generation_token"]

        self.assertTrue(delivered.wait(5.0), "уведомление о самоостановке не пришло")

        self._assert_untouched_then_stop(service, token, "quick_capture")


class SelfStopRacesTest(_RealRecorderCase):
    def test_worker_never_blocks_and_user_stop_wins(self) -> None:
        """Stop под lifecycle-lock выигрывает гонку: один STT, без deadlock."""
        recorder, service = self.make_real(_FakeStream(reads=6))
        lock = service._recording_lifecycle_lock
        with lock:
            token = service.handle_start_recording({"source": "dictation"})["generation_token"]
            # Core-lock занят нами, а worker всё равно обязан выйти.
            self.assertTrue(_wait_until(lambda: not recorder.is_worker_thread_alive))
            response = service.handle_stop_recording({"generation_token": token})
        self.assertEqual(response["status"], "ok", response)

        _join_background()

        self.assertEqual(self.transcriber.calls, 1)
        self.assertEqual(len(self.history_texts()), 1)

    def test_stop_timeout_keeps_generation_as_retry_handle(self) -> None:
        """Worker застрял после обрыва потока: G1 остаётся для повтора stop."""
        recorder, service = self.make_real(_FakeStream(reads=6))
        release = threading.Event()
        entered = threading.Event()

        def stuck_push(*args, **kwargs):
            entered.set()
            release.wait(30.0)

        recorder._error_bus.push.side_effect = stuck_push
        self.addCleanup(release.set)
        token = service.handle_start_recording({"source": "dictation"})["generation_token"]
        self.assertTrue(entered.wait(5.0))
        real_stop = recorder.stop
        with patch.object(
            recorder, "stop",
            lambda timeout_sec=3.0, trim_tail_ms=0: real_stop(
                timeout_sec=0.1, trim_tail_ms=trim_tail_ms
            ),
        ):
            timed_out = service.handle_stop_recording({"generation_token": token})
        self.assertEqual(timed_out["status"], "recorder_timeout", timed_out)

        release.set()
        self.assertTrue(_wait_until(lambda: not recorder.is_worker_thread_alive))
        _join_background()

        state = service.handle_get_recording_state({})
        self.assertEqual(state["generation_token"], token, state)
        retry = service.handle_stop_recording({"generation_token": token})
        self.assertEqual(retry["status"], "ok", retry)
        self.assertEqual(self.transcriber.calls, 1)

    def test_notification_after_shutdown_started_does_not_transcribe(self) -> None:
        stream = _FakeStream(reads=6)
        stream.go.clear()
        recorder, service = self.make_real(stream, audio_stream_starve_sec=0.3)
        service.handle_start_recording({"source": "dictation"})
        service.begin_shutdown()
        stream.go.set()
        self.assertTrue(_wait_until(lambda: not recorder.is_worker_thread_alive))
        _join_background()

        self.assertEqual(self.transcriber.calls, 0)
        self.assertTrue(service.close_background_workers())
        self.assertTrue(self.rescue_files(), "spill должен остаться для rescue")

    def test_close_while_notification_waits_for_lock(self) -> None:
        recorder, service = self.make_real(_FakeStream(reads=6))
        lock = service._recording_lifecycle_lock
        with lock:
            service.handle_start_recording({"source": "dictation"})
            self.assertTrue(_wait_until(lambda: not recorder.is_worker_thread_alive))
            self.assertTrue(service.close_background_workers())

        _join_background()

        self.assertEqual(self.transcriber.calls, 0)
        self.assertTrue(self.rescue_files(), "spill должен остаться для rescue")


class _CallbackRecorder:
    """Рекордер без потоков: тест сам доставляет уведомление о самоостановке."""

    sample_rate = 16000
    channels = 1

    def __init__(self) -> None:
        self.is_recording = False
        self.is_worker_thread_alive = False
        self.is_stop_timed_out = False
        self.callbacks: list = []
        self.stop_calls = 0
        self._pending = None

    def start(self, spill=None, max_recording_samples=None, on_self_stop=None):
        self.is_recording = True
        self.is_worker_thread_alive = True
        self.callbacks.append(on_self_stop)
        return True

    def self_stop(self) -> None:
        self.is_recording = False
        self.is_worker_thread_alive = False
        self._pending = (np.full(16000, 0.2, dtype=np.float32), 1.0)

    def stop(self, timeout_sec=3.0, trim_tail_ms=0):
        self.stop_calls += 1
        self.is_recording = False
        self.is_worker_thread_alive = False
        pending, self._pending = self._pending, None
        return pending

    def snapshot_rms(self):
        return 0.0


class LateNotificationTest(_CoreCase):
    def test_late_notification_of_old_generation_never_touches_new_one(self) -> None:
        recorder = _CallbackRecorder()
        service = self.make_service(recorder)
        first = service.handle_start_recording({"source": "dictation"})
        service.handle_stop_recording({"generation_token": first["generation_token"]})
        second = service.handle_start_recording({"source": "dictation"})
        stops = recorder.stop_calls

        recorder.callbacks[0]()  # G2 пишет
        recorder.self_stop()
        recorder.callbacks[0]()  # G2 тоже умерла, но уведомление — от G1

        self.assertEqual(recorder.stop_calls, stops)
        self.assertEqual(
            service._active_generation["token"], second["generation_token"]
        )
        recorder.callbacks[1]()
        self.assertIsNone(service._active_generation)

    def test_notification_during_start_waits_for_publication(self) -> None:
        """Захват умер, пока start ещё не опубликовал поколение."""
        recorder = _CallbackRecorder()
        service = self.make_service(recorder)
        original_start = recorder.start
        early: list = []

        def start_then_die(spill=None, max_recording_samples=None, on_self_stop=None):
            started = original_start(on_self_stop=on_self_stop)
            recorder.self_stop()
            thread = threading.Thread(
                target=on_self_stop, name=_SELF_STOP_THREAD, daemon=True,
            )
            thread.start()
            thread.join(0.1)
            early.append(thread.is_alive())  # ждёт lifecycle-lock
            return started

        recorder.start = start_then_die
        response = service.handle_start_recording({"source": "dictation"})
        _join_background()

        self.assertEqual(response["status"], "recording", response)
        self.assertEqual(early, [True])
        self.assertIsNone(service._active_generation)
        self.assertEqual(self.transcriber.calls, 1)

    def test_duplicate_notification_and_next_start_finalize_once(self) -> None:
        recorder = _CallbackRecorder()
        service = self.make_service(recorder)
        service.handle_start_recording({"source": "dictation"})
        recorder.self_stop()

        recorder.callbacks[0]()
        recorder.callbacks[0]()
        second = service.handle_start_recording({"source": "dictation"})
        _join_background()

        self.assertEqual(second["status"], "recording", second)
        self.assertEqual(recorder.stop_calls, 1)
        self.assertEqual(self.transcriber.calls, 1)

    def test_notification_with_stop_timeout_flag_keeps_generation(self) -> None:
        recorder = _CallbackRecorder()
        service = self.make_service(recorder)
        first = service.handle_start_recording({"source": "dictation"})
        recorder.self_stop()
        recorder.is_stop_timed_out = True

        recorder.callbacks[0]()

        self.assertEqual(recorder.stop_calls, 0)
        self.assertEqual(
            service._active_generation["token"], first["generation_token"]
        )


class PinnedSelfStopReplayTest(_CoreCase):
    """Текст проактивно финализированной диктовки дожидается позднего stop."""

    TEXT = "Самоостановка диктовки"

    def _self_stopped(self, *, join: bool = True):
        self.transcriber.calls = 0
        self.transcriber.entered.clear()
        recorder = _CallbackRecorder()
        service = self.make_service(recorder)
        self.addCleanup(self.transcriber.gate.set)
        token = service.handle_start_recording({"source": "dictation"})["generation_token"]
        recorder.self_stop()
        recorder.callbacks[0]()
        if join:
            _join_background()
            self.assertEqual(self.transcriber.calls, 1)
        else:
            self.assertTrue(self.transcriber.entered.wait(5.0))
        return recorder, service, token

    def _stop(self, service, token, after: float = 0.0) -> dict:
        with _later(after):
            return service.handle_stop_recording({"generation_token": token})

    def assert_text(self, response: dict) -> None:
        self.assertEqual(response["status"], "ok", response)
        self.assertEqual(response["text"], self.TEXT)
        self.assertTrue(response["history_id"])

    def assert_unknown(self, response: dict) -> None:
        self.assertEqual(response["status"], "unknown_generation", response)
        self.assertNotIn("text", response)

    def test_stop_after_default_ttl_still_returns_text(self) -> None:
        _, service, token = self._self_stopped()

        self.assert_text(self._stop(service, token, after=301.0))

    def test_other_terminal_entries_do_not_evict_it(self) -> None:
        _, service, token = self._self_stopped()
        # Более старые поколения, чей хвост закончился позже.
        for index in range(4):
            older = {
                "token": f"G-OLDER-{index}",
                "owner": "dictation",
                "state": "finalizing",
                "terminal_cache_epoch": service._terminal_cache_epoch_snapshot(),
            }
            service._finalizing_generations_locked()[older["token"]] = older
            service._terminalize_generation(older, {"status": "ok", "text": "чужой"})

        self.assert_text(self._stop(service, token))

    def test_first_replay_returns_entry_to_ordinary_rules(self) -> None:
        _, service, token = self._self_stopped()

        first = self._stop(service, token, after=900.0)
        self.assert_text(first)
        # Повтор после потерянного ответа живёт обычные 300 с от выдачи.
        self.assertEqual(self._stop(service, token, after=1000.0), first)
        self.assert_unknown(self._stop(service, token, after=1202.0))
        self.assertIsNone(service._pinned_terminal)

    def test_next_generation_releases_pin(self) -> None:
        _, service, token = self._self_stopped()
        second = service.handle_start_recording({"source": "dictation"})

        self.assert_text(self._stop(service, token))
        self.assert_unknown(self._stop(service, token, after=602.0))
        self.assertEqual(
            service._active_generation["token"], second["generation_token"]
        )

    def test_next_generation_releases_expired_pin_without_replay(self) -> None:
        _, service, token = self._self_stopped()
        with _later(301.0):
            service.handle_start_recording({"source": "dictation"})

        self.assert_unknown(self._stop(service, token, after=301.0))

    def test_next_generation_during_tail_prevents_pin(self) -> None:
        self.transcriber.gate.clear()
        _, service, token = self._self_stopped(join=False)
        second = service.handle_start_recording({"source": "dictation"})
        self.assertEqual(second["status"], "recording", second)
        self.transcriber.gate.set()
        _join_background()

        self.assert_text(self._stop(service, token))
        self.assert_unknown(self._stop(service, token, after=602.0))

    def test_pin_is_alive_just_before_cap(self) -> None:
        _, service, token = self._self_stopped()

        self.assert_text(self._stop(service, token, after=1790.0))

    def test_pin_expires_after_cap(self) -> None:
        _, service, token = self._self_stopped()

        self.assert_unknown(self._stop(service, token, after=1801.0))
        self.assertIsNone(service._pinned_terminal)

    def test_purge_drops_pinned_entry(self) -> None:
        for purge in ("clear_terminal_cache", "close_purge_epoch"):
            with self.subTest(purge=purge):
                _, service, token = self._self_stopped()
                self.assertIsNotNone(service._pinned_terminal)

                getattr(service, purge)()

                self.assertIsNone(service._pinned_terminal)
                self.assertEqual(len(service._terminal_cache), 0)
                self.assert_unknown(self._stop(service, token))
                self.assert_unknown(self._stop(service, token, after=301.0))

    def test_purge_during_tail_never_pins(self) -> None:
        self.transcriber.gate.clear()
        _, service, token = self._self_stopped(join=False)
        service.close_purge_epoch()
        self.transcriber.gate.set()
        _join_background()

        self.assert_unknown(self._stop(service, token))
        self.assertIsNone(getattr(service, "_pinned_terminal", None))

    def test_privacy_enabled_later_closes_replay_without_consuming(self) -> None:
        _, service, token = self._self_stopped()
        for state in (True, None):
            self.settings.values["privacy_mode_enabled"] = state
            self.assert_unknown(self._stop(service, token, after=301.0))

        self.settings.values["privacy_mode_enabled"] = False
        self.assert_text(self._stop(service, token, after=301.0))

    def test_ordinary_stop_is_not_pinned(self) -> None:
        recorder = _CallbackRecorder()
        service = self.make_service(recorder)
        token = service.handle_start_recording({"source": "dictation"})["generation_token"]
        recorder.self_stop()
        self.assert_text(self._stop(service, token))

        self.assert_unknown(self._stop(service, token, after=301.0))

    def test_privacy_mode_next_start_still_reaps(self) -> None:
        """Под privacy прежний ленивый путь не изменён."""
        self.settings.values["privacy_mode_enabled"] = True
        recorder = _CallbackRecorder()
        service = self.make_service(recorder)
        first = service.handle_start_recording({"source": "dictation"})
        recorder.self_stop()
        recorder.callbacks[0]()
        self.assertEqual(
            service._active_generation["token"], first["generation_token"]
        )

        second = service.handle_start_recording({"source": "dictation"})
        _join_background()

        self.assertEqual(second["status"], "recording", second)
        self.assertEqual(self.transcriber.calls, 1)
        self.assertIsNone(getattr(service, "_pinned_terminal", None))


class RecorderSelfStopNotificationTest(unittest.TestCase):
    def _recorder(self, stream, starve: float = 0.15) -> AudioRecorder:
        values = {"audio_stream_starve_sec": starve, "audio_read_poll_sec": 0.01}
        recorder = AudioRecorder(settings_get=lambda k, d=None: values.get(k, d))
        sd_patch = patch("backend.recorder.sd", _FakeSd(stream))
        sd_patch.start()
        self.addCleanup(sd_patch.stop)
        self.addCleanup(recorder.abort)
        return recorder

    def test_notified_once_after_worker_exit(self) -> None:
        recorder = self._recorder(_FakeStream(reads=2))
        seen: list = []
        recorder.start(
            on_self_stop=lambda: seen.append(
                (recorder.is_worker_thread_alive, recorder.is_recording)
            )
        )
        self.assertTrue(_wait_until(lambda: bool(seen)))
        _join_background()
        self.assertEqual(seen, [(False, False)])

    def test_user_stop_and_abort_do_not_notify(self) -> None:
        for finish in ("stop", "abort"):
            with self.subTest(finish=finish):
                recorder = self._recorder(_FakeStream(reads=10_000))
                seen: list = []
                recorder.start(on_self_stop=lambda: seen.append(finish))
                self.assertTrue(_wait_until(lambda: recorder.snapshot_audio()[0].size > 0))
                getattr(recorder, finish)()
                _join_background()
                self.assertEqual(seen, [])

    def test_failing_callback_leaves_recorder_usable(self) -> None:
        recorder = self._recorder(_FakeStream(reads=0))

        def boom():
            raise RuntimeError("callback упал")

        with self.assertLogs("KrabEar.Backend.Recorder", level="ERROR") as logs:
            recorder.start(on_self_stop=boom)
            self.assertTrue(
                _wait_until(lambda: any("callback" in line for line in logs.output))
            )
        self.assertTrue(recorder.start())


if __name__ == "__main__":
    unittest.main()
