"""K14: самовыход backend из тупика «все слоты IPC-воркеров зависли».

Решение владельца 02.12.2026: когда лимит воркеров исчерпан, запросы
отклоняются и ни один слот не освобождается дольше grace-периода, backend
обязан выйти сам (его поднимет launchd) — но никогда во время захвата аудио.

Тесты НИКОГДА не зовут ``os._exit`` в процессе pytest: ``exit_fn`` инъектируется,
настоящий выход проверяется только в подпроцессе с ограниченным ожиданием.
"""
from __future__ import annotations

import ast
import base64
import io
import json
import logging
import os
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
import wave
from pathlib import Path
from unittest import mock

import numpy as np

PROJECT_ROOT = Path(__file__).resolve().parents[1]
TESTS_DIR = Path(__file__).resolve().parent
for _path in (str(PROJECT_ROOT), str(TESTS_DIR)):
    if _path not in sys.path:
        sys.path.insert(0, _path)

import backend.activity_diagnostics as activity_diagnostics  # noqa: E402
import backend.ipc_server as ipc_server_module  # noqa: E402
import backend.wedge_self_exit as wedge  # noqa: E402
from backend.call_stt_service import CallSTTService  # noqa: E402
from backend.maintenance_fence import MaintenanceFence  # noqa: E402

import test_recording_spill_wiring as wiring  # noqa: E402

_LIMIT = 2


class _Component:
    """Фейковый компонент пробы: состояние меняет сам тест."""

    def __init__(self) -> None:
        self.reasons: list[str] = []
        self.state = "idle"
        self.error: Exception | None = None

    def activity_snapshot(self) -> dict:
        if self.error is not None:
            raise self.error
        return {"known": self.state != "unknown", "state": self.state, "busy_reasons": []}

    def self_exit_blockers(self) -> list[str]:
        if self.error is not None:
            raise self.error
        return list(self.reasons)


class _HangingService:
    """``hang`` не возвращается, пока тест не отпустит свой gate; прочее — мгновенно."""

    def __init__(self) -> None:
        self.gates: list[threading.Event] = []
        self.release_all = threading.Event()
        self._dispatch_table: dict = {}
        self._maintenance_fence = MaintenanceFence()
        self._recording_core_svc = _Component()
        self._call_stt = _Component()
        self._meeting_svc = _Component()
        self._call_assist = _Component()

    def handle_request(self, payload: dict) -> dict:
        if payload.get("method") == "hang" or payload.get("hang"):
            gate = threading.Event()
            self.gates.append(gate)
            while not (gate.wait(0.01) or self.release_all.is_set()):
                pass
        return {"id": payload.get("id"), "ok": True}


class _Clock:
    def __init__(self, start: float) -> None:
        self.now = start

    def __call__(self) -> float:
        return self.now


def _settled(probe) -> list[str]:
    """Ответ пробы, когда фоновые потоки отпустили лок: «unknown» по занятому
    локу — штатный fail-closed ответ, но не то, что проверяет вызывающий тест."""
    deadline = time.monotonic() + 5.0
    while True:
        reasons = probe()
        if not any(r.endswith("_unknown") for r in reasons) or time.monotonic() >= deadline:
            return reasons
        time.sleep(0.01)


