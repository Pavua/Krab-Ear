"""Тестовый процесс не достаёт до реального Keychain и боевого privacy-журнала.

Autouse-фикстуры conftest выключаются флагом ``--noconftest`` и не существуют под
``python -m unittest``, поэтому защита продублирована в продуктовом коде
(``backend/live_resource_guard.py``). Проверяется она в ДОЧЕРНИХ интерпретаторах:
в родительском pytest-процессе conftest подменяет ``subprocess.run`` и спрятал бы
результат.

Реальный ``security`` недостижим по построению: PATH дочернего процесса состоит
из одного каталога с заглушкой, а service/account — синтетические.
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

PROJECT_ROOT = Path(__file__).resolve().parents[1]
TESTS_DIR = PROJECT_ROOT / "tests"
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

_CHILD_ENV = "KRAB_EAR_TEST_GUARD_CHILD"
_STUB_ENV = "KRAB_EAR_TEST_GUARD_STUB"
_LOG_ENV = "KRAB_EAR_TEST_GUARD_STUB_LOG"
_SERVICE = "KrabEarGuardSynthetic"
_ACCOUNT = "guard-synthetic@example.invalid"


def _require_stub() -> Path:
    """Отказывается работать, если ``security`` резолвится не в заглушку."""
    stub = os.environ[_STUB_ENV]
    found = shutil.which("security")
    if found != stub or os.environ.get("PATH") != str(Path(stub).parent):
        raise AssertionError("security не заглушён — сценарий не запускается")
    return Path(os.environ[_LOG_ENV])


def _stub_calls(log: Path) -> list[str]:
    return log.read_text(encoding="utf-8").splitlines() if log.exists() else []


@unittest.skipUnless(os.environ.get(_CHILD_ENV) == "1", "только в дочернем процессе")
class GuardedChildScenario(unittest.TestCase):
    """Исполняется в дочернем тестовом процессе без conftest."""

    def setUp(self) -> None:
        from backend import crypto_keystore

        self.log = _require_stub()
        self.log.unlink(missing_ok=True)
        self.keystore = crypto_keystore
        for name, value in (("_SERVICE", _SERVICE), ("_ACCOUNT", _ACCOUNT)):
            patcher = mock.patch.object(crypto_keystore, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        # Платформа не должна решать за guard: на ubuntu иначе до spawn не дойдёт.
        patcher = mock.patch.object(crypto_keystore, "keychain_available", lambda: True)
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_delete_history_key_is_not_reported_as_shredded(self) -> None:
        try:
            outcome: object = self.keystore.delete_history_key()
        except self.keystore.KeystoreUnavailable:
            outcome = "unavailable"
        self.assertEqual(_stub_calls(self.log), [], "security был запущен")
        self.assertEqual(outcome, "unavailable")

    def test_key_creation_never_spawns_security(self) -> None:
        with self.assertRaises(self.keystore.KeystoreUnavailable):
            self.keystore._run_security(["add-generic-password", "-s", _SERVICE])
        with self.assertRaises(self.keystore.KeystoreUnavailable):
            self.keystore.get_or_create_history_key()
        self.assertEqual(_stub_calls(self.log), [])

    def test_smtp_password_helpers_never_spawn_security(self) -> None:
        from backend import email_sender

        saved = email_sender._set_smtp_password_in_keychain(_ACCOUNT, "synthetic")
        read = email_sender._get_smtp_password_from_keychain(_ACCOUNT)
        self.assertEqual(_stub_calls(self.log), [], "security был запущен")
        self.assertFalse(saved)
        self.assertEqual(read, "")

    def test_absolute_path_spawn_is_blocked_once_armed(self) -> None:
        with self.assertRaises(self.keystore.KeystoreUnavailable):
            self.keystore._run_security(["delete-generic-password", "-s", _SERVICE])
        with self.assertRaises(FileNotFoundError):
            subprocess.Popen([os.environ[_STUB_ENV], "delete-generic-password"])
        self.assertEqual(_stub_calls(self.log), [])

    def test_mocked_subprocess_on_top_still_works(self) -> None:
        from backend import email_sender

        done = subprocess.CompletedProcess([], 0, "", "")
        with mock.patch("subprocess.run", return_value=done) as run:
            self.assertTrue(email_sender._set_smtp_password_in_keychain(_ACCOUNT, "x"))
            self.assertEqual(self.keystore._run_security(["delete-generic-password"]), done)
        self.assertEqual(run.call_count, 2)

    def test_privacy_audit_never_writes_into_production_dir(self) -> None:
        from backend import live_resource_guard
        from backend.privacy_audit import PrivacyAuditLogger

        with tempfile.TemporaryDirectory() as tmp:
            # Подставной «боевой» каталог: настоящий тест не трогает ни при каком исходе.
            production = Path(tmp) / "KrabEar"
            outside = Path(tmp) / "elsewhere"
            with mock.patch.object(
                live_resource_guard, "_production_data_dir", lambda: os.path.realpath(production)
            ):
                redirected = PrivacyAuditLogger(log_path=production / "privacy_audit.log")
                redirected.log_event("test", "guard_probe")
                untouched = PrivacyAuditLogger(log_path=outside / "privacy_audit.log")
            self.assertFalse(production.exists(), "в боевой каталог что-то записано")
            self.assertEqual(redirected.total_count(), 1)
            self.assertEqual(untouched._log_path, outside / "privacy_audit.log")


_NORMAL_RUNTIME_PROBE = """
import os, shutil, sys
from pathlib import Path
assert shutil.which("security") == os.environ["KRAB_EAR_TEST_GUARD_STUB"]
from backend import crypto_keystore, email_sender
crypto_keystore._run_security(["delete-generic-password", "-s", "KrabEarGuardSynthetic"])
email_sender._set_smtp_password_in_keychain("guard-synthetic@example.invalid", "synthetic")
try:
    from backend import live_resource_guard
