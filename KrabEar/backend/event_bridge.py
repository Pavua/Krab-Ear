"""EventBridge — доставляет события из IPC-процесса в REST-процесс (Krab Ear).

Прод = два процесса (`service.py` IPC + `rest_server.py` :5005) с РАЗДЕЛЬНЫМИ
module-level шинами `backend/event_bus.py::bus` (два разных Python-интерпретатора,
общий исходный код `EventBus()`, НЕ общая память). События, эмитнутые в
IPC-процессе, никогда не доходили до SSE/WS-подписчиков REST-процесса — жертвы:
wake word / krab_error (обходной путь — IPC-поллинг), rewriter_recovered
(flash-green мёртв), live_subs.result агентским путём (см. Задача 1 плана волны;
живой аудит 2026-07-07 подтвердил гэп на throwaway IPC+REST паре).

Спека: docs/superpowers/specs/2026-07-07-event-bridge-design.md §2.1.

Архитектура: EventBridge подключается как push-листенер (event_bus.add_listener)
к ЛОКАЛЬНОЙ (IPC-процесса) шине. on_event() — неблокирующий (контракт
add_listener): кладёт готовый конверт в bounded deque(maxlen=256, drop-oldest)
и будит daemon sender-тред. Sender-тред батчами (<=20) POST-ит на
127.0.0.1:{settings.REST_SERVER_PORT}/internal/event с bridge-токеном; при
недоступности REST — экспоненциальный backoff 1->30s, WARN только по смене
состояния (up/down), эмиттеры никогда не блокируются. Однонаправленно
(IPC -> REST) — см. спека §2 "вариант А".

Stale-TTL (поправка контролёра №1, 2026-07-07): перед включением конверта в
батч sender сверяет его возраст (now - ts); конверты старше MAX_EVENT_AGE_SEC
отбрасываются (счётчик dropped_stale) вместо отправки задним числом после
долгого даунтайма REST — иначе восстановление после даунтайма выплюнуло бы
burst стухших UI-событий (старые субтитры поверх свежих). Невалидный/
отсутствующий ts трактуется как "свежий" (fail-open — не терять события
из-за формата).

Динамическое подавление (S3/Задача 6): когда REST поднят ВНУТРИ этого же
процесса (M2), IPC- и REST-сторона делят ОДНУ EventBus — мост, продолжающий
слать batches на /internal/event, задвоил бы доставку (`emit_envelope`
кладёт конверт в те же `_subscribers`, минуя листенеров, event_bus.py:210-217).
Владелец (BackendService) передаёт в конструктор `rest_running_fn` —
аксессор, опрашиваемый перед КАЖДЫМ батчем в `_tick()`, а не один раз при
старте: сторож REST способен поднять in-process сервер позже старта, и
одноразовое решение не заметило бы этого. Пока аксессор говорит "слушает" —
`state="suppressed"`, очередь не копится (on_event() не кладёт новые
конверты, `_tick()` подчищает случайно попавший остаток).
"""

from __future__ import annotations

import logging
import os
import secrets
import tempfile
import threading
import time
from collections import deque
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, TYPE_CHECKING

from backend.fd_io import write_all

if TYPE_CHECKING:
    from core.config import Settings

logger = logging.getLogger("KrabEar.Backend.EventBridge")

# --- Константы (спека §2.1, фиксированы — НЕ настройки) ---------------------
QUEUE_MAXLEN = 256               # bounded deque, drop-oldest при переполнении
BATCH_MAX = 20                   # максимум конвертов за один POST
POST_TIMEOUT_SEC = 2.0           # requests timeout на один POST
MAX_EVENT_AGE_SEC = 30.0         # stale-TTL при отправке (поправка контролёра №1)
BACKOFF_MIN_SEC = 1.0            # стартовый backoff при недоступности REST
BACKOFF_MAX_SEC = 30.0           # потолок backoff
# Верхняя граница ожидания в sender-цикле (держит stop()/backoff отзывчивыми;
# будится немедленно по wake_event.set() из on_event(), не влияет на задержку).
SENDER_POLL_SEC = 1.0
# R2-фикс 4 (финальное ревью S3): именованная константа вместо голого
# литерала в stop() ниже — посчитанный бюджет останова
# (test_rest_inprocess_drain_budget_S3_task5.py) ссылается на неё напрямую,
# не задваивая число магической копией. stop() зовётся из
# BackendService.close(), ПОСЛЕ IPC-дренажа и RestWatchdog.stop() —
# последовательно добавляется в общий бюджет ExitTimeOut.
STOP_JOIN_TIMEOUT_SEC = 5.0

