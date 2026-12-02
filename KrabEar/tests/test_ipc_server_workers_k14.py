"""K14: воркеры бизнес-запросов IPCServer и сборка строки запроса.

Покрывает находки триажа K14 (``ipc_server.py``):
  P2-04  slow-loris: таймаут на сообщение, а не на каждый recv()
  P2-05  лимит длины строки проверяется и когда '\\n' пришёл в последнем чанке
  P1-01  stop() не объявляет квиесценцию при живом (абандонённом) воркере
  P1-02  лимит числа незавершённых воркеров с мгновенным отказом
  P1-03  абандонённый воркер не держит интерпретатор на выходе
  P2-06  TimeoutError из бизнес-логики не маскируется под backstop-таймаут

Гонки сериализуются Event'ами/воротами, а не sleep; живой сокет и модели не
используются.
"""

from __future__ import annotations

import ast
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

import backend.ipc_server as ipc_server_module  # noqa: E402
from backend.ipc_constants import IPC_MAX_MESSAGE_BYTES  # noqa: E402
from backend.ipc_server import (  # noqa: E402
    IPC_CONN_RECV_TIMEOUT_SEC,
    IPCServer,
    _IPC_RECV_CHUNK,
)


# ---------------------------------------------------------------------------
# Вспомогательные заглушки
# ---------------------------------------------------------------------------

class _JSONConnection:
    """Минимальный потоковый сокет с одним JSON-запросом."""

    def __init__(self, request_id: str = "k14", method: str = "ping") -> None:
        payload = {"id": request_id, "method": method, "params": {}}
        self._chunks = [(json.dumps(payload) + "\n").encode("utf-8"), b""]
        self.closed = threading.Event()
        self.sent: list[bytes] = []

    def settimeout(self, _timeout: float | None) -> None:
        pass

    def recv(self, _size: int) -> bytes:
        return self._chunks.pop(0)

    def sendall(self, data: bytes) -> None:
        self.sent.append(data)

    def close(self) -> None:
        self.closed.set()

    def __enter__(self) -> "_JSONConnection":
        return self

    def __exit__(self, *_args: object) -> None:
        self.close()

    def response(self) -> dict:
        if not self.sent:
            raise AssertionError("ответ клиенту не отправлен")
        return json.loads(self.sent[0].decode("utf-8"))


class _GateService:
    """Сервис: каждый вызов считается и блокируется на общих воротах."""

    def __init__(self) -> None:
        self.release = threading.Event()
        self.calls = 0
        self.entered = threading.Semaphore(0)
        self._lock = threading.Lock()

    def handle_request(self, payload: dict) -> dict:
        with self._lock:
            self.calls += 1
        self.entered.release()
        self.release.wait()
        return {"id": payload.get("id"), "ok": True, "result": {}}


def _make_server(test_case: unittest.TestCase, service: object) -> IPCServer:
    temp_dir = tempfile.TemporaryDirectory(prefix="krab-ipc-k14-")
    test_case.addCleanup(temp_dir.cleanup)
    return IPCServer(socket_path=Path(temp_dir.name) / "k14.sock", service=service)


def _start(ipc: IPCServer, conn: _JSONConnection) -> bool:
    """Повторяет контракт accept-loop: сначала занимает semaphore-slot."""
    if not ipc._conn_semaphore.acquire(blocking=False):
        raise AssertionError("IPC semaphore неожиданно исчерпан")
    return ipc._start_connection_handler(conn)


# ---------------------------------------------------------------------------
# P2-04: общий дедлайн на сборку сообщения
# ---------------------------------------------------------------------------

class _TrickleSocket:
    """Каждый recv() отдаёт 1 байт без '\\n' и двигает подставные часы."""

    def __init__(self, clock: "_FakeClock", step_sec: float, limit: int = 200) -> None:
        self._clock = clock
        self._step = step_sec
        self._limit = limit
        self.recv_calls = 0
        self.timeouts: list[float | None] = []

    def settimeout(self, value: float | None) -> None:
        self.timeouts.append(value)

    def recv(self, _size: int) -> bytes:
        self.recv_calls += 1
        if self.recv_calls > self._limit:
            return b""
        self._clock.now += self._step
        return b"x"


class _FakeClock:
    def __init__(self) -> None:
        self.now = 1000.0

    def monotonic(self) -> float:
        return self.now


