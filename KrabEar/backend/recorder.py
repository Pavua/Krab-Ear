"""Локальная запись аудио для Krab Ear backend.

Сервис хранит данные чанками в памяти до команды stop, чтобы затем передать
единый numpy-массив в транскрибатор.
"""

from __future__ import annotations

import logging
import threading
import time
from typing import Any, Callable

import numpy as np

# sounddevice требует PortAudio native lib (libportaudio2 на Linux).
# На Ubuntu CI отсутствует → оборачиваем для test discovery.
try:
    import sounddevice as sd  # type: ignore
except Exception:
    sd = None  # type: ignore[assignment]

logger = logging.getLogger("KrabEar.Backend.Recorder")

_AUDIO_LEVEL_EMIT_INTERVAL_SEC = 0.033  # ~30 Hz для VU meter

# Максимальное количество семплов для защиты от утечки памяти.
# 4 часа @ 16 kHz = 230 400 000 семплов ≈ 880 МБ float32.
# При превышении запись автоматически останавливается с ошибкой audio.max_duration_reached.
MAX_RECORDING_SAMPLES = 16000 * 60 * 60 * 4  # 4 hours @ 16 kHz


from core.audio_stream_guard import (  # noqa: E402
    DEFAULT_POLL_SEC,
    DEFAULT_STARVE_SEC,
    StreamStarved,
    wait_for_frames,
)


class AudioRecorderStopTimeout(RuntimeError):
    """stop() не дождался выхода worker-потока за отведённый таймаут.

    Отличим от «нечего отдавать» (``None``): вызыватель обязан донести до
    пользователя громкий ``recorder_timeout``, а не тихий ``already_stopped``
    (F2, Fable-ревью 2026-07-22 — тихая полная потеря диктовки).
    """


