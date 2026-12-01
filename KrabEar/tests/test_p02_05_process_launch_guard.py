"""Самопроверка защитной фикстуры без запуска каких-либо программ."""

import importlib
import sys
from types import SimpleNamespace

import pytest

from _process_launch_guard import ProcessLaunchBlocked, ProcessLaunchGuard


# Модули, чьи фикстуры запрета проверяются одинаково (a52b3 — после переноса с PATH-шима).
GUARDED_MODULES = ("test_a52c1_purge_integrity", "test_a52b3_disk_guard")


@pytest.mark.parametrize("module_name", GUARDED_MODULES)
@pytest.mark.parametrize("event,args", [
    ("subprocess.Popen", ("security", ["security", "-h"], None, None)),
    ("subprocess.Popen", ("/usr/bin/security", ["/usr/bin/security", "-h"], None, None)),
    ("subprocess.Popen", ("/bin/sh", ["/bin/sh", "-c", ":"], None, None)),
    ("os.system", (b":",)),
    ("os.posix_spawn", ("/usr/bin/security", ["security", "-h"], {})),
    ("os.exec", ("/usr/bin/security", ["security", "-h"], {})),
    ("os.spawn", (0, "/usr/bin/security", ["security", "-h"], {})),
    ("os.fork", ()),
    ("os.forkpty", ()),
])
def test_launch_event_is_blocked_and_remains_visible_at_final_check(tmp_path, event, args, module_name):
    """Поздняя попытка ломает итоговую проверку после прежнего чистого замера."""
    guarded = importlib.import_module(module_name)
    _forbid_security_cli = guarded._forbid_security_cli
    _security_launch_guard = guarded._security_launch_guard

    factory = SimpleNamespace(mktemp=lambda _name: tmp_path)
    session = _security_launch_guard.__wrapped__(factory)
    guard = next(session)
    module = _forbid_security_cli.__wrapped__(guard)
    try:
        next(module)
        guard.assert_clean()
        # Это только событие: при сломанном запрете бинарь всё равно не запустится.
        with pytest.raises(ProcessLaunchBlocked):
            sys.audit(event, *args)
        module.close()
        assert guard.active is False
        assert guard.marker.read_text(encoding="utf-8") == event + "\n"
        # Проверяем настоящий finally фикстуры, а не его отдельный помощник.
        with pytest.raises(AssertionError, match="попытка запуска"):
            session.close()
    finally:
        guard.active = False
        module.close()
        session.close()


def test_guard_markers_are_isolated_and_inactive_hook_does_not_block(tmp_path):
    """Независимые маркеры не очищают друг друга; завершённый scope не мешает."""
    first = ProcessLaunchGuard(tmp_path / "first.log")
    second = ProcessLaunchGuard(tmp_path / "second.log")
    first.install()
    second.install()
    first.active = True
    try:
        with pytest.raises(ProcessLaunchBlocked):
            sys.audit("os.system", b":")
    finally:
        first.active = False
    second.assert_clean()
    with pytest.raises(AssertionError, match="попытка запуска"):
        first.assert_clean()
    sys.audit("os.system", b":")
    assert first.events == ["os.system"]
    assert second.events == []