class _FakeTimeModule:
    """Подмена имени ``time`` только внутри ipc_server (не глобальный time)."""

    def __init__(self, clock: _FakeClock) -> None:
        self.monotonic = clock.monotonic


class RecvDeadlineTestCase(unittest.TestCase):
    """P2-04: 1 байт раз в ~29 с не продлевает чтение бесконечно."""

    def setUp(self) -> None:
        self.ipc = IPCServer(Path("unused.sock"), MagicMock())

    def test_trickle_peer_times_out_on_whole_message_deadline(self) -> None:
        clock = _FakeClock()
        sock = _TrickleSocket(clock, step_sec=IPC_CONN_RECV_TIMEOUT_SEC - 1.0)

        with patch.object(ipc_server_module, "time", _FakeTimeModule(clock)):
            with self.assertRaises(socket.timeout):
                self.ipc._recv_until_newline(sock)

        # Бюджет 30 с на сообщение: после двух чтений по 29 с он исчерпан.
        self.assertLessEqual(sock.recv_calls, 3)

    def test_remaining_budget_is_applied_to_next_recv(self) -> None:
        clock = _FakeClock()
        sock = _TrickleSocket(clock, step_sec=10.0)

        with patch.object(ipc_server_module, "time", _FakeTimeModule(clock)):
            with self.assertRaises(socket.timeout):
                self.ipc._recv_until_newline(sock)

        # Второй recv получает остаток бюджета (≈20 с), а не свежие 30 с.
        self.assertTrue(sock.timeouts, "остаток бюджета не передан сокету")
        self.assertLess(sock.timeouts[0], IPC_CONN_RECV_TIMEOUT_SEC)
        self.assertGreater(sock.timeouts[0], 0.0)

    def test_send_timeout_is_restored_after_tightened_read(self) -> None:
        """Сжатый остаток бюджета не должен остаться таймаутом sendall()."""
        clock = _FakeClock()
        line = b"x" * 3 + b"\n"
        chunks = [line[0:1], line[1:2], line[2:]]

        class _Sock(_TrickleSocket):
            def recv(self_, _size: int) -> bytes:
                chunk = chunks.pop(0)
                clock.now += 10.0
                return chunk

        sock = _Sock(clock, step_sec=0.0)
        with patch.object(ipc_server_module, "time", _FakeTimeModule(clock)):
            result = self.ipc._recv_until_newline(sock)

        self.assertEqual(result, b"xxx")
        self.assertTrue(sock.timeouts, "ожидалось сжатие таймаута на втором recv")
        self.assertEqual(sock.timeouts[-1], IPC_CONN_RECV_TIMEOUT_SEC)

    def test_fast_single_chunk_request_does_not_touch_timeout(self) -> None:
        clock = _FakeClock()

        class _Sock(_TrickleSocket):
            def recv(self_, _size: int) -> bytes:
                return b'{"id": "1"}\n'

        sock = _Sock(clock, step_sec=0.0)
        with patch.object(ipc_server_module, "time", _FakeTimeModule(clock)):
            self.assertEqual(self.ipc._recv_until_newline(sock), b'{"id": "1"}')
        self.assertEqual(sock.timeouts, [])


# ---------------------------------------------------------------------------
# P2-05: лимит длины строки, '\n' в последнем чанке
# ---------------------------------------------------------------------------

class _ChunkedBytesSocket:
    def __init__(self, data: bytes, chunk_size: int) -> None:
        self._data = data
        self._pos = 0
        self._chunk = chunk_size

    def settimeout(self, _t: float | None) -> None:
        pass

    def recv(self, _n: int) -> bytes:
        chunk = self._data[self._pos:self._pos + self._chunk]
        self._pos += len(chunk)
        return chunk


class LineLimitTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self.ipc = IPCServer(Path("unused.sock"), MagicMock())

    def test_oversized_line_with_newline_in_last_chunk_is_rejected(self) -> None:
        data = b"x" * (IPC_MAX_MESSAGE_BYTES + 100) + b"\n"
        sock = _ChunkedBytesSocket(data, _IPC_RECV_CHUNK)
        with self.assertRaises(ValueError):
            self.ipc._recv_until_newline(sock)

    def test_oversized_line_in_single_chunk_is_rejected(self) -> None:
        data = b"x" * (IPC_MAX_MESSAGE_BYTES + 1) + b"\n"
        sock = _ChunkedBytesSocket(data, len(data))
        with self.assertRaises(ValueError):
            self.ipc._recv_until_newline(sock)

    def test_line_exactly_at_limit_is_accepted(self) -> None:
        data = b"x" * IPC_MAX_MESSAGE_BYTES + b"\n"
        sock = _ChunkedBytesSocket(data, _IPC_RECV_CHUNK)
        self.assertEqual(
            self.ipc._recv_until_newline(sock), b"x" * IPC_MAX_MESSAGE_BYTES,
        )

    def test_trailing_bytes_after_newline_are_not_returned(self) -> None:
        sock = _ChunkedBytesSocket(b'{"a": 1}\nGARBAGE', _IPC_RECV_CHUNK)
        self.assertEqual(self.ipc._recv_until_newline(sock), b'{"a": 1}')


# ---------------------------------------------------------------------------
# P1-01: stop() учитывает абандонённых воркеров
# ---------------------------------------------------------------------------

class AbandonedWorkerStopTestCase(unittest.TestCase):
    def test_stop_is_false_while_abandoned_worker_alive_then_true(self) -> None:
        service = _GateService()
        ipc = _make_server(self, service)
        self.addCleanup(service.release.set)
        ipc._request_timeout_sec = 0.05
        conn = _JSONConnection()

        self.assertTrue(_start(ipc, conn))
        self.assertTrue(service.entered.acquire(timeout=2.0))
        # Handler уже отправил backstop-ответ и закрыл conn, воркер ещё жив.
        self.assertTrue(conn.closed.wait(2.0))
        self.assertFalse(conn.response()["ok"])

        self.assertFalse(
            ipc.stop(timeout_sec=0.05),
            "stop() обязан быть False, пока абандонённый воркер не вышел",
        )

        service.release.set()
        self.assertTrue(ipc.stop(timeout_sec=2.0))
        with ipc._handler_threads_lock:
            self.assertEqual(ipc._business_workers, {})

    def test_stop_from_worker_does_not_wait_for_its_own_handler(self) -> None:
        """stop() из handle_request не сжигает бюджет на join родителя."""

        class _SelfStopping:
            ipc: IPCServer | None = None
            result: bool | None = None
            elapsed: float | None = None
            done = threading.Event()

            def handle_request(self_, payload: dict) -> dict:
                started = time.monotonic()
                self_.result = self_.ipc.stop(timeout_sec=3.0)
                self_.elapsed = time.monotonic() - started
                self_.done.set()
                return {"id": payload.get("id"), "ok": True, "result": {}}

        service = _SelfStopping()
        ipc = _make_server(self, service)
        service.ipc = ipc

        self.assertTrue(_start(ipc, _JSONConnection()))
        self.assertTrue(service.done.wait(5.0))
        self.assertFalse(service.result)
        self.assertLess(service.elapsed, 1.5)
        # После выхода воркера и handler-а внешний drain доказывает квиесценцию.
        self.assertTrue(ipc.stop(timeout_sec=2.0))


# ---------------------------------------------------------------------------
# P1-02: лимит воркеров, мгновенный отказ
# ---------------------------------------------------------------------------

