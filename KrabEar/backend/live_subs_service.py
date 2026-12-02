"""LiveSubsService — потоковый STT + перевод для живых субтитров (Sprint 2B).

Принимает audio-чанки (base64 PCM 16 kHz mono), аккумулирует в буфере
и выполняет flush при накоплении ≥3 секунд или при is_final=True.
После flush: Whisper STT → translate → emit live_subs.result через EventBus.

F3 (2026-08-12, backpressure): `ingest()` НИКОГДА не выполняет STT инлайн —
живой инцидент показал, что синхронный flush в IPC-треде при 2x-темпе видео
вешал handle_request на 180с (backstop-таймаут) на КАЖДЫЙ чанк, сжигая
коннект-слоты и деградируя весь бэкенд. Вместо этого ingest() снимает
снапшот буфера под локом и кладёт его в слот размера 1 фонового воркера —
"последний выигрывает": субтитры эфемерны, свежее окно важнее отставшего.
Единственное исключение — is_final (пользователь остановил захват и ждёт
последний кусок): здесь ingest()/stop() синхронно ждут воркер, но с явным
таймаутом, а не бесконечно.
"""

from __future__ import annotations

import base64
import logging
import threading
import time
from typing import Any, Callable, TYPE_CHECKING

import numpy as np

from backend.activity_diagnostics import mark_live_audio
from backend.event_bus import bus as event_bus
from backend.strict_bool import parse_bool
from contracts.live_subs_events import LiveSubsResult
from contracts.registry import EventType
from core.utils import is_likely_repetition_loop
from core import stt_budget

if TYPE_CHECKING:
    from backend.transcriber import Transcriber
    from backend.translator import Translator

logger = logging.getLogger("KrabEar.Backend.LiveSubsService")

# Размер буфера (в секундах), при достижении которого происходит авто-flush.
_FLUSH_THRESHOLD_SEC = 3.0

# Абсолютный потолок буфера (в сэмплах) — 1 минута при 16 kHz.
# Защита от OOM: sample_rate приходит от клиента (handle_ingest) и контролируется
# атакующим. Огромный sample_rate делает buffer_sec≈0 навсегда → flush по
# порогу _FLUSH_THRESHOLD_SEC никогда не срабатывает → буфер растёт без границ.
# Этот потолок форсирует flush независимо от sample_rate. См. W1770 HIGH.
_MAX_BUFFER_SAMPLES = 16000 * 60

# KE05A-07: ОДИН чанк ограничен двумя потолками буфера (int16 → 2 байта/сэмпл). Чанк чуть
# больше потолка по-прежнему допустим и форсирует flush; проверка — ДО декодирования, иначе
# огромный чанк раздувает память раньше, чем сработает потолок буфера.
_MAX_CHUNK_BYTES = _MAX_BUFFER_SAMPLES * 2 * 2

# Допустимый диапазон частоты дискретизации (Гц). Значения вне диапазона
# (включая отрицательные/огромные) клампятся в handle_ingest со структурным
# warning — нельзя доверять полю sample_rate из IPC-запроса.
_MIN_SAMPLE_RATE = 8000
_MAX_SAMPLE_RATE = 192000

# F3: сколько ждать фоновый воркер СИНХРОННО в is_final/stop() до того, как
# сдаться и вернуть flush_timeout. STT обычно занимает несколько секунд —
# таймаут даёт щедрый запас на загруженной машине, но остаётся далеко от
# 180с IPC-backstop'а, который уронил бэкенд в живом инциденте 2026-08-12.
_FINAL_FLUSH_TIMEOUT_SEC = 15.0

# F3: таймаут join() при остановке воркера (stop()/reset()/close()). daemon=True
# не требует join для завершения процесса — это best-effort, чтобы не оставить
# двух живых воркеров после быстрого рестарта сессии (см. _worker_loop).
_WORKER_JOIN_TIMEOUT_SEC = 2.0

# F3: период пробуждения воркера в холостом ожидании — ограничивает, насколько
# быстро stop_event будет замечен, даже если notify каким-то образом потерялся.
_WORKER_POLL_SEC = 1.0


