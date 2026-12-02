"""Unix-socket IPC server и вспомогательные функции для путей.

Выделено из ``backend/service.py`` в рамках W797 phase 2 (W813).
``BackendService`` остаётся в ``service.py``; ``IPCServer`` отвечает
только за приём подключений и маршрутизацию запросов.
"""

from __future__ import annotations

import concurrent.futures
import json
import logging
import os
import socket
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

from backend.socket_ownership import SocketOwnershipClaim
import backend.ipc_timing as ipc_timing
from backend.plaintext_export_redaction import safe_error, safe_request_id
from backend.ipc_constants import (
    IPC_MAX_MESSAGE_BYTES,
    IPC_SOCKET_BACKLOG,
    IPC_SOCKET_PERMISSIONS,
    IPC_SOCKET_TIMEOUT_SEC,
)

if TYPE_CHECKING:
    from backend.service import BackendService

logger = logging.getLogger("KrabEar.Backend.Service")

# W1767 #1 (HIGH): slow-loris / thread exhaustion guard.
# Принятый коннект без этого таймаута паркует handler-поток навсегда.
IPC_CONN_RECV_TIMEOUT_SEC: float = 30.0

# W1767 #1 (HIGH): максимальное число одновременных handler-потоков.
# При исчерпании новый коннект немедленно закрывается (structured warning).
_IPC_MAX_CONNECTIONS: int = 64

# Размер чанка для сборки потокового сообщения (W1767 #4 MED).
_IPC_RECV_CHUNK: int = 4096

# Живой инцидент 2026-08-04: conn.settimeout(IPC_CONN_RECV_TIMEOUT_SEC) защищает
# ТОЛЬКО recv()/sendall() на сокете — на self.service.handle_request(payload)
# (чистый Python-код между ними) таймаут сокета не действует вообще. Если
# бизнес-логика зависает (deadlock на локе, который никогда не освободится),
# finally: semaphore.release() никогда не срабатывает — поток навсегда
# застревает ВНУТРИ try, до finally. Наблюдение: 11667 срабатываний "лимит 64
# коннектов исчерпан" в логе за 8 дней, растущее в реальном времени — сервер
# накапливает перманентно потерянные слоты, пока не отклоняет ВСЕ подключения,
# включая HealthMonitor-пинги и попытки диктовки.
#
# Потолок ЩЕДРЫЙ и НАМЕРЕННО НЕ равен таймауту конкретного метода: цель —
# не оборвать легитимно долгую операцию, а гарантировать, что связанный с ней
# семафор-слот ОБЯЗАТЕЛЬНО вернётся в пул, даже если бизнес-логика зависла
# навсегда. 180с — с запасом над самым долгим клиентским IPC-таймаутом (Swift
# agent: stop_recording, timeoutSec=120). Абандон рабочего потока (Python не
# умеет принудительно прервать чужой поток) — меньшее зло по сравнению с
# перманентной утечкой слота, которая рано или поздно валит ВЕСЬ IPC-сервер.
#
# K14 (P1-01/02/03): абандонённый воркер НЕ исчезает из учёта. Он остаётся в
# registry (``IPCServer._business_workers``) и держит свой слот
# ``_worker_slots`` до фактического выхода: ``stop()`` не объявляет квиесценцию
# под живым воркером (иначе ``service.close()`` закрыл бы STT-ресурсы под ним),
# число таких воркеров ограничено ``_IPC_MAX_BUSINESS_WORKERS``, а сами воркеры
# — демон-потоки, не удерживающие интерпретатор на выходе.
IPC_REQUEST_TIMEOUT_SEC: float = 180.0

# K14 (P1-02): максимум одновременно ЖИВЫХ воркеров бизнес-запросов (включая
# абандонённые после backstop). Слот возвращает сам воркер при выходе, а не
# handler по таймауту. Равен лимиту коннектов: в штатной работе (каждый коннект
# = не более одного воркера) лимит недостижим и срабатывает только при
# накоплении зависших операций.
_IPC_MAX_BUSINESS_WORKERS: int = 64