class _MonitorTestCase(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.data_dir = Path(tmp.name)
        self.ledger_path = self.data_dir / "wedge_self_exit.json"
        limit = mock.patch.object(ipc_server_module, "_IPC_MAX_BUSINESS_WORKERS", _LIMIT)
        limit.start()
        self.addCleanup(limit.stop)
        # Метка живого аудио процессная: чужие тесты не должны влиять на пробу.
        stamp = mock.patch.object(activity_diagnostics, "_last_live_audio", None, create=True)
        stamp.start()
        self.addCleanup(stamp.stop)
        self.clock = _Clock(1000.0)
        self.wall = _Clock(1_800_000_000.0)
        self.exits: list[int] = []
        self.service, self.server = self._new_backend()

    def _new_backend(self):
        service = _HangingService()
        server = ipc_server_module.IPCServer(self.data_dir / "s.sock", service)
        server._request_timeout_sec = 0.02
        self.addCleanup(self._release, service, server)
        return service, server

    def _release(self, service, server) -> None:
        service.release_all.set()
        self.assertTrue(server.stop(timeout_sec=5.0))

    def _hang_one(self, server) -> None:
        started = len(server.service.gates)
        with self.assertRaises(ipc_server_module._IPCRequestDeadlineExceeded):
            server._call_handle_request_bounded({"method": "hang"})
        # Под нагрузкой backstop может сработать раньше, чем воркер дошёл до gate.
        deadline = time.monotonic() + 5.0
        while len(server.service.gates) == started:
            self.assertLess(time.monotonic(), deadline, "воркер не дошёл до зависания")
            time.sleep(0.005)

    def _reject_one(self, server) -> None:
        with self.assertRaises(ipc_server_module._IPCWorkersExhausted):
            server._call_handle_request_bounded({"method": "get_history"})

    def _ping(self, server=None) -> None:
        """Health-проба: при выбранном общем лимите идёт через резерв."""
        server = server or self.server
        previous, server._request_timeout_sec = server._request_timeout_sec, 5.0
        try:
            self.assertTrue(server._call_handle_request_bounded({"method": "ping"})["ok"])
        finally:
            server._request_timeout_sec = previous

    def _wedge(self, server=None) -> None:
        server = server or self.server
        for _ in range(_LIMIT):
            self._hang_one(server)
        self._reject_one(server)

    def _release_one(self, service, server) -> None:
        """Отпустить один зависший запрос и дождаться возврата его слота."""
        before = server.worker_slot_state().releases
        next(g for g in service.gates if not g.is_set()).set()
        deadline = time.monotonic() + 5.0
        while server.worker_slot_state().releases == before:
            self.assertLess(time.monotonic(), deadline, "слот не освободился")
            time.sleep(0.005)

    def _monitor(self, **overrides):
        options = dict(
            supervised=True,
            clock=self.clock,
            wall_clock=self.wall,
            exit_fn=self.exits.append,
            flush_fn=lambda: None,
            dump_fn=lambda: None,
        )
        options.update(overrides)
        server = options.pop("server", self.server)
        service = options.pop("service", self.service)
        monitor = wedge.WedgeSelfExitMonitor(server, service, self.data_dir, **options)
        self.addCleanup(monitor.stop)
        return monitor

    def _run_past_grace(self, monitor) -> str:
        self.assertEqual(monitor.tick(), "waiting")
        self.clock.now += wedge.WEDGE_GRACE_SEC + 1
        return monitor.tick()

    def _drain_log(self) -> None:
        """Лог монитора асинхронный: дождаться его внутри ``assertLogs``."""
        self.assertTrue(wedge._LOG.drain(5.0), "очередь лога монитора не вышла")

    def _admits(self, service=None) -> bool:
        fence = (service or self.service)._maintenance_fence
        return fence.status()["state"] == "open"


class WedgeDetectionTestCase(_MonitorTestCase):
    def test_wedge_exits_after_grace_even_if_clients_stop_asking(self) -> None:
        self._wedge()  # ровно один отказ, дальше клиенты молчат
        monitor = self._monitor()
        self.assertEqual(monitor.tick(), "waiting")
        self.clock.now += wedge.WEDGE_GRACE_SEC - 1
        self.assertEqual(monitor.tick(), "waiting")
        self.assertEqual(self.exits, [])
        self.clock.now += 2
        with self.assertLogs(wedge.logger, level="ERROR") as logs:
            self.assertEqual(monitor.tick(), "exit")
        self.assertEqual(self.exits, [wedge.WEDGE_EXIT_CODE])
        self.assertIn(f"limit={_LIMIT}", "\n".join(logs.output))
        self.assertEqual(len(json.loads(self.ledger_path.read_text())["exits"]), 1)
        # Перед выходом допуск новых сессий закрыт.
        self.assertIsNone(self.service._maintenance_fence.admit("recording"))

    def test_full_slots_without_rejections_is_not_a_wedge(self) -> None:
        for _ in range(_LIMIT):
            self._hang_one(self.server)
        monitor = self._monitor()
        self.assertEqual(monitor.tick(), "no_wedge")
        self.clock.now += wedge.WEDGE_GRACE_SEC * 3
        self.assertEqual(monitor.tick(), "no_wedge")
        self.assertEqual(self.exits, [])

    def test_slow_but_progressing_load_never_exits(self) -> None:
        self._wedge()
        monitor = self._monitor()
        for _ in range(5):
            self.assertEqual(monitor.tick(), "waiting")
            self.clock.now += wedge.WEDGE_GRACE_SEC * 0.8
            self.assertEqual(monitor.tick(), "waiting")
            # Один запрос всё-таки завершился, слот тут же занят новым.
            self._release_one(self.service, self.server)
            self.assertEqual(monitor.tick(), "no_wedge")
            self._hang_one(self.server)
            self._reject_one(self.server)
        self.assertEqual(self.exits, [])

    def test_release_between_two_ticks_restarts_grace(self) -> None:
        self._wedge()
        monitor = self._monitor()
        self.assertEqual(monitor.tick(), "waiting")
        self.clock.now += wedge.WEDGE_GRACE_SEC + 1
        self._release_one(self.service, self.server)
        self._hang_one(self.server)
        self._reject_one(self.server)
        self.assertEqual(monitor.tick(), "waiting")
        self.assertEqual(self.exits, [])

    def test_release_during_capture_probe_aborts_and_reopens_admission(self) -> None:
        self._wedge()
        monitor = self._monitor()
        case = self

        class _ReleasingComponent(_Component):
            def activity_snapshot(inner) -> dict:
                case._release_one(case.service, case.server)
                return super().activity_snapshot()

        self.service._meeting_svc = _ReleasingComponent()
        self.assertEqual(self._run_past_grace(monitor), "episode_ended")
        self.assertEqual(self.exits, [])
        self.assertTrue(self._admits())
        self.assertFalse(self.ledger_path.exists())

    def test_stopping_server_is_left_to_normal_shutdown(self) -> None:
        self._wedge()
        monitor = self._monitor()
        self.assertEqual(monitor.tick(), "waiting")
        self.clock.now += wedge.WEDGE_GRACE_SEC + 1
        self.server.request_stop_from_signal()
        self.assertEqual(monitor.tick(), "server_stopping")
        self.assertEqual(self.exits, [])

    def test_monitor_thread_runs_while_all_workers_hang(self) -> None:
        self._wedge()
        exited = threading.Event()

        def exit_fn(code: int) -> None:
            self.exits.append(code)
            exited.set()

        monitor = self._monitor(
            clock=time.monotonic, exit_fn=exit_fn, grace_sec=0.05, interval_sec=0.01,
        )
        monitor.start()
        self.assertTrue(exited.wait(5.0))
        monitor.stop()
        self.assertEqual(self.exits[0], wedge.WEDGE_EXIT_CODE)

    def test_hung_telemetry_flush_cannot_block_the_exit(self) -> None:
        self._wedge()
        unblock = threading.Event()
        self.addCleanup(unblock.set)
        monitor = self._monitor(flush_fn=lambda: unblock.wait(30), report_budget_sec=0.1)
        started = time.monotonic()
        self.assertEqual(self._run_past_grace(monitor), "exit")
        self.assertLess(time.monotonic() - started, 5.0)
        self.assertEqual(self.exits, [wedge.WEDGE_EXIT_CODE])

    def test_grace_is_far_above_the_per_request_backstop(self) -> None:
        self.assertGreaterEqual(wedge.WEDGE_GRACE_SEC, 5 * ipc_server_module.IPC_REQUEST_TIMEOUT_SEC)
        self.assertNotIn(wedge.WEDGE_EXIT_CODE, (0, 1, os.EX_SOFTWARE, os.EX_TEMPFAIL, os.EX_CANTCREAT))


class ControlTrafficTestCase(_MonitorTestCase):
    """Резерв управляющего пути не скрывает тупик общего пула."""

    def test_control_only_clients_still_reveal_the_wedge(self) -> None:
        for _ in range(_LIMIT):
            self._hang_one(self.server)
        self._ping()  # ни одного отказа: клиент шлёт только пробы
        monitor = self._monitor()
        self.assertEqual(self._run_past_grace(monitor), "exit")

    def test_reserve_traffic_does_not_restart_grace(self) -> None:
        self._wedge()
        monitor = self._monitor()
        self.assertEqual(monitor.tick(), "waiting")
        self.clock.now += wedge.WEDGE_GRACE_SEC - 1
        before = self.server.worker_slot_state().releases
        self._ping()
        self.assertEqual(monitor.tick(), "waiting")
        self.clock.now += 2
        self.assertEqual(monitor.tick(), "exit")
        self.assertEqual(self.server.worker_slot_state().releases, before)

    def test_freed_reserve_worker_is_not_progress(self) -> None:
        self._wedge()
        started = len(self.service.gates)
        with self.assertRaises(ipc_server_module._IPCRequestDeadlineExceeded):
            self.server._call_handle_request_bounded({"method": "stop_recording", "hang": True})
        deadline = time.monotonic() + 5.0
        while len(self.service.gates) == started:
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.005)
        before = self.server.worker_slot_state()
        with self.server._handler_threads_lock:
            workers = len(self.server._business_workers)
        self.service.gates[-1].set()
        while True:
            with self.server._handler_threads_lock:
                if len(self.server._business_workers) < workers:
                    break
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.005)
        time.sleep(0.05)  # слот возвращается сразу после снятия с учёта
        self.assertEqual(self.server.worker_slot_state(), before)


