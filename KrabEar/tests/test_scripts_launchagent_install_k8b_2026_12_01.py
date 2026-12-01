"""K8b (ревью scripts/13_launchagent_install): установщики backend/REST LaunchAgent.

Тесты запускают КОПИИ настоящих скриптов в песочнице под ``/tmp`` с подставными
``launchctl`` / ``plutil`` / ``curl`` / ``lsof`` / ``sleep`` в PATH (они идут
ПЕРВЫМИ) и ``HOME`` в песочнице. Реальные launchd (``ai.krab.ear.*``),
``~/Library/LaunchAgents``, сокет backend, REST-порт, TCC и микрофон не
затрагиваются; backend изображает частный AF_UNIX-сервер в песочнице.

* LA-01 backend: ``maintenance_fence_close`` между idle-снимком и ``bootout``;
  REST: busy-гейт после ввода токена/рендера, непосредственно перед остановкой.
* LA-02 откат прежнего plist (и повторный bootstrap), если bootstrap/smoke не прошли.
* LA-03 эксклюзивная блокировка установки.
* LA-04 REST: bootout подтверждается (fail-closed до замены plist).
* LA-05 backend: smoke-ping строгий и не роняет скрипт под ``set -e``.
* LA-06 REST: успех = pid + /health «krab-ear» + порт слушает этот pid.

Всё Bash 3.2: скрипты запускаются через ``/bin/bash`` (на macOS это 3.2.57).
Переменная ``K8B_SCRIPTS_DIR`` позволяет прогнать те же тесты против другой
ревизии скриптов (так снимается RED на базовой версии).
"""

from __future__ import annotations

import json
import os
import re
import shutil
import signal
import socket
import stat
import subprocess
import tempfile
import threading
import time
from pathlib import Path
from typing import Dict, Optional

import pytest

from test_restart_unknown_activity_2026_09_07 import FENCE_CLOSED, FENCE_TOKEN, reply

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = Path(os.environ.get("K8B_SCRIPTS_DIR", str(ROOT / "scripts")))
BACKEND = "install_backend_launchagent.command"
REST = "install_rest_launchagent.command"
BACKEND_LABEL = "ai.krab.ear.backend"
REST_LABEL = "ai.krab.ear.rest"
OLD = b"OLD-PLIST-BYTES-must-survive-rollback\n"

IDLE_REC = reply(is_recording=False)
IDLE_MEET = json.dumps({"id": "1", "ok": True, "result": {"active": False}})
PING_OK = reply(status="ok")
PING_NOT_READY = json.dumps({"id": "1", "ok": True, "result": {"status": "not_ready"}})


def _exe(path: Path, body: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/sh\n" + body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


_LAUNCHCTL = r"""
S="$K8B_STATE"
case "$1" in
  print)
    if [ -n "$K8B_PRINT_RC" ]; then exit "$K8B_PRINT_RC"; fi
    if [ -e "$S/loaded" ]; then
      if [ -z "$K8B_NO_PID" ]; then printf '\tpid = 4242\n'; else printf '\tstate = waiting\n'; fi
      exit 0
    fi
    exit 113 ;;
  bootout)
    echo "bootout $2" >> "$K8B_LOG"
    if [ -n "$K8B_BOOTOUT_RC" ]; then exit "$K8B_BOOTOUT_RC"; fi
    rm -f "$S/loaded"
    exit 0 ;;
  bootstrap)
    n=$(( $(cat "$S/bootstrap_n" 2>/dev/null || echo 0) + 1 ))
    echo "$n" > "$S/bootstrap_n"
    echo "bootstrap $2" >> "$K8B_LOG"
    cp "$3" "$S/bootstrap_$n.plist" 2>/dev/null
    if [ -n "$K8B_BOOTSTRAP_DELAY" ]; then /bin/sleep "$K8B_BOOTSTRAP_DELAY"; fi
    if [ -n "$K8B_BOOTSTRAP_FAIL_FIRST" ] && [ "$n" -le "$K8B_BOOTSTRAP_FAIL_FIRST" ]; then exit 5; fi
    if [ -n "$K8B_BOOTSTRAP_FAIL_ALL" ]; then exit 5; fi
    : > "$S/loaded"
    exit 0 ;;
esac
exit 0
"""

_CURL = r"""
case "${K8B_CURL:-ok}" in
  ok) echo '{"status": "ok", "service": "krab-ear", "profile": "balanced"}'; exit 0 ;;
  foreign) echo '{"status": "ok", "service": "something-else"}'; exit 0 ;;
  *) exit 7 ;;
esac
"""


# lsof: ветка -iTCP (REST) отдаёт K8B_LSOF; ветка -U (владелец IPC-сокета backend) печатает
# строку с путём сокета, только если запрошенный pid == K8B_SOCK_OWNER (по умолчанию pid юнита).
_LSOF = r"""
pid=""; prev=""
for a in "$@"; do
  if [ "$prev" = "-p" ]; then pid="$a"; fi
  prev="$a"
done
case " $* " in
  *" -U "*)
    if [ "${K8B_SOCK_OWNER-4242}" = "$pid" ]; then
      echo "Python  $pid user  3u  unix 0x0 0t0 $K8B_SOCK_PATH"
    fi
    exit 0 ;;
esac
echo "${K8B_LSOF-4242}"
"""


class FakeBackend:
    """Частный AF_UNIX-сервер, изображающий IPC backend (только песочница)."""

    def __init__(self, path: Path, log: Path, handlers: Optional[Dict[str, object]] = None):
        self.path = path
        self.log = log
        self.handlers: Dict[str, object] = {
            "get_recording_state": IDLE_REC,
            "get_meeting_live_state": IDLE_MEET,
            "maintenance_fence_close": FENCE_CLOSED,
            "maintenance_fence_open": json.dumps({"id": "1", "ok": True, "result": {"ok": True}}),
            "ping": PING_OK,
        }
        self.handlers.update(handlers or {})
        self._stop = threading.Event()
        self._server: Optional[socket.socket] = None
        self._thread: Optional[threading.Thread] = None
        self._lock = threading.Lock()

    def start(self) -> "FakeBackend":
        self.path.parent.mkdir(parents=True, exist_ok=True)
        if self.path.exists():
            self.path.unlink()
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(str(self.path))
        server.listen(8)
        server.settimeout(0.1)
        self._server = server
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()
        return self

    def start_late(self, delay: float) -> None:
        """Устаревший inode сокета без слушателя, слушатель появляется через ``delay`` с."""
        self.path.parent.mkdir(parents=True, exist_ok=True)
        stale = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        stale.bind(str(self.path))
        stale.close()  # файл сокета остаётся, connect → ConnectionRefused
        threading.Timer(delay, self.start).start()

    def stop(self) -> None:
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=2)
        if self._server is not None:
            self._server.close()

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._server.accept()  # type: ignore[union-attr]
            except socket.timeout:
                continue
            except OSError:
                return
            with conn:
                conn.settimeout(1)
                try:
                    data = b""
                    while b"\n" not in data:
                        part = conn.recv(4096)
                        if not part:
                            break
                        data += part
                    request = json.loads(data)
                    method = request.get("method")
                    if method in ("ping", "maintenance_fence_close", "maintenance_fence_open"):
                        extra = ""
                        if method == "maintenance_fence_open":
                            extra = ":" + str(request.get("params", {}).get("token"))
                        with self._lock, self.log.open("a") as stream:
                            stream.write(f"IPC:{method}{extra}\n")
                    value = self.handlers[method]
                    if callable(value):
                        value = value(request)
                    conn.sendall(((value or "") + "\n").encode())
                except (OSError, ValueError, KeyError):
                    pass


