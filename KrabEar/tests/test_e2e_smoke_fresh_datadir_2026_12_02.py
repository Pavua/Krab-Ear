"""Throwaway-смоки обязаны отдавать создание data-dir самому backend'у.

Заранее созданный (``mktemp -d`` / ``mkdir``) каталог без settings.json backend
считает существующим профилем с неизвестной приватностью: запись настроек
отклоняется, и смоки дают ложные FAIL (3 CRUD в e2e_ipc_smoke и сломанная
privacy-канарейка). Поведенческая проверка: запускаем настоящие запускатели с
подставным backend'ом и смотрим, что он получил на старте. Реальный backend,
прод-сокет и сеть не используются.
"""
from __future__ import annotations

import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import types
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
SCRIPTS = REPO / "scripts"
SH_PATH = "/bin/bash"

#: macOS: sun_path = 104 байта вместе с NUL.
_SUN_PATH_LIMIT = 103


def _launch_record(data_dir: str, audit_dir: str) -> dict:
    return {
        "data_dir": data_dir,
        "existed": os.path.lexists(data_dir),
        "parent_existed": os.path.isdir(os.path.dirname(data_dir)),
        "audit_dir": audit_dir,
    }


def _assert_fresh_launch(record: dict) -> None:
    data_dir = Path(record["data_dir"])
    assert not record["existed"], f"data-dir создан до старта backend: {data_dir}"
    assert record["parent_existed"], f"корень прогона не создан: {data_dir.parent}"
    audit = record["audit_dir"]
    assert audit, "privacy-журнал не уведён из боевого каталога"
    audit_path = Path(audit)
    assert audit_path != data_dir and data_dir not in audit_path.parents, (
        f"privacy-журнал внутри нового data-dir ({audit}) — это унаследованное состояние")
    assert data_dir.parent == audit_path or data_dir.parent in audit_path.parents, (
        f"privacy-журнал вне корня прогона — не будет убран: {audit}")


# ── shell-запускатели: настоящий скрипт, подставной интерпретатор ───────────

_STUB_PY = r'''
import json, os, re, socket, sys, time
args = sys.argv[1:]
log = os.environ["STUB_LOG"]

def note(**record):
    with open(log, "a") as fh:
        fh.write(json.dumps(record) + "\n")

def serve(data_dir, **extra):
    note(kind="backend", data_dir=data_dir, existed=os.path.lexists(data_dir),
         parent_existed=os.path.isdir(os.path.dirname(data_dir)),
         audit_dir=os.environ.get("KRAB_EAR_PRIVACY_AUDIT_DIR", ""), **extra)
    os.makedirs(data_dir, exist_ok=True)  # настоящий backend создаёт data-dir сам
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(os.path.join(data_dir, "krabear.sock"))
    s.listen(1)
    print("EventBridge: REST недоступен", flush=True)
    time.sleep(60)

if args and args[0] == "-c":
    print(45999)
elif args and args[0].endswith("main.py"):
    serve(args[args.index("--data-dir") + 1])
elif args and args[0].endswith("_ipc_driver.py"):
    source = open(args[0]).read()
    serve(re.search(r'"--data-dir", "([^"]+)"', source).group(1))
elif args and args[0].endswith("_rest_driver.py"):
    note(kind="rest", data_dir=os.environ.get("KRAB_EAR_DATA_DIR", ""))
    time.sleep(60)
elif args and args[0].endswith(".py"):
    note(kind="client", script=os.path.basename(args[0]), sock=args[1])
'''


def _run_shell_launcher(tmp_path: Path, name: str) -> list[dict]:
    root = tmp_path / "proj"
    (root / "scripts").mkdir(parents=True)
    shutil.copy2(SCRIPTS / name, root / "scripts")
    py = root / ".venv_krab_ear" / "bin" / "python"
    py.parent.mkdir(parents=True)
    stub = root / "stub_python.py"
    stub.write_text(_STUB_PY)
    # sh-обёртка, а не shebang: в пути интерпретатора бывают пробелы.
    py.write_text(f'#!/bin/sh\nexec "{sys.executable}" "{stub}" "$@"\n')
    py.chmod(0o755)
    stubbin = tmp_path / "stubbin"
    stubbin.mkdir()
    curl = stubbin / "curl"
    curl.write_text("#!/bin/sh\nexit 0\n")
    curl.chmod(0o755)
    log = tmp_path / "stub.jsonl"
    env = dict(os.environ, STUB_LOG=str(log), PATH=f"{stubbin}:/usr/bin:/bin",
               TMPDIR=str(tmp_path))
    env.pop("KRAB_EAR_PRIVACY_AUDIT_DIR", None)
    done = subprocess.run([SH_PATH, str(root / "scripts" / name)], env=env,
                          capture_output=True, text=True, timeout=120)
    assert done.returncode == 0, done.stdout + done.stderr
    return [json.loads(line) for line in log.read_text().splitlines()]