class FinalRecheckTestCase(_MonitorTestCase):
    """Пока идёт отчёт перед выходом, мир может измениться — тогда не выходим."""

    def _abort_during_report(self, during, expected: str):
        self._wedge()
        fired: list[int] = []

        def flush() -> None:
            if not fired:
                fired.append(1)
                during()

        monitor = self._monitor(flush_fn=flush)
        self.assertEqual(self._run_past_grace(monitor), expected)
        self.assertEqual(self.exits, [])
        self.assertEqual(json.loads(self.ledger_path.read_text())["exits"], [], "бронь не возвращена")
        self.assertTrue(self._admits())
        return monitor

    def test_live_stream_starting_during_report_aborts_exit(self) -> None:
        monitor = self._abort_during_report(activity_diagnostics.mark_live_audio, "capture_active")
        activity_diagnostics._last_live_audio -= wedge.LIVE_AUDIO_HOLD_SEC + 1
        self.assertEqual(monitor.tick(), "exit")

    def test_call_turn_starting_during_report_aborts_exit(self) -> None:
        component = self.service._call_stt
        monitor = self._abort_during_report(
            lambda: setattr(component, "reasons", ["call_stt_inflight"]), "capture_active",
        )
        component.reasons = []
        self.assertEqual(monitor.tick(), "exit")

    def test_slot_freed_during_report_aborts_exit(self) -> None:
        self._abort_during_report(
            lambda: self._release_one(self.service, self.server), "episode_ended",
        )

    def test_report_that_cannot_start_does_not_cancel_the_exit(self) -> None:
        self._wedge()
        monitor = self._monitor()
        self.assertEqual(monitor.tick(), "waiting")
        self.clock.now += wedge.WEDGE_GRACE_SEC + 1
        with mock.patch("threading.Thread.start", side_effect=RuntimeError("no threads")):
            self.assertEqual(monitor.tick(), "exit")
        self.assertEqual(self.exits, [wedge.WEDGE_EXIT_CODE])