class Sandbox:
    """Песочница под /tmp (короткий путь: лимит AF_UNIX ~104 байта)."""

    def __init__(self, script: str):
        self.script_name = script
        self.label = BACKEND_LABEL if script == BACKEND else REST_LABEL
        self.base = Path(tempfile.mkdtemp(prefix="k8b-", dir="/tmp"))
        self.home = self.base / "home"
        self.proj = self.base / "proj"
        self.state = self.base / "state"
        self.log = self.base / "calls.log"
        self.bindir = self.base / "stubbin"
        self.la = self.home / "Library" / "LaunchAgents"
        self.target = self.la / f"{self.label}.plist"
        self.lock_dir = self.home / "Library" / "Caches" / "KrabEar" / f"install-{self.label}.lock"
        self.sock = self.home / "Library" / "Application Support" / "KrabEar" / "krabear.sock"
        self.la.mkdir(parents=True)
        self.state.mkdir()
        scripts = self.proj / "scripts"
        scripts.mkdir(parents=True)
        for name in (script, "render_launchagent_plist.py"):
            shutil.copy2(SCRIPTS / name, scripts / name)
        # общая библиотека блокировки обслуживания (K8a) всегда берётся из чекаута:
        # K8B_SCRIPTS_DIR подменяет только сами установщики.
        shutil.copy2(ROOT / "scripts" / "agent_unit_maintenance.sh", scripts / "agent_unit_maintenance.sh")
        tpl = self.proj / "KrabEar" / "launchagents"
        tpl.mkdir(parents=True)
        shutil.copy2(ROOT / "KrabEar" / "launchagents" / f"{self.label}.plist.template", tpl)
        (self.proj / ".venv_krab_ear").mkdir()
        _exe(self.bindir / "launchctl", _LAUNCHCTL)
        _exe(self.bindir / "plutil", "exit 0\n")
        _exe(self.bindir / "sleep", 'exec /bin/sleep "${K8B_SLEEP:-0}"\n')
        _exe(self.bindir / "curl", _CURL)
        _exe(self.bindir / "lsof", _LSOF)
        # Заглушка гейта REST: пишет, сколько staged-файлов рендера уже лежит в LaunchAgents.
        _exe(scripts / "safe_backend_restart.command",
             'n=$(ls -A "$HOME/Library/LaunchAgents" | grep -c "^\\.ai\\.krab\\.ear\\.rest\\.plist\\.")\n'
             'echo "GATE staged=$n args=$*" >> "$K8B_LOG"\n'
             'exit "${K8B_GATE_RC:-0}"\n')
        self.env = dict(
            os.environ,
            PATH=f"{self.bindir}{os.pathsep}{os.environ['PATH']}",
            HOME=str(self.home),
            K8B_STATE=str(self.state),
            K8B_LOG=str(self.log),
            HF_TOKEN="hf_test_token_not_real",
            K8B_SOCK_PATH=str(self.sock),
        )
        self.env.pop("KRAB_EAR_REST_SERVER_PORT", None)
        self.env.pop("KRAB_EAR_MAINT_LOCK", None)
        self.maint_lock = self.home / "Library" / "Caches" / "KrabEar" / "agent_maintenance.lock"

    def loaded(self, on: bool = True) -> None:
        if on:
            (self.state / "loaded").write_text("")
        else:
            (self.state / "loaded").unlink(missing_ok=True)

    def old_plist(self) -> None:
        self.target.write_bytes(OLD)

    def run(self, *args: str, timeout: int = 60, **env) -> subprocess.CompletedProcess:
        full = dict(self.env, **env)
        return subprocess.run(["/bin/bash", str(self.proj / "scripts" / self.script_name), *args],
                              env=full, capture_output=True, text=True, timeout=timeout,
                              stdin=subprocess.DEVNULL)

    def popen(self, *args: str, **env) -> subprocess.Popen:
        full = dict(self.env, **env)
        return subprocess.Popen(["/bin/bash", str(self.proj / "scripts" / self.script_name), *args],
                                env=full, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                stdin=subprocess.DEVNULL)

    def calls(self) -> list:
        return self.log.read_text().splitlines() if self.log.exists() else []

    def launchctl_calls(self) -> list:
        return [c for c in self.calls() if c.startswith(("bootout", "bootstrap"))]

    def la_files(self) -> list:
        return sorted(p.name for p in self.la.iterdir())

    def backend(self, **handlers) -> FakeBackend:
        return FakeBackend(self.sock, self.log, handlers)

    def cleanup(self) -> None:
        shutil.rmtree(self.base, ignore_errors=True)


@pytest.fixture
def backend_sb():
    sb = Sandbox(BACKEND)
    yield sb
    sb.cleanup()