EVENT_BRIDGE_TOKEN_FILENAME = "event_bridge_token"
_TOKEN_BYTES = 32                # secrets.token_hex(32) -> 64 hex-символа


# ---------------------------------------------------------------------------
# Token file helpers — используются И EventBridge (IPC-сторона, создаёт при
# отсутствии), И rest_server.py (REST-сторона, ТОЛЬКО читает — никогда не
# создаёт, спека §2.2: порядок старта процессов произволен).
# ---------------------------------------------------------------------------

def resolve_token_path(data_dir: Path | str) -> Path:
    """ЕДИНАЯ формула пути к файлу токена. Абсолютный путь.

    🔴 Зачем отдельная функция. Путь разрешается ДВУМЯ независимыми каналами
    конфигурации: мост (IPC-процесс) берёт ``data_dir`` из CLI ``--data-dir``,
    а REST-процесс — из ``settings.DATA_DIR`` (env ``KRAB_EAR_DATA_DIR``,
    дефолт ``~/.krab_ear_data``). Слить каналы нельзя — это разные процессы с
    разным способом запуска. Но формула вычисления пути обязана быть ОДНА,
    иначе стороны разъедутся ещё и по ней.

    При расхождении каналов обе половины самолечения (P0d) перечитывают КАЖДАЯ
    СВОЙ файл, mtime ни одного не двигается, и 401 становится вечным — ровно
    инцидент 2026-07-12 (rest.plist без KRAB_EAR_DATA_DIR). Абсолютный путь
    нужен для того, чтобы две стороны можно было СВЕРИТЬ глазами.
    """
    return (Path(data_dir).expanduser() / EVENT_BRIDGE_TOKEN_FILENAME).resolve()


def read_bridge_token(data_dir: Path | str, log_source: bool = False) -> str | None:
    """Читает токен моста, НЕ создавая файл. None если отсутствует/пуст/битый.

    Вызывается REST-стороной лениво на первый запрос — REST может стартовать
    раньше IPC-процесса, который единственный создаёт файл.

    ``log_source=True`` печатает ПОЛНЫЙ путь читаемого файла. Это единственный
    способ увидеть расхождение каналов конфигурации: без него обе стороны
    рапортуют «файл прочитан», просто файлы разные.
    """
    token_path = resolve_token_path(data_dir)
    if log_source:
        logger.info("EventBridge: токен читается из %s", token_path)
    try:
        content = token_path.read_text(encoding="utf-8").strip()
        return content or None
    except Exception:
        return None


def _load_or_create_token(data_dir: Path) -> str:
    """Читает токен из <data_dir>/event_bridge_token или создаёт новый.

    Вызывается ТОЛЬКО из EventBridge.start() (IPC-сторона). Атомарная запись
    (tempfile + rename), права 0600 — паттерн идентичен
    backend/privacy_audit.py::_load_or_create_key.
    """
    existing = read_bridge_token(data_dir)
    if existing:
        return existing

    token_path = resolve_token_path(data_dir)
    token = secrets.token_hex(_TOKEN_BYTES)
    tmp_path = None
    try:
        fd, tmp_path = tempfile.mkstemp(dir=data_dir, prefix=".event_bridge_token.")
        try:
            write_all(fd, token.encode("utf-8"))
            os.fchmod(fd, 0o600)
            os.fsync(fd)
        finally:
            os.close(fd)
        os.rename(tmp_path, token_path)
        token_path.chmod(0o600)
    except Exception:
        logger.exception("EventBridge: не удалось записать event_bridge_token")
        if tmp_path is not None:
            try:
                Path(tmp_path).unlink(missing_ok=True)
            except Exception:
                pass
    return token