class _StuckLogTestCase(unittest.TestCase):
    """Зависший поток держит лок log-handler: монитор и fence обязаны жить."""

    def _hold_log_lock(self) -> None:
        handler = logging.StreamHandler(io.StringIO())
        loggers = (wedge.logger, logging.getLogger("KrabEar.Backend.MaintenanceFence"))
        for logger in loggers:
            logger.addHandler(handler)
            self.addCleanup(logger.removeHandler, handler)
        held = threading.Event()
        release = threading.Event()

        def hold() -> None:
            handler.acquire()
            try:
                held.set()
                release.wait(15.0)
            finally:
                handler.release()

        thread = threading.Thread(target=hold, daemon=True)
        thread.start()
        self.addCleanup(thread.join, 5.0)
        self.addCleanup(release.set)
        self.assertTrue(held.wait(5.0))

    def _bounded(self, fn):
        box: dict = {}
        thread = threading.Thread(target=lambda: box.update(result=fn()), daemon=True)
        thread.start()
        thread.join(3.0)
        self.assertFalse(thread.is_alive(), "поток заблокирован на логе или на локе под логом")
        self.assertIn("result", box)
        return box["result"]


class WedgeInLoggingTestCase(_StuckLogTestCase, _MonitorTestCase):
    def test_exit_happens_while_a_log_handler_lock_is_held(self) -> None:
        self._wedge()
        dumps: list[int] = []
        monitor = self._monitor(report_budget_sec=0.2, dump_fn=lambda: dumps.append(1))
        self._hold_log_lock()
        self.assertEqual(self._bounded(lambda: self._run_past_grace(monitor)), "exit")
        self.assertEqual(self.exits, [wedge.WEDGE_EXIT_CODE])
        self.assertEqual(dumps, [1], "дамп стеков не должен ждать logging")

    def test_held_exit_returns_and_admission_still_works(self) -> None:
        self._wedge()
        self.service._recording_core_svc.reasons = ["recording_active"]
        monitor = self._monitor()
        self._hold_log_lock()
        self.assertEqual(self._bounded(lambda: self._run_past_grace(monitor)), "capture_active")
        fence = self.service._maintenance_fence
        ticket = self._bounded(lambda: fence.admit("recording"))
        self.assertIsNotNone(ticket)
        fence.release(ticket)

    def test_failing_probe_and_broken_ledger_do_not_block(self) -> None:
        self._wedge()
        monitor = self._monitor()
        self._hold_log_lock()
        self.service._recording_core_svc.error = RuntimeError("boom")
        self.assertEqual(self._bounded(lambda: self._run_past_grace(monitor)), "capture_active")
        self.ledger_path.write_text("{не json", encoding="utf-8")
        self.assertEqual(self._bounded(monitor.tick), "ledger_corrupt")

    def test_log_backlog_stays_bounded(self) -> None:
        self._hold_log_lock()

        def flood() -> int:
            for number in range(2000):
                wedge._LOG.emit(wedge.logger, logging.ERROR, "wedge flood %d", number)
            return wedge._LOG.pending()

        self.assertLessEqual(self._bounded(flood), wedge._LOG_BACKLOG + 1)


class FenceLockWhileLoggingTestCase(_StuckLogTestCase):
    """Лог fence не пишется под его локом: ``admit``/``status`` не зависают."""

    def _assert_lock_free(self, fence: MaintenanceFence, action, state: str) -> None:
        thread = threading.Thread(target=action, daemon=True)
        # Cleanup идёт в обратном порядке: сначала отпустится лок лога, потом join.
        self.addCleanup(lambda: thread.join(5.0))
        self._hold_log_lock()
        thread.start()
        deadline = time.monotonic() + 3.0
        while fence._state != state:
            self.assertLess(time.monotonic(), deadline, "переход состояния не произошёл")
            time.sleep(0.005)
        time.sleep(0.05)  # действующий поток дошёл до вызова лога
        self.assertEqual(self._bounded(fence.status)["state"], state)

    def test_close_logs_outside_the_lock(self) -> None:
        fence = MaintenanceFence()
        self._assert_lock_free(fence, lambda: fence.close_if_quiet(lambda: []), "closed")

    def test_reopen_logs_outside_the_lock(self) -> None:
        fence = MaintenanceFence()
        token = fence.close_if_quiet(lambda: [])["token"]
        self._assert_lock_free(fence, lambda: fence.reopen(token), "open")

    def test_lease_expiry_logs_outside_the_lock(self) -> None:
        for action in ("status", "admit"):
            with self.subTest(action=action):
                clock = _Clock(100.0)
                fence = MaintenanceFence(clock=clock)
                fence.close_if_quiet(lambda: [])
                clock.now += 3600
                call = fence.status if action == "status" else (lambda f=fence: f.admit("recording"))
                self._assert_lock_free(fence, call, "open")
                self.doCleanups()


