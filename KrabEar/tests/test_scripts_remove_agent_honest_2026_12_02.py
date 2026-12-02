"""``remove_agent.command``: неизвестное состояние процессов ≠ «остановлен и удалён» (K8a, 02.12.2026).

Раньше сбои ``pgrep``/``ps``/``kill``/``pkill`` глотались (``|| true``), после чего скрипт
безусловно печатал «✅ … остановлен и удалён» и выходил с кодом 0.

🔴 Безопасность: исполняется ТОЛЬКО копия скрипта во временном дереве. ``launchctl``, ``pgrep``,
``ps``, ``kill``, ``pkill``, ``rm``, ``sleep`` — заглушки в ``PATH``; ``HOME`` — внутри
``tmp_path``. Встроенный ``kill`` zsh обходит ``PATH``, поэтому в КОПИЮ вставляется
``disable kill`` (с проверкой, что вставка произошла и ``kill`` разрешается в заглушку), а
подставные PID заведомо выше предела macOS (99998): настоящий процесс не может получить сигнал.
"""

from __future__ import annotations

import os
import shutil
import stat
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "scripts"
ZSH = None if os.environ.get("KE_SIMULATE_CI") else shutil.which("zsh")
pytestmark = pytest.mark.skipif(ZSH is None, reason="нужен zsh (shebang скрипта #!/bin/zsh)")

# PID, которых не бывает на macOS (PID_MAX 99999).
AGENT_PID = "4000001"
STRICT_LINE = "set -euo pipefail\n"
STUBBED = ("launchctl", "pgrep", "ps", "kill", "pkill", "rm", "sleep")
SUCCESS = "остановлен и удалён"


