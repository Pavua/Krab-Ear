"""K16-08b: CLI-фоллбэк ``lms`` только для loopback ``llm_base_url``.

Дефект: ``unload_model_async``/``load_model_async`` при неуспехе REST (таймаут,
не-2xx, 404, неизвестный исход) безусловно звали ``_try_cli`` — а ``lms`` CLI
всегда говорит с ЛОКАЛЬНЫМ LM Studio. Если ``llm_base_url`` указывает на другой
хост (LAN), REST-отказ запускал unload/load модели с тем же id на ДРУГОМ
(локальном) экземпляре.

Правило проекта (не меняется): LM Studio — общий слот Краба, пустой каталог не
означает «Studio down», enforce_brain никогда. Здесь только сужение CLI.

Без сети, без реального ``lms``: воркер исполняется инлайн, REST/CLI подменены.
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path
from unittest.mock import patch

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend import lm_studio_lifecycle as lifecycle  # noqa: E402

# conftest (autouse) подменяет атрибут lifecycle.unload_model_async заглушкой —
# привязываем настоящие функции на импорте (как test_lm_studio_lifecycle).
_UNLOAD = lifecycle.unload_model_async
_LOAD = lifecycle.load_model_async
_LOAD_SYNC = lifecycle.load_model_sync

MODEL_ID = "qwen3.6-35b-a3b"

LOOPBACK_URLS = (
    "http://localhost:1234/v1",
    "http://127.0.0.1:1234/v1",
    "http://[::1]:1234/v1",
    "http://LOCALHOST:1234/v1",
    "https://127.0.0.1:1234/v1",
)

# Не-loopback и обходные формы: userinfo, суффиксы/префиксы домена, соседние
# адреса, мусор. CLI для них запрещён (fail-closed).
NON_LOOPBACK_URLS = (
    "http://192.168.1.10:1234/v1",
    "http://10.0.0.5:1234/v1",
    "http://lmstudio.local:1234/v1",
    "http://example.com/v1",
    "http://localhost.evil.example:1234/v1",     # суффикс домена
    "http://evil-localhost:1234/v1",             # похожее имя
    "http://127.0.0.1.evil.example:1234/v1",     # IP как префикс домена
    "http://127.0.0.1:1234@evil.example/v1",     # userinfo-обход: хост — evil.example
    "http://localhost@192.168.1.10:1234/v1",     # userinfo-обход
    "http://127.0.0.2:1234/v1",                  # другой адрес loopback-блока: не из allowlist
    "http://0.0.0.0:1234/v1",
    "http://[::2]:1234/v1",
    "file:///etc/passwd",
    "localhost:1234/v1",                         # без схемы: hostname не определяется
    "http://[::1",                               # битый URL -> ValueError в urlparse
    "",
    "   ",
)


class _InlineThread:
    """Воркер выполняется при start() в том же потоке — детерминированно, без sleep."""

    def __init__(self, *, target, **kwargs) -> None:
        self._target = target

    def start(self) -> None:
        self._target()


def _run(fn, rest_name: str, base_url: str, *, rest_result: bool = False) -> "tuple[object, object]":
    """Прогоняет воркер; возвращает (мок REST, мок CLI)."""
    with patch(f"backend.lm_studio_lifecycle.{rest_name}", return_value=rest_result) as rest, \
         patch("backend.lm_studio_lifecycle._try_cli", return_value=False) as cli, \
         patch("backend.lm_studio_lifecycle.threading.Thread", _InlineThread):
        fn(base_url, MODEL_ID)
    return rest, cli


class CliFallbackLoopbackOnly(unittest.TestCase):
    def test_unload_non_loopback_never_calls_cli(self) -> None:
        for url in NON_LOOPBACK_URLS:
            with self.subTest(url=url):
                rest, cli = _run(_UNLOAD, "_try_rest_unload", url)
                rest.assert_called_once()
                cli.assert_not_called()

    def test_load_non_loopback_never_calls_cli(self) -> None:
        for url in NON_LOOPBACK_URLS:
            with self.subTest(url=url):
                rest, cli = _run(_LOAD, "_try_rest_load", url)
                rest.assert_called_once()
                cli.assert_not_called()

    def test_unload_loopback_still_falls_back_to_cli(self) -> None:
        for url in LOOPBACK_URLS:
            with self.subTest(url=url):
                _rest, cli = _run(_UNLOAD, "_try_rest_unload", url)
                cli.assert_called_once_with("unload", MODEL_ID)

    def test_load_loopback_still_falls_back_to_cli(self) -> None:
        for url in LOOPBACK_URLS:
            with self.subTest(url=url):
                _rest, cli = _run(_LOAD, "_try_rest_load", url)
                cli.assert_called_once_with("load", MODEL_ID)

    def test_rest_success_never_reaches_cli_for_any_host(self) -> None:
        for url in LOOPBACK_URLS + NON_LOOPBACK_URLS[:3]:
            with self.subTest(url=url):
                _rest, cli = _run(_UNLOAD, "_try_rest_unload", url, rest_result=True)
                cli.assert_not_called()

    def test_non_loopback_still_attempts_rest(self) -> None:
        # Семантика REST не меняется: удалённый сервер по-прежнему получает REST-запрос.
        rest, _cli = _run(_UNLOAD, "_try_rest_unload", "http://192.168.1.10:1234/v1")
        rest.assert_called_once()
        self.assertEqual(rest.call_args.args[0], "http://192.168.1.10:1234/v1")


def _run_sync(base_url: str) -> "tuple[bool, object, object]":
    """load_model_sync при отказе REST и «найденном» lms; subprocess подменён целиком."""
    with patch("backend.lm_studio_lifecycle._try_rest_load", return_value=False) as rest, \
         patch("backend.lm_studio_lifecycle.shutil.which", return_value="/nonexistent/lms"), \
         patch("backend.lm_studio_lifecycle.os.path.isfile", return_value=True), \
         patch("backend.lm_studio_lifecycle.subprocess.run") as run:
        run.return_value.returncode = 0
        result = _LOAD_SYNC(base_url, MODEL_ID, timeout_sec=1.0)
    return result, rest, run


class LoadModelSyncLoopbackOnly(unittest.TestCase):
    """Синхронная загрузка — третий CLI-путь, он обязан уважать тот же allowlist."""

    def test_non_loopback_never_runs_lms(self) -> None:
        for url in NON_LOOPBACK_URLS:
            with self.subTest(url=url):
                result, rest, run = _run_sync(url)
                rest.assert_called_once()
                run.assert_not_called()
                self.assertFalse(result)

    def test_loopback_still_falls_back_to_lms(self) -> None:
        for url in LOOPBACK_URLS:
            with self.subTest(url=url):
                result, _rest, run = _run_sync(url)
                run.assert_called_once()
                self.assertEqual(run.call_args.args[0], ["/nonexistent/lms", "load", "--", MODEL_ID])
                self.assertTrue(result)


if __name__ == "__main__":
    unittest.main()