class AudioRecorder:
    """Потокобезопасный рекордер c режимом start/stop."""

    def __init__(
        self,
        sample_rate: int = 16000,
        channels: int = 1,
        on_audio_level: Callable[[float], None] | None = None,
        device: "int | str | None" = None,
        max_recording_samples: int | None = None,
        settings_get: Callable[[str, Any], Any] | None = None,
    ) -> None:
        # Guarded read (спека 2026-08-23) читает через него killswitch и пороги.
        # None → модульные дефолты: встроенные вызовы и тесты не обязаны знать
        # про настройки, а прод получает реальный геттер из BackendService.
        self._settings_get: Callable[[str, Any], Any] = settings_get or (lambda k, d: d)
        self.sample_rate = sample_rate
        self.channels = channels
        self.chunk_size = int(self.sample_rate * 0.1)
        # Максимум семплов до авто-остановки. None → модульная константа MAX_RECORDING_SAMPLES.
        # Параметр нужен для тестов (tiny cap без выделения ~880 МБ).
        self._max_recording_samples: int = (
            max_recording_samples if max_recording_samples is not None else MAX_RECORDING_SAMPLES
        )
        self._device: "int | str | None" = device

        self._lock = threading.Lock()
        # wave-1770 MED (race): _lock is the DATA lock (protects _chunks/_is_recording)
        # and is released before stop()'s join() — the worker needs it to append chunks,
        # so holding it across join() would deadlock. That release window let a concurrent
        # start() slip in: it would see _is_recording=False, spawn a new worker, then the
        # still-running stop() would set _stop_event (killing the new recording) and null
        # the new _thread handle. _lifecycle_lock serialises start()/stop() AS WHOLE
        # operations; the worker never touches it, so holding it across join() is safe.
        self._lifecycle_lock = threading.Lock()
        self._stop_event = threading.Event()
        self._thread: threading.Thread | None = None
        self._chunks: list[np.ndarray] = []
        self._chunks_total_samples: int = 0  # O(1) счётчик для get_duration_sec без concatenate
        self._is_recording = False
        self._started_at: float = 0.0
        self._on_audio_level = on_audio_level
        # W1670: буфер для аудио, собранного при авто-остановке по max-duration.
        # Устанавливается воркером при MAX_RECORDING_SAMPLES, очищается в start().
        self._pending_result: tuple[np.ndarray, float] | None = None
        # 2026-08-05: per-session override потолка (см. start()). None между
        # записями — каждый start() задаёт его заново, старое значение не
        # протекает в следующую сессию.
        self._session_max_recording_samples: int | None = None
        # F-A1: уведомление о самоостановке ТЕКУЩЕЙ записи (см. start()).
        self._on_self_stop: "Callable[[], None] | None" = None
        # R1: continuous spill writer (duck-typed .append/.close/.failed), см.
        # backend/recording_spill.py. None = spill выключен для этой записи.
        self._spill = None
        # NEW-5 (MEDIUM), третий раунд ревью PortAudio-фикса #12 (2026-08-09):
        # sticky-флаг «stop() реально кинул AudioRecorderStopTimeout» —
        # ИМЕННО факт исключения, не выводимый из комбинации is_recording/
        # is_worker_thread_alive (та ложно совпадает с этим сигнатурой на
        # каждом ОБЫЧНОМ stop(), пока join() ждёт нормально завершающийся
        # worker — см. is_stop_timed_out ниже). Снимается следующим start()
        # и успешным stop()/abort().
        self._stop_timed_out = False
        # F2 (спека 2026-08-12): счётчик переполнений аудиобуфера за ТЕКУЩУЮ
        # запись. _preview_loop в recording_core_service.py использует рост
        # этого счётчика как сигнал «система не успевает вычитывать поток
        # захвата» — превью-воркер отступает (пропуск + экспоненциальный
        # бэкофф), чтобы не усугублять переполнение конкурентным инференсом
        # (живой инцидент: 9 превью-транскрибаций подряд, переполнение буфера,
        # потерянные кадры → "заикания" в финальном тексте).
        self._overflow_count = 0

    @property
    def is_recording(self) -> bool:
        """Флаг активной записи."""
        with self._lock:
            return self._is_recording

    def activity_snapshot(self) -> dict:
        """Неблокирующая metadata capture/retained worker, без audio buffers."""
        from backend.activity_diagnostics import nonblocking_snapshot

        def read():
            recording = self._is_recording
            if type(recording) is not bool:
                raise TypeError("recording metadata unavailable")
            alive = self._thread is not None and self._thread.is_alive()
            reasons = (["capturing"] if recording else []) + (["capture_worker"] if alive else [])
            return {"known": True, "state": "busy" if reasons else "idle",
                    "recording": recording, "worker_alive": alive, "busy_reasons": reasons}

        return nonblocking_snapshot((getattr(self, "_lifecycle_lock", None), getattr(self, "_lock", None)), read)

    @property
    def is_worker_thread_alive(self) -> bool:
        """Физическая живость фонового потока захвата — НЕЗАВИСИМО от is_recording.

        2026-08-09 (разбор PortAudio-сегфолта 2026-08-07). ``stop()`` кидает
        ``self._is_recording = False`` ДО попытки ``thread.join()``; если join
        таймаутит (``stream.read()`` завис внутри PortAudio), метод кидает
        ``AudioRecorderStopTimeout``, но ``self._thread`` не обнуляется в этой
        ветке — воркер физически жив и заблокирован, а ``is_recording`` уже
        ``False``. ``AudioReinitCoordinator`` использует ``is_recording`` как
        единственный гейт против ``Pa_Terminate`` под живым стримом рекордера
        (см. ``audio_reinit.py`` — сам код документирует это как crash-класс);
        в этом окне тот гейт слеп. Это свойство даёт отдельный честный сигнал
        именно физической живости потока — используется в
        ``BackendService._reinit_is_recording_gate()`` (combined OR-гейт) И
        ``BackendService._reinit_is_worker_hung_gate()`` (правка 2026-08-09,
        NEW-1: честная семантика заклинившего окна — ``not is_recording and
        is_worker_thread_alive``, не голое свойство само по себе, которое
        True для любой здоровой записи); остальные потребители
        ``is_recording`` (call_assist/meeting/realtime_silence_filter/
        recording_duration_watchdog) не меняются — им нужна пользовательская
        семантика «идёт диктовка», не эта.
        """
        with self._lock:
            return self._thread is not None and self._thread.is_alive()

    @property
    def is_stop_timed_out(self) -> bool:
        """Sticky-флаг: РОВНО факт, что ``stop()`` кинул
        ``AudioRecorderStopTimeout`` (worker не вышел за отведённый
        timeout_sec) — НЕ производный от комбинации is_recording/
        is_worker_thread_alive.

        NEW-5 (MEDIUM), третий раунд ревью 2026-08-09: та комбинация
        (``not is_recording and is_worker_thread_alive``, см.
        ``is_worker_thread_alive`` выше) — честный сигнал «поток жив, флаг
        уже упал», но она ТАКЖЕ верна для каждого ОБЫЧНОГО stop() всё
        время, пока ``thread.join(timeout_sec)`` ждёт нормально
        завершающийся worker (0-150мс на обычном stop(), секунды на
        max-duration авто-стопе, пока worker дособирает
        ``np.concatenate`` вне лока) — это не заклин, а штатное окно.
        ``BackendService._reinit_is_worker_hung_gate()`` читает ИМЕННО это
        свойство, а не ту комбинацию.

        Снимается следующим ``start()`` (новая сессия) и успешным
        ``stop()``/``abort()`` (worker в итоге доиграл до конца).
        """
        with self._lock:
            return self._stop_timed_out

    @property
    def overflow_count(self) -> int:
        """Число переполнений аудиобуфера (``stream.read`` ``overflowed=True``)
        за ТЕКУЩУЮ запись. Обнуляется в ``start()``. F2 (спека 2026-08-12) —
        см. комментарий на ``self._overflow_count`` в ``__init__``.
        """
        with self._lock:
            return self._overflow_count

    def start(
        self,
        spill: "object | None" = None,
        max_recording_samples: "int | None" = None,
        on_self_stop: "Callable[[], None] | None" = None,
    ) -> bool:
        """Запускает запись, если рекордер сейчас в idle состоянии.

        ``spill`` — опциональный открытый :class:`RecordingSpillWriter`
        (duck-typed .append/.close/.failed, R1). Recorder только дописывает
        и закрывает его; удаление (``discard()``) принадлежит вызывающей
        стороне (RecordingCoreService).

        ``max_recording_samples`` — per-session override потолка для ЭТОЙ
        записи (2026-08-05). None → потолок конструктора (``self.
        _max_recording_samples``, дефолт 4ч — общий memory-safety net).
        Recorder — ОБЩИЙ объект между диктовкой/quick-capture (тесный
        потолок уместен) и meeting (Fable HIGH-1: конструкторный тесный
        потолок тихо самофинализировал бы live-встречу C2 на её пороге) —
        поэтому потолок задаётся владельцем ЗАПИСИ, а не владельцем
        recorder'а.

        ``on_self_stop`` — F-A1: вызывается один раз, если ЭТА запись
        закончилась без stop()/abort() (голодание потока, исключение worker-а,
        потолок длительности). Вызов идёт из отдельного потока и только после
        фактического выхода worker-а; аудио остаётся в рекордере до stop().
        """
        # wave-1770 MED: serialise the whole start against a concurrent stop() so the
        # data-lock release window inside stop() cannot interleave with a new start.
        with self._lifecycle_lock:
            worker: threading.Thread | None = None
            try:
                with self._lock:
                    # После таймаута stop()/abort() старый CFFI-worker может
                    # быть жив, хотя публичный флаг уже False. Его handle
                    # намеренно сохраняется: очистка общего Event оживила бы
                    # старый цикл и запустила второй поток поверх него.
                    if self._is_recording or (
                        self._thread is not None
                        and self._thread.is_alive()
                    ):
                        return False
                    self._chunks = []
                    self._chunks_total_samples = 0
                    # F2: счётчик переполнений — про ТЕКУЩУЮ запись, старая
                    # сессия не должна протекать в новую.
                    self._overflow_count = 0
                    self._stop_event.clear()
                    self._is_recording = True
                    self._started_at = time.monotonic()
                    # W1670: сброс результата предыдущей авто-остановки.
                    self._pending_result = None
                    # NEW-5: новая сессия начинается — старый sticky-флаг
                    # (если был) относится к ПРЕДЫДУЩЕЙ записи и здесь
                    # неактуален; сам факт, что мы прошли гейт выше
                    # (``self._thread is None or not is_alive()``), уже
                    # доказывает, что прежний воркер больше не заклинен.
                    self._stop_timed_out = False
                    self._spill = spill
                    self._session_max_recording_samples = max_recording_samples
                    self._on_self_stop = on_self_stop
                    worker = threading.Thread(
                        target=self._worker,
                        daemon=True,
                    )
                    self._thread = worker
                    worker.start()
                    return True
            except Exception:
                # Thread.start() — последний fallible шаг после публикации
                # is_recording. Откатываем его атомарно, иначе Core честно
                # вернёт recording для рекордера без живого audio-worker.
                self._stop_event.set()
                spill_to_close = None
                with self._lock:
                    self._is_recording = False
                    self._started_at = 0.0
                    self._chunks = []
                    self._chunks_total_samples = 0
                    self._pending_result = None
                    if worker is None or not worker.is_alive():
                        if self._thread is worker:
                            self._thread = None
                        spill_to_close = self._spill
                        self._spill = None
                # Spill.close() делает I/O и потому выполняется строго вне
                # self._lock. Если worker каким-то образом всё же ожил, handle
                # и spill сохраняются для повторного abort().
                if spill_to_close is not None:
                    try:
                        spill_to_close.close()
                    except Exception:
                        logger.debug(
                            "AudioRecorder.start: spill close при rollback упал",
                            exc_info=True,
                        )
                raise

    def stop(self, timeout_sec: float = 3.0, trim_tail_ms: int = 0) -> tuple[np.ndarray, float] | None:
        """Останавливает запись и возвращает (audio, duration).

        W1670: если запись уже завершена авто-остановкой по MAX_RECORDING_SAMPLES,
        возвращает накопленный аудио-буфер из _pending_result вместо None.
        Это предотвращает потерю до ~880 МБ аудио при превышении лимита длительности.

        R1: во всех ветках выхода, КРОМЕ таймаута (воркер ещё может дописывать),
        принадлежащий этой записи spill-writer закрывается (файлы остаются на
        диске — удаление принадлежит вызывающей стороне). close() зовётся
        строго вне ``self._lock`` (I/O под данным-локом — запрещённый класс
        W1652/F3).
        """
        # wave-1770 MED: hold _lifecycle_lock across the ENTIRE stop (incl. join) so a
        # concurrent start() cannot spawn a new worker during the data-lock release window.
        # The worker uses _lock (data), never _lifecycle_lock → join() here can't deadlock.
        with self._lifecycle_lock:
            spill_local = None
            early_return = False
            early_result: tuple[np.ndarray, float] | None = None
            with self._lock:
                thread = self._thread
                if not self._is_recording and (
                    thread is None or not thread.is_alive()
                ):
                    # W1670: авто-остановка уже сработала — вернуть сохранённый результат
                    pending = self._pending_result
                    if pending is not None:
                        self._pending_result = None
                        if self._thread is thread:
                            self._thread = None
                        spill_local = self._spill
                        self._spill = None
                        early_result = pending
                        early_return = True
                        # NEW-5: этот stop() — успешный (нечего ждать,
                        # результат уже был). Если предыдущий stop() когда-то
                        # словил таймаут, воркер с тех пор доиграл — снимаем.
                        self._stop_timed_out = False
                    # Живой handle после предыдущего таймаута обрабатывается
                    # ниже повторным join. Мёртвый handle с чанками означает,
                    # что worker завершился уже после того таймаута: аудио ещё
                    # нужно безопасно забрать, а не потерять.
                    elif thread is None or not self._chunks:
                        if self._thread is thread:
                            self._thread = None
                        spill_local = self._spill
                        self._spill = None
                        early_return = True
                        # NEW-5: см. комментарий выше — успешный stop().
                        self._stop_timed_out = False
                    else:
                        self._is_recording = False
                else:
                    self._is_recording = False

            if not early_return:
                self._stop_event.set()
                if thread is not None and thread is not threading.current_thread():
                    thread.join(timeout=max(0.0, float(timeout_sec)))

                # Нельзя отдавать частичный буфер и терять handle, пока worker ещё
                # способен дописать чанк. Повторный stop() завершит сбор после его
                # фактического выхода. Исход обязан быть РАЗЛИЧИМЫМ от «нечего
                # отдавать»: None здесь превращался в тихий already_stopped и
                # пользователь молча терял диктовку (F2, Fable-ревью 2026-07-22).
                if thread is not None and thread.is_alive():
                    logger.warning(
                        "AudioRecorder worker не завершился за %.1f с при stop()",
                        timeout_sec,
                    )
                    # R1: воркер завис и может ещё дописывать — spill НЕ трогаем.
                    # NEW-5: РОВНО эта ветка — единственное место, где sticky-
                    # флаг вправе подняться: join() реально не вернулся за
                    # полный timeout_sec, а не просто застал is_recording=False
                    # в штатном окне до возврата join().
                    with self._lock:
                        self._stop_timed_out = True
                    raise AudioRecorderStopTimeout(
                        f"AudioRecorder worker не завершился за {timeout_sec:.1f} с"
                    )

                with self._lock:
                    spill_local = self._spill
                    self._spill = None
                    # NEW-5: join() вернулся, worker больше не жив — этот
                    # stop() успешен (даже если ПРЕДЫДУЩИЙ вызов таймаутил).
                    self._stop_timed_out = False
                    pending = self._pending_result
                    if pending is not None:
                        self._pending_result = None
                        if self._thread is thread:
                            self._thread = None
                        self._started_at = 0.0
                        early_result = pending
                        early_return = True
                    else:
                        duration = max(0.0, time.monotonic() - self._started_at)
                        chunks = list(self._chunks)
                        self._chunks = []
                        self._chunks_total_samples = 0
                        if self._thread is thread:
                            self._thread = None
                        self._started_at = 0.0

        # R1 spill: строго ВНЕ self._lock (I/O под локом — запрещённый класс
        # W1652/F3). close() оставляет файлы на диске — discard() решает
        # вызывающая сторона (RecordingCoreService) после успешного персиста.
        if spill_local is not None:
            spill_local.close()
        if early_return:
            return early_result

        if not chunks:
            return np.array([], dtype=np.float32), duration

        audio = np.concatenate(chunks, axis=0).reshape(-1).astype(np.float32)

        # Мягко отрезаем хвост записи, чтобы уменьшить риск захвата фонового аудио
        # в момент отпускания hotkey и переключения фокуса.
        trim_ms = max(0, int(trim_tail_ms))
        if trim_ms > 0:
            trim_samples = int((self.sample_rate * trim_ms) / 1000)
            if trim_samples > 0:
                if audio.size > trim_samples:
                    audio = audio[:-trim_samples]
                else:
                    audio = np.array([], dtype=np.float32)
        return audio, duration

    def abort(self, timeout_sec: float = 3.0) -> bool:
        """Остановить захват и отбросить аудио без сборки финального массива.

        Метод предназначен для shutdown процесса, когда транскрибация уже не
        начнётся. В отличие от :meth:`stop`, он не вызывает ``np.concatenate``
        и поэтому не удваивает пиковую память длинной записи. Идемпотентен и
        сериализован с ``start()``/``stop()`` тем же lifecycle-lock.

        R1: spill-writer закрывается (НЕ discard — файлы остаются на диске,
        это shutdown-путь и следующий старт восстановит аудио).
        """
        with self._lifecycle_lock:
            with self._lock:
                self._is_recording = False
                thread = self._thread

            self._stop_event.set()
            if thread is not None and thread is not threading.current_thread():
                thread.join(timeout=max(0.0, float(timeout_sec)))

            if thread is not None and thread.is_alive():
                logger.warning(
                    "AudioRecorder worker не завершился за %.1f с при abort()",
                    timeout_sec,
                )
                # Handle и буфер нужны для безопасного повторного abort():
                # worker всё ещё может дописать данные после этого возврата.
                # R1: spill тоже не трогаем — воркер может ещё дописывать.
                # NEW-5-доп. (Fable-ревью, третий раунд): симметрично ветке
                # stop() — abort() вызывается НЕ ТОЛЬКО на shutdown, но и из
                # рантайм-компенсации ошибки старта встречи
                # (MeetingSessionService → abort_recording_if_owner) и
                # recovery при её close. Заклин, обнаруженный ЗДЕСЬ, обязан
                # поднимать тот же sticky-флаг — иначе он навсегда
                # классифицируется как DEFERRED_RECORDING вместо
                # DEFERRED_WORKER_HUNG и WakeWordWatchdog молчит вечно
                # (ровно F1-класс, ради которого вся волна).
                with self._lock:
                    self._stop_timed_out = True
                return False

            # Очищаем только после join: worker при авто-лимите может временно
            # держать локальную копию чанков и записать _pending_result перед выходом.
            with self._lock:
                self._chunks = []
                self._chunks_total_samples = 0
                self._pending_result = None
                spill_local = self._spill
                self._spill = None
                if self._thread is thread:
                    self._thread = None
                self._started_at = 0.0
                # NEW-5: join() вернулся, worker больше не жив — этот
                # abort() успешен, даже если ПРЕДЫДУЩИЙ stop() таймаутил.
                self._stop_timed_out = False
            # R1 spill: close() строго вне self._lock (I/O под локом запрещено).
            if spill_local is not None:
                spill_local.close()
            return True

    def set_device(self, device: "int | str | None") -> None:
        """Устанавливает аудиоустройство для следующей записи.

        Валидирует существование устройства при ненулевом значении.
        Изменение вступает в силу при следующем вызове start() — текущая
        запись не прерывается.

        Raises:
            ValueError: если устройство не найдено в списке sounddevice.
        """
        if device is not None and sd is not None:
            try:
                sd.query_devices(device, "input")
            except Exception as exc:
                raise ValueError(
                    f"AudioRecorder: устройство {device!r} не найдено: {exc}"
                ) from exc
        with self._lock:
            self._device = device

    def set_session_max_recording_samples(self, value: "int | None") -> None:
        """Обновить потолок ТЕКУЩЕЙ (уже идущей) сессии записи.

        2026-08-05, Fable HIGH-A: owner записи может смениться БЕЗ нового
        физического start() — R2 promote (dictation→meeting adoption без
        рестарта recorder'а) и его CAS-rollback идут через ОДНУ и ту же
        RecordingCoreService._transition_generation_owner_locked, которая
        вызывает этот сеттер. _worker() читает потолок заново на КАЖДОМ
        чанке (не один раз до цикла), поэтому смена вступает в силу сразу,
        без гонки с уже читающим старое значение воркером.
        """
        with self._lock:
            self._session_max_recording_samples = value

    def get_duration_sec(self) -> float:
        """Возвращает длительность текущей записи в секундах."""
        with self._lock:
            if not self._is_recording:
                return 0.0
            return max(0.0, time.monotonic() - self._started_at)

    def snapshot_audio(self, max_duration_sec: float = 12.0) -> tuple[np.ndarray, float]:
        """Возвращает срез последнего аудио для realtime preview без остановки записи.

        Оптимизация (W1327 F1): обходит чанки с конца и накапливает только нужный
        хвост — не конкатенирует весь буфер (который может быть >200 МБ при 1-часовой
        записи). Сложность O(n) по числу чанков в окне, а не O(N) по всем семплам.
        """
        with self._lock:
            duration = max(0.0, time.monotonic() - self._started_at) if self._is_recording else 0.0
            chunks = list(self._chunks)

        if not chunks:
            return np.array([], dtype=np.float32), duration

        if max_duration_sec <= 0:
            # Весь буфер запрошен — конкатенируем полностью
            audio = np.concatenate(chunks, axis=0).reshape(-1).astype(np.float32)
            return audio, duration

        max_samples = int(self.sample_rate * max_duration_sec)
        if max_samples <= 0:
            return np.array([], dtype=np.float32), duration

        # Обходим чанки с конца, накапливая семплы пока не наберём нужное количество.
        # Это избегает конкатенации 200+ МБ буфера только чтобы взять последние 12 с.
        tail_chunks: list[np.ndarray] = []
        collected = 0
        for chunk in reversed(chunks):
            flat = chunk.reshape(-1)
            tail_chunks.append(flat)
            collected += flat.size
            if collected >= max_samples:
                break

        tail_chunks.reverse()
        audio = np.concatenate(tail_chunks, axis=0).astype(np.float32)
        if audio.size > max_samples:
            audio = audio[-max_samples:]
        return audio, duration

    def snapshot_range(self, from_sec: float, to_sec: float) -> np.ndarray:
        """Срез сырого буфера по диапазону секунд ОТ НАЧАЛА записи.

        Для meeting-аккумулятора (C2a): непересекающиеся чанки по курсору —
        полный транскрипт без дедупа. O(число чанков) на скан + O(диапазона)
        на копирование; полной конкатенации буфера нет (урок snapshot_audio).
        Диапазон за пределами буфера обрезается; вырожденный → пустой массив.
        """
        with self._lock:
            chunks = list(self._chunks)
        return self.materialize_captured_range(chunks, from_sec, to_sec)

    def capture_meeting_chunks(self) -> tuple[float, list[np.ndarray]] | None:
        """Зафиксировать ссылки на фрагменты текущей записи под локом данных."""
        with self._lock:
            if not self._is_recording:
                return None
            duration = max(0.0, time.monotonic() - self._started_at)
            return duration, list(self._chunks)

    def materialize_captured_range(
        self, chunks: list[np.ndarray], from_sec: float, to_sec: float,
    ) -> np.ndarray:
        """Собрать диапазон из сохранённых ссылок вне локов рекордера и Core."""
        if to_sec <= from_sec:
            return np.array([], dtype=np.float32)
        from_sample = max(0, int(from_sec * self.sample_rate))
        to_sample = int(to_sec * self.sample_rate)

        collected: list[np.ndarray] = []
        offset = 0
        for chunk in chunks:
            flat = chunk.reshape(-1)
            chunk_end = offset + flat.size
            if chunk_end <= from_sample:
                offset = chunk_end
                continue
            if offset >= to_sample:
                break
            start = max(0, from_sample - offset)
            end = min(flat.size, to_sample - offset)
            collected.append(flat[start:end])
            offset = chunk_end

        if not collected:
            return np.array([], dtype=np.float32)
        return np.concatenate(collected, axis=0).astype(np.float32)

    def snapshot_rms(self) -> float:
        """Возвращает RMS последнего записанного чанка (0.0-1.0) без остановки записи."""
        with self._lock:
            if not self._is_recording or not self._chunks:
                return 0.0
            last_chunk = self._chunks[-1]
        flat = last_chunk.reshape(-1).astype(np.float32)
        if flat.size == 0:
            return 0.0
        rms = float(np.sqrt(np.mean(flat ** 2)))
        return max(0.0, min(1.0, rms))

    def _worker(self) -> None:
        """Фоновый цикл чтения чанков из микрофона."""
        with self._lock:
            device = self._device
            spill = self._spill
            on_self_stop = self._on_self_stop
        try:
            stream_kwargs: dict = {
                "samplerate": self.sample_rate,
                "channels": self.channels,
                "dtype": "float32",
                "blocksize": self.chunk_size,
            }
            if device is not None:
                stream_kwargs["device"] = device
            with sd.InputStream(**stream_kwargs) as stream:
                last_level_emit_at = 0.0
                starved = False
                while not self._stop_event.is_set():
                    if self._guarded_read_enabled():
                        try:
                            if not wait_for_frames(
                                stream,
                                self.chunk_size,
                                stop_event=self._stop_event,
                                poll_sec=self._read_poll_sec(),
                                starve_sec=self._stream_starve_sec(),
                            ):
                                break  # попросили остановиться
                        except StreamStarved as exc:
                            # §4.5: НЕ переоткрываем (дыра в аудио + рассинхрон
                            # spill). Завершаем запись как max-duration и громко
                            # сообщаем: молчание здесь = владелец диктует в
                            # умерший захват и теряет всё сказанное.
                            logger.error(
                                "AudioRecorder: микрофонный поток перестал "
                                "отдавать кадры (%s) — завершаю запись", exc,
                            )
                            starved = True
                            break
                    data, overflowed = stream.read(self.chunk_size)
                    # 2026-08-13 (дренаж, спека recorder-drain-on-availability):
                    # блокирующее чтение выше забирает РОВНО chunk_size (100мс).
                    # Если планировщик не дал треду процессор дольше — за паузу
                    # накопилось больше, и отставание растёт с каждым циклом;
                    # размер буфера этого не лечит, только отсрочивает. Живой
                    # замер: при голодании 250 и 500мс дренаж даёт 0/12
                    # переполнений против 8-10/12 без него.
                    # Блокирующее чтение СОХРАНЕНО намеренно: отзывчивость на
                    # _stop_event и нагрузка на CPU не меняются (нет опроса).
                    # 🔴 Дренаж включается ТОЛЬКО на настоящем целом: тесты
                    # подделывают поток через MagicMock, у которого
                    # int(read_available) вернул бы 1 и мы прочитали бы фантом.
                    _avail = getattr(stream, "read_available", 0)
                    if isinstance(_avail, (int, np.integer)) and not isinstance(_avail, bool):
                        _extra_frames = int(_avail)
                        if _extra_frames > 0:
                            _extra_data, _extra_of = stream.read(_extra_frames)
                            overflowed = bool(overflowed) or bool(_extra_of)
                            data = np.concatenate([data, _extra_data], axis=0)
                    # PortAudio read может разблокироваться уже после abort().
                    # Такой последний чанк нельзя добавлять или собирать в
                    # pending_result: shutdown требует только отбросить аудио.
                    if self._stop_event.is_set():
                        break
                    if overflowed:
                        logger.warning("Переполнение аудиобуфера во время записи")
                        # F2: считаем переполнения ЭТОЙ записи — RecordingCoreService
                        # ._preview_loop читает overflow_count как сигнал отступить.
                        with self._lock:
                            self._overflow_count += 1
                        self._push_buffer_overflow_error()
                    _max_duration_exceeded = False
                    with self._lock:
                        # 2026-08-05 (Fable HIGH-A): читаем потолок ЗАНОВО на
                        # каждом чанке, а не один раз до цикла — owner записи
                        # может смениться БЕЗ нового start() (R2 promote
                        # dictation→meeting и его CAS-rollback идут через
                        # set_session_max_recording_samples()); разовое
                        # чтение до цикла навсегда заморозило бы старый cap.
                        session_max = self._session_max_recording_samples
                        effective_max_samples = (
                            session_max
                            if session_max is not None
                            else self._max_recording_samples
                        )
                        chunk_samples = data.reshape(-1).size
                        if self._chunks_total_samples + chunk_samples > effective_max_samples:
                            self._is_recording = False
                            logger.warning(
                                "Достигнут лимит длительности записи (%d сек)",
                                effective_max_samples // self.sample_rate,
                                extra={"max_samples": effective_max_samples},
                            )
                            _max_duration_exceeded = True
                            # 2026-08-13: влезающую ЧАСТЬ чанка сохраняем, а не
                            # выбрасываем чанк целиком. Раньше терялось до 100мс
                            # речи на границе; с дренажом (см. выше) чанк может
                            # быть в разы длиннее, и потеря выросла бы вместе с
                            # ним. Обрезка по границе корректна и без дренажа.
                            # 🔴 Срез по КАДРАМ, а не по сэмплам, и без reshape:
                            # _chunks хранит двумерные (frames, channels) массивы,
                            # одномерный хвост сломал бы финальный np.concatenate.
                            _room = effective_max_samples - self._chunks_total_samples
                            _ch = data.shape[1] if data.ndim > 1 else 1
                            _frames_room = _room // max(1, _ch)
                            if _frames_room > 0:
                                _head = data[:_frames_room].copy()
                                self._chunks.append(_head)
                                self._chunks_total_samples += _head.reshape(-1).size
                            # W1670: собрать накопленные чанки в финальный массив и
                            # сохранить в _pending_result, пока держим лок.
                            # Это гарантирует, что stop() вернёт аудио вместо None,
                            # и немедленно освобождает ~880 МБ из _chunks.
                            duration = max(0.0, time.monotonic() - self._started_at)
                            chunks_copy = self._chunks
                            self._chunks = []
                            self._chunks_total_samples = 0
                        else:
                            self._chunks.append(data.copy())
                            self._chunks_total_samples += chunk_samples
                    # R1 spill: строго ВНЕ self._lock (I/O под локом — запретный
                    # класс W1652/F3). Ошибки диска гасятся внутри append().
                    if spill is not None and not _max_duration_exceeded:
                        spill.append(data)
                    # Push error OUTSIDE the lock to avoid lock-order deadlock:
                    # error_bus._lock → event_bus.emit() → SSE callbacks that may
                    # call recorder.is_recording / snapshot_rms (which re-acquire
                    # self._lock). threading.Lock is not re-entrant.
                    if _max_duration_exceeded:
                        # Assemble audio outside the lock (CPU work, no lock needed).
                        if chunks_copy:
                            audio = np.concatenate(chunks_copy, axis=0).reshape(-1).astype(np.float32)
                        else:
                            audio = np.array([], dtype=np.float32)
                        with self._lock:
                            self._pending_result = (audio, duration)
                        # R1: авто-лимит останавливает запись здесь же — закрыть
                        # spill сразу (stop()/abort() уже не увидят этот _spill,
                        # т.к. worker завершится раньше следующего stop() под
                        # тем же lifecycle_lock; файлы остаются для восстановления).
                        if spill is not None:
                            spill.close()
                        self._push_max_duration_error(effective_max_samples)
                        break
                    if self._on_audio_level is not None:
                        now = time.monotonic()
                        if now - last_level_emit_at >= _AUDIO_LEVEL_EMIT_INTERVAL_SEC:
                            last_level_emit_at = now
                            flat = data.reshape(-1).astype(np.float32)
                            rms = float(np.sqrt(np.mean(flat ** 2))) if flat.size > 0 else 0.0
                            rms_clamped = max(0.0, min(1.0, rms))
                            try:
                                self._on_audio_level(rms_clamped)
                            except Exception:
                                logger.debug("Ошибка в on_audio_level callback", exc_info=True)

            if starved:
                # §4.5: финализируем как max-duration — накопленное аудио
                # обязано дойти до пользователя, spill закрыт, ошибка громкая.
                with self._lock:
                    chunks = list(self._chunks)
                if chunks:
                    audio = np.concatenate(chunks, axis=0)
                    duration = len(audio) / float(self.sample_rate)
                else:
                    audio = np.array([], dtype=np.float32)
                    duration = 0.0
                with self._lock:
                    self._pending_result = (audio, duration)
                if spill is not None:
                    spill.close()
                self._push_capture_starved_error()
        except Exception:
            logger.exception("Ошибка в потоке аудиозаписи")
        finally:
            with self._lock:
                self._is_recording = False
            # Stop-event взводят только stop()/abort()/откат start(): без него
            # захват закончился сам. Новый start() не очистит событие, пока этот
            # поток жив, поэтому чтение относится именно к этой записи.
            if on_self_stop is not None and not self._stop_event.is_set():
                self._deliver_self_stop(on_self_stop)

    def _deliver_self_stop(self, callback: "Callable[[], None]") -> None:
        """Вызвать ``callback`` из отдельного потока после выхода worker-а.

        Зовётся самим worker-ом последним действием и не ждёт получателя: тот
        вправе брать свои локи, под которыми другой поток сейчас делает
        join() этого worker-а. Никогда не бросает.
        """
        worker = threading.current_thread()

        def _deliver() -> None:
            worker.join()
            try:
                callback()
            except Exception:
                logger.exception("AudioRecorder: callback самоостановки упал")

        try:
            threading.Thread(
                target=_deliver, daemon=True, name="recorder-self-stop",
            ).start()
        except Exception:
            # Поколение подберёт следующий start (прежний ленивый путь).
            logger.exception("AudioRecorder: поток самоостановки не запущен")

    def _guarded_read_enabled(self) -> bool:
        """Killswitch guarded read (спека §9): False → прежний блокирующий путь."""
        try:
            return bool(self._settings_get("audio_guarded_read_enabled", True))
        except Exception:
            return True

    def _read_poll_sec(self) -> float:
        try:
            return float(self._settings_get("audio_read_poll_sec", DEFAULT_POLL_SEC))
        except Exception:
            return DEFAULT_POLL_SEC

    def _stream_starve_sec(self) -> float:
        try:
            return float(self._settings_get("audio_stream_starve_sec", DEFAULT_STARVE_SEC))
        except Exception:
            return DEFAULT_STARVE_SEC

    def _push_capture_starved_error(self) -> None:
        """Громкий сигнал «микрофонный поток умер». Никогда не бросает.

        Вызывается ПОСЛЕ освобождения self._lock — тот же анти-дедлок контракт,
        что у _push_max_duration_error (W1652 F3).
        """
        error_bus = getattr(self, "_error_bus", None)
        if error_bus is None:
            return
        try:
            from datetime import datetime, timezone

            from backend.error_bus import KrabError
            from backend.error_codes import ERROR_REGISTRY

            entry = ERROR_REGISTRY.get("audio.capture_starved", {})
            error_bus.push(KrabError(
                severity=entry.get("severity", "error"),
                component="audio",
                code="audio.capture_starved",
                message_user=entry.get(
                    "user_msg_ru",
                    "Микрофон перестал передавать звук — запись остановлена",
                ),
                message_debug="PortAudio stream stopped delivering frames",
                timestamp=datetime.now(timezone.utc),
                context={"starve_sec": self._stream_starve_sec()},
                actionable=False,
                action_id=None,
            ))
        except Exception:
            logger.exception("AudioRecorder: push audio.capture_starved упал")

    def _push_max_duration_error(self, max_samples: int) -> None:
        """Push audio.max_duration_reached to error bus. Never raises.

        W1652 (F3 fix): вызывается из _worker ПОСЛЕ освобождения self._lock во избежание
        deadlock: error_bus._lock → event_bus.emit() → SSE callback → recorder.is_recording.

        ``max_samples`` — 2026-08-05: эффективный потолок ЭТОЙ сессии
        (per-session override или конструкторный дефолт), а не всегда
        конструкторный — иначе сообщение врало бы про фактически применённый
        лимит для diction/quick_capture записей.
        """
        error_bus = getattr(self, "_error_bus", None)
        if error_bus is None:
            return
        try:
            from backend.error_bus import KrabError
            from datetime import datetime, timezone
            max_hours = max_samples // (self.sample_rate * 3600)
            max_minutes = max_samples // (self.sample_rate * 60)
            # 2026-08-05 LOW-C (Fable): per-session dictation-потолок теперь
            # обычно < 1ч (45 мин дефолт) — "(0 ч)" вводил в заблуждение.
            duration_label = f"{max_hours} ч" if max_hours >= 1 else f"{max_minutes} мин"
            err = KrabError(
                severity="warn",
                component="audio",
                code="audio.max_duration_reached",
                message_user=f"Запись превысила максимальную длительность ({duration_label}) и была автоматически остановлена",
                message_debug=f"max_recording_samples={max_samples} exceeded",
                timestamp=datetime.now(timezone.utc),
                context={
                    "max_samples": max_samples,
                    "max_hours": max_hours,
                    "max_minutes": max_minutes,
                },
                actionable=False,
                action_id=None,
            )
            error_bus.push(err)
        except Exception:
            logger.exception("AudioRecorder: error_bus.push (max_duration_reached) failed")

    def _push_buffer_overflow_error(self) -> None:
        """Push audio.buffer_overflow to error bus. Never raises.

        Wave 60: late-injected _error_bus attribute (set by BackendService).
        The error_codes registry has dedupe_seconds=5 so spam is suppressed.
        """
        error_bus = getattr(self, "_error_bus", None)
        if error_bus is None:
            return
        try:
            from backend.error_bus import KrabError
            from backend.error_codes import ERROR_REGISTRY
            from datetime import datetime, timezone
            entry = ERROR_REGISTRY.get("audio.buffer_overflow", {})
            err = KrabError(
                severity=entry.get("severity", "warn"),
                component="audio",
                code="audio.buffer_overflow",
                message_user=entry.get("user_msg_ru", "Аудиобуфер переполнен"),
                message_debug="sounddevice stream.read overflowed=True",
                timestamp=datetime.now(timezone.utc),
                context={},
                actionable=entry.get("actionable", False),
                action_id=entry.get("action_id"),
            )
            error_bus.push(err)
        except Exception:
            logger.exception("AudioRecorder: error_bus.push failed")
