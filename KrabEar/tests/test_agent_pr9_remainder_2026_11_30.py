"""PR 9: source-контракты IPC и разбор только временных startup-логов."""

from pathlib import Path
import os
import re
import runpy
import shlex
import subprocess

import pytest

ROOT = Path(__file__).resolve().parents[2]
SOURCES = ROOT / "native/KrabEarAgent/Sources/KrabEarAgent"
SCRIPT = ROOT / "scripts/measure_agent_cold_start.command"
RUN_A = "11111111-1111-4111-8111-111111111111"
RUN_B = "22222222-2222-4222-8222-222222222222"
PHASES = ("process_start", "backend_connected", "settings_loaded", "panel_ready", "hotkey_ready")


def code(name):
    text = (SOURCES / name).read_text()
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)


def row(phase, ns, run=RUN_A, outcome="ready"):
    return f"2026-11-30 01:00:00.000 [INFO] agent_startup_v1 run={run} phase={phase} elapsed_ns={ns} outcome={outcome}\n"


def complete(run=RUN_A):
    return "".join(row(phase, ns, run) for phase, ns in zip(PHASES, (0, 1_000_000, 3_000_000, 6_000_000, 10_000_000)))


def parse(tmp_path, content):
    assert SCRIPT.is_file(), "парсер startup-лога ещё не реализован"
    log = tmp_path / "existing log.txt"
    log.write_text(content)
    before = log.stat()
    result = subprocess.run(["/bin/bash", str(SCRIPT), str(log)], capture_output=True, text=True, timeout=5)
    after = log.stat()
    assert log.read_text() == content
    assert (before.st_size, before.st_mtime_ns) == (after.st_size, after.st_mtime_ns)
    assert sorted(p.name for p in tmp_path.iterdir()) == [log.name]
    return result


def test_sync_gate_precedes_serialization_and_socket():
    text = code("IPCClient.swift")
    body = text.split("func call(method: String, params: [String: Any] = [:], timeoutSec: Int)", 1)[1]
    assert body.index("try MainThreadSyncIPCGate.enforce(method: method)") < body.index("JSONSerialization.data") < body.index("socket(AF_UNIX")
    policy = code("IPCClient.swift")
    assert re.search(r"mainThreadAllowlist:\s*Set<String>\s*=\s*\[\]", policy)
    assert "Thread.isMainThread" in policy
    assert "throw MainThreadSyncIPCRefusal()" in policy
    assert 'NSLog("[IPC] sync main-thread call refused' in policy
    assert "fatalError(" not in policy and "assertionFailure(" not in policy


def test_startup_wiring_uses_monotonic_clock_and_honest_outcomes():
    timing = code("AgentStartupTiming.swift")
    assert "ContinuousClock" in timing
    assert "agent_startup_v1" in timing and "elapsed_ns=" in timing
    assert "Date()" not in timing
    main = code("main.swift")
    # Проверяем исполняемый вызов, не объявление redirect-функции.
    # Якорь часов — до redirect; запись process_start — только после успешного flock (дубль не пишет).
    assert main.rindex("_ = AgentStartupTiming.shared") < main.rindex("redirectRuntimeToBundleIfPresent()")
    launch = main.split("func applicationDidFinishLaunching(", 1)[1]
    lock_guard = launch.index("guard acquireFileLock(logger: logger)")
    owner_mark = launch.index("AgentStartupTiming.shared.record(.processStart)")
    duplicate_exit = launch.index("NSApp.terminate(nil)")
    assert lock_guard < duplicate_exit < owner_mark, "process_start до flock или в ветке дубля"
    assert main.count("record(.processStart)") == 1
    assert "record(.backendConnected)" in main
    continuation = main.split("private func continueStartup(", 1)[1].split("realtimeOverlay.setOpacityPercent", 1)[0]
    applied = re.search(r"let\s+(\w+)\s*=\s*applyConfirmedSettings\(payload, readStarted: readStarted, updateUI: false\)", continuation)
    assert applied, "готовность должна использовать результат применения настроек"
    assert f"record(.settingsLoaded, ready: {applied.group(1)})" in continuation
    assert "record(.panelReady, ready: historyPanel?.window?.contentView != nil)" in main
    assert "record(.hotkeyReady, ready: hotkeyManager?.hasInstalledMonitors == true)" in main
    assert "var hasInstalledMonitors: Bool" in code("HotkeyManager.swift")