@pytest.fixture
def rest_sb():
    sb = Sandbox(REST)
    yield sb
    sb.cleanup()


def _fence_reply(result=None, *, error=None) -> str:
    if error is not None:
        return json.dumps({"id": "1", "ok": False, "error": error})
    return json.dumps({"id": "1", "ok": True, "result": result})


# ═══════════════════════ LA-01 backend: fence перед bootout ═══════════════════════


class TestBackendFence:
    def test_fence_closed_before_bootout_and_not_reopened_after_confirmed_bootout(self, backend_sb):
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        srv = sb.backend().start()
        try:
            res = sb.run()
        finally:
            srv.stop()
        assert res.returncode == 0, res.stdout + res.stderr
        calls = sb.calls()
        fence_at = calls.index("IPC:maintenance_fence_close")
        bootout_at = next(i for i, c in enumerate(calls) if c.startswith("bootout"))
        assert fence_at < bootout_at, calls
        # старый процесс, закрывший fence, выгружен: токен не нужен, новый backend стартует открытым
        assert not any(c.startswith("IPC:maintenance_fence_open") for c in calls), calls

    @pytest.mark.parametrize("fence", [
        _fence_reply({"ok": False, "reason": "busy", "busy_reasons": ["starting_recording"]}),
        _fence_reply({"ok": True, "token": "../../evil"}),
        _fence_reply({"status": "weird"}),
        _fence_reply(error={"code": "internal", "message": "x"}),
        "not-json",
    ])
    def test_fence_refusal_or_garbage_blocks_install_without_mutation(self, backend_sb, fence):
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        srv = sb.backend(maintenance_fence_close=fence).start()
        try:
            res = sb.run()
        finally:
            srv.stop()
        assert res.returncode == 1, res.stdout + res.stderr
        assert sb.launchctl_calls() == [], sb.calls()
        assert sb.target.read_bytes() == OLD
        assert sb.la_files() == [f"{BACKEND_LABEL}.plist"], sb.la_files()

    def test_fence_busy_reason_is_reported(self, backend_sb):
        sb = backend_sb
        sb.loaded()
        fence = _fence_reply({"ok": False, "reason": "busy", "busy_reasons": ["starting_call_assist"]})
        srv = sb.backend(maintenance_fence_close=fence).start()
        try:
            res = sb.run()
        finally:
            srv.stop()
        assert res.returncode == 1
        assert "fence:starting_call_assist" in res.stderr

    def test_legacy_backend_without_fence_installs_with_loud_warning(self, backend_sb):
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        fence = _fence_reply(error={"code": "unknown_method", "message": "Неизвестный метод"})
        srv = sb.backend(maintenance_fence_close=fence).start()
        try:
            res = sb.run()
        finally:
            srv.stop()
        assert res.returncode == 0, res.stdout + res.stderr
        assert "maintenance_fence" in res.stdout
        assert any(c.startswith("bootout") for c in sb.calls())

    def test_fence_is_reopened_when_install_fails_before_bootout(self, backend_sb):
        """Состояние юнита неизвестно (код print ≠ 0/113) → отказ ДО изменений и допуск возвращён."""
        sb = backend_sb
        sb.old_plist()
        srv = sb.backend().start()
        try:
            res = sb.run(K8B_PRINT_RC="5")
        finally:
            srv.stop()
        assert res.returncode == 1, res.stdout + res.stderr
        calls = sb.calls()
        assert f"IPC:maintenance_fence_open:{FENCE_TOKEN}" in calls, calls
        assert sb.launchctl_calls() == []
        assert sb.target.read_bytes() == OLD

    def test_force_skips_busy_gate_and_fence(self, backend_sb):
        sb = backend_sb
        sb.loaded()
        srv = sb.backend(get_recording_state=reply(is_recording=True)).start()
        try:
            res = sb.run("--force")
        finally:
            srv.stop()
        assert res.returncode == 0, res.stdout + res.stderr
        assert "--force" in res.stdout
        assert not any(c.startswith("IPC:maintenance_fence") for c in sb.calls())


# ═══════════════════════ LA-02 откат plist ═══════════════════════


def _assert_no_leftovers(sb: Sandbox) -> None:
    assert sb.la_files() == [f"{sb.label}.plist"] or sb.la_files() == [], sb.la_files()
    assert not sb.lock_dir.exists(), "блокировка установки осталась после выхода"
    assert not sb.maint_lock.exists(), "блокировка обслуживания осталась после выхода"
    stale = [p.name for p in sb.lock_dir.parent.glob("*.stale.*")] if sb.lock_dir.parent.exists() else []
    assert not stale, stale