class WorkerLimitTestCase(unittest.TestCase):
    def test_third_request_is_rejected_immediately_when_limit_is_two(self) -> None:
        service = _GateService()
        with patch.object(
            ipc_server_module, "_IPC_MAX_BUSINESS_WORKERS", 2, create=True,
        ):
            ipc = _make_server(self, service)
        self.addCleanup(service.release.set)
        ipc._request_timeout_sec = 0.02

        for index in range(2):
            conn = _JSONConnection(f"stuck-{index}")
            self.assertTrue(_start(ipc, conn))
            self.assertTrue(service.entered.acquire(timeout=2.0))
            self.assertTrue(conn.closed.wait(2.0))  # backstop сработал, воркер жив
        with ipc._handler_threads_lock:
            stuck_workers = tuple(getattr(ipc, "_business_workers", {}))

        # Третий запрос не должен ждать backstop: ставим его огромным.
        ipc._request_timeout_sec = 60.0
        third = _JSONConnection("third", method="get_history")
        self.assertTrue(_start(ipc, third))
        self.assertTrue(third.closed.wait(2.0), "отказ обязан быть мгновенным")

        self.assertEqual(service.calls, 2, "лишний воркер не должен стартовать")
        answer = third.response()
        self.assertFalse(answer["ok"])
        self.assertEqual(answer["id"], "third")
        self.assertEqual(answer["error"]["code"], "internal_error")

        # Слоты возвращаются только по фактическому выходу воркеров.
        service.release.set()
        for worker in stuck_workers:
            worker.join(2.0)
        ipc._request_timeout_sec = 5.0
        fourth = _JSONConnection("fourth")
        self.assertTrue(_start(ipc, fourth))
        self.assertTrue(fourth.closed.wait(2.0))
        self.assertTrue(fourth.response()["ok"])

    def test_worker_start_failure_releases_slot_and_registry(self) -> None:
        service = _GateService()
        service.release.set()
        ipc = _make_server(self, service)
        server_sock, client_sock = socket.socketpair()
        client_sock.settimeout(2)
        self.addCleanup(client_sock.close)
        ipc._conn_semaphore.acquire()
        client_sock.sendall(
            (json.dumps({"id": "r", "method": "ping"}) + "\n").encode()
        )
        with patch(
            "threading.Thread.start", side_effect=RuntimeError("no threads"),
        ):
            ipc._handle_connection(server_sock)
        response = json.loads(client_sock.recv(4096))
        self.assertEqual(response["id"], "r")
        self.assertEqual(response["error"]["code"], "internal_error")
        self.assertEqual(service.calls, 0)
        with ipc._handler_threads_lock:
            self.assertEqual(ipc._business_workers, {})
        # Слот воркера вернулся: следующий запрос проходит.
        follow = _JSONConnection("follow")
        self.assertTrue(_start(ipc, follow))
        self.assertTrue(follow.closed.wait(2.0))
        self.assertTrue(follow.response()["ok"])


# ---------------------------------------------------------------------------
# Резерв управляющего пути: насыщение не отказывает в остановке захвата
# ---------------------------------------------------------------------------

_CONTROL_METHODS = (
    "ping",
    "stop_recording",
    "get_recording_state",
    "meeting_stop",
    "get_meeting_live_state",
    "stop_call_assist",
    "get_call_assist_state",
    "live_subs_stop",
    # Барьер безопасного рестарта (scripts/safe_backend_restart.command): close и
    # откат open должны проходить и при занятом общем пуле, иначе сбой kickstart
    # оставит допуск новых сессий закрытым до истечения lease.
    "maintenance_fence_close",
    "maintenance_fence_open",
)


class _SelectiveService:
    """Запросы с ``hang`` висят на общих воротах, прочие отвечают сразу."""

    def __init__(self) -> None:
        self.release = threading.Event()
        self.entered = threading.Semaphore(0)

    def handle_request(self, payload: dict) -> dict:
        if payload.get("hang"):
            self.entered.release()
            self.release.wait()
        return {"id": payload.get("id"), "ok": True, "result": {}}