def test_script_prints_phase_durations_and_never_changes_log(tmp_path):
    result = parse(tmp_path, "unrelated log\n" + complete())
    assert result.returncode == 0, result.stderr
    assert f"run={RUN_A}" in result.stdout
    assert "backend_connected: 1.000 ms (total 1.000 ms)" in result.stdout
    assert "settings_loaded: 2.000 ms (total 3.000 ms)" in result.stdout
    assert "panel_ready: 3.000 ms (total 6.000 ms)" in result.stdout
    assert "hotkey_ready: 4.000 ms (total 10.000 ms)" in result.stdout


def parse_stdin(content):
    # Исполняем ровно встроенный POSIX awk, без shell и чтения настоящего agent.log.
    awk = SCRIPT.read_text().split("/usr/bin/awk '", 1)[1].rsplit("' <", 1)[0]
    return subprocess.run(["/usr/bin/awk", awk], input=content, capture_output=True, text=True, timeout=5)


@pytest.mark.parametrize("prefix", [
    "".join(row(phase, ns) for phase, ns in zip(PHASES[2:], (3_000_000, 6_000_000, 10_000_000))),
    row("process_start", 0),
    complete().replace("outcome=ready", "outcome=unconfirmed"),
    complete() + row("panel_ready", 6_000_000),
    complete().replace("elapsed_ns=6000000", "elapsed_ns=nan"),
])
def test_awk_stdin_judges_only_last_started_run(prefix):
    result = parse_stdin(prefix + complete(RUN_B))
    assert result.returncode == 0, result.stderr
    assert f"run={RUN_B}" in result.stdout
    assert not result.stderr, "полный последний запуск не требует предупреждения о старом хвосте"


@pytest.mark.parametrize("suffix", ["", row("process_start", 0, RUN_B),
                                    complete(RUN_B).replace("outcome=ready", "outcome=unconfirmed")])
def test_awk_stdin_orphan_tail_without_valid_last_run_fails_with_warning(suffix):
    result = parse_stdin(row("panel_ready", 6_000_000) + suffix)
    assert result.returncode != 0
    assert not result.stdout
    assert "Предупреждение:" in result.stderr
    assert "Ошибка:" in result.stderr


def assert_full_swift_suite(workflow, tests_root):
    """Проверяем исполняемый YAML-шаг и непустой каталог, а не упоминание в комментарии."""
    steps = [step for job in workflow["jobs"].values() for step in job.get("steps", [])
             if step.get("name") == "Full Swift test suite"]
    assert len(steps) == 1, "нет единственного шага полного Swift suite"
    step = steps[0]
    assert step.get("timeout-minutes") == 30
    assert "if" not in step and not step.get("continue-on-error", False)
    commands = [shlex.split(line, comments=True) for line in step["run"].splitlines()]
    commands = [command for command in commands if command]
    assert commands == [
        ["cd", "native/KrabEarAgent"],
        ["swift", "build", "--build-tests", "-j", "2"],
        ["swift", "test", "--skip-build"],
    ], "Swift suite должен запускаться без фильтра и без маскирования exit status"
    classes = set()
    for path in tests_root.rglob("*.swift"):
        source = re.sub(r"/\*.*?\*/|//[^\n]*", "", path.read_text(), flags=re.S)
        classes.update(re.findall(r"\bclass\s+(\w+)\s*:[^{]*\bXCTestCase\b", source))
    assert classes, "каталог Tests пуст или не содержит XCTestCase-классов"
    return classes


@pytest.mark.parametrize("workflow", ["ci.yml", "krabear-ci.yml"])
def test_public_ci_runs_full_swift_suite(workflow):
    # Используем тот же YAML-парсер, что public-runner isolation guard (без новых зависимостей).
    load = runpy.run_path(str(ROOT / "scripts/audit_public_ci_runner_isolation.py"))["load_workflow"]
    classes = assert_full_swift_suite(load(ROOT / ".github/workflows" / workflow),
                                      ROOT / "native/KrabEarAgent/Tests")
    assert {"MainThreadSyncIPCGateTests", "AgentStartupTimingTests", "IPCClientTests",
            "DiagnosticsTabLayoutTests", "StatusIndicatorViewTests"} <= classes