# Резерв управляющего пути: когда общие слоты заняты зависшими запросами,
# пользователь обязан суметь остановить захват и увидеть его состояние — иначе
# живая диктовка и 64 зависших запроса дают тупик (stop отклонён, самовыход
# удержан записью). Имена — из ``BackendService._build_dispatch_table``.
_IPC_CONTROL_METHODS: frozenset[str] = frozenset({
    "ping",
    "stop_recording",
    "get_recording_state",
    "meeting_stop",
    "get_meeting_live_state",
    "stop_call_assist",
    "get_call_assist_state",
    "live_subs_stop",
    # Барьер безопасного рестарта (scripts/safe_backend_restart.command): close —
    # перед kickstart, open — откат при его сбое. Откат, отклонённый занятым пулом,
    # оставил бы допуск новых сессий закрытым до истечения lease.
    "maintenance_fence_close",
    "maintenance_fence_open",
})
# Резерв считается ПО МЕТОДАМ: зависший опрос состояния не отнимает слот у stop.
# Всего живых воркеров не больше лимита + это число × число методов. Двух хватает
# на зависший запрос и один параллельный повтор клиента.
_IPC_CONTROL_RESERVE_PER_METHOD: int = 2
#: Метка слота из общего пула (иначе слот — имя метода, чей резерв занят).
_SHARED_SLOT = ""


def _control_method(payload: dict) -> str | None:
    """Имя управляющего метода запроса или None; нормализация как в диспетчере."""
    raw = payload.get("method")
    name = raw.strip() if isinstance(raw, str) else ""
    return name if name in _IPC_CONTROL_METHODS else None


class _IPCRequestDeadlineExceeded(concurrent.futures.TimeoutError):
    """Воркер не вернулся за ``_request_timeout_sec`` (backstop-таймаут).

    Отдельный класс, а не голый ``TimeoutError``: на Python >= 3.11
    ``concurrent.futures.TimeoutError is TimeoutError``, и любой ``TimeoutError``
    из бизнес-логики маскировался бы под зависание (K14 P2-06).
    """


class _IPCWorkersExhausted(RuntimeError):
    """Все слоты воркеров заняты — запрос отклонён без запуска потока."""


@dataclass(frozen=True)
class WorkerSlotState:
    """Счётчики слотов воркеров для монитора тупика (``wedge_self_exit``)."""

    limit: int
    #: Освобождения слотов ОБЩЕГО пула; резерв о прогрессе пула не говорит.
    releases: int
    #: Запросы после последнего освобождения, не получившие общий слот (отклонены
    #: или ушли в резерв); > 0 = общий лимит исчерпан прямо сейчас.
    overflows: int


class _WorkerSlots:
    """Слоты воркеров с учётом «лимит выбран, и ничего не освобождается».

    Узкий лок защищает только счётчики и семафор: чужого кода под ним нет,
    поэтому зависший воркер не может его удерживать.
    """

    def __init__(self, limit: int) -> None:
        self._limit = limit
        self._slots = threading.BoundedSemaphore(limit)
        self._lock = threading.Lock()
        self._releases = 0
        self._overflows = 0
        self._reserved: dict[str, int] = {}

    def acquire(self, control_method: str | None = None) -> str | None:
        """Неблокирующий захват: ``_SHARED_SLOT``, имя метода (резерв) или None.

        Переполнение общего пула учитывается и тогда, когда запрос уходит в
        резерв: иначе тупик, в котором стучится только health-проба, невидим.
        """
        with self._lock:
            if self._slots.acquire(blocking=False):
                return _SHARED_SLOT
            self._overflows += 1
            if control_method is None:
                return None
            used = self._reserved.get(control_method, 0)
            if used >= _IPC_CONTROL_RESERVE_PER_METHOD:
                return None
            self._reserved[control_method] = used + 1
            return control_method

    def release(self, slot: str) -> None:
        with self._lock:
            if slot == _SHARED_SLOT:
                self._slots.release()
                self._releases += 1
                self._overflows = 0
            else:
                self._reserved[slot] -= 1

    def state(self) -> WorkerSlotState:
        with self._lock:
            return WorkerSlotState(self._limit, self._releases, self._overflows)