class ControlReserveTestCase(unittest.TestCase):
    """Все общие слоты зависли: остановить и увидеть захват всё ещё можно."""

    def setUp(self) -> None:
        self.service = _SelectiveService()
        with patch.object(ipc_server_module, "_IPC_MAX_BUSINESS_WORKERS", 2):
            self.ipc = _make_server(self, self.service)
        self.addCleanup(lambda: self.assertTrue(self.ipc.stop(timeout_sec=5.0)))
        self.addCleanup(self.service.release.set)
        for _ in range(2):
            self._hang("transcribe_paths")

    def _hang(self, method: str) -> None:
        self.ipc._request_timeout_sec = 0.02
        with self.assertRaises(ipc_server_module._IPCRequestDeadlineExceeded):
            self.ipc._call_handle_request_bounded({"method": method, "hang": True})
        self.assertTrue(self.service.entered.acquire(timeout=5.0))

    def _call(self, method: object) -> dict:
        self.ipc._request_timeout_sec = 5.0
        return self.ipc._call_handle_request_bounded({"id": "c", "method": method})

    def _assert_refused(self, method: object) -> None:
        with self.assertRaises(ipc_server_module._IPCWorkersExhausted):
            self._call(method)

    def test_saturated_server_still_serves_capture_control(self) -> None:
        for method in _CONTROL_METHODS:
            with self.subTest(method=method):
                self.assertTrue(self._call(method)["ok"])

    def test_saturated_connection_answers_stop_recording(self) -> None:
        conn = _JSONConnection("stop", method="stop_recording")
        self.assertTrue(_start(self.ipc, conn))
        self.assertTrue(conn.closed.wait(5.0))
        self.assertTrue(conn.response()["ok"], conn.response())

    def test_other_methods_cannot_use_the_reserve(self) -> None:
        for method in (
            "start_recording", "meeting_start", "start_call_assist", "get_history",
            "batch", "STOP_RECORDING", ["stop_recording"], None,
        ):
            with self.subTest(method=method):
                self._assert_refused(method)

    def test_saturated_server_still_routes_maintenance_fence_open(self) -> None:
        """Запрос отката барьера доходит до обработчика при занятом общем пуле.

        Проверяется только маршрутизация через резерв: обработчик здесь — заглушка.
        Само открытие барьера, токен и отказ чужому токену — в
        test_maintenance_fence_keg2_09.py.
        """
        conn = _JSONConnection("fence-open", method="maintenance_fence_open")
        self.assertTrue(_start(self.ipc, conn))
        self.assertTrue(conn.closed.wait(5.0))
        self.assertTrue(conn.response()["ok"], conn.response())

    def test_method_name_is_normalised_like_the_dispatcher(self) -> None:
        self.assertTrue(self._call(" stop_recording ")["ok"])

    def test_hung_observer_cannot_starve_stop(self) -> None:
        per_method = ipc_server_module._IPC_CONTROL_RESERVE_PER_METHOD
        for _ in range(per_method):
            self._hang("get_recording_state")
        self._assert_refused("get_recording_state")
        self.assertTrue(self._call("stop_recording")["ok"])

    def test_reserve_is_bounded(self) -> None:
        per_method = ipc_server_module._IPC_CONTROL_RESERVE_PER_METHOD
        self.assertLessEqual(per_method, 4)
        for method in _CONTROL_METHODS:
            for _ in range(per_method):
                self._hang(method)
        for method in _CONTROL_METHODS:
            self._assert_refused(method)
        with self.ipc._handler_threads_lock:
            self.assertEqual(
                len(self.ipc._business_workers), 2 + per_method * len(_CONTROL_METHODS),
            )

    def test_reserve_slot_returns_when_the_worker_cannot_start(self) -> None:
        for _ in range(ipc_server_module._IPC_CONTROL_RESERVE_PER_METHOD + 1):
            with patch("threading.Thread.start", side_effect=RuntimeError("no threads")):
                with self.assertRaisesRegex(RuntimeError, "no threads"):
                    self._call("stop_recording")
        self.assertTrue(self._call("stop_recording")["ok"])

    def test_control_set_matches_real_dispatch_names(self) -> None:
        source = (PROJECT_ROOT / "backend" / "service.py").read_text(encoding="utf-8")
        builder = next(
            node for node in ast.walk(ast.parse(source))
            if isinstance(node, ast.FunctionDef) and node.name == "_build_dispatch_table"
        )
        keys = {
            key.value for node in ast.walk(builder) if isinstance(node, ast.Dict)
            for key in node.keys if isinstance(key, ast.Constant)
        }
        self.assertEqual(set(ipc_server_module._IPC_CONTROL_METHODS), set(_CONTROL_METHODS))
        self.assertEqual(set(_CONTROL_METHODS) - keys, set())


# ---------------------------------------------------------------------------
# P1-03: абандонённый воркер не держит интерпретатор
# ---------------------------------------------------------------------------

_CHILD_SCRIPT = """
import sys, threading
sys.path.insert(0, {root!r})
from pathlib import Path
from unittest.mock import MagicMock
from backend.ipc_server import IPCServer

class Svc:
    def handle_request(self, payload):
        threading.Event().wait()  # навсегда, как зависший deadlock

ipc = IPCServer(Path("x.sock"), Svc())
ipc._request_timeout_sec = 0.05
try:
    ipc._call_handle_request_bounded({{"id": "1", "method": "ping"}})
except TimeoutError:
    print("backstop fired", flush=True)
"""


class InterpreterExitTestCase(unittest.TestCase):
    def test_process_exits_with_abandoned_worker(self) -> None:
        script = _CHILD_SCRIPT.format(root=str(PROJECT_ROOT))
        proc = subprocess.Popen(
            [sys.executable, "-c", script],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"},
        )
        try:
            try:
                out, err = proc.communicate(timeout=20)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.communicate()
                self.fail("процесс завис на выходе из-за абандонённого воркера")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
        self.assertIn("backstop fired", out, err)
        self.assertEqual(proc.returncode, 0, err)