@pytest.mark.parametrize("mutation", [
    "none", "filter", "missing_step", "missing_command", "disabled_step",
    "ignored_failure", "empty_tests", "comment_only",
])
def test_full_swift_suite_guard_rejects_silent_coverage_loss(tmp_path, mutation):
    (tmp_path / "NewFeatureTests.swift").write_text("final class NewFeatureTests: XCTestCase {}")
    step = {"name": "Full Swift test suite", "timeout-minutes": 30,
            "run": "cd native/KrabEarAgent\nswift build --build-tests -j 2\nswift test --skip-build\n"}
    workflow = {"jobs": {"swift": {"steps": [step]}}}
    if mutation == "filter":
        step["run"] = step["run"].replace("swift test --skip-build", 'swift test --skip-build --filter "OldTests"')
    elif mutation == "missing_step":
        workflow["jobs"]["swift"]["steps"] = []
    elif mutation == "missing_command":
        step["run"] = step["run"].replace("swift test --skip-build", "# swift test --skip-build")
    elif mutation == "disabled_step":
        step["if"] = False
    elif mutation == "ignored_failure":
        step["continue-on-error"] = True
    elif mutation == "empty_tests":
        (tmp_path / "NewFeatureTests.swift").unlink()
    elif mutation == "comment_only":
        (tmp_path / "NewFeatureTests.swift").write_text("// class OldTests: XCTestCase {}")
    if mutation == "none":
        assert assert_full_swift_suite(workflow, tmp_path) == {"NewFeatureTests"}
    else:
        with pytest.raises(AssertionError):
            assert_full_swift_suite(workflow, tmp_path)


@pytest.mark.parametrize("content", [
    "", "ordinary log only\n", row("process_start", 0),
    complete() + row("process_start", 0, RUN_B),
    complete().replace("outcome=ready", "outcome=unconfirmed", 1),
    complete().replace("elapsed_ns=6000000", "elapsed_ns=2000000"),
    complete().replace("elapsed_ns=6000000", "elapsed_ns=nan"),
    complete() + row("panel_ready", 6_000_000),
    complete().replace("phase=settings_loaded", "phase=unknown"),
    complete().replace("run=" + RUN_A, "run=bad-id"),
    complete().replace("phase=panel_ready elapsed_ns=6000000", "phase=panel_ready elapsed_ns=-1"),
    complete().replace(" outcome=ready", ""),
    complete() + row("backend_connected", 1_000_000, RUN_B),
])
def test_script_refuses_missing_malformed_or_incomplete_measurements(tmp_path, content):
    result = parse(tmp_path, content)
    assert result.returncode != 0
    assert not result.stdout


def test_script_selects_latest_run_without_mixing_interleaved_lines(tmp_path):
    content = complete() + row("process_start", 0, RUN_B) + row("backend_connected", 1_000_000, RUN_B)
    content += row("process_start", 0, "33333333-3333-4333-8333-333333333333")
    # Последним начался третий запуск: завершаем именно его, а второй остаётся частичным.
    run = "33333333-3333-4333-8333-333333333333"
    content += row("backend_connected", 1_000_000, run) + row("settings_loaded", 3_000_000, run)
    content += row("settings_loaded", 3_000_000, RUN_B) + row("panel_ready", 6_000_000, run) + row("hotkey_ready", 10_000_000, run)
    result = parse(tmp_path, content)
    assert result.returncode == 0, result.stderr
    assert f"run={run}" in result.stdout


def test_script_missing_path_and_extra_arguments_fail(tmp_path):
    for args in ([""], [str(tmp_path / "missing")], [str(tmp_path), "extra"]):
        result = subprocess.run(["/bin/bash", str(SCRIPT), *args], capture_output=True, text=True, timeout=5)
        assert result.returncode != 0 and not result.stdout


def test_script_default_path_uses_only_fixture_home(tmp_path):
    log = tmp_path / "Library/Application Support/KrabEar/agent.log"
    log.parent.mkdir(parents=True)
    log.write_text(complete())
    before = log.stat().st_mtime_ns
    result = subprocess.run(["/bin/bash", str(SCRIPT)], env={**os.environ, "HOME": str(tmp_path)}, capture_output=True, text=True, timeout=5)
    assert result.returncode == 0, result.stderr
    assert f"run={RUN_A}" in result.stdout
    assert log.read_text() == complete() and log.stat().st_mtime_ns == before


def test_script_has_no_lifecycle_or_write_commands():
    text = SCRIPT.read_text()
    assert text.startswith("#!/bin/bash\n")
    assert not re.search(r"\b(launchctl|kill|pkill|open|osascript|swift|tee|touch|rm|mv|cp)\b", text)
    assert not re.search(r"\b(mapfile|readarray|declare)\b", text)