class TestBackendRollback:
    def test_bootstrap_failure_restores_old_plist_and_reloads_old_unit(self, backend_sb):
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        srv = sb.backend().start()
        try:
            res = sb.run(K8B_BOOTSTRAP_FAIL_FIRST="1")
        finally:
            srv.stop()
        assert res.returncode == 1, res.stdout + res.stderr
        assert sb.target.read_bytes() == OLD, "прежний plist не возвращён"
        assert "прежняя установка восстановлена" in res.stderr
        assert (sb.state / "loaded").exists(), "прежний юнит не загружен обратно"
        launch = sb.launchctl_calls()
        assert [c.split()[0] for c in launch] == ["bootout", "bootstrap", "bootout", "bootstrap"], launch
        # первый bootstrap видел НОВЫЙ plist, второй (откат) — прежний
        assert (sb.state / "bootstrap_1.plist").read_bytes() != OLD
        assert (sb.state / "bootstrap_2.plist").read_bytes() == OLD
        _assert_no_leftovers(sb)

    @pytest.mark.parametrize("ping", [
        PING_NOT_READY,
        json.dumps({"id": "other", "ok": True, "result": {"status": "ok"}}),
        json.dumps({"id": "1", "ok": False, "error": {"code": "internal", "message": "x"}}),
        "not-json",
    ])
    def test_smoke_failure_is_not_accepted_and_rolls_back(self, backend_sb, ping):
        """LA-05 + LA-02: не-валидный/не-ready ответ не считается успехом; установка откатывается."""
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        srv = sb.backend(ping=ping).start()
        try:
            res = sb.run()
        finally:
            srv.stop()
        assert res.returncode == 1, res.stdout + res.stderr
        assert "не ответил на ping" in res.stderr
        assert "backend ответил" not in res.stdout
        assert sb.target.read_bytes() == OLD
        assert (sb.state / "loaded").exists()
        _assert_no_leftovers(sb)

    def test_first_install_failure_removes_new_plist(self, backend_sb):
        sb = backend_sb
        srv = sb.backend().start()
        try:
            res = sb.run(K8B_BOOTSTRAP_FAIL_ALL="1")
        finally:
            srv.stop()
        assert res.returncode == 1, res.stdout + res.stderr
        assert not sb.target.exists(), "новый plist остался после неудачной первой установки"
        assert "установка отменена" in res.stderr
        _assert_no_leftovers(sb)

    def test_rollback_that_cannot_reload_old_unit_is_reported_honestly(self, backend_sb):
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        srv = sb.backend().start()
        try:
            res = sb.run(K8B_BOOTSTRAP_FAIL_ALL="1")
        finally:
            srv.stop()
        assert res.returncode == 1
        assert "откат НЕ завершён" in res.stderr
        assert "восстановлена" not in res.stderr
        assert sb.target.read_bytes() == OLD, "plist всё равно возвращён"

    def test_success_replaces_plist_and_leaves_no_files_or_lock(self, backend_sb):
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        srv = sb.backend().start()
        try:
            res = sb.run()
        finally:
            srv.stop()
        assert res.returncode == 0, res.stdout + res.stderr
        new = sb.target.read_bytes()
        assert new != OLD and BACKEND_LABEL.encode() in new
        assert sb.la_files() == [f"{BACKEND_LABEL}.plist"]
        assert not sb.lock_dir.exists()

    def test_unknown_unit_state_refuses_before_any_change(self, backend_sb):
        sb = backend_sb
        sb.old_plist()
        res = sb.run("--force", K8B_PRINT_RC="5")
        assert res.returncode == 1
        assert "неизвестно" in res.stderr
        assert sb.launchctl_calls() == []
        assert sb.target.read_bytes() == OLD
        _assert_no_leftovers(sb)


# ═══════════════════════ LA-03 блокировка ═══════════════════════


def _plant_lock(sb: Sandbox, pid: int) -> None:
    sb.lock_dir.mkdir(parents=True)
    (sb.lock_dir / "pid").write_text(f"{pid}\n")


def _dead_pid() -> int:
    proc = subprocess.Popen(["/usr/bin/true"])
    proc.wait()
    return proc.pid


@pytest.mark.parametrize("which", [BACKEND, REST])
class TestInstallLock:
    def _sb(self, which):
        return Sandbox(which)

    def test_live_lock_refuses_without_touching_anything(self, which):
        sb = self._sb(which)
        try:
            sb.old_plist()
            _plant_lock(sb, os.getpid())
            res = sb.run("--force")
            assert res.returncode != 0, res.stdout + res.stderr
            assert "уже идёт" in res.stderr
            assert sb.launchctl_calls() == []
            assert sb.target.read_bytes() == OLD
            assert sb.la_files() == [f"{sb.label}.plist"]
            # чужая блокировка не снимается
            assert (sb.lock_dir / "pid").read_text().strip() == str(os.getpid())
        finally:
            sb.cleanup()

    def test_lock_without_pid_is_treated_as_held(self, which):
        sb = self._sb(which)
        try:
            sb.lock_dir.mkdir(parents=True)
            res = sb.run("--force")
            assert res.returncode != 0
            assert sb.launchctl_calls() == []
            assert sb.lock_dir.exists()
        finally:
            sb.cleanup()

    def test_stale_lock_is_taken_over_and_released(self, which):
        sb = self._sb(which)
        try:
            _plant_lock(sb, _dead_pid())
            srv = sb.backend().start() if which == BACKEND else None
            try:
                res = sb.run("--force")
            finally:
                if srv:
                    srv.stop()
            assert res.returncode == 0, res.stdout + res.stderr
            assert "снята брошенная блокировка" in res.stdout
            assert not sb.lock_dir.exists()
        finally:
            sb.cleanup()

    def test_lock_is_released_after_failed_install(self, which):
        sb = self._sb(which)
        try:
            srv = sb.backend().start() if which == BACKEND else None
            try:
                res = sb.run("--force", K8B_BOOTSTRAP_FAIL_ALL="1")
            finally:
                if srv:
                    srv.stop()
            assert res.returncode == 1
            assert not sb.lock_dir.exists()
        finally:
            sb.cleanup()

    def test_two_parallel_installers_do_not_interleave(self, which):
        """Второй запуск с тем же label отказывает, пока первый между mv и bootstrap."""
        sb = self._sb(which)
        try:
            srv = sb.backend().start() if which == BACKEND else None
            try:
                first = sb.popen("--force", K8B_BOOTSTRAP_DELAY="2", HF_TOKEN="hf_token_FIRST")
                time.sleep(0.5)
                second = sb.popen("--force", HF_TOKEN="hf_token_SECOND")
                out2, err2 = second.communicate(timeout=60)
                out1, err1 = first.communicate(timeout=60)
            finally:
                if srv:
                    srv.stop()
            assert first.returncode == 0, out1 + err1
            assert second.returncode != 0, out2 + err2
            assert "уже идёт" in err2
            # bootstrap был один и видел plist первого установщика
            assert sb.launchctl_calls() == ["bootstrap gui/%d" % os.getuid()]
            seen = (sb.state / "bootstrap_1.plist").read_text()
            assert "hf_token_FIRST" in seen and "hf_token_SECOND" not in seen
        finally:
            sb.cleanup()


# ═══════════════════════ LA-05 smoke-ping backend ═══════════════════════


