"""«Ложный успех» настроек: «Все настройки» и «Модель STT в памяти».

`applySettingsPatch` пишет «выстрелил и забыл», поэтому после него нельзя писать
владельцу «Сохранено» / «Применится при следующей загрузке». Оба места переходят на
`applySettingsPatchConfirmed` (образец — пресет Live Translation, #2350): пока
запись не подтверждена — «Сохраняю…», итог — только в completion.

Поведение проверяет Swift `SettingsConfirmedStatusSourceContractTests` (без окон).
Здесь — source-контракт: комментарии и строковые литералы вырезаются.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

_SRC = Path(__file__).resolve().parents[2] / "native" / "KrabEarAgent" / "Sources" / "KrabEarAgent"


def _strip(code: str) -> str:
    """Убирает комментарии и строковые литералы."""
    code = re.sub(r'"""[\s\S]*?"""', '""', code)
    code = re.sub(r"/\*[\s\S]*?\*/", "", code)
    code = re.sub(r"//[^\n]*", "", code)
    return re.sub(r'"(?:\\.|[^"\\\n])*"', '""', code)


def _func_body(name: str, signature: str) -> str:
    code = _strip((_SRC / name).read_text(encoding="utf-8"))
    start = code.find(signature)
    if start < 0:
        raise AssertionError(f"{name}: не найдено {signature!r}")
    brace = code.index("{", start + len(signature))
    depth = 0
    for k in range(brace, len(code)):
        if code[k] == "{":
            depth += 1
        elif code[k] == "}":
            depth -= 1
            if depth == 0:
                return code[brace:k + 1]
    raise AssertionError(f"{name}: незакрытое тело {signature!r}")


_SITES = (
    ("HistoryPanelController+AllSettings.swift", "func onAllSettingsFieldCommitted(", "allSettingsStatusLabel"),
    ("HistoryPanelController+STTModelMemory.swift", "func onSTTDeviceChanged()", "sttMemoryStatusLabel"),
)


class SettingsConfirmedStatusTests(unittest.TestCase):
    def test_sites_use_confirmed_write(self) -> None:
        for name, signature, _ in _SITES:
            body = _func_body(name, signature)
            self.assertIn("applySettingsPatchConfirmed(", body, name)
            self.assertIsNone(re.search(r"\bapplySettingsPatch\(", body), f"{name}: запись «выстрелил и забыл»")

    def test_final_status_only_inside_completion(self) -> None:
        # STT: «Сохраняю…» присваивается прямо, итог — в completion.
        name, signature, label = _SITES[1]
        body = _func_body(name, signature)
        call = body.index("applySettingsPatchConfirmed(")
        completion = body.index("saved in", call)
        self.assertEqual(body[:completion].count(f"{label}?.stringValue ="), 1, name)
        self.assertIn("SavingStatus", body[:call], name)
        self.assertGreaterEqual(body.count(f"{label}?.stringValue =", completion), 1, name)

    def test_all_settings_status_goes_through_generation(self) -> None:
        """«Все настройки»: строка одна на все ключи — «Сохраняю…» берёт поколение до записи,
        итог пишется в completion только для последней начатой записи (иначе после двойного
        клика виден итог первой записи)."""
        name = "HistoryPanelController+AllSettings.swift"
        for signature in ("func onAllSettingsFieldCommitted(", "func onAllSettingsToggle("):
            body = _func_body(name, signature)
            call = re.search(r"applySettingsPatch(?:Confirmed|OrRevert)\(", body)
            self.assertIsNotNone(call, signature)
            completion = body.index("saved in", call.start())
            before, after = body[:completion], body[completion:]
            self.assertNotIn("allSettingsStatusLabel?.stringValue =", body, f"{signature}: статус мимо поколения")
            self.assertEqual(before.count("beginAllSettingsWriteStatus("), 1, signature)
            self.assertLess(before.index("beginAllSettingsWriteStatus("), call.start(), signature)
            self.assertNotIn("finishAllSettingsWriteStatus(", before, signature)
            self.assertIn("finishAllSettingsWriteStatus(", after, signature)
            self.assertIn("generation: generation", after, signature)

        begin = _func_body(name, "func beginAllSettingsWriteStatus(")
        self.assertIn("allSettingsStatusGeneration += 1", begin)
        self.assertIn("allSettingsSavingStatus(", begin)
        finish = _func_body(name, "func finishAllSettingsWriteStatus(")
        guard = finish.index("guard generation == allSettingsStatusGeneration else { return }")
        self.assertLess(guard, finish.index("allSettingsSaveStatus(key: key, saved: saved)"))

    def test_status_text_depends_on_confirmation(self) -> None:
        all_settings = _func_body("HistoryPanelController+AllSettings.swift", "static func allSettingsSaveStatus(")
        stt = _func_body("HistoryPanelController+STTModelMemory.swift", "static func sttDeviceSaveStatus(")
        for body in (all_settings, stt):
            self.assertRegex(body, r"saved\s*\?")

    def test_stt_picker_reverts_to_actual_on_failure(self) -> None:
        body = _func_body("HistoryPanelController+STTModelMemory.swift", "func onSTTDeviceChanged()")
        completion = body[body.index("saved in"):]
        self.assertIn("settingsProvider().sttGigaamDevice", completion)


if __name__ == "__main__":
    unittest.main()
