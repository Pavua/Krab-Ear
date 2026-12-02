"""Защита живых ресурсов машины (Keychain, боевой privacy_audit.log) от тестов.

Autouse-фикстуры ``tests/conftest.py`` делают то же самое, но исчезают при
``pytest --noconftest`` и не существуют под ``python -m unittest``. Тогда тест
``purge_all_data`` доходил до ``security delete-generic-password`` настоящего
ключа истории.

Признак тестового процесса ровно один: загружен хотя бы один модуль из каталога
``tests`` рядом с этим пакетом. Продуктовый код оттуда ничего не импортирует.
Переменных окружения и настроек, которыми защиту можно включить или выключить,
намеренно нет: обычный рантайм не должен включить её случайно.

Это не песочница: дочерний процесс, не загрузивший ни одного тестового модуля,
защиту не получает.

Модуль листовой (только stdlib): его импортирует ``privacy_audit``.
"""

from __future__ import annotations

import atexit
import os
import shutil
import sys
import tempfile
import threading
from pathlib import Path

_TESTS_DIR = Path(os.path.realpath(__file__)).parents[1] / "tests"
_KEYCHAIN_CLI = "security"

_lock = threading.Lock()
_hook_installed = False
_throwaway_dir: str | None = None


class KeychainBlockedInTests(FileNotFoundError):
    """Запуск ``security`` из тестового процесса остановлен до исполнения.

    Наследник ``FileNotFoundError``, чтобы вызывающие трактовали это так же, как
    отсутствие CLI: «Keychain недоступен», а не «операция выполнена».
    """


def running_tests() -> bool:
    """True, если в процессе загружен модуль из каталога тестов этого пакета."""
    for module in list(sys.modules.values()):
        try:
            # Мимо __getattr__/__getattribute__ ленивых модулей: проверка не импортирует.
            path = object.__getattribute__(module, "__dict__").get("__file__")
        except AttributeError:
            continue
        if (
            isinstance(path, str)
            and "tests" in path
            and Path(os.path.realpath(path)).is_relative_to(_TESTS_DIR)
        ):
            return True
    return False


def _block_keychain_spawn(event: str, args: tuple) -> None:
    """Audit-хук: срабатывает только на настоящем запуске, подмены его не вызывают."""
    if event != "subprocess.Popen":
        return
    try:
        name = os.path.basename(os.fsdecode(args[0]))
    except TypeError:
        return
    if name == _KEYCHAIN_CLI:
        raise KeychainBlockedInTests("запуск security из тестового процесса запрещён")


def guard_keychain_in_tests() -> None:
    """Вызывается перед каждым запуском ``security``.

    В тестовом процессе один раз ставит audit-хук (снять его нельзя), в обычном
    рантайме не делает ничего. Хук, а не проверка в точке вызова: тесты, которые
    подменяют ``subprocess.run``/``Popen``, продолжают получать свою подмену.
    """
    global _hook_installed
    if _hook_installed or not running_tests():
        return
    with _lock:
        if not _hook_installed:
            sys.addaudithook(_block_keychain_spawn)
            _hook_installed = True


def _production_data_dir() -> str:
    """Боевой каталог данных по учётной записи: подмена HOME/Path.home не влияет."""
    import pwd  # POSIX-only, нужен лишь в тестовом процессе

    home = pwd.getpwuid(os.getuid()).pw_dir
    return os.path.realpath(os.path.join(home, "Library", "Application Support", "KrabEar"))


def isolate_production_path(path: Path) -> Path:
    """Уводит файл из боевого каталога данных во временный, если идут тесты.

    Вне тестов и для путей за пределами боевого каталога возвращает ``path`` как есть.
    """
    if not running_tests():
        return path
    if not Path(os.path.realpath(path)).is_relative_to(_production_data_dir()):
        return path
    global _throwaway_dir
    with _lock:
        if _throwaway_dir is None:
            _throwaway_dir = tempfile.mkdtemp(prefix="krab_ear_test_guard_")
            atexit.register(shutil.rmtree, _throwaway_dir, True)
    return Path(_throwaway_dir) / path.name