class TestBackendSmokePing:
    def test_stale_socket_then_listener_appears_is_not_aborted_by_set_e(self, backend_sb):
        """Файл сокета есть, слушателя нет (ConnectionRefused): первые попытки обязаны

        провалиться тихо и повториться, а не оборвать установку под `set -e`.
        """
        sb = backend_sb
        srv = sb.backend()
        srv.start_late(1.0)
        try:
            res = sb.run("--force", K8B_SLEEP="0.2", timeout=90)
        finally:
            srv.stop()
        assert res.returncode == 0, res.stdout + res.stderr
        assert "backend ответил на ping" in res.stdout

    def test_never_answering_backend_reports_timeout_message(self, backend_sb):
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        res = sb.run("--force")
        assert res.returncode == 1
        assert "не ответил на ping" in res.stderr
        assert "15 сек" not in res.stderr, "сообщение не должно врать про срок"
        assert sb.target.read_bytes() == OLD

    def test_smoke_wait_is_bounded_by_wall_clock_not_only_by_attempt_count(self, backend_sb):
        """P3(d): общий срок ограничен часами (60 с), а не «15 итераций × (1 с + до 4 с на ping)».

        `date` подменён: каждый вызов «сдвигает» время на 20 с — дедлайн наступает на третьей проверке.
        """
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        _exe(sb.bindir / "date",
             'n=$(cat "$K8B_STATE/date_n" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$K8B_STATE/date_n"\n'
             'echo $((1000000000 + n * 20))\n')
        srv = sb.backend(ping=PING_NOT_READY).start()
        try:
            res = sb.run("--force", timeout=30)
        finally:
            srv.stop()
        assert res.returncode == 1, res.stdout + res.stderr
        pings = [c for c in sb.calls() if c == "IPC:ping"]
        assert 1 <= len(pings) <= 4, pings
        assert "не ответил на ping" in res.stderr
        assert sb.target.read_bytes() == OLD


def _seq(*replies):
    """Обработчик FakeBackend: ответы по очереди, последний повторяется."""
    items = list(replies)
    lock = threading.Lock()

    def handler(_request):
        with lock:
            return items.pop(0) if len(items) > 1 else items[0]

    return handler


BUSY_FENCE = _fence_reply({"ok": False, "reason": "busy", "busy_reasons": ["starting_recording"]})


def _kept_backups(sb: Sandbox) -> list:
    return [p for p in sb.la.iterdir() if p.name.startswith(f".{sb.label}.backup.")]


# ═══════════════════════ P2-1: откат не выгружает занятый backend ═══════════════════════


class TestBackendRollbackGuard:
    """Smoke провален (сокет держит чужой pid), но на IPC отвечает живой backend: откат выгрузил бы юнит."""

    def _run(self, sb, **handlers):
        srv = sb.backend(**handlers).start()
        try:
            return sb.run(K8B_SOCK_OWNER="999")
        finally:
            srv.stop()

    def test_busy_backend_at_rollback_time_is_not_booted_out(self, backend_sb):
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        res = self._run(sb, get_recording_state=_seq(IDLE_REC, reply(is_recording=True)))
        assert res.returncode == 1, res.stdout + res.stderr
        assert "откат пропущен" in res.stderr
        assert "занят записью" in res.stderr
        assert "восстановлена" not in res.stderr
        # bootout/bootstrap только основного пути; откатного bootout нет
        assert [c.split()[0] for c in sb.launchctl_calls()] == ["bootout", "bootstrap"], sb.launchctl_calls()
        assert (sb.state / "loaded").exists(), "юнит должен остаться загруженным"
        assert sb.target.read_bytes() != OLD
        kept = _kept_backups(sb)
        assert len(kept) == 1 and kept[0].read_bytes() == OLD, "прежний plist потерян"
        assert kept[0].name in res.stderr
        assert not sb.lock_dir.exists() and not sb.maint_lock.exists()

    def test_unknown_activity_at_rollback_time_is_treated_as_busy(self, backend_sb):
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        res = self._run(sb, get_recording_state=_seq(IDLE_REC, "not-json"))
        assert res.returncode == 1
        assert "откат пропущен" in res.stderr
        assert [c.split()[0] for c in sb.launchctl_calls()] == ["bootout", "bootstrap"]

    def test_fence_refusal_at_rollback_time_skips_rollback(self, backend_sb):
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        res = self._run(sb, maintenance_fence_close=_seq(FENCE_CLOSED, BUSY_FENCE))
        assert res.returncode == 1
        assert "откат пропущен" in res.stderr
        assert [c.split()[0] for c in sb.launchctl_calls()] == ["bootout", "bootstrap"]

    def test_idle_backend_at_rollback_time_is_fenced_then_rolled_back(self, backend_sb):
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        res = self._run(sb)
        assert res.returncode == 1, res.stdout + res.stderr
        assert "прежняя установка восстановлена" in res.stderr
        assert sb.target.read_bytes() == OLD
        assert (sb.state / "loaded").exists()
        calls = sb.calls()
        boots = [i for i, c in enumerate(calls) if c.startswith("bootout")]
        closes = [i for i, c in enumerate(calls) if c == "IPC:maintenance_fence_close"]
        assert len(boots) == 2 and len(closes) == 2, calls
        assert closes[1] < boots[1], "перед откатным bootout fence должен быть закрыт"
        assert any(c.startswith("IPC:maintenance_fence_open") for c in calls), "fence не возвращён"
        assert _kept_backups(sb) == []
        _assert_no_leftovers(sb)


# ═══════════════════════ P2-2: сокет держит процесс именно этого юнита ═══════════════════════


class TestBackendSmokeSocketOwner:
    def test_foreign_process_answering_ping_is_not_success(self, backend_sb):
        """Первая установка (юнит не был загружен): чужой backend на сокете отвечает на ping."""
        sb = backend_sb
        srv = sb.backend().start()
        try:
            res = sb.run("--force", K8B_SOCK_OWNER="999")
        finally:
            srv.stop()
        assert res.returncode == 1, res.stdout + res.stderr
        assert "✅" not in res.stdout and "backend ответил" not in res.stdout
        assert "не ответил на ping" in res.stderr
        assert not sb.target.exists(), "новый plist остался после ложного успеха"
        # fence, закрытый откатом на ЧУЖОМ backend, возвращён
        calls = sb.calls()
        assert sum(c == "IPC:maintenance_fence_close" for c in calls) == \
            sum(c.startswith("IPC:maintenance_fence_open") for c in calls), calls
        _assert_no_leftovers(sb)

    def test_unit_without_pid_is_not_success(self, backend_sb):
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        srv = sb.backend().start()
        try:
            res = sb.run("--force", K8B_NO_PID="1")
        finally:
            srv.stop()
        assert res.returncode == 1
        assert "backend ответил" not in res.stdout
        assert sb.target.read_bytes() == OLD

    def test_lsof_probe_finding_nothing_is_not_success(self, backend_sb):
        sb = backend_sb
        srv = sb.backend().start()
        try:
            res = sb.run("--force", K8B_SOCK_OWNER="")
        finally:
            srv.stop()
        assert res.returncode == 1
        assert "backend ответил" not in res.stdout

    def test_socket_owned_by_unit_pid_is_success(self, backend_sb):
        sb = backend_sb
        srv = sb.backend().start()
        try:
            res = sb.run("--force")
        finally:
            srv.stop()
        assert res.returncode == 0, res.stdout + res.stderr
        assert "backend ответил на ping" in res.stdout