def _exe(path: Path, body: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/sh\n" + body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


class Sandbox:
    def __init__(self, tmp_path: Path) -> None:
        self.tmp = tmp_path.resolve()
        self.root = self.tmp / "proj"
        self.stub = self.tmp / "stubbin"
        self.home = self.tmp / "home"
        self.log = self.tmp / "calls.log"
        self.la = self.home / "Library" / "LaunchAgents"
        self.la.mkdir(parents=True)
        (self.la / "ai.krab.ear.agent.plist").write_text("x")
        (self.la / "com.krabear.agent.plist").write_text("x")
        scripts = self.root / "scripts"
        scripts.mkdir(parents=True)
        shutil.copy2(SCRIPTS / "agent_unit_maintenance.sh", scripts)
        source = (SCRIPTS / "remove_agent.command").read_text(encoding="utf-8")
        assert source.count(STRICT_LINE) == 1, "не найдено место для disable kill — тест небезопасен"
        self.script = scripts / "remove_agent.command"
        self.script.write_text(source.replace(STRICT_LINE, STRICT_LINE + "disable kill\n"), encoding="utf-8")
        _exe(scripts / "safe_backend_restart.command", "exit 0\n")

        self.stub_cmd("launchctl", '[ "$1" = print ] && exit 113\nexit 0\n')
        self.stub_cmd("pgrep", "exit 1\n")
        self.stub_cmd("ps", "exit 1\n")
        self.stub_cmd("pkill", "exit 1\n")
        self.stub_cmd("sleep", "exit 0\n")
        self.stub_cmd("security", "exit 1\n")  # настоящий Keychain недоступен из песочницы
        self.kill_stub(alive=False, term_rc=0)
        # rm удаляет только внутри песочницы.
        _exe(
            self.stub / "rm",
            'for a in "$@"; do\n'
            '  case "$a" in\n'
            "    -*) ;;\n"
            f'    "{self.tmp}"/*) ;;\n'
            '    *) echo "rm вне песочницы: $a" >&2; exit 99;;\n'
            "  esac\n"
            "done\n"
            'exec /bin/rm "$@"\n',
        )

    def stub_cmd(self, name: str, body: str) -> None:
        _exe(self.stub / name, f'echo "{name} $*" >> "$STUB_LOG"\n' + body)

    def kill_stub(self, *, alive: bool, term_rc: int) -> None:
        """Заглушка kill: ``-0`` отвечает «жив/мёртв», остальные сигналы — код ``term_rc``."""
        self.stub_cmd("kill", f'[ "$1" = -0 ] && exit {0 if alive else 1}\nexit {term_rc}\n')

    def env(self) -> dict:
        env = dict(os.environ)
        for name in ("KRAB_EAR_MAINT_LOCK", "LAUNCHCTL_BIN", "ZDOTDIR"):
            env.pop(name, None)
        env.update(
            PATH=f"{self.stub}{os.pathsep}/usr/bin{os.pathsep}/bin",
            HOME=str(self.home),
            TMPDIR=str(self.tmp),
            STUB_LOG=str(self.log),
        )
        return env

    def assert_isolated(self) -> None:
        names = " ".join(STUBBED)
        probe = subprocess.run(
            [ZSH, "-f", "-c", f"disable kill; for c in {names}; do whence -p $c; done; whence -w kill"],
            env=self.env(), capture_output=True, text=True, timeout=30,
        )
        lines = probe.stdout.splitlines()
        assert lines[:len(STUBBED)] == [str(self.stub / n) for n in STUBBED], probe.stdout + probe.stderr
        assert lines[-1] == "kill: command", probe.stdout

    def run(self) -> subprocess.CompletedProcess:
        self.assert_isolated()
        return subprocess.run(
            [ZSH, "-f", str(self.script)], env=self.env(), capture_output=True, text=True, timeout=30,
        )

    def calls(self, name: str) -> list[str]:
        if not self.log.exists():
            return []
        return [c for c in self.log.read_text().splitlines() if c.split(" ", 1)[0] == name]

    def lock_dir(self) -> Path:
        return self.home / "Library" / "Caches" / "KrabEar" / "agent_maintenance.lock"


@pytest.fixture
def box(tmp_path: Path) -> Sandbox:
    return Sandbox(tmp_path)


def _assert_refused(box: Sandbox, res: subprocess.CompletedProcess, needle: str) -> None:
    out = res.stdout + res.stderr
    assert res.returncode == 1, out
    assert SUCCESS not in out, out
    assert needle in res.stderr, out
    assert "НЕ подтверждена" in res.stderr, out
    assert not box.lock_dir().exists(), "блокировка обслуживания осталась после отказа"


class TestUnknownProcessStateFailsClosed:
    @pytest.mark.parametrize("rc", [2, 3, 127])
    def test_pgrep_failure_is_not_success(self, box, rc):
        box.stub_cmd("pgrep", f"exit {rc}\n")
        res = box.run()
        _assert_refused(box, res, "pgrep")
        assert not box.calls("kill"), box.calls("kill")
        assert box.calls("pkill"), "остановка backend должна выполняться и при сбое pgrep агента"

    def test_pgrep_failure_for_legacy_runtime_binary_only(self, box):
        legacy = box.root / "native" / "runtime" / "KrabEarAgent"
        _exe(legacy, "exit 0\n")
        box.stub_cmd("pgrep", 'case "$*" in *native/runtime*) exit 3;; esac\nexit 1\n')
        _assert_refused(box, box.run(), "pgrep")

    @pytest.mark.parametrize("ps_body", ["exit 1\n", "exit 0\n", "echo garbage\nexit 2\n"])
    def test_ps_failure_for_live_candidate_is_not_success(self, box, ps_body):
        box.stub_cmd("pgrep", f"echo {AGENT_PID}\nexit 0\n")
        box.stub_cmd("ps", ps_body)
        box.kill_stub(alive=True, term_rc=0)
        res = box.run()
        _assert_refused(box, res, AGENT_PID)
        assert box.calls("kill") == [f"kill -0 {AGENT_PID}"], "неопознанному процессу нельзя слать сигнал"

    def test_sigterm_failure_for_live_agent_is_not_success(self, box):
        box.stub_cmd("pgrep", f"echo {AGENT_PID}\nexit 0\n")
        box.stub_cmd("ps", "echo KrabEarAgent\nexit 0\n")
        box.kill_stub(alive=True, term_rc=1)
        res = box.run()
        _assert_refused(box, res, AGENT_PID)
        assert f"kill -TERM {AGENT_PID}" in box.calls("kill")

    @pytest.mark.parametrize("rc", [2, 3])
    def test_backend_pkill_failure_is_not_success(self, box, rc):
        box.stub_cmd("pkill", f"exit {rc}\n")
        _assert_refused(box, box.run(), "pkill")


class TestKnownStateStaysSuccess:
    def _assert_ok(self, box: Sandbox, res: subprocess.CompletedProcess) -> None:
        assert res.returncode == 0, res.stdout + res.stderr
        assert SUCCESS in res.stdout, res.stdout
        assert not box.lock_dir().exists()

    def test_no_processes(self, box):
        self._assert_ok(box, box.run())
        assert not (box.la / "ai.krab.ear.agent.plist").exists()

    def test_agent_terminated_and_backend_matched(self, box):
        box.stub_cmd("pgrep", f"echo {AGENT_PID}\nexit 0\n")
        box.stub_cmd("ps", "echo KrabEarAgent\nexit 0\n")
        box.stub_cmd("pkill", "exit 0\n")
        self._assert_ok(box, box.run())
        assert box.calls("kill") == [f"kill -TERM {AGENT_PID}"]

    def test_candidate_vanished_before_ps(self, box):
        box.stub_cmd("pgrep", f"echo {AGENT_PID}\nexit 0\n")
        box.kill_stub(alive=False, term_rc=1)
        self._assert_ok(box, box.run())

    def test_agent_vanished_before_sigterm(self, box):
        box.stub_cmd("pgrep", f"echo {AGENT_PID}\nexit 0\n")
        box.stub_cmd("ps", "echo KrabEarAgent\nexit 0\n")
        box.kill_stub(alive=False, term_rc=1)
        self._assert_ok(box, box.run())

    def test_foreign_process_is_left_alone(self, box):
        box.stub_cmd("pgrep", f"echo {AGENT_PID}\nexit 0\n")
        box.stub_cmd("ps", "echo lldb\nexit 0\n")
        box.kill_stub(alive=True, term_rc=0)
        self._assert_ok(box, box.run())
        assert not box.calls("kill")
