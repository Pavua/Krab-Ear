"""Остальные вызывающие setAutostart: результат launchd не теряется (хвост #2360)."""

from __future__ import annotations

import re
import unittest
from pathlib import Path

_SRC = Path(__file__).resolve().parents[2] / "native" / "KrabEarAgent" / "Sources" / "KrabEarAgent"


def _code(name: str) -> str:
    text = (_SRC / name).read_text(encoding="utf-8")
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"//[^\n]*", "", text)


class AutostartCallersHonestTests(unittest.TestCase):
    def test_no_bare_set_autostart_statements_left(self) -> None:
        """Голый вызов-«statement» без проверки результата — ложный успех."""
        offenders = []
        for path in sorted(_SRC.glob("*.swift")):
            if path.name in {"LaunchAgentManager.swift", "PermissionWizard.swift"}:
                continue
            for number, line in enumerate(_code(path.name).splitlines(), 1):
                if "setAutostart(enabled:" in line and not re.search(r"(guard|if)\s+!?.*setAutostart", line):
                    offenders.append(f"{path.name}:{number}")
        self.assertEqual(offenders, [], "результат setAutostart игнорируется")

    def test_settings_side_effect_reconciles_with_fact(self) -> None:
        code = _code("main+StatusMenu.swift")
        self.assertIn("applyAutostartChange(desired: current.autoStartEnabled)", code)
        body = code.split("func applyAutostartChange", 1)[1].split("func applySettingsSideEffects", 1)[0]
        self.assertIn("launchAgentManager.isAutostartEnabled()", body)
        self.assertIn("settings.autoStartEnabled = settled", body)
        self.assertIn('persistSettingsPayload(["auto_start_enabled": settled])', body)
        self.assertIn("notify(", body)

    def test_quick_start_finish_reports_failure(self) -> None:
        # Итог QuickStart теперь решает PermissionWizard.applyAutostartChoice (результат launchd
        # + факт isAutostartEnabled), а чекбокс и запись настройки берут ИМЕННО итог (#2367).
        code = _code("main.swift")
        self.assertIn("PermissionWizard.applyAutostartChoice(", code)
        self.assertIn("persist: onAutostartSettled", code)
        self.assertIn("onFailed: onAutostartFailed", code)
        self.assertIn("autostartCheckbox.state = settled ? .on : .off", code)
        wizard = _code("PermissionWizard.swift")
        # Тело функции — до следующего объявления, а не до конца файла.
        body = wizard.split("static func applyAutostartChoice", 1)[1].split("nonisolated static func settledAutostart", 1)[0]
        self.assertIn("requested: shouldAutostart", code)
        self.assertRegex(body, r"launchAgentManager\.setAutostart\(enabled: requested\)")
        self.assertIn("launchAgentManager.isAutostartEnabled()", body)
        self.assertIn("if !applied { onFailed(requested, settled) }", body)


if __name__ == "__main__":
    unittest.main()