# ═══════════════════════ P2-3: сигналы — поведенчески ═══════════════════════


def _wait_for(predicate, timeout: float = 20.0) -> bool:
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if predicate():
            return True
        time.sleep(0.05)
    return False


@pytest.mark.parametrize("which", [BACKEND, REST])
@pytest.mark.parametrize("sig,code", [(signal.SIGTERM, 143), (signal.SIGINT, 130), (signal.SIGHUP, 129)])
def test_signal_between_mv_and_smoke_rolls_back_and_cleans_up(which, sig, code):
    """Сигнал во время bootstrap нового plist: прежняя установка возвращена, всё снято, код выхода сохранён."""
    sb = Sandbox(which)
    try:
        sb.old_plist()
        sb.loaded()
        srv = sb.backend().start() if which == BACKEND else None
        try:
            proc = sb.popen("--force", K8B_BOOTSTRAP_DELAY="2")
            assert _wait_for(lambda: (sb.state / "bootstrap_n").exists()), "bootstrap не начался"
            proc.send_signal(sig)
            out, err = proc.communicate(timeout=60)
        finally:
            if srv:
                srv.stop()
        assert proc.returncode == code, (proc.returncode, out, err)
        assert sb.target.read_bytes() == OLD, "прежний plist не возвращён"
        assert (sb.state / "loaded").exists(), "прежний юнит не загружен обратно"
        assert (sb.state / "bootstrap_1.plist").read_bytes() != OLD
        assert (sb.state / "bootstrap_2.plist").read_bytes() == OLD
        _assert_no_leftovers(sb)
        if srv:
            calls = sb.calls()
            assert sum(c == "IPC:maintenance_fence_close" for c in calls) == \
                sum(c.startswith("IPC:maintenance_fence_open") for c in calls), calls
    finally:
        sb.cleanup()


def test_signal_while_waiting_for_idle_changes_nothing_and_cleans_up(backend_sb):
    """Сигнал в busy-ожидании (до bootout): ничего не тронуто, обе блокировки сняты."""
    sb = backend_sb
    sb.old_plist()
    sb.loaded()
    srv = sb.backend(get_recording_state=reply(is_recording=True)).start()
    try:
        proc = sb.popen("--wait", "60", K8B_SLEEP="1")
        assert _wait_for(lambda: sb.lock_dir.exists() and sb.maint_lock.exists()), "блокировки не взяты"
        time.sleep(1.5)
        proc.send_signal(signal.SIGTERM)
        out, err = proc.communicate(timeout=60)
    finally:
        srv.stop()
    assert proc.returncode == 143, (proc.returncode, out, err)
    assert "жду" in out
    assert sb.launchctl_calls() == []
    assert sb.target.read_bytes() == OLD
    _assert_no_leftovers(sb)


@pytest.mark.parametrize("script", [BACKEND, REST])
def test_signals_are_ignored_before_the_success_flag_is_cleared(script):
    """P3(c): сигнал между `NEED_ROLLBACK=0` и `exit` не должен давать 143 при успехе — игнор раньше сброса."""
    text = (SCRIPTS / script).read_text(encoding="utf-8")
    matches = list(re.finditer(r"^( *)trap '' INT TERM HUP\n\1NEED_ROLLBACK=0\n", text, re.M))
    assert len(matches) == 1, "ровно одно успешное завершение: игнор сигналов, затем сброс флага"
    success = matches[0].start()
    assert text.index("cleanup_install()") < success
    # после сброса флага до exit/конца скрипта нет ничего, кроме логов
    tail = text[matches[0].end():].split("exit 0")[0]
    commands = [ln.strip() for ln in tail.splitlines() if ln.strip() and not ln.strip().startswith("#")]
    assert all(ln.startswith("log ") for ln in commands), commands


# ═══════════════════════ P3(a): bootout подтверждается и в backend ═══════════════════════


@pytest.mark.parametrize("script", [BACKEND, REST])
@pytest.mark.parametrize("rc,expected", [(113, "0"), (0, "1"), (5, "1"), (1, "1"), (64, "1")])
def test_wait_for_bootout_only_113_confirms_unload(tmp_path, script, rc, expected):
    source = (SCRIPTS / script).read_text(encoding="utf-8")
    function = _function(source, "wait_for_bootout")
    bindir = tmp_path / "bin"
    _exe(bindir / "launchctl", 'exit "$STUB_RC"\n')
    _exe(bindir / "sleep", "exit 0\n")
    code = f"UID_NUM=501\nlog() {{ :; }}\n{function}\nwait_for_bootout lbl 2 >/dev/null\necho \"rc=$?\"\n"
    res = subprocess.run(["/bin/bash", "-c", code], capture_output=True, text=True, timeout=30,
                         env=dict(os.environ, PATH=f"{bindir}{os.pathsep}{os.environ['PATH']}", STUB_RC=str(rc)))
    assert res.stdout.strip() == f"rc={expected}", (res.stdout, res.stderr)