class IPCServer:
    """Unix socket сервер, который проксирует запросы в BackendService."""

    def __init__(
        self,
        socket_path: Path,
        service: "BackendService",
        *,
        ownership: SocketOwnershipClaim | None = None,
    ) -> None:
        self.socket_path = socket_path
        # Спека 2026-08-22 socket-ownership: production передаёт claim,
        # захваченный в main() ДО тяжёлых side effects; None — embedded/unit
        # вызовы, тогда serve_forever() захватывает и освобождает локальный.
        self._ownership = ownership
        self.service = service
        self._stop_event = threading.Event()
        # Python вызывает signal callback между произвольными bytecode main-
        # потока. Поэтому callback меняет только эту простую метку и не входит
        # в Lock/Event; полный drain выполняется позже из обычного finally.
        self._signal_stop_requested = False
        # W1767 #1 (HIGH): semaphore ограничивает число параллельных коннектов.
        self._conn_semaphore = threading.BoundedSemaphore(_IPC_MAX_CONNECTIONS)
        # Registry нужен не для статистики: shutdown обязан дождаться handlers,
        # иначе service может закрыть STT-ресурсы под выполняющимся запросом.
        self._handler_threads: set[threading.Thread] = set()
        self._handler_threads_lock = threading.Lock()
        # K14: воркеры handle_request (демон-потоки) -> породивший их handler.
        # Под тем же ``_handler_threads_lock``. Воркер остаётся здесь и после
        # backstop-таймаута, пока реально не вышел; parent нужен, чтобы stop(),
        # вызванный изнутри воркера, не ждал handler, который ждёт его самого.
        self._business_workers: dict[threading.Thread, threading.Thread] = {}
        # K14 (P1-02): слот воркера берётся без ожидания ДО старта потока и
        # возвращается самим воркером при выходе.
        self._worker_slots = _WorkerSlots(_IPC_MAX_BUSINESS_WORKERS)
        # Backstop против навсегда зависшего handle_request (2026-08-04) —
        # см. комментарий у IPC_REQUEST_TIMEOUT_SEC. Instance-атрибут (не
        # константа напрямую), чтобы тесты могли подставить короткое значение.
        self._request_timeout_sec = IPC_REQUEST_TIMEOUT_SEC

    def request_stop_from_signal(self) -> None:
        """Попросить accept-loop завершиться без lock, I/O и логирования."""
        self._signal_stop_requested = True

    def worker_slot_state(self) -> WorkerSlotState:
        """Снимок слотов воркеров без ожидания бизнес-локов."""
        return self._worker_slots.state()

    def is_stopping(self) -> bool:
        """True после ``stop()`` или сигнала: дальше действует обычный shutdown."""
        return self._signal_stop_requested or self._stop_event.is_set()

    def stop(self, timeout_sec: float = 1.5) -> bool:
        """Закрывает допуск новых соединений и ждёт активные handlers.

        ``timeout_sec`` — общий бюджет на все потоки, а не таймаут каждого
        ``join()``. Живые после deadline handles остаются в registry, поэтому
        повторный вызов может дождаться их после разблокировки.

        Вызов из самого handler (или из воркера ``handle_request``) закрывает
        admission и дренирует остальные потоки, но возвращает ``False``: текущий
        поток ещё не квиесцирован. Изнутри воркера породивший его handler не
        ждётся — он сам ждёт этого воркера и бюджет ушёл бы впустую.

        K14 (P1-01): в дренаж входят и воркеры ``handle_request``, включая
        абандонённые после backstop-таймаута (их handler уже вышел). Пока такой
        воркер жив, ``stop()`` возвращает ``False``: координатор shutdown тогда
        делает ``os._exit`` ДО ``service.close()`` и не закрывает общий STT-ресурс
        под работающей операцией.

        :returns: ``True`` только после завершения всех handler-потоков и
            воркеров бизнес-запросов.
        """
        timeout = max(0.0, float(timeout_sec))
        deadline = time.monotonic() + timeout
        current = threading.current_thread()
        current_is_registered = False

        # Admission-event ставим до registry-lock: пока coordinator ждёт lock,
        # поздний conn уже будет отвергнут внутри _start_connection_handler.
        # Signal callback сюда больше не входит — он меняет отдельную bool-метку.
        self._stop_event.set()

        while True:
            with self._handler_threads_lock:
                current_is_registered = (
                    current in self._handler_threads
                    or current in self._business_workers
                )
                excluded = {current}
                parent = self._business_workers.get(current)
                if parent is not None:
                    excluded.add(parent)
                pending = self._live_threads_locked(excluded)

            if not pending:
                return not current_is_registered

            for thread in pending:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                thread.join(timeout=remaining)

            with self._handler_threads_lock:
                alive = self._live_threads_locked(excluded)

            if not alive:
                return not current_is_registered
            if time.monotonic() >= deadline:
                logger.warning(
                    "IPC: %d потоков (handlers/воркеров) не завершились за %.2fс",
                    len(alive),
                    timeout,
                    extra={"alive_handlers": len(alive)},
                )
                return False

    def _live_threads_locked(
        self, excluded: set[threading.Thread],
    ) -> list[threading.Thread]:
        """Живые handlers и воркеры, кроме ``excluded``; мёртвых вычищает.

        Вызывать под ``_handler_threads_lock``. Нормальный поток удаляет себя в
        finally; чистка страхует завершение между snapshot и проверкой.
        """
        alive: list[threading.Thread] = []
        for handler in tuple(self._handler_threads):
            if handler in excluded:
                continue
            if handler.is_alive():
                alive.append(handler)
            else:
                self._handler_threads.discard(handler)
        for worker in tuple(self._business_workers):
            if worker in excluded:
                continue
            if worker.is_alive():
                alive.append(worker)
            else:
                self._business_workers.pop(worker, None)
        return alive

    def serve_forever(self) -> None:
        """Основной цикл обработки входящих подключений."""
        # Спека 2026-08-22: bind разрешён только под sidecar-flock claim'ом.
        # prepare_for_bind() удаляет ТОЛЬКО доказанный stale inode (identity
        # re-check под claim'ом); живой listener и не-сокет — отказ без unlink.
        claim = self._ownership
        local_claim = claim is None
        if local_claim:
            claim = SocketOwnershipClaim(self.socket_path)
            claim.acquire()
        try:
            claim.prepare_for_bind()
        except BaseException:
            if local_claim:
                claim.release()
            raise

        # W1767 #5 (MED): сокет создаём ВНУТРИ try/finally — bind() failure
        # (EADDRINUSE, нет прав) больше не утечёт файловый дескриптор.
        # Ранее `server = socket.socket(...)` стоял ДО первого try, поэтому
        # OSError при bind() оставляла fd открытым.
        # Wave 58 LOW-2: umask сужаем ДО bind(), чтобы сокет сразу создавался
        # с owner-only правами (umask 0o022 → нач. perms 0o755 → race window).
        _old_umask = os.umask(0o077)
        try:
            server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        except BaseException:
            os.umask(_old_umask)
            if local_claim:
                claim.release()
            raise
        try:
            try:
                server.bind(str(self.socket_path))
            finally:
                # Восстанавливаем umask сразу после bind — не задерживаем.
                os.umask(_old_umask)
            claim.record_bound_socket()
            os.chmod(str(self.socket_path), IPC_SOCKET_PERMISSIONS)
            server.listen(IPC_SOCKET_BACKLOG)
            claim.mark_listening()
            server.settimeout(IPC_SOCKET_TIMEOUT_SEC)

            logger.info("IPC сервер запущен на %s", self.socket_path)
            while not (
                self._stop_event.is_set() or self._signal_stop_requested
            ):
                try:
                    conn, _ = server.accept()
                    accepted_at = ipc_timing.clock()
                except socket.timeout:
                    continue
                except OSError:
                    if (
                        self._stop_event.is_set()
                        or self._signal_stop_requested
                    ):
                        break
                    raise

                # Сигнал мог прийти, пока accept() ждал соединение. Такой conn
                # уже нельзя передавать бизнес-логике перед shutdown-барьером.
                if self._signal_stop_requested:
                    conn.close()
                    break

                # W1767 #1 (HIGH): проверяем лимит коннектов.
                # BoundedSemaphore.acquire(blocking=False) — не блокирует;
                # при лимите закрываем коннект без запуска потока.
                if not self._conn_semaphore.acquire(blocking=False):
                    logger.warning(
                        "IPC: лимит %d коннектов исчерпан — новый коннект отклонён",
                        _IPC_MAX_CONNECTIONS,
                        extra={"conn_limit": _IPC_MAX_CONNECTIONS},
                    )
                    conn.close()
                    continue

                self._start_connection_handler(conn, accepted_at=accepted_at)
        finally:
            server.close()
            # Удаляем ТОЛЬКО собственный bound inode (тип + st_dev/st_ino);
            # replacement inode чужого процесса не трогаем. Production-claim
            # остаётся захваченным — им владеет lifecycle main().
            claim.cleanup_bound_socket()
            if local_claim:
                claim.release()
            logger.info("IPC сервер остановлен")

    def _start_connection_handler(
        self, conn: socket.socket, *, accepted_at: tuple[int, int] | None = None,
    ) -> bool:
        """Регистрирует и запускает handler для уже занятого semaphore-slot.

        Регистрация происходит до ``start()`` под lifecycle-lock. При shutdown
        или ошибке запуска метод сам закрывает conn и возвращает semaphore-slot.
        """
        should_cleanup = False
        handler: threading.Thread | None = None
        with self._handler_threads_lock:
            if self._stop_event.is_set() or self._signal_stop_requested:
                should_cleanup = True
            else:
                try:
                    handler = threading.Thread(
                        target=self._handle_connection,
                        args=(conn, accepted_at or ipc_timing.clock()),
                        name="ipc-conn",
                        daemon=True,
                    )
                    self._handler_threads.add(handler)
                    handler.start()
                except Exception:
                    if handler is not None:
                        self._handler_threads.discard(handler)
                    logger.exception("IPC: не удалось запустить handler-поток")
                    should_cleanup = True
                else:
                    return True

        if should_cleanup:
            try:
                conn.close()
            except OSError as exc:
                logger.debug("IPC: ошибка закрытия незапущенного conn: %s", exc)
            finally:
                self._conn_semaphore.release()
        return False

    def _call_handle_request_bounded(self, payload: dict) -> dict:
        """Вызывает ``self.service.handle_request`` с backstop-таймаутом.

        См. комментарий у ``IPC_REQUEST_TIMEOUT_SEC``. K14: воркер — явный
        демон-поток + ``Future`` (результат/исключение кладёт сам поток), а не
        ``ThreadPoolExecutor``: поток пула недемонический и на выходе Python
        join'ится через ``threading._register_atexit``, т.е. абандонённый воркер
        вешал бы завершение процесса даже после ``pool.shutdown(wait=False)``.
        Воркер учитывается в ``_business_workers`` и держит слот
        ``_worker_slots`` до фактического выхода, поэтому ``stop()`` его видит, а
        число зависших воркеров ограничено.

        :raises _IPCRequestDeadlineExceeded: business-логика не вернулась за
            ``self._request_timeout_sec`` — вызывающая сторона обязана
            перехватить это исключение и вернуть клиенту честный ответ.
            ``TimeoutError`` самой бизнес-логики пробрасывается как есть.
        :raises _IPCWorkersExhausted: слоты воркеров исчерпаны (для управляющих
            методов — и их резерв) — отказ мгновенный, без ожидания и без запуска
            потока (health-проба не смеет ждать).
        """
        timing_trace = ipc_timing.current()
        slot = self._worker_slots.acquire(_control_method(payload))
        if slot is None:
            logger.warning(
                "IPC: лимит %d воркеров запросов исчерпан — запрос отклонён",
                _IPC_MAX_BUSINESS_WORKERS,
                extra={"worker_limit": _IPC_MAX_BUSINESS_WORKERS},
            )
            raise _IPCWorkersExhausted(
                f"исчерпан лимит {_IPC_MAX_BUSINESS_WORKERS} воркеров запросов"
            )

        future: concurrent.futures.Future = concurrent.futures.Future()

        def run_request() -> None:
            try:
                try:
                    with ipc_timing.bind(timing_trace):
                        ipc_timing.mark("worker_started")
                        try:
                            result = self.service.handle_request(payload)
                        finally:
                            ipc_timing.mark("dispatch_finished")
                except BaseException as exc:  # как ThreadPoolExecutor: в Future
                    future.set_exception(exc)
                else:
                    future.set_result(result)
            finally:
                self._release_worker(threading.current_thread(), slot)

        try:
            ipc_timing.record(timing_trace, "worker_submitted")
            parent = threading.current_thread()
            # Регистрация ДО start() под lifecycle-lock (как у handler): stop()
            # не может увидеть воркер «ещё не живым» и счесть его завершённым.
            with self._handler_threads_lock:
                worker = threading.Thread(
                    target=run_request, name="ipc-worker", daemon=True,
                )
                self._business_workers[worker] = parent
                try:
                    worker.start()
                except BaseException:
                    self._business_workers.pop(worker, None)
                    raise
        except BaseException:
            # Поток не стартовал — вернуть слот здесь (иначе его вернул бы воркер).
            self._worker_slots.release(slot)
            raise

        # НЕ ждём абандонённый воркер дольше backstop — иначе backstop
        # бессмысленен (снова заблокируемся на той же зависшей операции).
        done, _ = concurrent.futures.wait(
            (future,), timeout=self._request_timeout_sec,
        )
        if not done:
            raise _IPCRequestDeadlineExceeded(
                f"handle_request не вернулся за {self._request_timeout_sec}с"
            )
        return future.result()

    def _release_worker(self, worker: threading.Thread, slot: str) -> None:
        """Снимает воркер с учёта и возвращает его слот (вызывает сам воркер)."""
        try:
            with self._handler_threads_lock:
                self._business_workers.pop(worker, None)
        finally:
            self._worker_slots.release(slot)

    def _handle_connection(
        self, conn: socket.socket, accepted_at: tuple[int, int] | None = None,
    ) -> None:
        """Чтение одной JSON-команды и возврат JSON-ответа.

        Выполняется в отдельном потоке на коннект. Socket закрываем здесь же
        через `with conn:` — вызывающая сторона (accept-loop) не trackает.

        W1767 #1: семафор освобождается в finally-блоке независимо от исхода.
        W1767 #4: recv заменён на цикл до '\\n' с защитой от memory-DoS.
        """
        connection_started = ipc_timing.clock()
        timing_trace = None
        try:
            # W1767 #1 (HIGH): принятый коннект получает явный recv-таймаут.
            # Без этого peer, который подключился но молчит, навсегда паркует
            # данный handler-поток; semaphore slot не будет освобождён.
            conn.settimeout(IPC_CONN_RECV_TIMEOUT_SEC)

            with conn:
                try:
                    # W1767 #4 (MED): читаем до '\n' накопительным циклом.
                    # POSIX stream НЕ гарантирует целое сообщение за один recv().
                    # Большие payload (live_subs_ingest ~42 KB, transcribe_paths)
                    # могут прийти фрагментами → json.loads кидал бы JSONDecodeError.
                    raw = self._recv_until_newline(conn)
                    if not raw:
                        return
                    text = raw.decode("utf-8").strip()
                    payload = json.loads(text)
                    if not isinstance(payload, dict):
                        raise ValueError("payload должен быть JSON-объектом")
                    timing_trace = ipc_timing.STORE.begin(payload)
                    ipc_timing.record(timing_trace, "accepted", accepted_at or connection_started)
                    ipc_timing.record(timing_trace, "connection_started", connection_started)
                    ipc_timing.record(timing_trace, "request_decoded")
                except socket.timeout:
                    # W1767 #1 (HIGH): slow-loris guard — тихо закрываем коннект.
                    logger.debug(
                        "IPC: коннект закрыт по recv-таймауту (%ss) — slow-loris guard",
                        IPC_CONN_RECV_TIMEOUT_SEC,
                    )
                    return
                except Exception:
                    response = {
                        "id": None,
                        "ok": False,
                        "error": {"code": "invalid_json", "message": "Некорректный JSON-запрос"},
                    }
                    try:
                        conn.sendall((json.dumps(response, ensure_ascii=False) + "\n").encode("utf-8"))
                    except (BrokenPipeError, ConnectionResetError, OSError):
                        # Swift client disconnected before response sent — normal during
                        # crash/quit mid-call.  Log at debug, not error.
                        logger.debug("IPC client disconnected before invalid_json response")
                    except Exception:
                        # Неразобранный input не даёт доверенного auth context.
                        logger.error("Ошибка отправки invalid_json-ответа")
                    return

                try:
                    with ipc_timing.bind(timing_trace):
                        response = self._call_handle_request_bounded(payload)
                except _IPCWorkersExhausted:
                    # K14 P1-02: слоты воркеров заняты зависшими запросами. Отказ
                    # мгновенный: заклинивший бэкенд должен быстро отвечать
                    # ошибкой, а не зависать. Остановка и наблюдение захвата (и
                    # ping) идут через резерв, см. _IPC_CONTROL_METHODS. Сам по
                    # себе отказ рестарт не запускает (Swift в launchd-режиме не
                    # считает backendError признаком wedge): если общий пул не
                    # освобождается, backend выходит сам — см.
                    # backend/wedge_self_exit.py.
                    response = {
                        "id": safe_request_id(payload),
                        "ok": False,
                        "error": {
                            "code": "internal_error",
                            "message": "backend перегружен: слишком много незавершённых запросов",
                        },
                    }
                except _IPCRequestDeadlineExceeded:
                    ipc_timing.record(timing_trace, "backstop_timeout")
                    # Имя берём только из реальной таблицы, а не отражаем input.
                    method = payload.get("method")
                    dispatch = getattr(self.service, "_dispatch_table", {})
                    if not isinstance(method, str) or not isinstance(dispatch, dict) or method not in dispatch:
                        method = "<unknown>"
                    # Живой инцидент 2026-08-04: зависшая бизнес-логика (deadlock)
                    # без этого backstop'а держит семафор-слот НАВСЕГДА — не
                    # symptom-фикс, а страховка независимо от конкретной причины
                    # зависания. Рабочий поток абандонится (Python не может
                    # принудительно прервать чужой поток) — это меньшее зло
                    # по сравнению с перманентной утечкой connection-слота.
                    logger.error(
                        "handle_request завис дольше %.0fс (method=%s) — "
                        "backstop-таймаут, слот освобождён, рабочий поток абандонен",
                        self._request_timeout_sec,
                        method,
                    )
                    response = {
                        "id": safe_request_id(payload),
                        "ok": False,
                        "error": {
                            "code": "internal_error",
                            "message": "backend завис при обработке запроса (backstop timeout)",
                        },
                    }
                except Exception as exc:
                    message, trace = safe_error(exc, context=payload, with_traceback=True)
                    logger.error("Непойманная ошибка в handle_request: %s\n%s", message, trace)
                    response = {
                        "id": safe_request_id(payload),
                        "ok": False,
                        "error": {"code": "internal_error", "message": message},
                    }
                try:
                    encoded_response = (json.dumps(response, ensure_ascii=False) + "\n").encode("utf-8")
                    ipc_timing.record(timing_trace, "response_serialized")
                    ipc_timing.record(timing_trace, "send_started")
                    conn.sendall(encoded_response)
                    ipc_timing.record(timing_trace, "send_finished")
                except (BrokenPipeError, ConnectionResetError, OSError) as exc:
                    ipc_timing.record(timing_trace, "send_failed")
                    # Swift client disconnected before response sent — common when the
                    # agent crashes or quits mid-call.  Log at debug, not error.
                    logger.debug(
                        "IPC client disconnected before response: %s",
                        safe_error(exc, context={"request": payload, "response": response})[0],
                    )
                except Exception as exc:
                    ipc_timing.record(timing_trace, "send_failed")
                    message, trace = safe_error(
                        exc, context={"request": payload, "response": response}, with_traceback=True,
                    )
                    logger.error("Ошибка отправки ответа клиенту: %s\n%s", message, trace)
        finally:
            # W1767 #1 (HIGH): освобождаем семафор в любом случае,
            # в том числе при socket.timeout (slow-loris guard).
            try:
                self._conn_semaphore.release()
            finally:
                # Удаляем именно текущий поток: handle может завершиться в любой
                # точке и должен исчезнуть из registry даже при ошибке release().
                with self._handler_threads_lock:
                    self._handler_threads.discard(threading.current_thread())

    # ------------------------------------------------------------------
    # W1767 #4 (MED): вспомогательный метод сборки потокового сообщения
    # ------------------------------------------------------------------

    def _recv_until_newline(
        self,
        conn: socket.socket,
        *,
        clock: Callable[[], float] | None = None,
    ) -> bytes:
        """Читает байты из коннекта до появления символа '\\n'.

        Собирает чанки по ``_IPC_RECV_CHUNK`` байт; прерывается как только
        буфер содержит '\\n'.  Возвращает содержимое ДО первого '\\n'.

        Защита от memory-DoS: если до '\\n' накоплено > ``IPC_MAX_MESSAGE_BYTES``
        байт — бросает ``ValueError``. Предел действует и на строку, чей '\\n'
        пришёл в последнем чанке (K14 P2-05): принятая строка никогда не длиннее
        ``IPC_MAX_MESSAGE_BYTES``.

        Защита от slow-loris (K14 P2-04): ``IPC_CONN_RECV_TIMEOUT_SEC`` — бюджет
        на ВСЮ сборку сообщения, а не на каждый ``recv()``. Пир, шлющий по байту
        раз в ~29 с, иначе держал бы handler-поток и слот семафора неограниченно.
        Первый ``recv()`` использует таймаут, уже выставленный вызывающим на
        сокете (полный бюджет); каждый следующий получает остаток.

        :param clock: монотонные часы (для детерминированных тестов).
        :raises ValueError: превышен лимит IPC_MAX_MESSAGE_BYTES.
        :raises socket.timeout: бюджет сборки сообщения исчерпан.
        """
        now = clock if clock is not None else time.monotonic
        budget = IPC_CONN_RECV_TIMEOUT_SEC
        deadline = now() + budget
        buf = bytearray()
        tightened = False
        try:
            while True:
                if buf:
                    remaining = deadline - now()
                    if remaining <= 0:
                        raise socket.timeout("IPC: сообщение не собрано за отведённое время")
                    conn.settimeout(remaining)
                    tightened = True
                chunk = conn.recv(_IPC_RECV_CHUNK)
                if not chunk:
                    # Пир закрыл коннект без сообщения.
                    return b""
                scan_from = len(buf)
                buf += chunk
                newline = buf.find(b"\n", scan_from)
                if newline >= 0:
                    # Берём только первое сообщение (до первой '\n').
                    if newline > IPC_MAX_MESSAGE_BYTES:
                        self._reject_oversized_message()
                    return bytes(buf[:newline])
                if len(buf) > IPC_MAX_MESSAGE_BYTES:
                    # W1767 #4 (MED): memory-DoS guard — сброс коннекта.
                    self._reject_oversized_message()
        finally:
            if tightened:
                # Сжатый остаток бюджета не должен стать таймаутом sendall().
                try:
                    conn.settimeout(budget)
                except OSError:
                    pass

    @staticmethod
    def _reject_oversized_message() -> None:
        logger.warning(
            "IPC: сообщение превысило лимит %d байт — коннект закрыт",
            IPC_MAX_MESSAGE_BYTES,
            extra={"limit_bytes": IPC_MAX_MESSAGE_BYTES},
        )
        raise ValueError(
            f"IPC message exceeded {IPC_MAX_MESSAGE_BYTES} bytes without newline"
        )


def default_data_dir() -> Path:
    """Каталог состояния приложения в профиле пользователя."""
    return Path.home() / "Library" / "Application Support" / "KrabEar"


def default_socket_path(data_dir: Path) -> Path:
    """Путь Unix socket внутри того же каталога состояния."""
    return data_dir / "krabear.sock"