class SupervisionTestCase(_MonitorTestCase):
    def test_only_the_backend_launchd_job_counts_as_supervised(self) -> None:
        label = "ai.krab.ear.backend"
        self.assertTrue(wedge.is_launchd_supervised({"XPC_SERVICE_NAME": label}, lambda: 1))
        # Дочерний процесс агента, осиротевший процесс, ручной запуск, чужой job.
        self.assertFalse(wedge.is_launchd_supervised({"XPC_SERVICE_NAME": label}, lambda: 4321))
        self.assertFalse(wedge.is_launchd_supervised({"XPC_SERVICE_NAME": "0"}, lambda: 1))
        self.assertFalse(wedge.is_launchd_supervised({}, lambda: 1))
        self.assertFalse(wedge.is_launchd_supervised({"XPC_SERVICE_NAME": "ai.krab.ear.agent"}, lambda: 1))

    def test_label_matches_the_installed_plist_template(self) -> None:
        template = PROJECT_ROOT / "launchagents" / "ai.krab.ear.backend.plist.template"
        text = template.read_text(encoding="utf-8")
        self.assertIn(f"<string>{wedge.LAUNCHD_LABEL}</string>", text)
        self.assertRegex(text, r"<key>KeepAlive</key>\s*<true/>")

    def test_unsupervised_process_stays_alive_and_logs_error(self) -> None:
        self._wedge()
        monitor = self._monitor(supervised=False)
        self.assertEqual(monitor.tick(), "waiting")
        self.clock.now += wedge.WEDGE_GRACE_SEC + 1
        with self.assertLogs(wedge.logger, level="ERROR"):
            self.assertEqual(monitor.tick(), "unsupervised")
            self._drain_log()
        self.assertEqual(self.exits, [])
        self.assertFalse(self.ledger_path.exists())
        self.assertTrue(self._admits())


class CaptureGateTestCase(_MonitorTestCase):
    def _assert_blocks_then_exits(self, block, unblock, expected_reason: str) -> None:
        self._wedge()
        monitor = self._monitor()
        block()
        with self.assertLogs(wedge.logger, level="ERROR") as logs:
            self.assertEqual(self._run_past_grace(monitor), "capture_active")
            self._drain_log()
        self.assertIn(expected_reason, "\n".join(logs.output))
        self.assertEqual(self.exits, [])
        self.assertFalse(self.ledger_path.exists())
        self.assertTrue(self._admits(), "после отказа допуск обязан быть открыт")
        self.clock.now += wedge.WEDGE_CHECK_INTERVAL_SEC
        self.assertEqual(monitor.tick(), "capture_active")
        unblock()
        self.clock.now += wedge.WEDGE_CHECK_INTERVAL_SEC
        self.assertEqual(monitor.tick(), "exit")
        self.assertEqual(self.exits, [wedge.WEDGE_EXIT_CODE])

    def test_recording_blockers_hold_the_exit(self) -> None:
        component = self.service._recording_core_svc
        self._assert_blocks_then_exits(
            lambda: setattr(component, "reasons", ["recording_active"]),
            lambda: setattr(component, "reasons", []),
            "recording_active",
        )

    def test_call_stt_turn_holds_the_exit(self) -> None:
        component = self.service._call_stt
        self._assert_blocks_then_exits(
            lambda: setattr(component, "reasons", ["call_stt_inflight"]),
            lambda: setattr(component, "reasons", []),
            "call_stt_inflight",
        )

    def test_meeting_holds_the_exit(self) -> None:
        component = self.service._meeting_svc
        self._assert_blocks_then_exits(
            lambda: setattr(component, "state", "busy"),
            lambda: setattr(component, "state", "idle"),
            "meeting_busy",
        )

    def test_call_assist_holds_the_exit(self) -> None:
        component = self.service._call_assist
        self._assert_blocks_then_exits(
            lambda: setattr(component, "state", "busy"),
            lambda: setattr(component, "state", "idle"),
            "call_assist_busy",
        )

    def test_unknown_meeting_state_counts_as_active(self) -> None:
        component = self.service._meeting_svc
        self._assert_blocks_then_exits(
            lambda: setattr(component, "state", "unknown"),
            lambda: setattr(component, "state", "idle"),
            "meeting_unknown",
        )

    def test_probe_exception_counts_as_active(self) -> None:
        component = self.service._recording_core_svc
        self._assert_blocks_then_exits(
            lambda: setattr(component, "error", RuntimeError("boom")),
            lambda: setattr(component, "error", None),
            "recording_unknown",
        )

    def test_missing_component_counts_as_active(self) -> None:
        original = self.service._call_assist
        self._assert_blocks_then_exits(
            lambda: setattr(self.service, "_call_assist", None),
            lambda: setattr(self.service, "_call_assist", original),
            "call_assist_unavailable",
        )

    def test_missing_fence_counts_as_active(self) -> None:
        original = self.service._maintenance_fence
        self._wedge()
        monitor = self._monitor()
        self.service._maintenance_fence = None
        self.assertEqual(self._run_past_grace(monitor), "capture_active")
        self.assertEqual(self.exits, [])
        self.service._maintenance_fence = original
        self.assertEqual(monitor.tick(), "exit")

    def test_session_start_in_flight_holds_the_exit(self) -> None:
        tickets: list = []
        fence = self.service._maintenance_fence
        self._assert_blocks_then_exits(
            lambda: tickets.append(fence.admit("recording")),
            lambda: fence.release(tickets.pop()),
            "starting_recording",
        )

    def test_recent_live_audio_holds_the_exit(self) -> None:
        def unblock() -> None:
            activity_diagnostics._last_live_audio -= wedge.LIVE_AUDIO_HOLD_SEC + 1

        self._assert_blocks_then_exits(
            activity_diagnostics.mark_live_audio, unblock, "live_audio_recent",
        )