# ---------------------------------------------------------------------------
# P2-06: TimeoutError из бизнес-логики — не backstop
# ---------------------------------------------------------------------------

class HandlerTimeoutErrorTestCase(unittest.TestCase):
    def test_timeout_error_from_handler_is_not_reported_as_backstop(self) -> None:
        class _Raising:
            def handle_request(self, payload: dict) -> dict:
                raise TimeoutError("handler-level timeout")

        ipc = _make_server(self, _Raising())
        ipc._request_timeout_sec = 30.0
        conn = _JSONConnection("raise")
        self.assertTrue(_start(ipc, conn))
        self.assertTrue(conn.closed.wait(5.0))

        answer = conn.response()
        self.assertFalse(answer["ok"])
        self.assertEqual(answer["error"]["code"], "internal_error")
        self.assertNotIn("backstop", answer["error"]["message"])


# ---------------------------------------------------------------------------
# Shutdown-риск: abandoned worker -> stop() False -> hard exit; bulk cancel
# ---------------------------------------------------------------------------

class ShutdownWithAbandonedWorkerTestCase(unittest.TestCase):
    def test_abandoned_worker_triggers_documented_hard_exit_before_close(self) -> None:
        import backend.service as service_module

        service = _GateService()
        ipc = _make_server(self, service)
        self.addCleanup(service.release.set)
        ipc._request_timeout_sec = 0.05
        conn = _JSONConnection()
        self.assertTrue(_start(ipc, conn))
        self.assertTrue(service.entered.acquire(timeout=2.0))
        self.assertTrue(conn.closed.wait(2.0))

        backend = MagicMock()
        backend.close.return_value = True
        handler = MagicMock()
        exits: list[int] = []
        with patch.object(service_module, "_IPC_DRAIN_BUDGET_SEC", 0.05):
            result = service_module._shutdown_backend(
                backend, ipc, handler,
                flush_fn=lambda: None,
                exit_fn=exits.append,
            )

        self.assertFalse(result)
        self.assertEqual(exits, [os.EX_SOFTWARE])
        backend.close.assert_not_called()
        handler.shutdown.assert_not_called()

    def test_bulk_reprocess_cancelled_before_ipc_drain(self) -> None:
        import backend.service as service_module

        events: list[str] = []
        server = MagicMock()
        server.stop.side_effect = lambda **_kw: (events.append("ipc"), True)[1]
        backend = MagicMock()
        backend._bulk_reprocessor.cancel.side_effect = lambda: events.append("cancel")
        backend.close.side_effect = lambda: (events.append("close"), True)[1]
        handler = MagicMock()
        handler.shutdown.side_effect = lambda **_kw: (events.append("meta"), True)[1]

        result = service_module._shutdown_backend(
            backend, server, handler,
            flush_fn=lambda: None, exit_fn=lambda _code: None,
        )

        self.assertTrue(result)
        self.assertEqual(events, ["cancel", "ipc", "close", "meta"])

    def test_bulk_cancel_failure_does_not_abort_teardown(self) -> None:
        import backend.service as service_module

        server = MagicMock()
        server.stop.return_value = True
        backend = MagicMock()
        backend._bulk_reprocessor.cancel.side_effect = RuntimeError("boom")
        backend.close.return_value = True
        handler = MagicMock()
        handler.shutdown.return_value = True

        result = service_module._shutdown_backend(
            backend, server, handler,
            flush_fn=lambda: None, exit_fn=lambda _code: None,
        )

        self.assertTrue(result)
        backend.close.assert_called_once_with()

    def test_missing_bulk_reprocessor_is_tolerated(self) -> None:
        import backend.service as service_module

        server = MagicMock()
        server.stop.return_value = True
        backend = MagicMock()
        backend._bulk_reprocessor = None
        backend.close.return_value = True
        handler = MagicMock()
        handler.shutdown.return_value = True

        self.assertTrue(service_module._shutdown_backend(
            backend, server, handler,
            flush_fn=lambda: None, exit_fn=lambda _code: None,
        ))


if __name__ == "__main__":
    unittest.main()
