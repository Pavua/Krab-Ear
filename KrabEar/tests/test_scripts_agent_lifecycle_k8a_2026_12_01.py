"""Контракт lifecycle-скриптов агента (карточка K8a, ревью 12_scripts_lifecycle, 01.12.2026).

Скрипты запускаются по-настоящему, но ТОЛЬКО как копии во временном дереве и против ЗАГЛУШЕК в
``PATH`` (launchctl, pkill, pgrep, ps, tccutil, open, sleep, mv): реальный launchd
(``com.antigravity.krab-ear``, ``ai.krab.ear.*``), ``~/Library/LaunchAgents``, ``.app``, TCC и
микрофон не затрагиваются; ``HOME`` — каталог внутри ``tmp_path``.

Закрыто (находки сверены с кодом базы 2f7f6b5b):
- LC-02 ``install_agent_launchagent``: сбой ``mv`` после bootout и сигнал между bootout и mv
  возвращают прежний юнит; итоговая строка не лжёт «восстановлена», если юнит не загрузился;
- LC-03 ``remove_agent``: bootout подтверждается ``launchctl print``; загруженный юнит не теряет
  plist и не даёт «✅ остановлен»;
- LC-04 ``remove_agent``: bootout backend не зависит от наличия plist; агент из ``.app`` без
  ``--project-root`` находится;
- LC-05 ``repair_permissions``: повторный busy-гейт перед ``kickstart -k``/``open``;
- LC-06 ``ensure_agent_running`` / ``repair_permissions``: ошибка pgrep ≠ «процессов нет»,
  посторонний процесс с путём агента в argv не считается агентом;
- LC-07 ``remove_agent`` / ``install_agent_launchagent`` / ``repair_permissions``: общая
  блокировка обслуживания агента (та же, что у ``update_agent``/``verify_binaries``);
- LC-08 ``repair_permissions``: «Готово!» не печатается при неполном обязательном сбросе TCC.

Не закрыто: LC-01 — атомарный quiesce-барьер (``maintenance_fence_close``) в этих скриптах: по
решению владельца вне объёма (как у ``update_agent``); остаётся снимок ``--check-only``.
"""

from __future__ import annotations

import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import time
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "scripts"
UID = str(os.getuid())
ZSH = None if os.environ.get("KE_SIMULATE_CI") else shutil.which("zsh")
BASH = shutil.which("bash") or "/bin/bash"
needs_zsh = pytest.mark.skipif(ZSH is None, reason="нужен zsh (shebang скриптов #!/bin/zsh)")
PLUTIL = shutil.which("plutil") if sys.platform == "darwin" else None
needs_plutil = pytest.mark.skipif(PLUTIL is None, reason="plutil доступен только на macOS")
needs_ps_ucomm = pytest.mark.skipif(sys.platform != "darwin", reason="ucomm-сверка проверяется на macOS")