class _SpillingRecorder(wiring._FakeRecorder):
    """Как настоящий AudioRecorder: пишет чанки в spill и закрывает его на stop."""

    def __init__(self, *, written_fraction: float = 1.0) -> None:
        super().__init__()
        self.written_fraction = written_fraction

    def stop(self, timeout_sec=3.0, trim_tail_ms=0):
        stopped = super().stop(timeout_sec, trim_tail_ms)
        if stopped is None:
            return None
        spill = self.received_spill
        if spill not in (None, "__unset__"):
            audio = stopped[0]
            spill.append(audio[: int(audio.size * self.written_fraction)])
            spill.close()
        return stopped

    def activity_snapshot(self) -> dict:
        state = "busy" if self.is_recording else "idle"
        return {"known": True, "state": state, "busy_reasons": []}


class RecordingBlockersTestCase(unittest.TestCase):
    """Реальный RecordingCoreService: что именно держит самовыход во время записи."""

    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = tmp.name
        self.rescue_dir = Path(tmp.name) / "rescue"

    def _service(self, recorder, **settings):
        settings.setdefault("recording_spill_enabled", True)
        service = wiring._make_service(
            self.tmp, self.rescue_dir, recorder=recorder, settings_overrides=settings,
        )
        self.addCleanup(service.close_background_workers)
        return service

    def _hang_finalization(self, service):
        """Stop, зависший в тяжёлом хвосте после физической остановки микрофона."""
        entered = threading.Event()
        release = threading.Event()
        original = service._stop_recording_phase_b

        def blocked(*args, **kwargs):
            entered.set()
            release.wait(10.0)
            return original(*args, **kwargs)

        service._stop_recording_phase_b = blocked
        thread = threading.Thread(target=service.handle_stop_recording, args=({},), daemon=True)
        thread.start()
        self.addCleanup(thread.join, 10.0)
        self.addCleanup(release.set)
        self.assertTrue(entered.wait(5.0))
        return release, thread

    def test_active_dictation_blocks_and_finished_one_does_not(self) -> None:
        service = self._service(_SpillingRecorder())
        self.assertEqual(_settled(service.self_exit_blockers), [])
        service.handle_start_recording({})
        reasons = _settled(service.self_exit_blockers)
        self.assertIn("recording_active", reasons)
        self.assertIn("recording_capture", reasons)
        service.handle_stop_recording({})
        self.assertEqual(_settled(service.self_exit_blockers), [])

    def test_hung_stop_with_audio_on_disk_does_not_block(self) -> None:
        recorder = _SpillingRecorder()
        service = self._service(recorder)
        service.handle_start_recording({})
        release, thread = self._hang_finalization(service)
        self.assertTrue(recorder.received_spill.part_path.exists())
        self.assertEqual(_settled(service.self_exit_blockers), [])
        release.set()
        thread.join(10.0)
        self.assertEqual(_settled(service.self_exit_blockers), [])

    def test_hung_stop_without_spill_blocks_until_it_finishes(self) -> None:
        service = self._service(_SpillingRecorder(), recording_spill_enabled=False)
        service.handle_start_recording({})
        release, thread = self._hang_finalization(service)
        self.assertEqual(_settled(service.self_exit_blockers), ["recording_finalizing_not_durable"])
        release.set()
        thread.join(10.0)
        self.assertEqual(_settled(service.self_exit_blockers), [])

    def test_hung_stop_with_truncated_spill_blocks(self) -> None:
        service = self._service(_SpillingRecorder(written_fraction=0.5))
        service.handle_start_recording({})
        self._hang_finalization(service)
        self.assertEqual(_settled(service.self_exit_blockers), ["recording_finalizing_not_durable"])

    def test_hung_stop_with_failed_or_removed_spill_blocks(self) -> None:
        recorder = _SpillingRecorder()
        service = self._service(recorder)
        service.handle_start_recording({})
        self._hang_finalization(service)
        recorder.received_spill.failed = True
        self.assertEqual(_settled(service.self_exit_blockers), ["recording_finalizing_not_durable"])
        recorder.received_spill.failed = False
        recorder.received_spill.part_path.unlink()
        self.assertEqual(_settled(service.self_exit_blockers), ["recording_finalizing_not_durable"])

    def test_lifecycle_lock_held_elsewhere_is_unknown_without_waiting(self) -> None:
        service = self._service(_SpillingRecorder())
        lock, _ = service._ensure_recording_lifecycle_state()
        held = threading.Event()
        release = threading.Event()

        def hold() -> None:
            with lock:
                held.set()
                release.wait(10.0)

        thread = threading.Thread(target=hold, daemon=True)
        thread.start()
        self.addCleanup(thread.join, 10.0)
        self.addCleanup(release.set)
        self.assertTrue(held.wait(5.0))
        started = time.monotonic()
        self.assertEqual(service.self_exit_blockers(), ["recording_unknown"])
        self.assertLess(time.monotonic() - started, 1.0)


