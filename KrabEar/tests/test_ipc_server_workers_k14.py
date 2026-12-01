"""K14: воркеры бизнес-запросов IPCServer и сборка строки запроса.

Покрывает находки триажа K14 (``ipc_server.py``):
  P2-04  slow-loris: таймаут на сообщение, а не на каждый recv()
  P2-05  лимит длины строки проверяется и когда '\\n' пришёл в последнем чанке

Время подменяется детерминированными часами, без sleep; живой сокет и модели
не используются.
"""

from __future__ import annotations

import socket
import sys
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


if __name__ == "__main__":
    unittest.main()