class TestBackendBootoutConfirmation:
    def test_unconfirmed_bootout_refuses_before_plist_replace_and_reopens_fence(self, backend_sb):
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        srv = sb.backend().start()
        try:
            res = sb.run(K8B_BOOTOUT_RC="1")
        finally:
            srv.stop()
        assert res.returncode == 1, res.stdout + res.stderr
        assert "bootout не подтверждён" in res.stderr
        assert sb.target.read_bytes() == OLD, "plist заменён при неподтверждённом bootout"
        assert not any(c.startswith("bootstrap") for c in sb.calls()), sb.calls()
        assert (sb.state / "loaded").exists()
        # старый процесс мог остаться жив: допуск записи обязан быть возвращён
        assert f"IPC:maintenance_fence_open:{FENCE_TOKEN}" in sb.calls(), sb.calls()
        _assert_no_leftovers(sb)

    def test_unknown_launchctl_print_code_is_not_a_confirmed_unload(self, backend_sb):
        """print после bootout вернул неизвестный код (не 113): выгрузка не подтверждена."""
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        stub = _LAUNCHCTL.replace("    exit 113 ;;", "    if [ -e \"$S/booted\" ]; then exit 7; fi\n    exit 113 ;;")
        stub = stub.replace('    rm -f "$S/loaded"\n', '    rm -f "$S/loaded"; : > "$S/booted"\n')
        _exe(sb.bindir / "launchctl", stub)
        srv = sb.backend().start()
        try:
            res = sb.run()
        finally:
            srv.stop()
        assert res.returncode == 1, res.stdout + res.stderr
        assert "bootout не подтверждён" in res.stderr
        assert sb.target.read_bytes() == OLD
        # plist не заменялся: единственная bootstrap-попытка — откатная, с прежним plist
        assert all(p.read_bytes() == OLD for p in sb.state.glob("bootstrap_*.plist"))


# ═══════════════════════ P3(b): общая блокировка обслуживания ═══════════════════════


class TestBackendMaintenanceLock:
    def test_live_maintenance_lock_refuses_before_any_change(self, backend_sb):
        """remove_agent/update_agent держат agent_maintenance.lock: установщик backend не гоняется с ними."""
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        sb.maint_lock.mkdir(parents=True)
        (sb.maint_lock / "pid").write_text(f"{os.getpid()}\n")
        res = sb.run("--force")
        assert res.returncode == 1, res.stdout + res.stderr
        assert "Обслуживание агента уже идёт" in res.stderr
        assert sb.launchctl_calls() == []
        assert sb.target.read_bytes() == OLD
        assert (sb.maint_lock / "pid").read_text().strip() == str(os.getpid()), "чужая блокировка снята"
        assert not sb.lock_dir.exists(), "собственная блокировка установки осталась"

    def test_maintenance_lock_is_taken_during_install_and_released_after(self, backend_sb):
        sb = backend_sb
        sb.old_plist()
        sb.loaded()
        srv = sb.backend().start()
        try:
            proc = sb.popen("--force", K8B_BOOTSTRAP_DELAY="2")
            assert _wait_for(lambda: (sb.state / "bootstrap_n").exists())
            assert sb.maint_lock.exists(), "во время установки блокировка обслуживания не удерживается"
            out, err = proc.communicate(timeout=60)
        finally:
            srv.stop()
        assert proc.returncode == 0, out + err
        assert not sb.maint_lock.exists()

    def test_maintenance_lock_is_released_after_failed_install(self, backend_sb):
        sb = backend_sb
        res = sb.run("--force", K8B_BOOTSTRAP_FAIL_ALL="1")
        assert res.returncode == 1
        _assert_no_leftovers(sb)

    def test_no_deadlock_with_install_lock_order(self, backend_sb):
        """Порядок install-<label>.lock → agent_maintenance.lock: чужой держатель install-lock не мешает снять maintenance."""
        sb = backend_sb
        _plant_lock(sb, os.getpid())
        res = sb.run("--force")
        assert res.returncode == 1
        assert not sb.maint_lock.exists(), "maintenance-блокировка взята раньше install-блокировки"


# ═══════════════════════ REST ═══════════════════════


def _rest_run(sb: Sandbox, *args: str, **env):
    return sb.run(*args, **env)


class TestRestGateOrder:
    def test_gate_runs_after_render_right_before_stop(self, rest_sb):
        sb = rest_sb
        sb.loaded()
        res = _rest_run(sb)
        assert res.returncode == 0, res.stdout + res.stderr
        calls = sb.calls()
        gate = next(c for c in calls if c.startswith("GATE"))
        # к моменту гейта plist уже отрендерен (staged-файл лежит в LaunchAgents)
        assert "staged=1" in gate, gate
        assert "--check-only" in gate
        assert calls.index(gate) < next(i for i, c in enumerate(calls) if c.startswith("bootout"))

    def test_gate_refusal_leaves_everything_untouched(self, rest_sb):
        sb = rest_sb
        sb.old_plist()
        sb.loaded()
        res = _rest_run(sb, K8B_GATE_RC="1")
        assert res.returncode == 1
        assert sb.launchctl_calls() == []
        assert sb.target.read_bytes() == OLD
        assert sb.la_files() == [f"{REST_LABEL}.plist"]
        _assert_no_leftovers(sb)

    def test_script_order_prompt_render_gate_stop(self):
        text = (SCRIPTS / REST).read_text(encoding="utf-8")
        prompt = text.index("  read -rs HF_TOKEN")
        render = text.index("render_launchagent_plist.py")
        lint = text.index('plutil -lint "$STAGED_PLIST"')
        gate = text.index("safe_backend_restart.command\" --check-only")
        stop = text.index('  launchctl bootout "gui/$UID_NUM/$LABEL" 2>&1 || true')
        swap = text.index('\nmv -f -- "$STAGED_PLIST" "$TARGET"')
        boot = text.index('\nlaunchctl bootstrap "gui/$UID_NUM" "$TARGET"')
        assert prompt < render < lint < gate < stop < swap < boot


