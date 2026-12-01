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


def assert_full_swift_suite(workflow, tests_root, expected_job):
    """Проверяем контекст исполнения YAML-шага и непустой каталог XCTest."""
    jobs = workflow["jobs"]
    assert expected_job in jobs, "нет ожидаемого Swift job"
    job = jobs[expected_job]
    assert job.get("if") == "${{ needs.changes.outputs.swift == 'true' }}", "изменено условие запуска Swift job"
    assert job.get("continue-on-error", False) is False, "ошибки Swift job не должны игнорироваться"
    assert job.get("needs") in ("changes", ["changes"]), "изменены зависимости Swift job"
    assert job.get("runs-on") == "macos-latest", "Swift suite требует статического macOS runner"
    job_timeout = job.get("timeout-minutes", 360)
    assert type(job_timeout) is int and 30 <= job_timeout <= 360, "job должен вмещать 30-минутный Swift suite"
    assert "strategy" not in job, "matrix требует отдельной проверки каждой конфигурации"
    # PATH/BASH_ENV и defaults наследуются шагом и могут подменить команды или их контекст.
    for scope in (workflow, job):
        assert not scope.get("env"), "окружение Swift suite должно оставаться стандартным"
        assert not scope.get("defaults", {}).get("run"), "унаследованные run defaults требуют проверки"
    steps = [(job_id, step) for job_id, item in jobs.items() for step in item.get("steps", [])
             if step.get("name") == "Full Swift test suite"]
    assert len(steps) == 1, "нет единственного шага полного Swift suite"
    job_id, step = steps[0]
    assert job_id == expected_job, "Swift suite перенесён из ожидаемого job"
    assert step.get("timeout-minutes") == 30
    assert "if" not in step and step.get("continue-on-error", False) is False
    assert "working-directory" not in step, "cd должен выполняться от корня checkout"
    assert step.get("shell", "bash") in ("bash", "bash --noprofile --norc -e -o pipefail {0}"), "shell должен исполнять скрипт с fail-fast"
    assert not step.get("env"), "окружение шага может подменить Swift или shell"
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


@pytest.mark.parametrize("workflow,job_id", [("ci.yml", "swift"), ("krabear-ci.yml", "swift-build")])
def test_public_ci_runs_full_swift_suite(workflow, job_id):
    # Используем тот же YAML-парсер, что public-runner isolation guard (без новых зависимостей).
    load = runpy.run_path(str(ROOT / "scripts/audit_public_ci_runner_isolation.py"))["load_workflow"]
    classes = assert_full_swift_suite(load(ROOT / ".github/workflows" / workflow),
                                      ROOT / "native/KrabEarAgent/Tests", job_id)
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
    workflow = {"jobs": {"swift": {
        "if": "${{ needs.changes.outputs.swift == 'true' }}", "needs": "changes",
        "runs-on": "macos-latest", "steps": [step],
    }}}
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
        assert assert_full_swift_suite(workflow, tmp_path, "swift") == {"NewFeatureTests"}
    else:
        with pytest.raises(AssertionError):
            assert_full_swift_suite(workflow, tmp_path, "swift")