def _exe(path: Path, body: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("#!/bin/sh\n" + body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


def _tree(tmp_path: Path, *names: str) -> Path:
    """Копия реальных скриптов (+ общий lifecycle-хелпер) в tmp_path/scripts; корень = tmp_path."""
    scripts = tmp_path / "scripts"
    scripts.mkdir(exist_ok=True)
    for name in (*names, "agent_unit_maintenance.sh"):
        shutil.copy2(SCRIPTS / name, scripts / name)
    return tmp_path


def _env(tmp_path: Path, launchctl: str = "exit 0\n") -> dict:
    """Окружение с заглушками. launchctl по умолчанию: print → 113 (юнит не загружен)."""
    stub = tmp_path / "stubbin"
    home = tmp_path / "home"
    (home / "Library" / "LaunchAgents").mkdir(parents=True, exist_ok=True)
    _exe(
        stub / "launchctl",
        'echo "launchctl $*" >> "$STUB_LOG"\n' + (launchctl if launchctl != "exit 0\n" else '[ "$1" = print ] && exit 113\nexit 0\n'),
    )
    if not (stub / "sleep").exists():
        _exe(stub / "sleep", "exit 0\n")
    if not (stub / "pkill").exists():
        _exe(stub / "pkill", 'echo "pkill $*" >> "$STUB_LOG"\nexit 0\n')
    return dict(
        os.environ,
        PATH=f"{stub}{os.pathsep}{os.environ['PATH']}",
        HOME=str(home),
        STUB_LOG=str(tmp_path / "calls.log"),
    )


def _calls(tmp_path: Path) -> list[str]:
    log = tmp_path / "calls.log"
    return log.read_text().splitlines() if log.exists() else []


def _gate(tmp_path: Path, rc: int = 0) -> None:
    _exe(tmp_path / "scripts" / "safe_backend_restart.command", f'echo "gate $*" >> "$STUB_LOG"\nexit {rc}\n')


def _lock_dir(tmp_path: Path) -> Path:
    return tmp_path / "home" / "Library" / "Caches" / "KrabEar" / "agent_maintenance.lock"


def _hold_lock(tmp_path: Path) -> subprocess.Popen:
    """Живой владелец общей блокировки обслуживания (как у update_agent/verify_binaries)."""
    victim = subprocess.Popen(["sleep", "60"])
    lock = _lock_dir(tmp_path)
    lock.mkdir(parents=True)
    (lock / "pid").write_text(f"{victim.pid}\n")
    return victim


def _run(argv: list[str], env: dict, timeout: int = 60) -> subprocess.CompletedProcess:
    return subprocess.run(argv, env=env, capture_output=True, text=True, timeout=timeout)


# ═══ remove_agent ══════════════════════════════════════════════════════════


def _ra_tree(tmp_path: Path, *, gate_rc: int = 0, launchctl: str = "exit 0\n", backend_plist: bool = True) -> dict:
    _tree(tmp_path, "remove_agent.command")
    _gate(tmp_path, gate_rc)
    env = _env(tmp_path, launchctl)
    la = tmp_path / "home" / "Library" / "LaunchAgents"
    (la / "ai.krab.ear.agent.plist").write_text("x")
    (la / "com.krabear.agent.plist").write_text("x")
    if backend_plist:
        (la / "ai.krab.ear.backend.plist").write_text("x")
    return {"env": env, "la": la}


def _run_ra(tmp_path: Path, ctx: dict, *args: str) -> subprocess.CompletedProcess:
    return _run([ZSH, str(tmp_path / "scripts" / "remove_agent.command"), *args], ctx["env"], timeout=30)


# bootout всегда неудачен; print: агент ещё загружен (0), остальные юниты — нет (113).
_STUCK_AGENT = (
    'case "$1" in\n'
    "  bootout) exit 1;;\n"
    '  print) case "$2" in *ai.krab.ear.agent) exit 0;; *) exit 113;; esac;;\n'
    "esac\nexit 0\n"
)


@needs_zsh
class TestRemoveAgentLC03:
    def test_failed_bootout_of_loaded_job_keeps_plist_and_is_not_success(self, tmp_path):
        ctx = _ra_tree(tmp_path, launchctl=_STUCK_AGENT)
        res = _run_ra(tmp_path, ctx)
        assert res.returncode != 0, res.stdout + res.stderr
        assert (ctx["la"] / "ai.krab.ear.agent.plist").exists(), "plist удалён при незавершённом bootout"
        assert "остановлен и удалён" not in res.stdout, res.stdout
        assert "ai.krab.ear.agent" in res.stderr
        assert not any(c.startswith("pkill") for c in _calls(tmp_path)), "pkill после неудачного bootout"

    def test_failed_bootout_of_job_that_is_not_loaded_is_success(self, tmp_path):
        # bootout уже выгруженного юнита возвращает ненулевой код — это норма (идемпотентность).
        ctx = _ra_tree(tmp_path, launchctl='case "$1" in\n  bootout) exit 1;;\n  print) exit 113;;\nesac\nexit 0\n')
        res = _run_ra(tmp_path, ctx)
        assert res.returncode == 0, res.stdout + res.stderr
        assert "остановлен и удалён" in res.stdout
        assert not (ctx["la"] / "ai.krab.ear.agent.plist").exists()
        assert not (ctx["la"] / "com.krabear.agent.plist").exists()

    def test_unknown_launchctl_state_is_refusal_not_success(self, tmp_path):
        ctx = _ra_tree(tmp_path, launchctl='case "$1" in\n  bootout) exit 1;;\n  print) exit 5;;\nesac\nexit 0\n')
        res = _run_ra(tmp_path, ctx)
        assert res.returncode != 0, res.stdout + res.stderr
        assert (ctx["la"] / "ai.krab.ear.agent.plist").exists()
        assert "остановлен и удалён" not in res.stdout


@needs_zsh
class TestRemoveAgentLC04:
    def test_backend_is_booted_out_even_without_its_plist(self, tmp_path):
        ctx = _ra_tree(tmp_path, backend_plist=False)
        res = _run_ra(tmp_path, ctx)
        assert res.returncode == 0, res.stdout + res.stderr
        assert f"launchctl bootout gui/{UID}/ai.krab.ear.backend" in _calls(tmp_path)

    def test_pkill_patterns_find_shipped_agent_without_project_root(self, tmp_path):
        source = (SCRIPTS / "remove_agent.command").read_text(encoding="utf-8")
        patterns = re.findall(r'(?:pkill -f|stop_agent_by_path) "([^"]+)"', source)
        assert patterns, "в remove_agent.command нет pkill -f"
        assigns = dict(re.findall(r'^([A-Z_]+)="([^"]*)"$', source, flags=re.M))
        fake_root = tmp_path / "fake_root"
        agent = fake_root / "Krab Ear.app" / "Contents" / "MacOS" / "KrabEarAgent"
        agent.parent.mkdir(parents=True)
        agent.write_text("#!/bin/sh\nsleep 30\n", encoding="utf-8")
        agent.chmod(0o755)
        proc = subprocess.Popen([str(agent)])  # argv БЕЗ --project-root, как у живого агента
        try:
            matched = False
            deadline = time.monotonic() + 10.0
            while time.monotonic() < deadline and not matched:
                for raw in patterns:
                    pattern = raw
                    for _ in range(3):  # раскрываем $VAR из присваиваний скрипта (APP_AGENT_BIN → $ROOT_DIR/...)
                        for name, value in assigns.items():
                            if name != "ROOT_DIR":
                                pattern = pattern.replace(f"${name}", value)
                    pattern = pattern.replace("$ROOT_DIR", str(fake_root))
                    out = subprocess.run(["pgrep", "-f", pattern], capture_output=True, text=True).stdout
                    if str(proc.pid) in out.split():
                        matched = True
                time.sleep(0.1)
            assert matched, f"ни один pkill-паттерн {patterns!r} не находит агент из .app без --project-root"
        finally:
            proc.kill()
            proc.wait(timeout=5)


@needs_zsh
class TestRemoveAgentLC07:
    def test_lock_held_by_live_process_refuses_before_any_change(self, tmp_path):
        ctx = _ra_tree(tmp_path)
        victim = _hold_lock(tmp_path)
        try:
            res = _run_ra(tmp_path, ctx)
            assert res.returncode == 1, res.stdout + res.stderr
            assert "Обслуживание агента уже идёт" in res.stderr
            assert not any(c.startswith(("launchctl", "pkill")) for c in _calls(tmp_path)), _calls(tmp_path)
            assert (ctx["la"] / "ai.krab.ear.agent.plist").exists()
            assert _lock_dir(tmp_path).is_dir(), "чужая блокировка снята"
        finally:
            victim.kill()
            victim.wait()

    def test_lock_is_released_after_success(self, tmp_path):
        ctx = _ra_tree(tmp_path)
        res = _run_ra(tmp_path, ctx)
        assert res.returncode == 0, res.stdout + res.stderr
        assert not _lock_dir(tmp_path).exists()

    def test_lock_is_released_on_busy_refusal(self, tmp_path):
        ctx = _ra_tree(tmp_path, gate_rc=1)
        res = _run_ra(tmp_path, ctx)
        assert res.returncode == 1, res.stdout + res.stderr
        assert not _lock_dir(tmp_path).exists(), "блокировка осталась после отказа"

    def test_lock_is_released_after_failed_bootout(self, tmp_path):
        ctx = _ra_tree(tmp_path, launchctl=_STUCK_AGENT)
        res = _run_ra(tmp_path, ctx)
        assert res.returncode != 0
        assert not _lock_dir(tmp_path).exists()


# ═══ install_agent_launchagent ═════════════════════════════════════════════

_STATEFUL_LAUNCHCTL = (
    # состояние «юнит загружен» — файл $STUB_LOG.loaded; bootstrap плиста с FAIL_BOOTSTRAP в имени не удаётся
    'case "$1" in\n'
    '  print) if [ -e "$STUB_LOG.loaded" ]; then echo "pid = 4242"; exit 0; fi; exit 113;;\n'
    '  bootout) rm -f "$STUB_LOG.loaded"; exit 0;;\n'
    '  bootstrap) [ -e "$STUB_LOG.fail_bootstrap" ] && exit 1; touch "$STUB_LOG.loaded"; exit 0;;\n'
    "esac\nexit 0\n"
)


def _ia_tree(tmp_path: Path, *, gate_rc: int = 0, initially_loaded: bool = True) -> dict:
    root = tmp_path / "agent_proj"
    (root / "scripts").mkdir(parents=True)
    for name in ("install_agent_launchagent.command", "agent_unit_maintenance.sh"):
        shutil.copy2(SCRIPTS / name, root / "scripts" / name)
    _exe(root / "scripts" / "safe_backend_restart.command", f'echo "gate $*" >> "$STUB_LOG"\nexit {gate_rc}\n')
    tpl = root / "KrabEar" / "launchagents"
    tpl.mkdir(parents=True)
    shutil.copy2(ROOT / "KrabEar" / "launchagents" / "ai.krab.ear.agent.plist.template", tpl)
    binary = root / "Krab Ear.app" / "Contents" / "MacOS" / "KrabEarAgent"
    binary.parent.mkdir(parents=True)
    binary.write_text("#!/bin/sh\n")
    binary.chmod(0o755)
    env = _env(tmp_path, _STATEFUL_LAUNCHCTL)
    if initially_loaded:
        Path(env["STUB_LOG"] + ".loaded").write_text("")
    target = tmp_path / "home" / "Library" / "LaunchAgents" / "ai.krab.ear.agent.plist"
    target.write_text("OLD-PLIST")
    return {"root": root, "env": env, "target": target}


def _mv_shim_failing_for_staged(tmp_path: Path) -> None:
    """mv падает только для подмены STAGED→TARGET; откат из резервной копии проходит."""
    _exe(
        tmp_path / "stubbin" / "mv",
        'for a in "$@"; do case "$a" in */.ai.krab.ear.agent.backup.*) exec /bin/mv "$@";; esac; done\n'
        'for a in "$@"; do case "$a" in */.ai.krab.ear.agent.??????) echo "mv-fail $*" >> "$STUB_LOG"; exit 1;; esac; done\n'
        'exec /bin/mv "$@"\n',
    )


def _run_ia(ctx: dict, *args: str) -> subprocess.CompletedProcess:
    return _run([BASH, str(ctx["root"] / "scripts" / "install_agent_launchagent.command"), *args], ctx["env"])


@needs_plutil
class TestInstallAgentLC02:
    def test_mv_failure_after_bootout_reloads_previous_unit(self, tmp_path):
        ctx = _ia_tree(tmp_path)
        _mv_shim_failing_for_staged(tmp_path)
        res = _run_ia(ctx)
        assert res.returncode != 0, res.stdout + res.stderr
        calls = _calls(tmp_path)
        assert any(c.startswith("mv-fail") for c in calls), "шим mv не сработал — тест не проверяет сбой подмены"
        boot = [i for i, c in enumerate(calls) if c.startswith("launchctl bootout")]
        again = [i for i, c in enumerate(calls) if c.startswith("launchctl bootstrap")]
        assert boot and again and again[-1] > boot[0], calls
        assert ctx["target"].read_text() == "OLD-PLIST", "прежний plist потерян"
        assert Path(ctx["env"]["STUB_LOG"] + ".loaded").exists(), "прежний юнит не загружен обратно"
        assert "восстановлена" in res.stderr, res.stderr
        assert not list(ctx["target"].parent.glob(".ai.krab.ear.agent*")), "остались временные файлы"

    def test_failed_reload_of_previous_unit_is_not_reported_as_restored(self, tmp_path):
        ctx = _ia_tree(tmp_path)
        _mv_shim_failing_for_staged(tmp_path)
        Path(ctx["env"]["STUB_LOG"] + ".fail_bootstrap").write_text("")  # bootstrap прежнего юнита не проходит
        res = _run_ia(ctx)
        assert res.returncode != 0, res.stdout + res.stderr
        assert "восстановлена" not in res.stderr + res.stdout, res.stderr
        assert "launchctl bootstrap" in res.stderr, "нет подсказки ручного восстановления"
        assert ctx["target"].read_text() == "OLD-PLIST"

    def test_failed_bootstrap_of_new_and_old_units_is_not_reported_as_restored(self, tmp_path):
        ctx = _ia_tree(tmp_path)
        Path(ctx["env"]["STUB_LOG"] + ".fail_bootstrap").write_text("")
        res = _run_ia(ctx)
        assert res.returncode != 0, res.stdout + res.stderr
        assert "восстановлена" not in res.stderr + res.stdout, res.stderr

    def test_signal_between_bootout_and_swap_restores_previous_unit(self, tmp_path):
        ctx = _ia_tree(tmp_path)
        marker = tmp_path / "in_sleep"
        _exe(tmp_path / "stubbin" / "sleep", f'touch "{marker}"\n/bin/sleep 2\n')
        proc = subprocess.Popen([BASH, str(ctx["root"] / "scripts" / "install_agent_launchagent.command")],
                                env=ctx["env"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 20
            while not marker.exists() and time.monotonic() < deadline:
                time.sleep(0.05)
            assert marker.exists(), "скрипт не дошёл до паузы после bootout"
            proc.send_signal(signal.SIGTERM)
            proc.communicate(timeout=30)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
        assert proc.returncode != 0
        assert ctx["target"].read_text() == "OLD-PLIST"
        assert Path(ctx["env"]["STUB_LOG"] + ".loaded").exists(), "юнит остался выгруженным после сигнала"
        assert not list(ctx["target"].parent.glob(".ai.krab.ear.agent*")), "остались временные файлы"
        assert not _lock_dir(tmp_path).exists(), "блокировка осталась после сигнала"


@needs_plutil
class TestInstallAgentLC07:
    def test_lock_held_by_live_process_refuses_before_any_change(self, tmp_path):
        ctx = _ia_tree(tmp_path)
        victim = _hold_lock(tmp_path)
        try:
            res = _run_ia(ctx)
            assert res.returncode != 0, res.stdout + res.stderr
            assert "Обслуживание агента уже идёт" in res.stderr
            assert not any(c.startswith(("launchctl", "gate")) for c in _calls(tmp_path)), _calls(tmp_path)
            assert ctx["target"].read_text() == "OLD-PLIST"
            assert _lock_dir(tmp_path).is_dir(), "чужая блокировка снята"
        finally:
            victim.kill()
            victim.wait()

    def test_lock_is_released_after_success(self, tmp_path):
        ctx = _ia_tree(tmp_path)
        res = _run_ia(ctx)
        assert res.returncode == 0, res.stdout + res.stderr
        assert not _lock_dir(tmp_path).exists()

    def test_lock_is_released_on_busy_refusal(self, tmp_path):
        ctx = _ia_tree(tmp_path, gate_rc=1)
        res = _run_ia(ctx)
        assert res.returncode != 0
        assert not _lock_dir(tmp_path).exists()


# ═══ repair_permissions ════════════════════════════════════════════════════


def _rp_tree(tmp_path: Path, *, launchctl_loaded: bool = False, tcc_fail: str = "", pgrep_rc: int = 1) -> Path:
    root = _tree(tmp_path, "repair_permissions.command")
    (root / "Krab Ear.app").mkdir()
    env_launchctl = (
        '[ "$1" = print ] && exit 0\nexit 0\n' if launchctl_loaded else '[ "$1" = print ] && exit 113\nexit 0\n'
    )
    stub = tmp_path / "stubbin"
    _exe(stub / "pkill", 'echo "pkill $*" >> "$STUB_LOG"\nexit 0\n')
    _exe(stub / "pgrep", f'echo "pgrep $*" >> "$STUB_LOG"\nexit {pgrep_rc}\n')
    _exe(stub / "open", 'echo "open $*" >> "$STUB_LOG"\nexit 0\n')
    _exe(
        stub / "tccutil",
        'echo "tccutil $*" >> "$STUB_LOG"\n'
        + (f'case "$*" in *"{tcc_fail}"*) exit 1;; esac\n' if tcc_fail else "")
        + "exit 0\n",
    )
    _exe(stub / "sleep", "exit 0\n")
    _env(tmp_path, env_launchctl)  # создаёт launchctl-заглушку
    return root


def _rp_env(tmp_path: Path, loaded: bool) -> dict:
    return _env(tmp_path, '[ "$1" = print ] && exit 0\nexit 0\n' if loaded else '[ "$1" = print ] && exit 113\nexit 0\n')


def _run_rp(root: Path, env: dict, *args: str) -> subprocess.CompletedProcess:
    return _run([ZSH, str(root / "scripts" / "repair_permissions.command"), *args], env, timeout=30)


def _counting_gate(tmp_path: Path, *rcs: int) -> None:
    """Гейт с состоянием: n-й вызов --check-only отвечает rcs[n] (последний код повторяется)."""
    cases = "\n".join(f"  {i}) exit {rc};;" for i, rc in enumerate(rcs[:-1]))
    _exe(
        tmp_path / "scripts" / "safe_backend_restart.command",
        'echo "gate $*" >> "$STUB_LOG"\n'
        'f="$STUB_LOG.gatecount"\nn=$(cat "$f" 2>/dev/null || echo 0)\necho $((n+1)) > "$f"\n'
        f'case "$n" in\n{cases}\n  *) exit {rcs[-1]};;\nesac\n',
    )


@needs_zsh
class TestRepairPermissionsLC05:
    def test_busy_on_second_check_skips_kickstart(self, tmp_path):
        root = _rp_tree(tmp_path, launchctl_loaded=True)
        _counting_gate(tmp_path, 0, 1)
        res = _run_rp(root, _rp_env(tmp_path, loaded=True))
        assert res.returncode != 0, res.stdout + res.stderr
        calls = _calls(tmp_path)
        assert not any(c.startswith("launchctl kickstart") for c in calls), calls
        assert "Готово" not in res.stdout
        assert sum(c.startswith("gate --check-only") for c in calls) == 2, calls

    def test_busy_on_second_check_does_not_open_bundle_without_unit(self, tmp_path):
        root = _rp_tree(tmp_path, launchctl_loaded=False)
        _counting_gate(tmp_path, 0, 1)
        res = _run_rp(root, _rp_env(tmp_path, loaded=False))
        assert res.returncode != 0, res.stdout + res.stderr
        assert not any(c.startswith("open") and "Krab Ear.app" in c for c in _calls(tmp_path)), _calls(tmp_path)

    def test_idle_on_both_checks_kickstarts(self, tmp_path):
        root = _rp_tree(tmp_path, launchctl_loaded=True)
        _counting_gate(tmp_path, 0)
        res = _run_rp(root, _rp_env(tmp_path, loaded=True))
        assert res.returncode == 0, res.stdout + res.stderr
        calls = _calls(tmp_path)
        assert any(c.startswith("launchctl kickstart -k") for c in calls), calls
        assert sum(c.startswith("gate --check-only") for c in calls) == 2, calls

    def test_force_never_calls_the_gate(self, tmp_path):
        root = _rp_tree(tmp_path, launchctl_loaded=True)
        _counting_gate(tmp_path, 1)
        res = _run_rp(root, _rp_env(tmp_path, loaded=True), "--force")
        assert res.returncode == 0, res.stdout + res.stderr
        assert not any(c.startswith("gate") for c in _calls(tmp_path))


@needs_zsh
class TestRepairPermissionsLC06:
    def test_pgrep_error_aborts_before_any_stop_or_reset(self, tmp_path):
        root = _rp_tree(tmp_path, pgrep_rc=3)
        _counting_gate(tmp_path, 0)
        res = _run_rp(root, _rp_env(tmp_path, loaded=False))
        assert res.returncode != 0, res.stdout + res.stderr
        calls = _calls(tmp_path)
        assert not any(c.startswith(("pkill", "tccutil")) for c in calls), calls

    def test_agent_is_selected_by_exact_name_not_by_command_line_substring(self, tmp_path):
        root = _rp_tree(tmp_path)
        _counting_gate(tmp_path, 0)
        res = _run_rp(root, _rp_env(tmp_path, loaded=False))
        assert res.returncode == 0, res.stdout + res.stderr
        sel = [c for c in _calls(tmp_path) if c.startswith(("pgrep", "pkill"))]
        assert sel
        for c in sel:
            assert " -x " in f" {c} " and "KrabEarAgent" in c, c
            assert " -f " not in f" {c} ", c


@needs_zsh
class TestRepairPermissionsLC08:
    @pytest.mark.parametrize("fail", ["Accessibility com.antigravity.krab-ear", "Microphone com.antigravity.krab-ear"])
    def test_failed_required_reset_never_prints_done_banner(self, tmp_path, fail):
        root = _rp_tree(tmp_path, tcc_fail=fail)
        _counting_gate(tmp_path, 0)
        res = _run_rp(root, _rp_env(tmp_path, loaded=False))
        assert res.returncode == 1, res.stdout + res.stderr
        assert "НЕ полностью" in res.stderr
        assert "Готово" not in res.stdout, res.stdout

    def test_full_success_still_prints_done_banner(self, tmp_path):
        root = _rp_tree(tmp_path)
        _counting_gate(tmp_path, 0)
        res = _run_rp(root, _rp_env(tmp_path, loaded=False))
        assert res.returncode == 0, res.stdout + res.stderr
        assert "Готово" in res.stdout


@needs_zsh
class TestRepairPermissionsLC07:
    def test_lock_held_by_live_process_refuses_before_any_change(self, tmp_path):
        root = _rp_tree(tmp_path)
        _counting_gate(tmp_path, 0)
        victim = _hold_lock(tmp_path)
        try:
            res = _run_rp(root, _rp_env(tmp_path, loaded=False))
            assert res.returncode == 1, res.stdout + res.stderr
            assert "Обслуживание агента уже идёт" in res.stderr
            assert not any(c.startswith(("pkill", "tccutil", "gate", "open")) for c in _calls(tmp_path)), _calls(tmp_path)
            assert _lock_dir(tmp_path).is_dir()
        finally:
            victim.kill()
            victim.wait()

    def test_lock_is_released_after_success_and_after_failure(self, tmp_path):
        root = _rp_tree(tmp_path)
        _counting_gate(tmp_path, 0)
        assert _run_rp(root, _rp_env(tmp_path, loaded=False)).returncode == 0
        assert not _lock_dir(tmp_path).exists()
        _counting_gate(tmp_path, 1)
        assert _run_rp(root, _rp_env(tmp_path, loaded=False)).returncode == 1
        assert not _lock_dir(tmp_path).exists()


# ═══ ensure_agent_running ══════════════════════════════════════════════════


def _ea_tree(tmp_path: Path, *, pgrep_body: str, ps_body: str) -> dict:
    root = tmp_path / "proj"
    (root / "scripts").mkdir(parents=True)
    shutil.copy2(SCRIPTS / "ensure_agent_running.command", root / "scripts")
    (root / "Krab Ear.app").mkdir()
    stub = tmp_path / "stubbin"
    _exe(stub / "pgrep", pgrep_body)
    _exe(stub / "ps", ps_body)
    _exe(stub / "open", 'echo "open $*" >> "$STUB_LOG"\nexit 0\n')
    _exe(stub / "sleep", "exit 0\n")
    env = dict(os.environ, PATH=f"{stub}{os.pathsep}{os.environ['PATH']}", STUB_LOG=str(tmp_path / "calls.log"))
    return {"root": root, "env": env}


def _run_ea(ctx: dict) -> subprocess.CompletedProcess:
    return _run([BASH, str(ctx["root"] / "scripts" / "ensure_agent_running.command"), "--quiet"], ctx["env"], timeout=30)


def _log_text(ctx: dict) -> str:
    log = ctx["root"] / ".remember" / "agent-recovery.log"
    return log.read_text() if log.exists() else ""


class TestEnsureAgentRunningLC06:
    def test_foreign_process_with_agent_path_in_argv_is_not_the_agent(self, tmp_path):
        path = tmp_path / "Krab Ear.app" / "Contents" / "MacOS" / "KrabEarAgent"
        foreign = subprocess.Popen(["sh", "-c", "sleep 30", str(path)])
        try:
            ctx = _ea_tree(
                tmp_path,
                pgrep_body=f'echo "{foreign.pid} sh -c sleep 30 {path}"\nexit 0\n',
                ps_body='exec /bin/ps "$@"\n',  # настоящий ps: ucomm постороннего процесса — sh/sleep
            )
            res = _run_ea(ctx)
            log = _log_text(ctx)
            assert "already running" not in log + res.stdout, log
            assert any(c.startswith("open") for c in _calls(tmp_path)), "recovery не запущен: посторонний процесс принят за агента"
        finally:
            foreign.kill()
            foreign.wait()

    def test_agent_whose_path_contains_grep_is_counted(self, tmp_path):
        ctx = _ea_tree(
            tmp_path,
            pgrep_body='echo "4242 /x/grep_dir/Krab Ear.app/Contents/MacOS/KrabEarAgent"\nexit 0\n',
            ps_body='case "$*" in *ucomm=*|*comm=*) echo KrabEarAgent;; esac\nexit 0\n',
        )
        res = _run_ea(ctx)
        assert res.returncode == 0, res.stdout + res.stderr + _log_text(ctx)
        assert "already running (pids=1)" in _log_text(ctx)
        assert not any(c.startswith("open") for c in _calls(tmp_path))

    def test_pgrep_error_is_not_read_as_agent_absent(self, tmp_path):
        ctx = _ea_tree(tmp_path, pgrep_body="exit 3\n", ps_body="exit 0\n")
        res = _run_ea(ctx)
        assert res.returncode != 0, res.stdout + res.stderr
        assert not any(c.startswith("open") for c in _calls(tmp_path)), "open при сбое pgrep (агент мог быть жив)"
        assert "pgrep" in _log_text(ctx)

    def test_no_match_exit_1_is_agent_absent_and_recovers(self, tmp_path):
        ctx = _ea_tree(tmp_path, pgrep_body="exit 1\n", ps_body="exit 0\n")
        _run_ea(ctx)
        assert any(c.startswith("open") for c in _calls(tmp_path)), "pgrep=1 (нет совпадений) — агента нет, нужен open"


# ═══ Ревью Opus-гейта по PR #2397 (REVISE) ═════════════════════════════════

# bootstrap плиста первого вызова не удаётся (флаг fail_once снимается), второй bootout (в откате)
# медленный и ставит маркер — в это окно тест шлёт сигнал.
_SLOW_ROLLBACK_LAUNCHCTL = (
    'case "$1" in\n'
    '  print) if [ -e "$STUB_LOG.loaded" ]; then echo "pid = 4242"; exit 0; fi; exit 113;;\n'
    '  bootout) n=$(cat "$STUB_LOG.bo" 2>/dev/null || echo 0); echo $((n+1)) > "$STUB_LOG.bo"\n'
    '           rm -f "$STUB_LOG.loaded"\n'
    '           if [ "$n" -ge 1 ]; then touch "$STUB_LOG.rb_marker"; /bin/sleep 2; fi; exit 0;;\n'
    '  bootstrap) if [ -e "$STUB_LOG.fail_once" ]; then rm -f "$STUB_LOG.fail_once"; exit 1; fi\n'
    '             touch "$STUB_LOG.loaded"; exit 0;;\n'
    "esac\nexit 0\n"
)


@needs_plutil
class TestInstallAgentReviewFixes:
    def test_signal_during_rollback_does_not_destroy_previous_plist(self, tmp_path):
        """P2-1: второй сигнал во время отката не должен удалить единственную копию прежнего plist."""
        ctx = _ia_tree(tmp_path)
        _exe(tmp_path / "stubbin" / "launchctl", 'echo "launchctl $*" >> "$STUB_LOG"\n' + _SLOW_ROLLBACK_LAUNCHCTL)
        Path(ctx["env"]["STUB_LOG"] + ".fail_once").write_text("")
        marker = Path(ctx["env"]["STUB_LOG"] + ".rb_marker")
        proc = subprocess.Popen([BASH, str(ctx["root"] / "scripts" / "install_agent_launchagent.command")],
                                env=ctx["env"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 20
            while not marker.exists() and time.monotonic() < deadline:
                time.sleep(0.05)
            assert marker.exists(), "скрипт не дошёл до отката"
            proc.send_signal(signal.SIGTERM)
            proc.communicate(timeout=30)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
        assert ctx["target"].read_text() == "OLD-PLIST", "прежний plist потерян сигналом во время отката"
        assert Path(ctx["env"]["STUB_LOG"] + ".loaded").exists(), "прежний юнит не загружен обратно"
        assert not list(ctx["target"].parent.glob(".ai.krab.ear.agent*")), "остались временные файлы"

    @pytest.mark.parametrize("print_rc", [5, 112])
    def test_unknown_unit_state_refuses_before_any_change(self, tmp_path, print_rc):
        """P2-2: код launchctl print ≠0/113 — состояние неизвестно, а не «не загружен»."""
        ctx = _ia_tree(tmp_path)
        _exe(tmp_path / "stubbin" / "launchctl",
             f'echo "launchctl $*" >> "$STUB_LOG"\n[ "$1" = print ] && exit {print_rc}\nexit 0\n')
        res = _run_ia(ctx)
        assert res.returncode != 0, res.stdout + res.stderr
        calls = _calls(tmp_path)
        assert not any(c.startswith(("launchctl bootout", "launchctl bootstrap")) for c in calls), calls
        assert ctx["target"].read_text() == "OLD-PLIST"
        assert "восстановлена" not in res.stderr + res.stdout
        assert not list(ctx["target"].parent.glob(".ai.krab.ear.agent*")), "остались временные файлы"

    def test_was_loaded_is_set_before_rollback_is_armed(self):
        """P3-3: NEED_ROLLBACK=1 не раньше WAS_LOADED=1, иначе сигнал в окне между ними откатит без загрузки юнита."""
        src = (SCRIPTS / "install_agent_launchagent.command").read_text(encoding="utf-8")
        assert src.index("WAS_LOADED=1") < src.index("\nNEED_ROLLBACK=1")


class TestEnsureAgentRunningReviewFixes:
    def test_ps_failure_for_live_candidate_is_unknown_not_absent(self, tmp_path):
        """P3-5: pgrep нашёл живой кандидат, ps упал — состояние неизвестно: exit 3, без open."""
        live = subprocess.Popen(["sleep", "30"])
        try:
            ctx = _ea_tree(
                tmp_path,
                pgrep_body=f'echo "{live.pid} /x/Krab Ear.app/Contents/MacOS/KrabEarAgent"\nexit 0\n',
                ps_body="exit 1\n",
            )
            res = _run_ea(ctx)
            assert res.returncode == 3, res.stdout + res.stderr + _log_text(ctx)
            assert not any(c.startswith("open") for c in _calls(tmp_path)), "open при неопределённом состоянии агента"
        finally:
            live.kill()
            live.wait()

    def test_ps_failure_for_vanished_candidate_is_absent(self, tmp_path):
        gone = subprocess.Popen(["true"])
        gone.wait()
        ctx = _ea_tree(
            tmp_path,
            pgrep_body=f'echo "{gone.pid} /x/Krab Ear.app/Contents/MacOS/KrabEarAgent"\nexit 0\n',
            ps_body="exit 1\n",
        )
        _run_ea(ctx)
        assert any(c.startswith("open") for c in _calls(tmp_path)), "исчезнувший PID — агента нет, нужен recovery"


@needs_zsh
class TestRemoveAgentReviewFixes:
    def _victim_tree(self, tmp_path: Path, ps_body: str):
        ctx = _ra_tree(tmp_path)
        victim = subprocess.Popen(["sleep", "60"])
        stub = tmp_path / "stubbin"
        _exe(stub / "pgrep", f'echo "pgrep $*" >> "$STUB_LOG"\necho {victim.pid}\nexit 0\n')
        _exe(stub / "ps", ps_body)
        return ctx, victim

    def test_foreign_process_matching_agent_path_is_not_killed(self, tmp_path):
        """P3-6: lldb/codesign с путём агента в argv не должны получать SIGTERM (реальный ps: ucomm = sleep)."""
        ctx, victim = self._victim_tree(tmp_path, 'exec /bin/ps "$@"\n')
        try:
            res = _run_ra(tmp_path, ctx)
            assert res.returncode == 0, res.stdout + res.stderr
            time.sleep(0.3)
            assert victim.poll() is None, "посторонний процесс с путём агента убит"
        finally:
            victim.kill()
            victim.wait()

    def test_real_agent_by_ucomm_is_terminated_with_uid_filter(self, tmp_path):
        ctx, victim = self._victim_tree(tmp_path, 'case "$*" in *ucomm=*) echo KrabEarAgent;; esac\nexit 0\n')
        try:
            res = _run_ra(tmp_path, ctx)
            assert res.returncode == 0, res.stdout + res.stderr
            assert victim.wait(timeout=10) is not None, "агент с ucomm=KrabEarAgent не остановлен"
            pg = [c for c in _calls(tmp_path) if c.startswith("pgrep")]
            assert pg and all(f"-u {UID}" in c for c in pg), pg
        finally:
            if victim.poll() is None:
                victim.kill()
                victim.wait()

    def test_failure_message_states_what_is_already_done(self, tmp_path):
        """P3-7: к моменту отказа остальные юниты выгружены и их plist удалены — сообщение так и говорит."""
        ctx = _ra_tree(tmp_path, launchctl=_STUCK_AGENT)
        res = _run_ra(tmp_path, ctx)
        assert res.returncode != 0
        assert "уже выгружены" in res.stderr and "plist удалены" in res.stderr, res.stderr
        assert not (ctx["la"] / "com.krabear.agent.plist").exists(), "plist выгруженного legacy-юнита должен быть удалён"
