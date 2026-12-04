"""Система воспроизведения событий Krab Ear для отладки.

EventReplayManager записывает все события в кольцевой буфер и опционально
сохраняет их в NDJSON-файл. Предоставляет методы для фильтрации, воспроизведения
и статистики событий.

Интеграция: подписывается на EventBus, либо принимает события напрямую
через record_event(). Используется через IPC-методы get_event_log / get_event_stats.
"""

from __future__ import annotations

import json
import logging
import os
import threading
import time
from collections import defaultdict, deque
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Optional

logger = logging.getLogger("KrabEar.Backend.EventReplay")

_MAX_BUFFER_SIZE = 10_000

# Жёсткий байтовый предел файла персистенции.
# W829 truncate-on-restart ограничивает рост только МЕЖДУ перезапусками; внутри
# одной длительной сессии (launchd backend живёт сутками) record_event делает
# append на каждое событие, и файл растёт без границ, хотя in-memory кольцо
# ограничено 10 000 записей. Когда размер файла превышает этот предел, файл
# атомарно пересобирается из текущего кольцевого буфера (последние ~10 000
# событий) — так файл отслеживает кольцо, а не растёт вечно. 8 МБ заведомо
# больше, чем 2× содержимое полного кольца, поэтому пересборка случается редко
# и общий путь (append) остаётся быстрым.
_MAX_FILE_BYTES = 8 * 1024 * 1024

# K19-G1: после пересборки файл содержит ХВОСТ кольца не больше этой доли лимита
# (старые→новые), иначе при кольце крупнее лимита пересборка шла бы на каждое
# событие. Следующая пересборка нужна лишь после прироста на (1 - доля) лимита.
_COMPACT_TARGET_FRACTION = 0.5

# Событие, чья строка больше этой доли лимита, в файл не пишется (только кольцо):
# одна такая запись сама гнала бы пересборку на каждый append.
_MAX_LINE_FRACTION = 0.5

# Потолок шага backoff-а повторной пересборки после сбоя (в лимитах файла).
_COMPACT_BACKOFF_CAP_FACTOR = 2

# Потолок паузы (в событиях) между попытками переоткрыть потерянный дескриптор.
_REOPEN_BACKOFF_CAP_EVENTS = 1024

# Максимальное количество событий, возвращаемых replay_events за один вызов.
# Защита от DoS: клиент не может получить все 10 000 событий разом через IPC.
_MAX_REPLAY_EVENTS = 10_000

# Максимальный временной диапазон (секунды) для handle_replay_events.
# from_ts=0, to_ts=now мог бы вернуть всю историю, поэтому ограничиваем 7 днями.
_MAX_REPLAY_WINDOW_SEC = 86_400 * 7  # 7 суток


def _utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def _parse_ts(ts: str) -> datetime:
    """Разбирает ISO 8601 строку в datetime с tzinfo=UTC."""
    try:
        dt = datetime.fromisoformat(ts)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt
    except (ValueError, TypeError) as exc:
        raise ValueError(f"Неверный формат timestamp: {ts!r}") from exc