def _wav_b64() -> str:
    buffer = io.BytesIO()
    with wave.open(buffer, "wb") as handle:
        handle.setnchannels(1)
        handle.setsampwidth(2)
        handle.setframerate(16000)
        handle.writeframes(np.zeros(1600, dtype="<i2").tobytes())
    return base64.b64encode(buffer.getvalue()).decode("ascii")


class CallSTTBlockersTestCase(unittest.TestCase):
    def test_call_turn_blocks_only_while_within_its_deadline(self) -> None:
        release = threading.Event()

        class _Lease:
            def run(self, audio, rate, deadline):
                release.wait(10.0)
                return {"status": "ok", "text": "x", "language": "ru"}

            def release(self) -> None:
                pass

        class _Router:
            def reserve_gigaam_call(self):
                return _Lease(), "ok"

        service = CallSTTService(_Router(), lambda: False)
        self.addCleanup(service.close, 5.0)
        self.addCleanup(release.set)
        self.assertEqual(service.self_exit_blockers(), [])
        deadline = time.monotonic() + 2.0
        result: dict = {}
        thread = threading.Thread(
            target=lambda: result.update(service.handle({
                "request_id": "r1", "language": "ru",
                "deadline_monotonic": deadline, "audio_wav_b64": _wav_b64(),
            })),
            daemon=True,
        )
        thread.start()
        while service._active is None and time.monotonic() < deadline:
            time.sleep(0.005)
        self.assertEqual(_settled(service.self_exit_blockers), ["call_stt_inflight"])
        thread.join(8.0)
        self.assertEqual(result.get("status"), "timeout")
        # Инференс всё ещё висит, но его ход звонка уже потерян: не держит выход.
        self.assertEqual(_settled(service.self_exit_blockers), [])


class LiveAudioStampTestCase(unittest.TestCase):
    def setUp(self) -> None:
        stamp = mock.patch.object(activity_diagnostics, "_last_live_audio", None, create=True)
        stamp.start()
        self.addCleanup(stamp.stop)

    def test_live_subtitles_chunk_marks_live_audio(self) -> None:
        from backend.live_subs_service import LiveSubsService

        service = LiveSubsService(
            transcriber=mock.MagicMock(), translator=mock.MagicMock(),
            settings_get=lambda key, default=None: default,
        )
        self.addCleanup(service.close)
        service.ingest(b"", 16000, "off", False)
        self.assertIsNone(activity_diagnostics.live_audio_age_sec())
        service.ingest(np.zeros(160, dtype="<i2").tobytes(), 16000, "off", False)
        self.assertLess(activity_diagnostics.live_audio_age_sec(), 5.0)

    def test_cloud_websocket_stream_marks_live_audio(self) -> None:
        import backend.rest_server as rest_server

        chunk = base64.b64encode(b"\x00\x00" * 160).decode("ascii")

        class _WS:
            def __init__(self) -> None:
                self.messages = [
                    json.dumps({"type": "config", "backend": "cloud"}),
                    json.dumps({"type": "audio", "data": chunk}),
                    None,
                ]

            def receive(self):
                return self.messages.pop(0)

            def send(self, message) -> None:
                pass

            def close(self, *args, **kwargs) -> None:
                pass

        with mock.patch.object(rest_server, "_privacy_mode_enabled", return_value=False), \
                mock.patch.object(rest_server, "_ws_check_auth", return_value=True), \
                mock.patch.object(rest_server, "_deps", return_value=mock.MagicMock()), \
                rest_server.app.test_request_context("/v1/stream"):
            rest_server._ws_stream_handler(_WS())
        self.assertIsNotNone(activity_diagnostics.live_audio_age_sec())

    def test_rest_call_turn_marks_live_audio(self) -> None:
        import backend.rest_server as rest_server

        guard = rest_server._privacy_gate(lambda: ("ok", 200))
        with mock.patch.object(rest_server, "_call_profile_privacy_enabled", return_value=False), \
                rest_server.app.test_request_context(
                    "/v1/stt/transcribe", method="POST",
                    data={"request_profile": "voice_gateway_call"},
                ):
            guard()
        self.assertIsNotNone(activity_diagnostics.live_audio_age_sec())


class RealBackendProbeTestCase(unittest.TestCase):
    """Проба обязана видеть настоящие атрибуты BackendService, а не только фейки."""

    def test_idle_backend_has_no_blockers(self) -> None:
        from backend.service import BackendService
        from backend.state_store import StateStore

        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        service = BackendService(store=StateStore(data_dir=Path(tmp.name)))
        self.addCleanup(service.close)
        with mock.patch.object(activity_diagnostics, "_last_live_audio", None, create=True):
            self.assertEqual(_settled(lambda: wedge.collect_capture_blockers(service)), [])