class LiveSubsService:
    """Буферизация и обработка потоковых аудио-чанков для живых субтитров."""

    def __init__(
        self,
        transcriber: "Transcriber",
        translator: "Translator",
        settings_get: Callable[[str, Any], Any] | None = None,
        stt_acquire: Callable[[float], bool] | None = None,
        stt_release: Callable[[], None] | None = None,
        read_capture_epoch: Callable[[], str | None] | None = None,
    ) -> None:
        self._transcriber = transcriber
        self._translator = translator
        self._settings_get: Callable[[str, Any], Any] = settings_get or (lambda k, d: d)
        self._read_capture_epoch = read_capture_epoch
        # Владелец поколения, включая окно после снятия с буфера.
        self._capture_epoch: str | None = None
        # P0e: REST /v1/stream делит MLX с POST /v1/stt/transcribe в том же PID.
        # IPC BackendService эти колбэки не передаёт (другой процесс) — default None.
        self._stt_acquire = stt_acquire
        self._stt_release = stt_release
        self._lock = threading.RLock()
        self._buffer: list[np.ndarray] = []
        self._buffer_samples: int = 0
        # K17-2 (L01): частота и целевой язык ПОСЛЕДНЕГО непустого чанка сессии —
        # нужны stop(), чтобы хвост буфера ушёл в STT с той же частотой и тем же
        # переводом, что и обычные окна (Swift шлёт нативные 48 кГц).
        self._buffer_sample_rate: int | None = None
        self._buffer_target_lang: str | None = None
        self._session_start: float = time.monotonic()

        # F3: фоновый flush-воркер + слот "последний выигрывает" (backpressure).
        # _worker_start_lock сериализует старт/стоп воркера (отдельно от
        # _worker_cond, который защищает pending/completed-состояние) —
        # исключает двойной спавн при конкурентных ingest() (double-checked
        # locking, тот же паттерн, что и lazy-load STT-адаптеров).
        self._worker_start_lock = threading.Lock()
        self._worker_cond = threading.Condition()
        # Отдельный reentrant gate линеаризует reset с доставкой. Buffer/worker
        # locks никогда не удерживаются во время внешнего event callback.
        self._delivery_lock = threading.RLock()
        self._generation = 0
        self._invalidated_seq = 0
        self._processing = False
        self._closed = False
        self._worker_thread: threading.Thread | None = None
        # Экземпляр Event, захваченный ТЕКУЩИМ потоком воркера — см. _worker_loop
        # про то, почему это не общий на сервис флаг.
        self._worker_stop_event: threading.Event | None = None
        self._pending_window: dict[str, Any] | None = None
        self._pending_seq: int = 0
        self._completed_seq: int = 0
        self._completed_result: dict[str, Any] | None = None
        self._dropped_windows: int = 0
        # Лог дропа — один раз на эпизод (серию подряд идущих дропов), а не на
        # каждый: под нагрузкой это устроило бы тот же лог-шторм, что и сам
        # инцидент. Сбрасывается, когда сабмит застаёт слот пустым (воркер
        # догнал очередь).
        self._drop_episode_logged: bool = False

    # ── public API ────────────────────────────────────────────────────────────

    @property
    def dropped_windows(self) -> int:
        """Сколько окон дропнуто слотом воркера с момента создания сервиса (F3, наблюдаемость)."""
        with self._worker_cond:
            return self._dropped_windows

    def ingest(
        self,
        audio_bytes: bytes,
        sample_rate: int,
        target_lang: str,
        is_final: bool,
        *,
        generation: int | None = None,
        capture_epoch: str | None = None,
    ) -> dict[str, Any] | None:
        """Добавляет чанк в буфер; при необходимости планирует flush.

        F3: STT НИКОГДА не выполняется в этом треде. При достижении порога
        снапшот буфера снимается под локом и уходит в фоновый воркер через
        слот размера 1 — метод возвращается немедленно. Единственное
        исключение — is_final=True: вызывающий (пользователь остановил
        захват) ждёт последний кусок синхронно, но с явным таймаутом
        (_FINAL_FLUSH_TIMEOUT_SEC), а не бесконечно.

        Returns:
            None — буфер ещё не достиг порога, ИЛИ (только при is_final=True)
                финальный flush не успел завершиться за таймаут.
            dict — результат финального flush либо причина отказа IPC при
                смене политики между проверкой запроса и записью в буфер.
        """
        # sample_rate приходит от клиента. WS /v1/stream вызывает ingest() НАПРЯМУЮ,
        # минуя handle_ingest-санитайзер, поэтому клампим ЗДЕСЬ — в общей точке обоих
        # путей (IPC + WS). Крошечный sample_rate иначе даёт resample_poly ~16000×
        # upsample в _process_window → попытка аллокации десятков GB → OOM/swap-thrash (W1771 HIGH).
        if generation is None:
            if self._read_capture_epoch is not None:
                capture_epoch = self._read_capture_epoch()
            generation, denial = self._admit_ingest(capture_epoch)
            if denial is not None:
                self._reject_ingest(denial)
                return {"text": "", "translation": None} if is_final else None
        sample_rate = self._sanitize_sample_rate(sample_rate)
        if len(audio_bytes) > _MAX_CHUNK_BYTES:
            raise ValueError(f"audio chunk too large: {len(audio_bytes)} bytes > {_MAX_CHUNK_BYTES}")
        audio_array = self._decode_audio(audio_bytes, sample_rate)
        if audio_array.size:
            mark_live_audio()
        # Под локом — ТОЛЬКО мутация буфера, решение о flush и снапшот+сброс.
        # Сам STT (несколько секунд) НИКОГДА не выполняется под этим локом —
        # ни здесь, ни где-либо ещё (F3): он живёт исключительно в фоновом
        # воркере, вне self._lock и вне IPC-тредов.
        with self._lock:
            if self._closed:
                raise RuntimeError("LiveSubsService is closed")
            denial = self._capture_denial(capture_epoch)
            if denial is not None:
                return {"reason": denial}
            if generation != self._generation:
                return None
            # K17-2 (L06): пустой чанк в буфер не кладём — иначе список растёт без
            # предела (порог по сэмплам не срабатывает). Не-финальный пустой чанк
            # ничего не меняет и flush не планирует (его «чужая» частота исказила бы
            # buffer_sec). is_final с пустым чанком идёт дальше: ему нужен flush
            # накопленного (или пустой ответ) — с частотой/языком самой сессии.
            if audio_array.size == 0:
                if not is_final:
                    return None
                sample_rate = self._buffer_sample_rate or sample_rate
                target_lang = self._buffer_target_lang or target_lang
            else:
                self._buffer.append(audio_array)
                self._buffer_samples += len(audio_array)
                self._buffer_sample_rate = sample_rate
                self._buffer_target_lang = target_lang
            buffer_sec = self._buffer_samples / max(sample_rate, 1)
            # Потолок _MAX_BUFFER_SAMPLES форсирует flush даже если sample_rate
            # настолько велик, что buffer_sec никогда не достигнет порога (OOM-защита).
            over_cap = self._buffer_samples >= _MAX_BUFFER_SAMPLES
            should_flush = is_final or buffer_sec >= _FLUSH_THRESHOLD_SEC or over_cap
            if over_cap and not (is_final or buffer_sec >= _FLUSH_THRESHOLD_SEC):
                logger.warning(
                    "LiveSubsService: буфер достиг потолка — форсирую flush",
                    extra={
                        "buffer_samples": self._buffer_samples,
                        "max_buffer_samples": _MAX_BUFFER_SAMPLES,
                        "sample_rate": sample_rate,
                    },
                )
            if not should_flush:
                return None
            start_ts = self._session_start
            end_ts = time.monotonic()
            audio = (
                np.concatenate(self._buffer).astype(np.float32)
                if self._buffer_samples > 0
                else np.empty(0, dtype=np.float32)
            )
            self._reset()

        # Живой инцидент 2026-08-12: is_final форсирует flush безусловно, и если
        # буфер к этому моменту уже опустошён автофлашем (или чанк пришёл
        # пустым), снапшот получается нулевой длины. Такое окно доезжало до STT
        # и роняло GigaAM на WAV без фреймов — распознавать в нём нечего,
        # поэтому воркер его вообще не видит.
        #
        # is_final отвечает ПУСТЫМ результатом, а не None: None по контракту
        # handle_ingest означает «воркер не успел за таймаут» (status=stopped,
        # reason=flush_timeout) — выдавать этот диагноз там, где просто нечего
        # распознавать, значит подменить один ложный сигнал другим.
        if audio.size == 0:
            logger.debug(
                "LiveSubsService: пустой снапшот буфера (is_final=%s) — окно не сабмитим",
                is_final,
            )
            return {"text": "", "translation": None} if is_final else None

        # Лок отпущен — дальше только сабмит снапшота в фоновый воркер (F3).
        seq = self._submit_window(
            audio=audio,
            sample_rate=sample_rate,
            target_lang=target_lang,
            start_ts=start_ts,
            end_ts=end_ts,
            generation=generation,
            capture_epoch=capture_epoch,
        )
        if not is_final:
            # Немедленный возврат — обычный путь. Результат (если/когда воркер
            # его посчитает) уйдёт наружу только через EventBus (live_subs.result).
            return None

        result = self._await_completion(seq, timeout=_FINAL_FLUSH_TIMEOUT_SEC)
        denial = self._capture_denial(capture_epoch)
        if denial is not None:
            return {"reason": denial}
        if result is None:
            logger.warning(
                "LiveSubsService: is_final flush не успел за %.1fс — воркер занят/завис",
                _FINAL_FLUSH_TIMEOUT_SEC,
            )
        return result

    def stop(self, *, expected_epoch: str | None = None) -> dict[str, Any]:
        """Flush оставшегося буфера и сброс сессии с reusable worker.

        Если privacy_mode_enabled=True — буфер сбрасывается БЕЗ транскрипции
        и эмиссии событий (аудио, накопленное до переключения режима, не утекает).

        F3: финальный flush синхронный (пользователь ждёт последний кусок), но
        ограничен _FINAL_FLUSH_TIMEOUT_SEC — истёк таймаут → возвращаем
        {"status": "stopped", "flushed": False, "reason": "flush_timeout"},
        а не виснем на неопределённое время.
        """
        with self._lock:
            if self._stop_epoch_is_stale(expected_epoch):
                return {"status": "stopped", "flushed": False, "reason": "stale_capture_policy"}
            generation = self._generation
            capture_epoch = self._capture_epoch
            privacy_active = not self._permit_current(capture_epoch)
            tail_sample_rate, tail_target_lang = 16000, "off"
            if privacy_active:
                self._reset()
                has_data = False
                audio = None
                start_ts = end_ts = 0.0
            else:
                # Ориентируемся на количество сэмплов, а не на bool(self._buffer):
                # иначе в воркер уйдёт окно нулевой длины (тот же гард в ingest();
                # пустые чанки с K17-2 в буфер не попадают, но гард оставлен).
                has_data = self._buffer_samples > 0
                tail_sample_rate = self._buffer_sample_rate or 16000
                tail_target_lang = self._buffer_target_lang or "off"
                if has_data:
                    start_ts = self._session_start
                    end_ts = time.monotonic()
                    audio = np.concatenate(self._buffer).astype(np.float32)
                else:
                    audio = None
                    start_ts = end_ts = 0.0
                self._reset()

        if privacy_active:
            # Privacy fail-safe: сессия завершена под privacy_mode — не даём
            # уже засабмиченному ДО переключения режима окну (если такое есть)
            # доехать до STT/emit. Та же логика, что и в _process_window/reset().
            self._discard_pending_window(expected_generation=generation)
            return {"status": "stopped", "flushed": False, "skipped": True,
                    "reason": "privacy_mode_active"}

        if not has_data:
            self._discard_pending_window(expected_generation=generation)
            return {"status": "stopped", "flushed": False}

        seq = self._submit_window(
            audio=audio, sample_rate=tail_sample_rate, target_lang=tail_target_lang,
            start_ts=start_ts, end_ts=end_ts,
            generation=generation,
            capture_epoch=capture_epoch,
        )
        result = self._await_completion(seq, timeout=_FINAL_FLUSH_TIMEOUT_SEC)
        if result is None:
            self._discard_pending_window(expected_generation=generation)
        if result is None:
            logger.warning(
                "LiveSubsService: финальный flush в stop() не успел за %.1fс",
                _FINAL_FLUSH_TIMEOUT_SEC,
            )
            return {"status": "stopped", "flushed": False, "reason": "flush_timeout"}
        return {"status": "stopped", "flushed": True}

    def buffer_duration_sec(self, sample_rate: int = 16000) -> float:
        """Текущая длительность буфера в секундах."""
        with self._lock:
            return self._buffer_samples / max(sample_rate, 1)

    def wait_until_idle(self, timeout: float = 2.0) -> bool:
        """Блокирует, пока фоновый воркер не обработает все засабмиченные окна.

        F3: детерминированная точка синхронизации для тестов и диагностики —
        замена time.sleep() при проверке асинхронного flush. Возвращает True,
        если воркер догнал очередь (слот пуст, последнее засабмиченное окно
        обработано) до истечения timeout, иначе False.
        """
        deadline = time.monotonic() + timeout
        with self._worker_cond:
            while not (not self._processing and self._pending_window is None and self._completed_seq >= self._pending_seq):
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return False
                self._worker_cond.wait(timeout=remaining)
            return True

    def _permit_current(self, capture_epoch: str | None) -> bool:
        if self._read_capture_epoch is None:  # Локальный WS-владелец проверяет собственные настройки.
            return self._settings_get("privacy_mode_enabled", False) is False
        return capture_epoch is not None and self._read_capture_epoch() == capture_epoch

    def _capture_denial(self, capture_epoch: str | None) -> str | None:
        if self._read_capture_epoch is None:
            return None if self._permit_current(None) else "privacy_mode_active"
        current = self._read_capture_epoch()
        if current is None:
            return "privacy_mode_active"
        return None if capture_epoch == current else "stale_capture_policy"

    def _admit_ingest(self, capture_epoch: str | None) -> tuple[int, str | None]:
        with self._lock:
            denial = self._capture_denial(capture_epoch)
            if denial is not None or self._capture_epoch == capture_epoch:
                return self._generation, denial
        # Новый владелец отзывает и PCM, и уже снятые окна предыдущей эпохи.
        with self._delivery_lock, self._lock:
            denial = self._capture_denial(capture_epoch)
            if denial is None and self._capture_epoch != capture_epoch:
                self.reset()
                self._capture_epoch = capture_epoch
            return self._generation, denial

    def _reject_ingest(self, reason: str) -> dict[str, Any]:
        if reason == "privacy_mode_active":
            # Пока запрос ждал лок, другой захват мог получить новое разрешение.
            with self._delivery_lock, self._lock:
                if self._capture_denial(None) == "privacy_mode_active":
                    self.reset()
        return {"ok": True, "skipped": True, "reason": reason}

    def _stop_epoch_is_stale(self, epoch: str | None) -> bool:
        if epoch is None or self._read_capture_epoch is None:
            return False
        current = self._read_capture_epoch()
        # При полном запрете сброс безопасен даже для уже отозванного захвата.
        return current is not None and current != epoch

    def on_settings_saved(self, old: dict, new: dict) -> None:
        """Отзыв PCM принадлежит серверу и не зависит от доставки stop по IPC."""
        if new.get("privacy_mode_enabled") is False:
            return
        with self._delivery_lock, self._lock:
            # После быстрого ON→OFF новый владелец уже мог принять PCM.
            if self._read_capture_epoch is None or not self._permit_current(self._capture_epoch):
                self.reset()

    def reset(self) -> None:
        """Очищает буфер БЕЗ транскрипции и эмиссии событий (под локом).

        Публичная точка для privacy-purge: handle_purge_all_data вызывает её,
        чтобы накопленное system-audio было стёрто немедленно, не пройдя через
        STT/EventBus. Отличается от stop(): никакого flush, никаких событий.

        Инвалидирует старое поколение, включая уже выполняемый STT/перевод.
        Один idle daemon остаётся reusable до close(); обработанное окно и
        его текст не удерживаются в стеке. Это не подтверждение STT-drain:
        уже выполняемый нативный вызов отменить синхронно невозможно.
        """
        with self._delivery_lock:
            with self._lock:
                self._reset()
                self._discard_pending_window()
        # Занятый worker остаётся единственным владельцем STT и после
        # возврата старого вызова сможет обработать окно новой сессии.
        # Не останавливаем reusable worker: exit между ensure и enqueue
        # иначе мог бы оставить новое принятое окно без потребителя.

    def close(self) -> bool:
        """Терминально закрывает приём, отменяет хвост и bounded-join worker.

        False означает живой retained worker, True — подтверждённое завершение.

        Идемпотентен — безопасно вызывать несколько раз. Тот же паттерн, что и
        другие daemon-треды сервиса (DiskSpaceMonitor/RecapScheduler/
        WakeWordWatchdog) в BackendService.close(): без явного join() поток мог
        бы залогировать уже после начала teardown интерпретатора в CI
        (feedback_backendservice_teardown_ci.md).
        """
        with self._delivery_lock:
            with self._lock:
                self._closed = True
                self._reset()
                self._discard_pending_window()
        return self._stop_worker()

    # ── IPC handlers ──────────────────────────────────────────────────────────

    def handle_ingest(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC handler: live_subs_ingest."""
        capture_epoch = params.get("live_subs_policy_epoch") if self._read_capture_epoch is not None else None
        generation, denial = self._admit_ingest(capture_epoch)
        if denial is not None:
            return self._reject_ingest(denial)

        audio_b64 = params.get("audio_chunk", "")
        target_lang = str(params.get("target_lang", "off"))
        sample_rate = self._sanitize_sample_rate(params.get("sample_rate", 16000))
        # KE05A-18: bool("false") is True — строки разбираем строго.
        is_final = parse_bool(params.get("is_final", False), False)

        # Размер base64 проверяем ДО декодирования: 4 символа → 3 байта (+ запас на padding).
        if len(str(audio_b64)) > (_MAX_CHUNK_BYTES * 4) // 3 + 16:
            raise ValueError("audio_chunk: payload too large")
        try:
            # validate=True: мусор вне алфавита base64 не принимается молча; переносы строк
            # и пробелы (обёрнутый base64) убираем заранее.
            audio_bytes = base64.b64decode("".join(str(audio_b64).split()), validate=True)
        except Exception as exc:
            raise ValueError(f"audio_chunk: invalid base64: {exc}") from exc

        result = self.ingest(
            audio_bytes=audio_bytes,
            sample_rate=sample_rate,
            target_lang=target_lang,
            is_final=is_final,
            generation=generation,
            capture_epoch=capture_epoch,
        )
        if result is not None and "reason" in result:
            return self._reject_ingest(result["reason"])

        buf_sec = self.buffer_duration_sec(sample_rate)
        if result is not None:
            return {
                "status": "flushed",
                "buffer_duration_sec": buf_sec,
                "text": result.get("text"),
                "translation": result.get("translation"),
            }
        if is_final:
            # F3: финальный flush был отправлен в воркер, но не успел завершиться
            # за таймаут — тишина лучше зависшего IPC-хендлера (живой инцидент
            # 2026-08-12: синхронный flush на КАЖДЫЙ чанк ронял весь бэкенд).
            # Явный статус вместо неотличимого от "accepted" молчания.
            return {
                "status": "stopped",
                "flushed": False,
                "reason": "flush_timeout",
                "buffer_duration_sec": buf_sec,
            }
        return {"status": "accepted", "buffer_duration_sec": buf_sec}

    def handle_stop(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC handler: live_subs_stop."""
        epoch = params.get("live_subs_policy_epoch")
        if params.get("discard") is True:
            with self._delivery_lock, self._lock:
                if self._stop_epoch_is_stale(epoch):
                    return {"status": "stopped", "flushed": False, "reason": "stale_capture_policy"}
                self.reset()
            return {"status": "stopped", "flushed": False, "discarded": True}
        return self.stop(expected_epoch=epoch)

    # ── internals: backpressure worker (F3) ──────────────────────────────────

    def _ensure_worker_started(self) -> None:
        """Лениво стартует фоновый flush-воркер (double-checked locking).

        Тот же паттерн, что и lazy-load у STT-адаптеров (_load_lock, см.
        CLAUDE.md): проверка без лока → лок → повторная проверка — иначе два
        конкурентных ingest() могут заспавнить два воркера одновременно.
        """
        if self._worker_thread is not None and self._worker_thread.is_alive():
            return
        with self._worker_start_lock:
            with self._lock:
                if self._closed:
                    return
            if self._worker_thread is not None and self._worker_thread.is_alive():
                return
            stop_event = threading.Event()
            thread = threading.Thread(
                target=self._worker_loop,
                args=(stop_event,),
                name="LiveSubsFlushWorker",
                daemon=True,
            )
            self._worker_stop_event = stop_event
            self._worker_thread = thread
            thread.start()

    def _worker_loop(self, stop_event: threading.Event) -> None:
        """Тело фонового воркера: STT/translate/emit выполняются здесь, полностью
        вне IPC-тредов и вне self._lock.

        stop_event — экземпляр, захваченный ИМЕННО этим потоком (а не общий на
        сервис флаг): при рестарте воркера (новая сессия после stop()/reset())
        новый поток получает СВОЙ собственный Event. Если бы флаг был общим —
        clear() для новой сессии тихо реанимировал бы старый, ещё не успевший
        выйти поток вместо того, чтобы дать ему корректно завершиться.
        """
        while not stop_event.is_set():
            with self._worker_cond:
                while self._pending_window is None and not stop_event.is_set():
                    self._worker_cond.wait(timeout=_WORKER_POLL_SEC)
                window = self._pending_window
                self._pending_window = None
                self._processing = window is not None
            if window is None:
                continue
            try:
                result = self._process_window(window)
            except Exception:
                # Fail-safe (F3): исключение внутри STT/translate/emit не должно
                # убивать воркер молча — следующий ingest() иначе ждал бы полный
                # _FINAL_FLUSH_TIMEOUT_SEC впустую перед self-heal рестартом.
                logger.exception("LiveSubsService: фоновый flush упал с исключением")
                result = {"text": "", "translation": None}
            with self._worker_cond:
                self._processing = False
                if window.get("generation", self._generation) == self._generation:
                    self._completed_seq = window["seq"]
                    self._completed_result = result
                self._worker_cond.notify_all()
            # После purge отменённое аудио/текст не остаются в стеке idle worker.
            del window, result

    def _stop_worker(self) -> bool:
        """Останавливает текущий воркер (если запущен) и джойнит с таймаутом.

        daemon=True не блокирует завершение процесса сам по себе, но не
        джойнить вовсе — значит рисковать двумя одновременно живыми воркерами
        после быстрого рестарта сессии (см. _worker_loop). join с таймаутом —
        best-effort: если воркер завис внутри transcribe() дольше
        _WORKER_JOIN_TIMEOUT_SEC, поток остаётся daemon'ом и завершится сам,
        когда (если) STT когда-нибудь вернётся — не блокируем вызывающего.
        """
        with self._worker_start_lock:
            thread = self._worker_thread
            stop_event = self._worker_stop_event
            if thread is None or stop_event is None:
                return True
            with self._worker_cond:
                stop_event.set()
                self._worker_cond.notify_all()
        # Не держим start lock во время join: callback может вызвать reset.
        if thread is threading.current_thread():
            return False
        thread.join(timeout=_WORKER_JOIN_TIMEOUT_SEC)
        with self._worker_start_lock:
            if thread.is_alive():
                logger.warning(
                    "LiveSubsService: воркер не завершился за %.1fс при остановке — "
                    "оставлен daemon-потоком",
                    _WORKER_JOIN_TIMEOUT_SEC,
                )
                return False
            if self._worker_thread is thread:
                self._worker_thread = None
                self._worker_stop_event = None
            return True

    def _submit_window(
        self,
        audio: np.ndarray,
        sample_rate: int,
        target_lang: str,
        start_ts: float,
        end_ts: float,
        generation: int | None = None,
        capture_epoch: str | None = None,
    ) -> int:
        """Кладёт снапшот в слот воркера (размер 1, последний выигрывает).

        Если слот уже занят необработанным окном — оно ДРОПАЕТСЯ: субтитры
        эфемерны, показать свежее окно правильнее, чем тащить отставшее.
        dropped_windows считает дропы для наблюдаемости; warning логируется
        один раз на эпизод (серию подряд идущих дропов), а не на каждый —
        иначе лог-шторм воспроизвёл бы тот же паттерн, что и живой инцидент.
        """
        with self._worker_cond:
            if generation is not None and generation != self._generation:
                return self._invalidated_seq
        self._ensure_worker_started()
        with self._worker_cond:
            if generation is not None and generation != self._generation:
                return self._invalidated_seq
            self._pending_seq += 1
            seq = self._pending_seq
            if self._pending_window is not None:
                self._dropped_windows += 1
                if not self._drop_episode_logged:
                    logger.warning(
                        "LiveSubsService: воркер не успевает — окно дропнуто (backpressure)",
                        extra={"dropped_windows": self._dropped_windows},
                    )
                    self._drop_episode_logged = True
            else:
                self._drop_episode_logged = False
            self._pending_window = {
                "seq": seq,
                "generation": self._generation,
                "capture_epoch": capture_epoch,
                "audio": audio,
                "sample_rate": sample_rate,
                "target_lang": target_lang,
                "start_ts": start_ts,
                "end_ts": end_ts,
            }
            self._worker_cond.notify_all()
        return seq

    def _await_completion(self, seq: int, timeout: float) -> dict[str, Any] | None:
        """Ждёт результат данного окна до таймаута или вытеснения.

        Используется ТОЛЬКО синхронными путями (is_final через ingest(), stop()).
        Обычный (не финальный) путь никогда не ждёт воркер — возвращается сразу.
        """
        deadline = time.monotonic() + timeout
        with self._worker_cond:
            while self._completed_seq < seq:
                if seq <= self._invalidated_seq:
                    return None
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return None
                self._worker_cond.wait(timeout=remaining)
            if seq <= self._invalidated_seq or seq != self._completed_seq:
                return None
            return self._completed_result

    def _discard_pending_window(self, expected_generation: int | None = None) -> None:
        """Выкидывает окно из слота БЕЗ обработки.

        Используется reset()/stop()-под-privacy/close() — окно, засабмиченное
        до явного сброса состояния, не должно доехать до STT/emit.
        """
        with self._delivery_lock:
            with self._lock:
                with self._worker_cond:
                    if expected_generation is not None and expected_generation != self._generation:
                        return
                    self._generation += 1
                    self._invalidated_seq = self._pending_seq
                    self._completed_seq = self._pending_seq
                    self._completed_result = None
                    self._pending_window = None
                    self._worker_cond.notify_all()

    def _window_is_current(self, window: dict[str, Any]) -> bool:
        with self._worker_cond:
            current = window.get("generation", self._generation) == self._generation
        return current and self._permit_current(window.get("capture_epoch"))

    # ── internals: flush pipeline ─────────────────────────────────────────────

    def _process_window(self, window: dict[str, Any]) -> dict[str, Any]:
        """Выполняет STT + translate по уже снятому окну и эмитит событие.

        F3: выполняется ИСКЛЮЧИТЕЛЬНО в фоновом воркере — снапшот буфера уже
        снят вызывающим (ingest()/stop()) под self._lock ДО сабмита в слот,
        этот метод self._buffer вообще не трогает.
        """
        # Privacy fail-safe (W1771 MED, сохранено из исходного _flush): даже
        # если per-chunk gate вызывающего проиграл гонку с privacy-toggle,
        # НИКОГДА не транскрибируем и не эмитим аудио, накопленное до
        # переключения режима. Окно теперь может ждать своей очереди в
        # воркере ДОЛЬШЕ, чем раньше висел один синхронный STT-вызов — тем
        # более веская причина перепроверять здесь, а не только на входе.
        if not self._window_is_current(window):
            return {"text": "", "translation": None}

        # Defense-in-depth (W1771 HIGH): не доверяем несанитизированному
        # sample_rate даже здесь — window["sample_rate"] уже клампнут
        # ingest()/stop(), но повторный клампинг идемпотентен и защищает
        # любой будущий прямой вызов _process_window с битым rate.
        sample_rate = self._sanitize_sample_rate(window["sample_rate"])
        audio = window["audio"]
        target_lang = window["target_lang"]
        start_ts = window["start_ts"]
        end_ts = window["end_ts"]

        # Ресемплинг: Swift/SCStream отдаёт нативную частоту (обычно 48 kHz),
        # Whisper ожидает строго 16 kHz. Без ресемплинга Whisper воспринимает
        # audio pitch-shifted (×3 медленнее) → text="" → confidence=0.00.
        _WHISPER_SR = 16000
        if sample_rate != _WHISPER_SR and sample_rate > 0:
            try:
                from scipy.signal import resample_poly  # type: ignore[import]
                from math import gcd
                _g = gcd(sample_rate, _WHISPER_SR)
                audio = resample_poly(audio, _WHISPER_SR // _g, sample_rate // _g).astype(np.float32)
                logger.debug(
                    "LiveSubsService: resampled %d Hz → %d Hz (%d → %d samples)",
                    sample_rate, _WHISPER_SR, len(audio) * sample_rate // _WHISPER_SR, len(audio),
                )
            except Exception:
                logger.exception("LiveSubsService: ресемплинг не удался, STT получит raw %d Hz", sample_rate)

        # lang_hint (2026-08-12): язык субтитров задаётся независимо от языка
        # диктовки. Без него `_effective_lang` в engine падал на общий
        # TRANSCRIBE_LANGUAGE, то есть иностранное видео принудительно шло по
        # RU-цепочке (GigaAM → RU-finetune). "auto" — прежнее поведение.
        live_subs_lang = self._settings_get("live_subs_language", "ru")
        lang_hint = None if live_subs_lang == "auto" else live_subs_lang

        # STT (skip_vad_prefilter=True для live_subs: VAD-модель тренирована на
        # mic input и speech_ratio=0.0 на компрессированном system-audio из YouTube
        # → STT никогда не вызывается. Для live субтитров VAD контрпродуктивен —
        # короткие чанки уже отфильтрованы на уровне Swift SystemAudioCapture.)
        # context_free=True (2026-08-12, живой инцидент): live subs флашит окна
        # каждые ~3s без initial_prompt — иначе TRANSCRIBE_PROMPT и история/
        # hotwords владельца утекают в субтитры чужого видео как "Сохраняй
        # смысл 0 тяги" (см. core/engine.py и docs/superpowers/specs/
        # 2026-08-12-live-subs-prompt-leakage-design.md).
        # single_pass=True (2026-08-12, живой инцидент — 9.49с на окно 2.5с):
        # цепочка диктовки (GigaAM → confidence-retry на whisper-large-v3 →
        # whisper-large-v3-turbo) спроектирована для одного финального
        # результата, за который пользователь готов подождать. Live subs
        # флашит окна каждые ~3s — тот же путь втрое медленнее реального
        # времени. single_pass отключает и confidence-retry, и request-local
        # fallback после пустого GigaAM: что первый движок вернул, то и
        # результат, включая пустоту (см. core/engine.py::AudioEngine.transcribe
        # и docs/superpowers/specs/2026-08-12-live-subs-single-pass-design.md).
        # P0e: гейт ТОЛЬКО вокруг transcribe — не ingest(), не resample, не
        # translate/emit, не всё WS-соединение. timeout=0: занято POST → дроп
        # окна (субтитры эфемерны), не копить лаг ожиданием deadline_sec.
        acquired = False
        if self._stt_acquire is not None:
            try:
                acquired = bool(self._stt_acquire(0.0))
            except Exception:
                logger.exception(
                    "LiveSubsService: stt_acquire упал — окно дропнуто fail-safe",
                )
                acquired = False
            if not acquired:
                with self._worker_cond:
                    self._dropped_windows += 1
                    dropped_total = self._dropped_windows
                logger.warning(
                    "LiveSubsService: REST STT busy — окно дропнуто (singleflight)",
                    extra={"dropped_windows": dropped_total},
                )
                return {
                    "text": "",
                    "translation": None,
                    "start_ts": start_ts,
                    "end_ts": end_ts,
                    "language_detected": None,
                }

        try:
            # Спека 2026-08-26 §5: live subs — interactive (окно ~3 с; scope
            # в этом же worker-треде сервиса, ContextVar виден engine).
            with stt_budget.stt_budget_scope(
                stt_budget.INTERACTIVE,
                settings_get=self._settings_get,
                audio_duration_sec=(
                    len(audio) / 16000.0
                    if isinstance(audio, np.ndarray) and len(audio) > 0
                    else None
                ),
                # quiet: окно приходит ~раз в 3 с (~1200 строк/час) — INFO
                # на каждое окно утопил бы строки диктовки и импорта.
                quiet=True,
            ):
                stt_result = self._transcriber.transcribe(
                    audio, quality_profile="balanced", skip_vad_prefilter=True,
                    context_free=True, lang_hint=lang_hint, single_pass=True,
                )
        finally:
            if acquired and self._stt_release is not None:
                try:
                    self._stt_release()
                except Exception:
                    logger.exception("LiveSubsService: stt_release упал")
        if not self._window_is_current(window):
            return {"text": "", "translation": None}
        text = stt_result.get("text", "").strip()
        language_detected = stt_result.get("language")

        # single_pass пустой результат (2026-08-12): первый движок в chain не
        # распознал речь в окне — не показываем субтитр и не эмитим событие.
        # Тот же паттерн раннего return без emit, что и у repetition-loop ниже.
        if not text:
            logger.info(
                "LiveSubsService: flush EMPTY (STT вернул пустой текст) — "
                "событие не эмитится",
                extra={"lang": language_detected},
            )
            return {
                "text": "",
                "translation": None,
                "start_ts": start_ts,
                "end_ts": end_ts,
                "language_detected": language_detected,
            }

        # G2 (2026-08-12, живой инцидент — «Сохраняй смысл 0 тяги» x17 на экране
        # чужого YouTube-видео): зацикленное окно Whisper не должно доехать до
        # субтитров. Отличие от пути диктовки (engine.py:~1138, «не врём про
        # input»: пользователь видит реальный вывод + warning-тост и решает,
        # перезаписать ли фразу) — чужое видео перезаписать нельзя, поэтому для
        # live subs правильная реакция — дроп, а не показ мусора. Переиспользуем
        # dropped_windows (F3) — тот же счётчик наблюдаемости для обеих причин
        # дропа (backpressure и repetition-loop), новый заводить не нужно.
        # text здесь гарантированно непуст — ранний return выше уже отсеял
        # пустой результат.
        _is_loop, _loop_reason = is_likely_repetition_loop(text)
        if _is_loop:
            with self._worker_cond:
                self._dropped_windows += 1
                _dropped_total = self._dropped_windows
            # W1770 MED: не логируем сам текст/бигу/предложение из _loop_reason
            # (потенциальный фрагмент чужой речи) — только тип эвристики.
            logger.warning(
                "LiveSubsService: зацикленное окно дропнуто (repetition loop)",
                extra={
                    "loop_heuristic": _loop_reason.split(":", 1)[0],
                    "dropped_windows": _dropped_total,
                    "text_len": len(text),
                },
            )
            return {
                "text": "",
                "translation": None,
                "start_ts": start_ts,
                "end_ts": end_ts,
                "language_detected": language_detected,
            }

        # Translate
        translation: str | None = None
        if target_lang and target_lang not in ("off", "none", ""):
            try:
                tr = self._translator.translate(
                    text=text,
                    mode=target_lang,
                    network_mode="offline_default",
                )
                translation = tr.text or None
            except Exception:
                logger.exception("LiveSubsService: ошибка перевода")

        # Emit event
        event_payload = LiveSubsResult(
            text=text,
            translation=translation,
            start_ts=start_ts,
            end_ts=end_ts,
            language_detected=language_detected,
        )
        with self._delivery_lock:
            if not self._window_is_current(window):
                return {"text": "", "translation": None}
            event_bus.emit_typed(EventType.LIVE_SUBS_RESULT, event_payload)
        # W1770 MED: НИКОГДА не логируем сам текст транскрипта/перевода (PII).
        # Только метаданные — гарантия metadata-only логирования.
        logger.info(
            "LiveSubsService: flush OK",
            extra={
                "text_len": len(text),
                "lang": language_detected,
                "translation_len": len(translation) if translation else 0,
            },
        )

        return {
            "text": text,
            "translation": translation,
            "start_ts": start_ts,
            "end_ts": end_ts,
            "language_detected": language_detected,
        }

    def _reset(self) -> None:
        """Сбрасывает буфер и метки времени."""
        self._buffer = []
        self._buffer_samples = 0
        self._buffer_sample_rate = None
        self._buffer_target_lang = None
        self._session_start = time.monotonic()

    @staticmethod
    def _sanitize_sample_rate(raw: Any) -> int:
        """Валидирует и клампит sample_rate из IPC-запроса в безопасный диапазон.

        sample_rate приходит от клиента и нельзя ему доверять (W1770 HIGH):
        огромное значение ломает flush-gate по buffer_sec → OOM; нулевое/
        отрицательное приводит к делению на ноль / некорректному ресемплингу.
        Значения вне [_MIN_SAMPLE_RATE, _MAX_SAMPLE_RATE] клампятся со структурным
        warning; нечисловой ввод → дефолт 16000.
        """
        try:
            sr = int(raw)
        except (TypeError, ValueError, OverflowError):  # int(float("inf")) → OverflowError (KE05A-19)
            logger.warning(
                "LiveSubsService: нечисловой sample_rate — дефолт 16000",
                extra={"raw_sample_rate": repr(raw)},
            )
            return 16000
        if sr < _MIN_SAMPLE_RATE or sr > _MAX_SAMPLE_RATE:
            clamped = min(max(sr, _MIN_SAMPLE_RATE), _MAX_SAMPLE_RATE)
            logger.warning(
                "LiveSubsService: sample_rate вне диапазона — клампинг",
                extra={
                    "requested_sample_rate": sr,
                    "clamped_sample_rate": clamped,
                    "min_sample_rate": _MIN_SAMPLE_RATE,
                    "max_sample_rate": _MAX_SAMPLE_RATE,
                },
            )
            return clamped
        return sr

    @staticmethod
    def _decode_audio(audio_bytes: bytes, sample_rate: int) -> np.ndarray:
        """Декодирует сырые PCM int16 байты в float32 [-1, 1]."""
        if len(audio_bytes) == 0:
            return np.zeros(0, dtype=np.float32)
        # Ожидаем 16-bit PCM (2 байта на сэмпл)
        if len(audio_bytes) % 2 != 0:
            audio_bytes = audio_bytes[: len(audio_bytes) - 1]
        pcm = np.frombuffer(audio_bytes, dtype=np.int16)
        return pcm.astype(np.float32) / 32768.0