needs_macos_shell = pytest.mark.skipif(
    sys.platform != "darwin", reason="*.command — macOS-запускатели")


@needs_macos_shell
@pytest.mark.parametrize("name", ["run_e2e_smokes.command", "run_e2e_bridge_smoke.command"])
def test_shell_launcher_lets_backend_create_data_dir(tmp_path, name):
    records = _run_shell_launcher(tmp_path, name)
    backends = [r for r in records if r["kind"] == "backend"]
    assert len(backends) == 1, records
    _assert_fresh_launch(backends[0])
    data_dir = Path(backends[0]["data_dir"])
    sock = str(data_dir / "krabear.sock")
    assert len(sock.encode()) <= _SUN_PATH_LIMIT
    clients = [r for r in records if r["kind"] == "client"]
    assert clients and all(r["sock"] == sock for r in clients), records
    # REST моста обязан смотреть в тот же профиль, что и backend.
    assert all(r["data_dir"] == str(data_dir) for r in records if r["kind"] == "rest")
    # cleanup по EXIT убирает весь корень прогона, а не только data-dir.
    assert not data_dir.parent.exists(), f"корень прогона не убран: {data_dir.parent}"


# ── python-смоки: настоящий main(), подставной Popen ────────────────────────

PY_SMOKES = (
    "e2e_rescue_smoke",
    "e2e_owner_gate_smoke",
    "e2e_recommended_setup_smoke",
    "rest_inprocess_load_smoke",
    "s3_gpu_contention_smoke",
)


def _load_smoke(name: str, monkeypatch):
    # Сетевые зависимости смокам для этой проверки не нужны.
    for module_name in ("requests", "websockets", "websockets.sync", "websockets.sync.client"):
        try:
            importlib.import_module(module_name)
        except ImportError:
            monkeypatch.setitem(sys.modules, module_name, types.ModuleType(module_name))
    spec = importlib.util.spec_from_file_location(f"_fresh_datadir_{name}", SCRIPTS / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@pytest.mark.parametrize("name", PY_SMOKES)
def test_python_smoke_lets_backend_create_data_dir(tmp_path, monkeypatch, name):
    module = _load_smoke(name, monkeypatch)
    launches: list[dict] = []

    class _DeadBackend:
        """Backend «умер на старте»: смок обязан выйти и убрать за собой."""

        pid = 0
        returncode = 1

        def __init__(self, argv, *, env, **_kwargs):
            data_dir = argv[argv.index("--data-dir") + 1]
            launches.append(_launch_record(data_dir, env.get("KRAB_EAR_PRIVACY_AUDIT_DIR", "")))

        def poll(self):
            return 1

        def wait(self, timeout=None):
            return 1

        def terminate(self):
            pass

        def kill(self):
            pass

    monkeypatch.setattr(module, "subprocess", types.SimpleNamespace(
        Popen=_DeadBackend, STDOUT=subprocess.STDOUT, TimeoutExpired=subprocess.TimeoutExpired))
    monkeypatch.setattr(module, "VENV_PY", Path(sys.executable))
    if hasattr(module, "_preserve_failure_logs"):  # пишет в фиксированный путь /tmp
        monkeypatch.setattr(module, "_preserve_failure_logs", lambda *_a: None)
    monkeypatch.setattr(tempfile, "tempdir", str(tmp_path))
    monkeypatch.setattr(sys, "argv", [f"{name}.py"])
    monkeypatch.delenv("KRAB_EAR_PRIVACY_AUDIT_DIR", raising=False)

    assert module.main() != 0

    assert len(launches) == 1, launches
    _assert_fresh_launch(launches[0])
    run_root = Path(launches[0]["data_dir"]).parent
    assert run_root.parent == tmp_path and not run_root.exists(), f"корень прогона не убран: {run_root}"
