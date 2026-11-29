"""Контракт: пресет Live Translation сообщает итог только по подтверждённой записи.

Раньше `onEnableLiveTranslationPreset` звал `applySettingsPatch` (запись
«выстрелил и забыл»: `updateSettingsFromPanel` возвращает СТАРЫЕ настройки) и
сразу показывал «Включен пресет…» — даже если бэкенд запись не принял.

Поведение проверяет Swift-тест `LiveTranslationPresetConfirmationTests`
(тихий показчик). Здесь — дешёвый source-контракт, который гоняется и в CI.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

_SRC = Path(__file__).resolve().parents[2] / "native" / "KrabEarAgent" / "Sources" / "KrabEarAgent"


def _strip(code: str) -> str:
    """Убирает комментарии и строковые литералы, сохраняя переводы строк."""
    out: list[str] = []
    i, n = 0, len(code)
    while i < n:
        if code.startswith("//", i):
            j = code.find("\n", i)
            i = n if j < 0 else j
        elif code.startswith("/*", i):
            j = code.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append("\n" * code.count("\n", i, j))
            i = j
        elif code.startswith('"""', i):
            j = code.find('"""', i + 3)
            j = n if j < 0 else j + 3
            out.append('""' + "\n" * code.count("\n", i, j))
            i = j
        elif code[i] == '"':
            j = i + 1
            while j < n and code[j] != '"' and code[j] != "\n":
                j += 2 if code[j] == "\\" else 1
            out.append('""')
            i = j + 1
        else:
            out.append(code[i])
            i += 1
    return "".join(out)


def _func_body(path: Path, signature: str) -> str:
    code = _strip(path.read_text(encoding="utf-8"))
    start = code.find(signature)
    if start < 0:
        raise AssertionError(f"{path.name}: не найдено {signature!r}")
    brace = code.index("{", start + len(signature))
    depth = 0
    for k in range(brace, len(code)):
        if code[k] == "{":
            depth += 1
        elif code[k] == "}":
            depth -= 1
            if depth == 0:
                return code[brace:k + 1]
    raise AssertionError(f"{path.name}: незакрытое тело {signature!r}")


class LiveTranslationPresetConfirmedWriteTests(unittest.TestCase):
    def test_preset_uses_confirmed_write_not_fire_and_forget(self) -> None:
        body = _func_body(
            _SRC / "HistoryPanelController+LiveTranslation.swift",
            "func onEnableLiveTranslationPreset()",
        )
        self.assertIn("applySettingsPatchConfirmed(", body)
        self.assertIsNone(
            re.search(r"\bapplySettingsPatch\(", body),
            "пресет снова пишет «выстрелил и забыл» — успех без подтверждения",
        )

    def test_success_alert_only_inside_completion(self) -> None:
        body = _func_body(
            _SRC / "HistoryPanelController+LiveTranslation.swift",
            "func onEnableLiveTranslationPreset()",
        )
        call = body.index("applySettingsPatchConfirmed(")
        before = body[:call]
        self.assertNotIn("showInfoAlert(", before, "алерт показан до ответа записи")
        # Алерты — только в замыкании-completion (после `saved in`).
        completion = body.index("saved in", call)
        self.assertGreaterEqual(body.count("showInfoAlert(", completion), 2)
        self.assertEqual(body.count("showInfoAlert("), body.count("showInfoAlert(", completion))

    def test_confirmed_helper_fails_closed_without_committer(self) -> None:
        body = _func_body(
            _SRC / "HistoryPanelController+Settings.swift",
            "func applySettingsPatchConfirmed(",
        )
        self.assertRegex(body, r"guard let settingsCommitter\b[^{]*else\s*\{\s*completion\(false\)")
        self.assertIn("await operation.value", body)

    def test_app_wires_committer_to_acknowledged_mutation(self) -> None:
        main = _SRC / "main.swift"
        code = _strip(main.read_text(encoding="utf-8"))
        self.assertRegex(code, r"settingsCommitter:\s*\{[^}]*commitSettingsFromPanel\(")
        body = _func_body(main, "func commitSettingsFromPanel(")
        # performSettingsMutation возвращает Task<Bool> = ack set_settings + свежий get_settings.
        # Строковые литералы вырезаны, поэтому имя метода сверяем по сырому тексту.
        self.assertRegex(body, r'return performSettingsMutation\(""\s*,\s*params:\s*patch\)')
        raw = main.read_text(encoding="utf-8")
        sig = raw.index("func commitSettingsFromPanel(")
        window = raw[sig:sig + len(body) + 200]
        self.assertIn('performSettingsMutation("set_settings"', window)
        self.assertNotIn("persistSettingsPayload(", body, "двойное сообщение: системное + алерт панели")


if __name__ == "__main__":
    unittest.main()
