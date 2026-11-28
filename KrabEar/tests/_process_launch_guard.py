"""Запрет запусков через audit-события CPython; это не системная песочница."""

import sys
from pathlib import Path


class ProcessLaunchBlocked(RuntimeError):
    """Попытка запуска остановлена до исполнения внешней программы."""


class ProcessLaunchGuard:
    """Хук нельзя удалить: после scope он остаётся неактивным.

    Дочерним интерпретаторам хук не передаётся. Не сохраняет argv, env и секреты.
    """

    EVENTS = frozenset({
        "subprocess.Popen", "os.system", "os.posix_spawn", "os.exec",
        "os.spawn", "os.fork", "os.forkpty",
    })
    INSTALL_EVENT = "krab.tests.process_guard_installed"

    def __init__(self, marker):
        self.marker = Path(marker)
        self.active = False
        self.events = []
        self._installed = False

    def install(self):
        """Проверяет регистрацию: чужой audit-хук мог запретить addaudithook."""
        sys.addaudithook(self._audit)
        sys.audit(self.INSTALL_EVENT, self)
        if not self._installed:
            raise RuntimeError("Не удалось установить запрет запуска процессов")

    def _audit(self, event, args):
        if event == self.INSTALL_EVENT and args == (self,):
            self._installed = True
        if not self.active or event not in self.EVENTS:
            return
        self.events.append(event)
        with self.marker.open("a", encoding="utf-8") as stream:
            stream.write(event + "\n")
        raise ProcessLaunchBlocked("Запуск процесса запрещён в изолированном тесте")

    def assert_clean(self):
        """Даже пойманное тестом исключение остаётся ошибкой итогового контроля."""
        assert not self.events and not self.marker.exists(), "Зафиксирована попытка запуска процесса"