except ImportError:
    pass
else:
    assert not live_resource_guard.running_tests()
    path = Path("/nonexistent/KrabEar/privacy_audit.log")
    live_resource_guard._production_data_dir = lambda: "/nonexistent/KrabEar"
    assert live_resource_guard.isolate_production_path(path) == path
"""


class LiveResourceGuardTestCase(unittest.TestCase):
    """Поднимает дочерние интерпретаторы с заглушкой ``security`` в PATH."""

    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        bin_dir = root / "bin"
        bin_dir.mkdir()
        self.log = root / "security.log"
        stub = bin_dir / "security"
        # exit 44 = «элемента нет»: без защиты удаление выглядело бы успешным.
        stub.write_text(f'#!/bin/sh\necho "$@" >> "{self.log}"\nexit 44\n', encoding="utf-8")
        stub.chmod(0o755)
        self.root = root
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("PYTEST_")}
        self.env.update(
            {
                "PATH": str(bin_dir),
                "PYTHONPATH": str(PROJECT_ROOT),
                "KRAB_EAR_PRIVACY_AUDIT_DIR": str(root / "audit"),
                "KRAB_EAR_SETTINGS_BACKUP_DIR": str(root / "backup"),
                _STUB_ENV: str(stub),
                _LOG_ENV: str(self.log),
            }
        )

    def _run(self, args: list[str], cwd: Path) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, *args], cwd=cwd, env=self.env,
            capture_output=True, text=True, timeout=120,
        )

    def _assert_child_green(self, result: subprocess.CompletedProcess) -> None:
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertNotIn("skipped", output)

    def test_plain_unittest_process_cannot_reach_keychain(self) -> None:
        self.env[_CHILD_ENV] = "1"
        result = self._run(
            ["-m", "unittest", f"{Path(__file__).stem}.GuardedChildScenario"], TESTS_DIR
        )
        self._assert_child_green(result)

    def test_pytest_noconftest_process_cannot_reach_keychain(self) -> None:
        self.env[_CHILD_ENV] = "1"
        result = self._run(
            ["-m", "pytest", "--noconftest", "-p", "no:cacheprovider",
             f"{Path(__file__).resolve()}::GuardedChildScenario"],
            PROJECT_ROOT,
        )
        self._assert_child_green(result)

    def test_normal_runtime_is_not_guarded(self) -> None:
        """Процесс без тестовых модулей ведёт себя как раньше: ``security`` запускается."""
        result = self._run(["-c", _NORMAL_RUNTIME_PROBE], self.root)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        verbs = [line.split()[0] for line in _stub_calls(self.log)]
        self.assertEqual(verbs, ["delete-generic-password", "add-generic-password"])


if __name__ == "__main__":
    unittest.main()