@pytest.mark.parametrize("workflow_name,job_id", [("ci.yml", "swift"), ("krabear-ci.yml", "swift-build")])
@pytest.mark.parametrize("mutation", [
    "disabled_job", "ignored_job_failure", "moved_job", "moved_disabled_job", "duplicate_step",
    "wrong_needs", "missing_needs", "wrong_runner", "dynamic_runner", "short_job_timeout",
    "dynamic_job_timeout", "wrong_directory", "true_shell", "step_env", "job_env", "workflow_env",
    "job_defaults_directory", "workflow_defaults_shell", "empty_matrix", "matrix_include",
    "missing_job", "missing_job_condition", "conditional_job", "dynamic_ignored_failure",
    "invalid_job_timeout", "excessive_job_timeout", "non_failfast_shell", "job_defaults_shell",
    "workflow_defaults_directory",
])
def test_full_swift_suite_guard_rejects_execution_context_loss(tmp_path, workflow_name, job_id, mutation):
    load = runpy.run_path(str(ROOT / "scripts/audit_public_ci_runner_isolation.py"))["load_workflow"]
    workflow = load(ROOT / ".github/workflows" / workflow_name)
    job = workflow["jobs"][job_id]
    step = next(step for step in job["steps"] if step.get("name") == "Full Swift test suite")
    if mutation == "disabled_job":
        job["if"] = False
    elif mutation == "ignored_job_failure":
        job["continue-on-error"] = True
    elif mutation in {"moved_job", "moved_disabled_job"}:
        job["steps"].remove(step)
        workflow["jobs"]["decoy"] = {"runs-on": "macos-latest", "steps": [step]}
        if mutation == "moved_disabled_job":
            workflow["jobs"]["decoy"]["if"] = False
    elif mutation == "duplicate_step":
        workflow["jobs"]["decoy"] = {"if": False, "steps": [dict(step)]}
    elif mutation == "wrong_needs":
        job["needs"] = ["changes", "backend-tests"]
    elif mutation == "missing_needs":
        del job["needs"]
    elif mutation == "wrong_runner":
        job["runs-on"] = "ubuntu-latest"
    elif mutation == "dynamic_runner":
        job["runs-on"] = "${{ matrix.os }}"
    elif mutation == "short_job_timeout":
        job["timeout-minutes"] = 1
    elif mutation == "dynamic_job_timeout":
        job["timeout-minutes"] = "${{ matrix.timeout }}"
    elif mutation == "wrong_directory":
        step["working-directory"] = "/tmp"
    elif mutation == "true_shell":
        step["shell"] = "bash -c 'true' {0}"
    elif mutation == "step_env":
        step["env"] = {"BASH_ENV": "/tmp/skip-swift.sh"}
    elif mutation == "job_env":
        job["env"] = {"PATH": "/tmp/fake-bin"}
    elif mutation == "workflow_env":
        workflow["env"] = {"BASH_ENV": "/tmp/skip-swift.sh"}
    elif mutation == "job_defaults_directory":
        job["defaults"] = {"run": {"working-directory": "/tmp"}}
    elif mutation == "workflow_defaults_shell":
        workflow["defaults"] = {"run": {"shell": "bash -c 'true' {0}"}}
    elif mutation == "empty_matrix":
        job["strategy"] = {"matrix": {"os": []}}
    elif mutation == "matrix_include":
        job["strategy"] = {"matrix": {"include": [{"os": "ubuntu-latest"}]}}
    elif mutation == "missing_job":
        workflow["jobs"]["decoy"] = workflow["jobs"].pop(job_id)
    elif mutation == "missing_job_condition":
        del job["if"]
    elif mutation == "conditional_job":
        job["if"] += " && github.event_name == 'push'"
    elif mutation == "dynamic_ignored_failure":
        job["continue-on-error"] = "${{ matrix.experimental }}"
    elif mutation == "invalid_job_timeout":
        job["timeout-minutes"] = True
    elif mutation == "excessive_job_timeout":
        job["timeout-minutes"] = 361
    elif mutation == "non_failfast_shell":
        step["shell"] = "bash {0}"
    elif mutation == "job_defaults_shell":
        job["defaults"] = {"run": {"shell": "bash -c 'true' {0}"}}
    elif mutation == "workflow_defaults_directory":
        workflow["defaults"] = {"run": {"working-directory": "/tmp"}}
    with pytest.raises(AssertionError):
        assert_full_swift_suite(workflow, ROOT / "native/KrabEarAgent/Tests", job_id)


@pytest.mark.parametrize("workflow_name,job_id", [("ci.yml", "swift"), ("krabear-ci.yml", "swift-build")])
@pytest.mark.parametrize("job_timeout,shell", [
    (30, "bash"), (360, "bash --noprofile --norc -e -o pipefail {0}"),
])
def test_full_swift_suite_guard_accepts_explicit_safe_context(workflow_name, job_id, job_timeout, shell):
    load = runpy.run_path(str(ROOT / "scripts/audit_public_ci_runner_isolation.py"))["load_workflow"]
    workflow = load(ROOT / ".github/workflows" / workflow_name)
    job = workflow["jobs"][job_id]
    job.update({"timeout-minutes": job_timeout, "continue-on-error": False, "needs": ["changes"], "env": {}})
    step = next(step for step in job["steps"] if step.get("name") == "Full Swift test suite")
    step.update({"shell": shell, "continue-on-error": False, "env": {}})
    assert "StatusIndicatorViewTests" in assert_full_swift_suite(workflow, ROOT / "native/KrabEarAgent/Tests", job_id)


def test_full_swift_suite_yaml_alias_cannot_hide_disabled_job(tmp_path):
    # Тот же загрузчик обязан отказать до guard: aliases: false, merge-key не разворачивается.
    load = runpy.run_path(str(ROOT / "scripts/audit_public_ci_runner_isolation.py"))["load_workflow"]
    path = tmp_path / "anchored.yml"
    path.write_text("jobs:\n  disabled: &disabled\n    if: false\n  swift:\n    <<: *disabled\n    runs-on: macos-latest\n")
    with pytest.raises(ValueError, match="yaml_parse_error"):
        workflow = load(path)
        assert_full_swift_suite(workflow, ROOT / "native/KrabEarAgent/Tests", "swift")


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
