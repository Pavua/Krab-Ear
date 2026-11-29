"""PR 9 редизайна: чтение настроек на старте агента не держит main-поток.

Было: `@MainActor completeStartupAfterBackendReady()` синхронно звал `loadSettings()` →
`callWithRecovery("get_settings")` — синхронный IPC на main с таймаутом 60 с (+ повтор).

Контракт (по коду без комментариев):
- в `completeStartupAfterBackendReady` нет синхронного чтения, есть Task + await;
- срок privacy отсчитывается от начала чтения (`readStarted` до Task);
- остаток старта в отдельной функции, строго один раз, и порядок прежний:
  применить настройки → HealthMonitor → панель истории → хоткей;
- fail-closed: нет подтверждённого ответа → privacy включён, срок сброшен.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

_MAIN = (
    Path(__file__).resolve().parents[2]
    / "native" / "KrabEarAgent" / "Sources" / "KrabEarAgent" / "main.swift"
)


def _code() -> str:
    text = _MAIN.read_text(encoding="utf-8")
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"//[^\n]*", "", text)


def _body(code: str, name: str) -> str:
    """Тело функции `name` по парным фигурным скобкам (строковые литералы пропускаются)."""
    match = re.search(r"func\s+" + re.escape(name) + r"\s*\(", code)
    if match is None:
        raise AssertionError(f"функция {name} не найдена в main.swift")
    start = code.index("{", match.end())
    depth, i, in_str = 0, start, False
    while i < len(code):
        ch = code[i]
        if in_str:
            if ch == "\\":
                i += 2
                continue
            if ch == '"':
                in_str = False
        elif ch == '"':
            in_str = True
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return code[start:i + 1]
        i += 1
    raise AssertionError(f"не найдено закрытие тела {name}")


def _pos(body: str, needle: str) -> int:
    index = body.find(needle)
    if index < 0:
        raise AssertionError(f"нет `{needle}`")
    return index


class StartupSettingsOffMainTests(unittest.TestCase):
    def test_startup_entry_has_no_sync_settings_read(self) -> None:
        body = _body(_code(), "completeStartupAfterBackendReady")
        self.assertNotIn("loadSettings()", body)
        self.assertNotIn("callWithRecovery(", body)
        self.assertNotIn("ipcClient.call(", body)
        self.assertIn("Task", body)
        self.assertIn("await self.loadStartupSettings()", body)

    def test_sync_get_settings_read_is_gone(self) -> None:
        code = _code()
        # search + короткое сообщение: assertNotRegex печатает весь main.swift
        sync_read = re.search(r'callWithRecovery\(\s*method:\s*"get_settings"', code)
        self.assertIsNone(sync_read, "синхронное чтение get_settings осталось")
        self.assertIsNone(re.search(r"func\s+loadSettings\s*\(", code), "осталась sync loadSettings()")
        read = _body(code, "loadStartupSettings")
        self.assertRegex(read, r'await\s+callAsyncWithRecovery\(\s*method:\s*"get_settings"')

    def test_read_window_starts_before_the_read(self) -> None:
        body = _body(_code(), "completeStartupAfterBackendReady")
        self.assertLess(
            _pos(body, "let readStarted = privacyNow()"), _pos(body, "startupSettingsRead = Task")
        )
        self.assertIn("readStarted: readStarted", body)

    def test_entry_and_continuation_are_one_shot(self) -> None:
        code = _code()
        entry = _body(code, "completeStartupAfterBackendReady")
        self.assertLess(
            _pos(entry, "guard startupSettingsRead == nil else"),
            _pos(entry, "ipcClient = IPCClient("),
        )
        cont = _body(code, "continueStartup")
        self.assertLess(_pos(cont, "guard !startupContinued else"), _pos(cont, "applyConfirmedSettings("))
        self.assertIn("startupContinued = true", cont)
        # завершение во время чтения не поднимает хоткеи и панель
        self.assertIn("guard !Task.isCancelled else", entry)
        self.assertIn("startupSettingsRead?.cancel()", _body(code, "applicationWillTerminate"))

    def test_continuation_keeps_startup_order(self) -> None:
        cont = _body(_code(), "continueStartup")
        order = [
            "applyConfirmedSettings(payload, readStarted: readStarted, updateUI: false)",
            "setupHealthMonitor()",
            "setupErrorBus(toastPresenter:",
            "HistoryPanelController(",
            "hotkeyManager = makeHotkeyManager(",
            "hotkeyManager?.start()",
            "applyMode(settings.mode, persist: false)",
        ]
        positions = [_pos(cont, needle) for needle in order]
        self.assertEqual(positions, sorted(positions), order)

    def test_fail_closed_branch_kept(self) -> None:
        code = _code()
        apply = _body(code, "applyConfirmedSettings")
        guard_else = apply[: apply.index("let previous = settings")]
        self.assertIn("privacyVerifiedAt = nil", guard_else)
        self.assertIn("setPrivacyMode(true)", guard_else)
        parse = _body(code, "confirmedSettingsPayload")
        self.assertIn('confirmedPrivacyFlag(response?["ok"]) == true', parse)


if __name__ == "__main__":
    unittest.main()