class LoopProtectionTestCase(_MonitorTestCase):
    def _self_exit_once(self) -> str:
        """Новый «процесс»: свежие сервер и монитор над тем же data-dir."""
        service, server = self._new_backend()
        self._wedge(server)
        monitor = self._monitor(service=service, server=server)
        return self._run_past_grace(monitor)

    def test_budget_survives_restarts_and_recovers_after_window(self) -> None:
        for _ in range(wedge.WEDGE_MAX_EXITS):
            self.assertEqual(self._self_exit_once(), "exit")
            self.wall.now += 60
        with self.assertLogs(wedge.logger, level="ERROR"):
            self.assertEqual(self._self_exit_once(), "budget_exhausted")
            self._drain_log()
        self.assertEqual(len(self.exits), wedge.WEDGE_MAX_EXITS)
        self.wall.now += wedge.WEDGE_WINDOW_SEC
        self.assertEqual(self._self_exit_once(), "exit")
        self.assertEqual(len(json.loads(self.ledger_path.read_text())["exits"]), 1)

    def test_corrupt_ledger_forbids_exit_and_heals_after_window(self) -> None:
        for garbage in ("{не json", "[]", '{"schema": 1, "exits": ["x"]}', '{"schema": 1, "exits": [NaN]}'):
            self.ledger_path.write_text(garbage, encoding="utf-8")
            self.assertEqual(self._self_exit_once(), "ledger_corrupt", garbage)
        self.assertEqual(self.exits, [])
        self.assertEqual(self._self_exit_once(), "budget_exhausted")
        self.wall.now += wedge.WEDGE_WINDOW_SEC
        self.assertEqual(self._self_exit_once(), "exit")

    def test_unreadable_ledger_forbids_exit(self) -> None:
        self.ledger_path.mkdir()
        self.assertEqual(self._self_exit_once(), "ledger_unreadable")
        self.assertEqual(self.exits, [])

    def test_unwritable_ledger_forbids_exit_and_reopens_admission(self) -> None:
        self._wedge()
        monitor = self._monitor()
        with mock.patch.object(wedge, "atomic_write_text", side_effect=OSError("disk full")):
            self.assertEqual(self._run_past_grace(monitor), "ledger_unwritable")
        self.assertEqual(self.exits, [])
        self.assertTrue(self._admits())


class MainWiringTestCase(unittest.TestCase):
    def test_main_starts_monitor_around_serve_forever(self) -> None:
        source = (PROJECT_ROOT / "backend" / "service.py").read_text(encoding="utf-8")
        main = next(
            node for node in ast.parse(source).body
            if isinstance(node, ast.FunctionDef) and node.name == "main"
        )

        def calls(nodes) -> list[str]:
            return [
                ast.unparse(node.func)
                for statement in nodes for node in ast.walk(statement)
                if isinstance(node, ast.Call)
            ]

        block = next(
            node for node in ast.walk(main)
            if isinstance(node, ast.Try) and any(
                isinstance(statement, ast.Expr)
                and ast.unparse(statement.value) == "server.serve_forever()"
                for statement in node.body
            )
        )
        body = calls(block.body)
        self.assertLess(body.index("wedge_monitor.start"), body.index("server.serve_forever"))
        final = calls(block.finalbody)
        self.assertLess(final.index("wedge_monitor.stop"), final.index("_shutdown_backend"))
        self.assertIn("is_launchd_supervised", calls([main]))


_CHILD = textwrap.dedent(
    """
    import sys, time
    from pathlib import Path

    import backend.ipc_server as ipc
    import backend.wedge_self_exit as wedge
    from backend.maintenance_fence import MaintenanceFence

    ipc._IPC_MAX_BUSINESS_WORKERS = 1

    class Idle:
        def activity_snapshot(self):
            return {"known": True, "state": "idle", "busy_reasons": []}
        def self_exit_blockers(self):
            return []

    class Service:
        _dispatch_table = {}
        _maintenance_fence = MaintenanceFence()
        _recording_core_svc = _call_stt = _meeting_svc = _call_assist = Idle()
        def handle_request(self, payload):
            time.sleep(3600)

    data_dir = Path(sys.argv[1])
    server = ipc.IPCServer(data_dir / "s.sock", Service())
    server._request_timeout_sec = 0.05
    for expected in (ipc._IPCRequestDeadlineExceeded, ipc._IPCWorkersExhausted):
        try:
            server._call_handle_request_bounded({"method": "hang"})
        except expected:
            pass
    wedge.WedgeSelfExitMonitor(
        server, server.service, data_dir, supervised=True,
        grace_sec=0.2, interval_sec=0.05,
    ).start()
    time.sleep(15)
    sys.exit(3)
    """
)


class RealProcessExitTestCase(unittest.TestCase):
    def test_wedged_process_exits_with_distinct_code(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, PYTHONPATH=str(PROJECT_ROOT), SENTRY_DSN="")
            completed = subprocess.run(
                [sys.executable, "-c", _CHILD, tmp],
                env=env, capture_output=True, text=True, timeout=22,
            )
            self.assertEqual(completed.returncode, wedge.WEDGE_EXIT_CODE, completed.stderr[-2000:])
            ledger = json.loads((Path(tmp) / "wedge_self_exit.json").read_text())
            self.assertEqual(len(ledger["exits"]), 1)
            # Улика для разбора: стеки зависших потоков в stderr (launchd err.log).
            self.assertIn("most recent call first", completed.stderr)


if __name__ == "__main__":
    unittest.main()