def _default_post_fn(url: str, payload: dict[str, Any], token: str, timeout: float) -> bool:
    """Реальный сетевой POST. True на 2xx, False на любой сбой (никогда не бросает).

    Тесты ВСЕГДА инжектируют свой post_fn и никогда не проходят через эту
    функцию (спека требует "без сети" в юнит-тестах).
    """
    import requests  # локальный импорт — держим event_bridge.py дешёвым при disabled

    try:
        resp = requests.post(
            url,
            json=payload,
            headers={"Authorization": f"Bearer {token}"},
            timeout=timeout,
        )
        return 200 <= resp.status_code < 300
    except Exception:
        return False


def _envelope_age_sec(envelope: dict[str, Any], now: datetime) -> float:
    """Возраст конверта в секундах (now - ts). Fail-open: невалидный/отсутствующий
    ts -> возраст 0.0 (считается свежим — не терять события из-за формата)."""
    ts_str = envelope.get("ts")
    if not ts_str:
        return 0.0
    try:
        ts = datetime.fromisoformat(ts_str)
        if ts.tzinfo is None:
            ts = ts.replace(tzinfo=timezone.utc)
        return (now - ts).total_seconds()
    except Exception:
        return 0.0


class EventBridge:
    """Мост IPC -> REST: подписывается на локальную шину, батчами POST-ит на REST.

    Конструктор НЕ запускает поток — вызывающая сторона обязана вызвать start()
    (симметрично stop()), как DiskSpaceMonitor/LLMHttpProbe.
    """

    def __init__(
        self,
        settings: "Settings",
        data_dir: Path,
        post_fn: Callable[[str, dict[str, Any], str, float], bool] | None = None,
        rest_running_fn: Callable[[], bool] | None = None,
    ) -> None:
        self._settings = settings
        self._data_dir = Path(data_dir)
        # Полный путь к токену считаем ОДИН раз общей формулой — он же уходит
        # в диагностику, чтобы стороны можно было сверить глазами.
        self._token_path = resolve_token_path(data_dir)
        self._post_fn = post_fn or _default_post_fn

        # S3/Задача 6: рубильник REST_IN_PROCESS_ENABLED больше НЕ читается
        # здесь — одноразового решения в конструкторе недостаточно (сторож
        # REST, отдельная задача волны, способен поднять in-process REST
        # ПОЗЖЕ старта; одноразовое подавление оставило бы мост живым при
        # работающем REST — он начал бы постить события в собственный
        # процесс, `emit_envelope` доставил бы их подписчикам ВТОРОЙ раз в
        # обход `_subscribers`, минуя листенеров, см. event_bus.py:210-217).
        # Вместо этого владелец (BackendService) передаёт аксессор,
        # отвечающий на вопрос «слушает ли in-process REST ПРЯМО СЕЙЧАС» —
        # он вызывается перед КАЖДЫМ батчем в _tick(), не один раз в init.
        # None означает «владельца нет» (standalone-режим, тесты) и
        # трактуется как «не слушает» — мост работает как раньше.
        self._enabled = bool(getattr(settings, "EVENT_BRIDGE_ENABLED", True))
        self._rest_running_fn = rest_running_fn
        self._rest_port = int(getattr(settings, "REST_SERVER_PORT", 5005))
        self._url = f"http://127.0.0.1:{self._rest_port}/internal/event"

        self._token: str | None = None  # ленивое создание — только в start()

        self._queue: deque[dict[str, Any]] = deque(maxlen=QUEUE_MAXLEN)
        self._lock = threading.Lock()
        self._wake_event = threading.Event()
        self._stop_event = threading.Event()
        self._thread: threading.Thread | None = None

        self._state = "disabled" if not self._enabled else "unknown"  # unknown|up|down|disabled
        self._current_backoff = BACKOFF_MIN_SEC
        self._next_retry_ts = 0.0

        self._sent_count = 0
        self._dropped_count = 0
        self._dropped_stale_count = 0
        self._failed_count = 0

    # ------------------------------------------------------------------
    # EventBus listener (add_listener contract: неблокирующий, без I/O)
    # ------------------------------------------------------------------

    def on_event(self, event_type: str, payload: dict[str, Any]) -> None:
        """Push-листенер EventBus. НЕ делает I/O — только deque.append + wake.

        S3/Задача 6, пункт 5: пока in-process REST слушает, конверты вообще
        не копятся в очереди — иначе вечный drop-oldest на здоровой системе
        (dropped/failed растут без единого реального сбоя, ложная тревога для
        канарейки). Не только экономия — POST в подавленном состоянии всё
        равно пропускается в _tick(), очередь бы просто копилась впустую."""
        if not self._enabled:
            return
        if self._is_suppressed():
            return
        envelope = {
            "type": event_type,
            "ts": datetime.now(timezone.utc).isoformat(timespec="seconds"),
            "data": payload,
        }
        with self._lock:
            if len(self._queue) >= self._queue.maxlen:
                self._dropped_count += 1
            self._queue.append(envelope)
        self._wake_event.set()

    def _is_suppressed(self) -> bool:
        """True когда in-process REST слушает ПРЯМО СЕЙЧАС — постить в
        собственный процесс нельзя. None-аксессор (владельца нет) трактуется
        как «не слушает». Аксессор не должен ронять мост: исключение —
        fail-open в сторону работающего моста, не в сторону тихой потери
        событий."""
        if self._rest_running_fn is None:
            return False
        try:
            return bool(self._rest_running_fn())
        except Exception:
            logger.exception("EventBridge: rest_running_fn бросил — считаем REST не слушающим")
            return False

    # ------------------------------------------------------------------
    # Lifecycle
    # ------------------------------------------------------------------

    def start(self) -> None:
        """Запускает daemon sender-тред. Idempotent. No-op если EVENT_BRIDGE_ENABLED=False."""
        if not self._enabled:
            logger.info("EventBridge отключён (EVENT_BRIDGE_ENABLED=False)")
            return
        if self._token is None:
            self._token = _load_or_create_token(self._data_dir)
        if self._thread is not None and self._thread.is_alive():
            return
        self._stop_event.clear()
        self._thread = threading.Thread(target=self._loop, name="EventBridge", daemon=True)
        self._thread.start()
        logger.info("EventBridge запущен (url=%s)", self._url)

    def stop(self) -> None:
        """Graceful shutdown: дожидается завершения потока (до STOP_JOIN_TIMEOUT_SEC). Idempotent."""
        self._stop_event.set()
        self._wake_event.set()  # немедленно будим поток, не дожидаясь SENDER_POLL_SEC
        thread = self._thread
        if thread is not None and thread.is_alive():
            thread.join(timeout=STOP_JOIN_TIMEOUT_SEC)
        logger.debug("EventBridge остановлен")

    # ------------------------------------------------------------------
    # Sender loop
    # ------------------------------------------------------------------

    def _loop(self) -> None:
        while not self._stop_event.is_set():
            self._wake_event.wait(timeout=SENDER_POLL_SEC)
            self._wake_event.clear()
            if self._stop_event.is_set():
                break
            self._tick()

    def _tick(self) -> None:
        """Один шаг sender-цикла — проверка подавления, затем попытка отправки.

        Вынесено из _loop() отдельным методом ради юнит-тестируемости без
        реального треда (образец — существующие тесты, вызывающие
        _drain_and_send() напрямую). Подавление проверяется здесь, перед
        КАЖДОЙ попыткой, а не один раз при старте (S3/Задача 6, пункт 2)."""
        if self._is_suppressed():
            with self._lock:
                self._queue.clear()
            self._set_state("suppressed")
            return
        if self._state == "suppressed":
            # Разожмён — возвращаемся к "unknown", реальный up/down определит
            # следующая попытка отправки (батч почти всегда пуст: on_event()
            # не копил очередь, пока был подавлен).
            self._set_state("unknown")
        now = time.monotonic()
        if self._state == "down" and now < self._next_retry_ts:
            return
        self._drain_and_send()

    def _drain_and_send(self) -> None:
        """Отправляет до BATCH_MAX свежих конвертов. Peek (не pop) до подтверждения
        успеха — на неудаче батч ОСТАЁТСЯ в очереди для следующей попытки
        (спека: эмиттеры не блокируются, но события, которые ещё В ОЧЕРЕДИ,
        не считаются "потерянными при даунтайме" — потеря только через
        drop-oldest при переполнении в on_event()).

        Stale-TTL (поправка контролёра №1): ПЕРЕД формированием батча очередь
        сканируется целиком и конверты старше MAX_EVENT_AGE_SEC вычищаются
        безусловно (не отправляются НИКОГДА, даже при следующей попытке) —
        иначе долгий даунтайм REST привёл бы к burst стухших событий при
        восстановлении."""
        now = datetime.now(timezone.utc)
        with self._lock:
            fresh: deque[dict[str, Any]] = deque(maxlen=self._queue.maxlen)
            stale_dropped = 0
            for envelope in self._queue:
                if _envelope_age_sec(envelope, now) > MAX_EVENT_AGE_SEC:
                    stale_dropped += 1
                else:
                    fresh.append(envelope)
            if stale_dropped:
                self._queue.clear()
                self._queue.extend(fresh)
                self._dropped_stale_count += stale_dropped
                logger.warning(
                    "EventBridge: %d стухших конвертов (> %.0fс) отброшены при отправке",
                    stale_dropped, MAX_EVENT_AGE_SEC,
                )
            batch = list(self._queue)[:BATCH_MAX]
        if not batch:
            return
        ok = self._post_fn(self._url, {"events": batch}, self._token or "", POST_TIMEOUT_SEC)
        if not ok:
            refreshed = read_bridge_token(self._data_dir)
            if refreshed and refreshed != (self._token or ""):
                self._token = refreshed
                ok = self._post_fn(
                    self._url, {"events": batch}, self._token, POST_TIMEOUT_SEC,
                )
        if ok:
            with self._lock:
                # Во время POST bounded deque может вытеснить часть батча.
                # Удаляем только отправленные объекты, сохраняя новые события.
                sent_ids = {id(envelope) for envelope in batch}
                retained = [envelope for envelope in self._queue
                            if id(envelope) not in sent_ids]
                self._queue.clear()
                self._queue.extend(retained)
                self._sent_count += len(batch)
            self._current_backoff = BACKOFF_MIN_SEC
            self._next_retry_ts = 0.0
            self._set_state("up")
        else:
            with self._lock:
                self._failed_count += len(batch)
            self._next_retry_ts = time.monotonic() + self._current_backoff
            self._current_backoff = min(self._current_backoff * 2, BACKOFF_MAX_SEC)
            self._set_state("down")

    def _set_state(self, new_state: str) -> None:
        with self._lock:
            old_state = self._state
            if old_state == new_state:
                return
            self._state = new_state
        if new_state == "down":
            logger.warning(
                "EventBridge: REST недоступен (%s) — backoff=%.0fs", self._url, self._current_backoff
            )
        elif new_state == "up" and old_state != "unknown":
            logger.info("EventBridge: REST снова доступен (%s)", self._url)
        elif new_state == "suppressed":
            logger.info("EventBridge: подавлен работающим in-process REST (%s)", self._url)
        elif old_state == "suppressed":
            logger.info("EventBridge: in-process REST больше не слушает — мост разожмён")

    # ------------------------------------------------------------------
    # Diagnostics (get_diagnostics.event_bridge, Задача 5)
    # ------------------------------------------------------------------

    def get_diagnostics(self) -> dict[str, Any]:
        with self._lock:
            return {
                "enabled": self._enabled,
                "state": self._state,
                "queue_depth": len(self._queue),
                "sent": self._sent_count,
                "dropped": self._dropped_count,
                "dropped_stale": self._dropped_stale_count,
                "failed": self._failed_count,
                # 🔴 Путь и факт наличия — РАЗНЫЕ вопросы, нужны оба: расхождение
                # каналов конфигурации иначе невидимо (обе стороны читают «свой» файл).
                "token_path": str(self._token_path),
                "token_present": self._token_path.exists(),
            }