class EventReplayManager:
    """Потокобезопасный менеджер воспроизведения событий.

    Хранит последние 10 000 событий в кольцевом буфере и опционально
    персистирует их в NDJSON-файл.

    Формат записи:
        {"type": str, "ts": ISO-8601 UTC, "data": dict, "seq": int}
    """

    def __init__(
        self,
        persist_path: Path | str | None = None,
        max_buffer: int = _MAX_BUFFER_SIZE,
        settings_provider: Optional[Callable[[], dict]] = None,
        max_file_bytes: int = _MAX_FILE_BYTES,
    ) -> None:
        self._lock = threading.Lock()
        self._buffer: deque[dict[str, Any]] = deque(maxlen=max_buffer)
        self._seq: int = 0  # монотонный счётчик для восстановления порядка
        self._persist_path: Path | None = Path(persist_path) if persist_path else None
        self._settings_provider = settings_provider
        # Байтовый предел файла; при превышении — атомарная пересборка из кольца.
        self._max_file_bytes: int = max(1, int(max_file_bytes))
        # Счётчик байт, записанных в текущий открытый файл (дешевле, чем stat()
        # на каждое событие): мы всегда дописываем в конец, поэтому ведём учёт сами.
        self._file_bytes: int = 0
        self._file_handle = None
        # K19-G1: выставляется только close() — после него дескриптор не
        # переоткрывается (shutdown окончателен).
        self._closed: bool = False
        # K19-G1 P1-01: backoff пересборки после сбоя — не штормить fsync под
        # локом в потоке эмиттера. Следующая попытка — когда файл вырастет до
        # ``_compact_retry_after_bytes``; шаг растёт с числом подряд сбоев.
        self._compact_failures: int = 0
        self._compact_retry_after_bytes: int = 0
        # K19-G1 P1-02: потерянный дескриптор переоткрывается не на каждом
        # событии, а с экспоненциальной паузой в событиях.
        self._reopen_failures: int = 0
        self._reopen_skip_events: int = 0
        self._oversize_warned: bool = False

        if self._persist_path:
            self._persist_path.parent.mkdir(parents=True, exist_ok=True)
            # Открываем в режиме "w" (truncate), а не "a" (append):
            # файл ограничен событиями текущей сессии — in-memory кольцевой буфер
            # уже ограничивает их до 10 000. Режим "a" приводил к неограниченному
            # росту (~14 МБ/день, ~5 ГБ/год). W829 CRIT-1.
            self._file_handle = self._persist_path.open("w", encoding="utf-8")
            self._file_bytes = 0
            logger.info("EventReplayManager: персистенция в %s (truncate на старте)", self._persist_path)

    # ------------------------------------------------------------------
    # Публичный API
    # ------------------------------------------------------------------

    def _is_privacy_mode(self) -> bool:
        """FAIL-CLOSED чтение ``privacy_mode_enabled``.

        Эталон: ``RecordingCoreService._privacy_mode_enabled``.
        Без провайдера — False (тесты без инжекта). IO/lock ошибка → True.
        Отсутствие ключа после успешного чтения → False.
        """
        if self._settings_provider is None:
            return False
        try:
            return bool(self._settings_provider().get("privacy_mode_enabled", False))
        except Exception:
            logger.warning(
                "Не удалось прочитать privacy_mode_enabled — считаем privacy ON (fail-closed)",
                exc_info=True,
            )
            return True

    @staticmethod
    def _redact_entry(entry: dict[str, Any]) -> dict[str, Any]:
        """Возвращает копию записи события с заглушкой вместо payload.

        Метаданные (``type``/``ts``/``seq``) сохраняются для отладки, но
        ``data`` заменяется на ``{"redacted": True, "reason": "privacy_mode"}``,
        чтобы ни текст транскрипций, ни иной PII не покинул процесс через
        read-path в режиме конфиденциальности.
        """
        redacted = dict(entry)
        redacted["data"] = {"redacted": True, "reason": "privacy_mode"}
        return redacted

    def _snapshot(self) -> list[dict[str, Any]]:
        """Снимок кольцевого буфера под локом.

        Если privacy_mode_enabled активен СЕЙЧАС, payload каждой записи
        заменяется заглушкой — это закрывает read-leak: события, записанные ДО
        включения privacy (cleartext в кольце/файле), не возвращаются read-path
        методами в открытом виде, пока privacy включён. record_event редактирует
        write-time; этот метод — read-time, симметрично (W23 MED).
        """
        with self._lock:
            snapshot = list(self._buffer)
        if self._is_privacy_mode():
            return [self._redact_entry(e) for e in snapshot]
        return snapshot

    def record_event(
        self,
        event_type: str,
        data: dict[str, Any],
        ts: Optional[str] = None,
        *,
        admit: Optional[Callable[[], bool]] = None,
    ) -> None:
        """Записывает событие с указанным или текущим timestamp.

        ``admit`` (B4): если задан, вычисляется под ``self._lock`` до записи;
        ``False`` или исключение — событие отбрасывается. ``clear()`` берёт тот
        же лок, поэтому публикация старого поколения не попадёт в журнал после
        очистки purge.

        Args:
            event_type: тип события (например ``"stt.final"``).
            data: payload события.
            ts: ISO 8601 UTC timestamp. Если передан — используется как есть,
                что позволяет сохранить тот же момент времени, который был
                вычислен в EventBus.emit() (W1673 F4 LOW). Если ``None`` —
                берётся текущее время (обратная совместимость).

        В режиме конфиденциальности (privacy_mode_enabled=True) вместо
        оригинальных данных сохраняются только метаданные-заглушки, чтобы
        текст транскрипций не попал в лог событий.
        """
        if self._is_privacy_mode():
            event_data: dict[str, Any] = {"redacted": True, "reason": "privacy_mode"}
        else:
            event_data = data if isinstance(data, dict) else {}
        entry = {
            "type": event_type,
            "ts": ts if ts is not None else _utc_now_iso(),
            "data": event_data,
        }
        with self._lock:
            if admit is not None:
                try:
                    if not admit():
                        return
                except Exception:
                    logger.warning("EventReplayManager: проверка поколения не удалась", exc_info=True)
                    return
            self._seq += 1
            entry["seq"] = self._seq
            # K19-G1 P2-12: сериализуем ДО попадания в кольцо — запись, которую
            # нельзя записать в JSON, не должна портить кольцо и компакцию.
            line, line_bytes = self._serialize_entry(entry)
            self._buffer.append(entry)
            if self._file_handle is None:
                self._try_reopen_locked()
            if self._file_handle is None:
                return
            if line_bytes > int(self._max_file_bytes * _MAX_LINE_FRACTION):
                if not self._oversize_warned:
                    self._oversize_warned = True
                    logger.warning(
                        "EventReplayManager: событие %r (%d байт) слишком велико для "
                        "файла персистенции — оставлено только в кольце",
                        event_type,
                        line_bytes,
                    )
                return
            try:
                self._file_handle.write(line)
                # W23 LOW (NOTE — оставлено намеренно): per-event flush() —
                # это user-space flush (НЕ os.fsync, без syscall на диск), и
                # write/_file_bytes/компакция (os.replace + reopen)
                # обязаны оставаться под _lock: они мутируют общий дескриптор
                # и счётчик байт; вынесение flush наружу гонялось бы с
                # компакцией другого потока (close дескриптора mid-flush).
                # Существующий контракт (test_clear_truncates_persist_file и
                # др.) требует, чтобы данные были видны на диске сразу после
                # record_event без явного flush, поэтому flush остаётся здесь.
                self._file_handle.flush()
                # Учёт по фактическим UTF-8 байтам (кириллица многобайтовая).
                self._file_bytes += line_bytes
            except OSError as exc:
                logger.warning("EventReplayManager: ошибка записи в файл: %s", exc)
            except ValueError as exc:
                # Закрытый дескриптор («I/O operation on closed file»): персистенция
                # восстановится переоткрытием на следующих событиях (K19-G1 P1-02).
                logger.warning("EventReplayManager: дескриптор файла недоступен: %s", exc)
                self._drop_handle_locked()
            # Файл перерос предел — атомарно пересобираем его из кольцевого
            # буфера, чтобы он не рос без границ внутри одной сессии (W1770).
            # После сбоя пересборки следующая попытка — только после прироста
            # файла на шаг backoff (K19-G1 P1-01).
            if (
                self._file_handle is not None
                and self._file_bytes > self._max_file_bytes
                and self._file_bytes >= self._compact_retry_after_bytes
            ):
                self._compact_file_to_buffer_locked()

    @staticmethod
    def _serialize_entry(entry: dict[str, Any]) -> tuple[str, int]:
        """Строка NDJSON (с ``\n``) и её размер в UTF-8 байтах. Не бросает.

        Несериализуемый payload нормализуется ПО МЕСТУ: объекты -> ``str()``,
        иначе (циклы, нестроковые ключи) ``data`` заменяется заглушкой
        ``{"non_serializable": True}`` — кольцо всегда JSON-безопасно, как для
        файла, так и для IPC ``get_event_log``. Быстрый путь — один ``dumps``.
        """
        for attempt in range(3):
            try:
                if attempt == 0:
                    line = json.dumps(entry, ensure_ascii=False)
                elif attempt == 1:
                    line = json.dumps(entry, ensure_ascii=False, default=str)
                    entry["data"] = json.loads(line)["data"]
                else:
                    entry["data"] = {"non_serializable": True}
                    entry["type"] = str(entry.get("type"))
                    entry["ts"] = str(entry.get("ts"))
                    line = json.dumps(entry, ensure_ascii=False)
                line += "\n"
                try:
                    return line, len(line.encode("utf-8"))
                except UnicodeEncodeError:
                    # одиночные суррогаты не кодируются в UTF-8 — экранируем.
                    line = json.dumps(entry, ensure_ascii=True) + "\n"
                    return line, len(line)
            except (TypeError, ValueError):
                continue
        # Недостижимо (последняя попытка использует только строки), но не бросаем.
        entry["data"] = {"non_serializable": True}
        line = '{"type": "?", "data": {"non_serializable": true}}\n'
        return line, len(line)

    def _drop_handle_locked(self) -> None:
        """Закрывает и забывает дескриптор (под ``_lock``); запись возобновится
        переоткрытием в ``_try_reopen_locked``."""
        handle = self._file_handle
        self._file_handle = None
        if handle is not None:
            try:
                handle.close()
            except (OSError, ValueError):
                pass

    def _try_reopen_locked(self) -> None:
        """Переоткрывает потерянный дескриптор в режиме "a" (под ``_lock``).

        K19-G1 P1-02: после сбоя пересборки/записи дескриптор мог остаться
        закрытым; без переоткрытия персистенция была бы мертва до рестарта.
        После ``close()`` (shutdown) не делает ничего. Неудача — не шторм:
        следующая попытка через 2**n событий (потолок ``_REOPEN_BACKOFF_CAP_EVENTS``).
        """
        if self._persist_path is None or self._closed or self._file_handle is not None:
            return
        if self._reopen_skip_events > 0:
            self._reopen_skip_events -= 1
            return
        try:
            handle = self._persist_path.open("a", encoding="utf-8")
        except OSError as exc:
            self._reopen_failures += 1
            self._reopen_skip_events = min(2**self._reopen_failures, _REOPEN_BACKOFF_CAP_EVENTS)
            if self._reopen_failures == 1:
                logger.warning("EventReplayManager: не удалось переоткрыть файл персистенции: %s", exc)
            return
        try:
            size = os.fstat(handle.fileno()).st_size
        except OSError:
            size = 0
        self._file_handle = handle
        self._file_bytes = size
        self._reopen_failures = 0
        self._reopen_skip_events = 0
        logger.info("EventReplayManager: файл персистенции переоткрыт (bytes=%d)", size)

    def _note_compaction_failure_locked(self, exc: BaseException, tmp_path: Path) -> None:
        """Учитывает сбой пересборки: backoff по росту файла + чистка tmp."""
        self._compact_failures += 1
        base = max(1, self._max_file_bytes // 4)
        step = min(
            base << min(self._compact_failures - 1, 8),
            self._max_file_bytes * _COMPACT_BACKOFF_CAP_FACTOR,
        )
        self._compact_retry_after_bytes = self._file_bytes + step
        logger.warning(
            "EventReplayManager: ошибка пересборки файла (подряд=%d, повтор после %d байт): %s",
            self._compact_failures,
            self._compact_retry_after_bytes,
            exc,
        )
        # Подчищаем временный файл, если он остался.
        try:
            tmp_path.unlink(missing_ok=True)
        except OSError:
            pass

    def _compact_file_to_buffer_locked(self) -> None:
        """Пересобирает файл персистенции из ХВОСТА текущего кольцевого буфера.

        Вызывать ТОЛЬКО при удержании ``self._lock``. Пишет самые свежие события
        кольца (до ``_COMPACT_TARGET_FRACTION`` лимита файла, порядок
        старые->новые) во временный файл и атомарно (tmp + ``os.replace``) заменяет
        им основной файл, затем переключает дескриптор на новый (режим "a").

        Порядок защищает от потери персистенции (K19-G1 P1-02): старый
        дескриптор остаётся рабочим, пока ``os.replace`` не удался и новый
        файл не открылся; закрывается он последним. Если после replace новый
        файл открыть не вышло — дескриптор сбрасывается (``None``), запись
        возобновится через ``_try_reopen_locked``. При любом сбое — backoff
        (K19-G1 P1-01), чтобы не пересобирать на каждое событие.
        """
        if self._persist_path is None or self._file_handle is None:
            return
        tmp_path = self._persist_path.with_name(self._persist_path.name + ".tmp")
        target = int(self._max_file_bytes * _COMPACT_TARGET_FRACTION)
        max_line = int(self._max_file_bytes * _MAX_LINE_FRACTION)
        try:
            tail: list[str] = []
            written = 0
            for item in reversed(self._buffer):
                line, nbytes = self._serialize_entry(item)
                if nbytes > max_line:
                    continue  # как и при append — только в кольце
                if written + nbytes > target:
                    break
                tail.append(line)
                written += nbytes
            tail.reverse()
            with tmp_path.open("w", encoding="utf-8") as tmp:
                tmp.writelines(tail)
                tmp.flush()
                os.fsync(tmp.fileno())
            os.replace(tmp_path, self._persist_path)
        except OSError as exc:
            # Старый дескриптор и старый файл не тронуты — запись продолжается.
            self._note_compaction_failure_locked(exc, tmp_path)
            return
        # Замена удалась: старый дескриптор теперь указывает на «осиротевший»
        # inode, пишем в новый файл.
        old_handle = self._file_handle
        try:
            self._file_handle = self._persist_path.open("a", encoding="utf-8")
        except OSError as exc:
            self._file_handle = None
            logger.warning("EventReplayManager: файл пересобран, но не переоткрыт: %s", exc)
        else:
            logger.info(
                "EventReplayManager: файл пересобран из кольца (events=%d, bytes=%d)",
                len(tail),
                written,
            )
        self._file_bytes = written
        self._compact_failures = 0
        self._compact_retry_after_bytes = 0
        try:
            old_handle.close()
        except (OSError, ValueError):
            pass

    def get_events(
        self,
        since: str | None = None,
        event_type: str | None = None,
        limit: int = 100,
    ) -> list[dict[str, Any]]:
        """Возвращает события из буфера с опциональной фильтрацией.

        Args:
            since: ISO 8601 timestamp — возвращать только события после него.
            event_type: фильтр по типу события.
            limit: максимальное количество возвращаемых записей (не более 10 000).
        """
        limit = max(1, min(limit, _MAX_BUFFER_SIZE))
        since_dt: datetime | None = _parse_ts(since) if since else None

        # _snapshot редактирует payload, если privacy_mode активен СЕЙЧАС —
        # фильтрация по type/ts работает по метаданным, которые сохраняются.
        snapshot = self._snapshot()

        results = []
        for entry in snapshot:
            if event_type and entry["type"] != event_type:
                continue
            if since_dt:
                try:
                    entry_dt = _parse_ts(entry["ts"])
                except ValueError:
                    continue
                if entry_dt <= since_dt:
                    continue
            results.append(entry)
            if len(results) >= limit:
                break

        return results

    def replay_events(self, from_ts: str, to_ts: str) -> list[dict[str, Any]]:
        """Возвращает события в диапазоне [from_ts, to_ts] в хронологическом порядке.

        Args:
            from_ts: начало диапазона (включительно), ISO 8601.
            to_ts: конец диапазона (включительно), ISO 8601.

        Возвращает не более _MAX_REPLAY_EVENTS записей; если буфер содержит больше
        совпадающих событий, список усекается и в последний элемент добавляется
        маркер ``{"truncated": True}``.
        """
        return self._collect_replay(from_ts, to_ts)[0]

    def _collect_replay(self, from_ts: str, to_ts: str) -> tuple[list[dict[str, Any]], bool]:
        """Возвращает (события, truncated). truncated=True ТОЛЬКО если совпавших событий было
        БОЛЬШЕ лимита (G3-audio-03 A03-10: прежний признак ``len(events) == MAX`` помечал
        усечённым и полный результат ровно из _MAX_REPLAY_EVENTS событий)."""
        from_dt = _parse_ts(from_ts)
        to_dt = _parse_ts(to_ts)

        # _snapshot редактирует payload при активном privacy_mode (read-leak fix);
        # фильтрация по диапазону опирается на метаданные ts, которые остаются.
        snapshot = self._snapshot()

        results = []
        for entry in snapshot:
            try:
                entry_dt = _parse_ts(entry["ts"])
            except ValueError:
                continue
            if from_dt <= entry_dt <= to_dt:
                results.append(entry)

        # Сортируем по seq для гарантированного порядка
        results.sort(key=lambda e: e.get("seq", 0))

        # Защита от DoS: не возвращаем более _MAX_REPLAY_EVENTS событий.
        truncated = len(results) > _MAX_REPLAY_EVENTS
        if truncated:
            logger.warning(
                "EventReplayManager.replay_events: результат обрезан до %d событий (было %d)",
                _MAX_REPLAY_EVENTS,
                len(results),
            )
            results = results[:_MAX_REPLAY_EVENTS]

        return results, truncated

    def get_event_stats(self) -> dict[str, Any]:
        """Возвращает статистику: количество событий по типу, скорость за минуту.

        Статистика агрегирует только метаданные (``type``/``ts``), поэтому
        transcript-текст здесь не фигурирует даже без privacy. Используем тот же
        ``_snapshot`` (редактирует payload при активном privacy_mode), чтобы все
        read-path методы шли единым путём и счётчики не зависели от того, был ли
        privacy включён при записи (W23 MED — read-path consistency).
        """
        snapshot = self._snapshot()
        total = len(snapshot)

        counts_by_type: dict[str, int] = defaultdict(int)
        for entry in snapshot:
            counts_by_type[entry["type"]] += 1

        # Скорость за последнюю минуту
        now = datetime.now(timezone.utc)
        rate_by_type: dict[str, float] = defaultdict(float)
        minute_counts: dict[str, int] = defaultdict(int)
        for entry in snapshot:
            try:
                entry_dt = _parse_ts(entry["ts"])
            except ValueError:
                continue
            age_sec = (now - entry_dt).total_seconds()
            if age_sec <= 60:
                minute_counts[entry["type"]] += 1

        for t, cnt in minute_counts.items():
            rate_by_type[t] = round(cnt / 1.0, 2)  # events per minute window

        return {
            "total_events": total,
            "counts_by_type": dict(counts_by_type),
            "rate_per_minute_by_type": dict(rate_by_type),
            "buffer_capacity": self._buffer.maxlen,
        }

    def clear(self) -> None:
        """Очищает кольцевой буфер и усекает файл персистенции (если задан).

        Используется для privacy-purge: файл event_replay.ndjson содержит
        cleartext-текст транскрипций, поэтому при полной очистке данных его надо
        обнулить вместе с in-memory кольцом. Координатор (handle_purge_all_data)
        вызывает этот метод — здесь только сама очистка.

        Усекается ИМЕННО открытый дескриптор (seek(0) + truncate(0)), а не
        отдельный fd: запись идёт в режиме "w"/"a", у дескриптора своё смещение,
        и truncate через сторонний open() оставил бы «дыру» — последующие
        события легли бы за нулями. Файл на диске сохраняется (не удаляется),
        содержимое обнуляется.

        K19-G1 P1-03: если открытый текст МОГ пережить очистку (не удалось ни
        усечь дескриптор, ни усечь файл по пути, файл не опустел или остался
        compaction-``.tmp``), метод поднимает ``OSError`` — вызывающий
        (purge / privacy-хук) не должен рапортовать «чисто». Кольцо в RAM
        очищается в любом случае.
        """
        with self._lock:
            self._buffer.clear()
            failure: OSError | None = None
            truncated = False
            handle = self._file_handle
            if handle is not None:
                try:
                    handle.seek(0)
                    handle.truncate(0)
                    handle.flush()
                    truncated = True
                except (OSError, ValueError) as exc:
                    failure = exc if isinstance(exc, OSError) else OSError(str(exc))
            if not truncated and self._persist_path is not None:
                # Дескриптор закрыт/сломан — усекаем файл по пути напрямую.
                try:
                    self._truncate_path_locked()
                    truncated = True
                    failure = None
                    if handle is not None:
                        # Смещение старого дескриптора устарело: заменяем его.
                        self._drop_handle_locked()
                        self._try_reopen_locked()
                except OSError as exc:
                    failure = failure or exc
            if truncated:
                self._file_bytes = 0
                self._compact_failures = 0
                self._compact_retry_after_bytes = 0
                if self._persist_path is not None and self._file_handle is not None:
                    try:
                        current = self._persist_path.stat()
                        opened = os.fstat(self._file_handle.fileno())
                        if (current.st_dev, current.st_ino) != (opened.st_dev, opened.st_ino):
                            failure = OSError("event_replay: файл заменён во время работы")
                            # Следующая запись должна открыть актуальный файл.
                            self._drop_handle_locked()
                        elif current.st_size != 0 or opened.st_size != 0:
                            failure = OSError("event_replay: файл не пуст после очистки")
                            # При следующей записи размер будет прочитан заново.
                            self._drop_handle_locked()
                    except FileNotFoundError:
                        # Путь удалён, но открытый inode уже усечён.
                        self._drop_handle_locked()
                    except (OSError, ValueError) as exc:
                        failure = exc if isinstance(exc, OSError) else OSError(str(exc))
            # Остаток незавершённой пересборки тоже содержит cleartext.
            if self._persist_path is not None:
                tmp_path = self._persist_path.with_name(self._persist_path.name + ".tmp")
                try:
                    tmp_path.unlink(missing_ok=True)
                except OSError as exc:
                    failure = failure or exc
            if failure is not None:
                logger.warning("event_replay: clear() не смог стереть файл персистенции: %s", failure)
                raise failure

    def _truncate_path_locked(self) -> None:
        """Усекает файл персистенции по пути и проверяет, что он пуст."""
        assert self._persist_path is not None
        try:
            os.truncate(self._persist_path, 0)
            size = self._persist_path.stat().st_size
        except FileNotFoundError:
            return  # файла нет — стирать нечего
        if size != 0:
            raise OSError(f"event_replay: файл персистенции не пуст после truncate ({size} байт)")

    def close(self) -> None:
        """Закрывает файл персистенции, если он открыт. После close() — окончательно."""
        with self._lock:
            self._closed = True
            if self._file_handle is not None:
                try:
                    self._file_handle.close()
                except OSError:
                    pass
                self._file_handle = None
            self._file_bytes = 0

    # ------------------------------------------------------------------
    # IPC-обработчики (совместимы с паттерном handle_* в BackendService)
    # ------------------------------------------------------------------

    def handle_get_event_log(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC-обработчик get_event_log."""
        try:
            limit = int(params.get("limit", 100))
            if limit < 1 or limit > 10_000:
                limit = max(1, min(10_000, limit))
        except (TypeError, ValueError):
            return {"ok": False, "error": "limit must be an integer 1-10000"}
        events = self.get_events(
            since=params.get("since"),
            event_type=params.get("event_type"),
            limit=limit,
        )
        return {"events": events, "count": len(events)}

    def handle_get_event_stats(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC-обработчик get_event_stats."""
        return self.get_event_stats()

    def handle_replay_events(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC-обработчик replay_events.

        Принимает числовые Unix-эпох timestamps (float/int). Валидирует:
        - from_ts <= to_ts
        - временное окно не превышает _MAX_REPLAY_WINDOW_SEC (7 суток)

        Если from_ts или to_ts не переданы, используются разумные значения
        по умолчанию (0 и текущее время соответственно), что всё равно
        будет отклонено guard'ом ширины окна.
        """
        try:
            from_ts_num = float(params.get("from_ts", 0))
            to_ts_num = float(params.get("to_ts", time.time()))
        except (TypeError, ValueError):
            return {"ok": False, "reason": "from_ts and to_ts must be numeric (Unix epoch)"}

        # wave-1770 HIGH: datetime.fromtimestamp() raises ValueError (NaN),
        # OverflowError (year outside 1..9999), or OSError (platform time_t limit)
        # on out-of-range values. Guard here before the window check.
        import math as _math
        if not (_math.isfinite(from_ts_num) and _math.isfinite(to_ts_num)):
            return {"ok": False, "reason": "from_ts and to_ts must be finite numbers"}

        if from_ts_num > to_ts_num:
            return {"ok": False, "reason": "from_ts must be <= to_ts"}

        window = to_ts_num - from_ts_num
        if window > _MAX_REPLAY_WINDOW_SEC:
            return {"ok": False, "reason": "time window too large (max 7 days)"}

        # Конвертируем числовые timestamps в ISO 8601 для replay_events.
        try:
            from_iso = datetime.fromtimestamp(from_ts_num, tz=timezone.utc).isoformat(timespec="seconds")
            to_iso = datetime.fromtimestamp(to_ts_num, tz=timezone.utc).isoformat(timespec="seconds")
        except (ValueError, OverflowError, OSError):
            return {"ok": False, "reason": "from_ts or to_ts out of valid date range"}

        events, truncated = self._collect_replay(from_iso, to_iso)
        return {"events": events, "count": len(events), "truncated": truncated}


# Глобальный синглтон — создаётся без персистенции; BackendService может
# переопределить путь при инициализации.
replay_manager = EventReplayManager()