class TestRestRollback:
    def test_bootstrap_failure_restores_old_plist(self, rest_sb):
        sb = rest_sb
        sb.old_plist()
        sb.loaded()
        res = _rest_run(sb, K8B_BOOTSTRAP_FAIL_FIRST="1")
        assert res.returncode == 1, res.stdout + res.stderr
        assert sb.target.read_bytes() == OLD
        assert "прежняя установка восстановлена" in res.stderr
        assert (sb.state / "loaded").exists()
        _assert_no_leftovers(sb)

    def test_unit_without_pid_is_rolled_back(self, rest_sb):
        sb = rest_sb
        sb.old_plist()
        sb.loaded()
        res = _rest_run(sb, K8B_NO_PID="1")
        assert res.returncode == 1
        assert "установлен и запущен" not in res.stdout
        assert sb.target.read_bytes() == OLD
        _assert_no_leftovers(sb)

    def test_first_install_failure_removes_new_plist(self, rest_sb):
        sb = rest_sb
        res = _rest_run(sb, K8B_BOOTSTRAP_FAIL_ALL="1")
        assert res.returncode == 1
        assert not sb.target.exists()
        assert "установка отменена" in res.stderr

    def test_unknown_unit_state_refuses_before_any_change(self, rest_sb):
        sb = rest_sb
        sb.old_plist()
        res = _rest_run(sb, "--force", K8B_PRINT_RC="5")
        assert res.returncode == 1
        assert "неизвестно" in res.stderr
        assert sb.launchctl_calls() == []
        assert sb.target.read_bytes() == OLD


class TestRestBootoutConfirmation:
    def test_unconfirmed_bootout_is_fail_closed_before_plist_replace(self, rest_sb):
        """LA-04: bootout вернул ошибку и юнит остался загружен → plist на диске не меняется."""
        sb = rest_sb
        sb.old_plist()
        sb.loaded()
        res = _rest_run(sb, "--force", K8B_BOOTOUT_RC="1")
        assert res.returncode == 1, res.stdout + res.stderr
        assert "bootout не подтверждён" in res.stderr
        assert sb.target.read_bytes() == OLD
        assert not any(c.startswith("bootstrap") for c in sb.calls()), sb.calls()
        assert (sb.state / "loaded").exists()
        _assert_no_leftovers(sb)

    def test_confirmed_bootout_proceeds(self, rest_sb):
        sb = rest_sb
        sb.old_plist()
        sb.loaded()
        res = _rest_run(sb, "--force")
        assert res.returncode == 0, res.stdout + res.stderr
        assert [c.split()[0] for c in sb.launchctl_calls()] == ["bootout", "bootstrap"]


class TestRestServingProbe:
    """LA-06: pid юнита недостаточно — /health и слушатель порта."""

    def test_curl_failure_means_not_installed(self, rest_sb):
        sb = rest_sb
        sb.old_plist()
        sb.loaded()
        res = _rest_run(sb, "--force", K8B_CURL="fail")
        assert res.returncode == 1
        assert "установлен и запущен" not in res.stdout
        assert "/health" in res.stderr
        assert sb.target.read_bytes() == OLD

    def test_foreign_health_answer_is_not_accepted(self, rest_sb):
        sb = rest_sb
        sb.loaded()
        res = _rest_run(sb, "--force", K8B_CURL="foreign")
        assert res.returncode == 1
        assert "установлен и запущен" not in res.stdout

    def test_listener_is_a_different_process(self, rest_sb):
        sb = rest_sb
        sb.loaded()
        res = _rest_run(sb, "--force", K8B_LSOF="999")
        assert res.returncode == 1
        assert "установлен и запущен" not in res.stdout

    def test_empty_lsof_output_is_failure(self, rest_sb):
        sb = rest_sb
        sb.loaded()
        res = _rest_run(sb, "--force", K8B_LSOF="")
        assert res.returncode == 1

    def test_health_ok_and_listener_is_unit_pid_succeeds(self, rest_sb):
        sb = rest_sb
        sb.loaded()
        res = _rest_run(sb, "--force", K8B_LSOF="999\n4242")
        assert res.returncode == 0, res.stdout + res.stderr
        assert "установлен и запущен" in res.stdout

    def test_port_follows_env_override(self, rest_sb):
        sb = rest_sb
        sb.loaded()
        _exe(sb.bindir / "curl", 'echo "$*" >> "$K8B_LOG"\n' + _CURL)
        res = _rest_run(sb, "--force", KRAB_EAR_REST_SERVER_PORT="5099")
        assert res.returncode == 0, res.stdout + res.stderr
        assert any("127.0.0.1:5099/health" in c for c in sb.calls()), sb.calls()


# ═══════════════════════ общие контракты ═══════════════════════


def _function(source: str, name: str) -> str:
    match = re.search(rf"^{re.escape(name)}\(\) \{{.*?\n\}}\n", source, re.S | re.M)
    assert match, f"{name}() не найдена"
    return match.group(0)


def test_shared_install_helpers_are_identical_in_both_scripts():
    """Блокировка/откат/состояние юнита — копии: разъезд версий = разное поведение двух установщиков."""
    backend = (SCRIPTS / BACKEND).read_text(encoding="utf-8")
    rest = (SCRIPTS / REST).read_text(encoding="utf-8").replace("[install-rest]", "[install]")
    for name in ("wait_for_bootout", "unit_state", "install_lock_acquire", "install_lock_release",
                 "rollback_install", "fail_with_rollback"):
        assert _function(backend, name) == _function(rest, name), name


@pytest.mark.parametrize("script", [BACKEND, REST])
def test_scripts_parse_under_bash_3_2(script):
    """macOS = Bash 3.2: синтаксис проверяется системным /bin/bash, а не Homebrew."""
    res = subprocess.run(["/bin/bash", "-n", str(SCRIPTS / script)], capture_output=True, text=True)
    assert res.returncode == 0, res.stderr
    text = (SCRIPTS / script).read_text(encoding="utf-8")
    for banned in ("mapfile", "readarray", "declare -A"):
        assert banned not in text, f"{script}: {banned} недоступен в Bash 3.2"
    assert not re.search(r"\[\[ ", text), f"{script}: [[ ... ]] вместо [ ... ] — не по образцу репозитория"
    assert "^^}" not in text and ",,}" not in text, "регистр в подстановке параметров — Bash 4+"


def test_backend_smoke_does_not_use_inline_grep_or_single_recv():
    text = (SCRIPTS / BACKEND).read_text(encoding="utf-8")
    assert "recv(4096)" not in text
    assert "grep -q '\"ok\":" not in text
    assert "$(ipc_call ping)" in text
    # P2-2/P3(d): владелец сокета и часовой дедлайн вместо «15 итераций»
    assert "socket_owned_by_unit" in text and "SMOKE_DEADLINE" in text
    assert "за 15 сек" not in text and "до 15 секунд" not in text
