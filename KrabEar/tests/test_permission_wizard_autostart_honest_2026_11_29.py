"""Автозапуск в онбординге: итог в настройках — только по подтверждённому результату."""

from __future__ import annotations

import re
import unittest
from pathlib import Path

_SRC = Path(__file__).resolve().parents[2] / "native" / "KrabEarAgent" / "Sources" / "KrabEarAgent"


def _code(name: str) -> str:
    text = (_SRC / name).read_text(encoding="utf-8")
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"//[^\n]*", "", text)


class AutostartHonestOutcomeTests(unittest.TestCase):
    def test_protocol_reports_outcome(self) -> None:
        code = _code("LaunchAgentManager.swift")
        self.assertRegex(code, r"func setAutostart\(enabled: Bool\) -> Bool")

    def test_install_and_uninstall_report_outcome(self) -> None:
        code = _code("LaunchAgentManager.swift")
        self.assertRegex(code, r"func install\(\) -> Bool")
        self.assertRegex(code, r"func uninstall\(\) -> Bool")

    def test_install_judges_by_bootstrap_exit_code(self) -> None:
        code = _code("LaunchAgentManager.swift")
        self.assertRegex(code, r'runLaunchctl\(args: \["bootstrap".*?\]\) == 0')

    def test_wizard_does_not_persist_requested_value_blindly(self) -> None:
        code = _code("PermissionWizard.swift")
        self.assertNotRegex(code, r"autoStartEnabled = (shouldEnableAutostart|autostart)\b")
        # 3 вызова (два пути updateSettings + applyAutostartChoice, #2367) + определение;
        # при провале решает ФАКТ, а не обратное намерение
        self.assertEqual(len(re.findall(r"settledAutostart\(", code)), 4)
        self.assertEqual(len(re.findall(r"actual: launchAgentManager\.isAutostartEnabled\(\)", code)), 3)

    def test_failed_install_removes_written_plist(self) -> None:
        code = _code("LaunchAgentManager.swift")
        self.assertRegex(code, r"guard reloadAgent\(\) else \{[^}]*restorePreviousPlist\(previousPlist\)[^}]*return false")
        restore = code.split("func restorePreviousPlist", 1)[1].split("/// Удаляет старый", 1)[0]
        self.assertIn("removeItem(atPath: plistPath)", restore)

    def test_install_remembers_previous_plist_and_defers_legacy_removal(self) -> None:
        code = _code("LaunchAgentManager.swift")
        body = code.split("func install() -> Bool", 1)[1].split("private func restorePreviousPlist", 1)[0]
        self.assertLess(body.index("previousPlist = try?"), body.index("plist.write("))
        # legacy убирается только после подтверждённого bootstrap
        self.assertGreater(body.index("removeLegacyPlistIfPresent()"), body.index("guard reloadAgent()"))

    def test_uninstall_removes_legacy_plist_too(self) -> None:
        code = _code("LaunchAgentManager.swift")
        body = code.split("func uninstall() -> Bool", 1)[1].split("private func reloadAgent", 1)[0]
        self.assertIn("removeLegacyPlistIfPresent()", body)
        self.assertIn("legacyPlistPath", body)

    def test_protocol_exposes_actual_state(self) -> None:
        code = _code("LaunchAgentManager.swift")
        protocol = code.split("protocol AutostartManaging", 1)[1].split("}", 1)[0]
        self.assertIn("func isAutostartEnabled() -> Bool", protocol)

    def test_wizard_tells_owner_when_autostart_failed(self) -> None:
        code = _code("PermissionWizard.swift")
        self.assertIn("showAutostartFailure(requested:", code)
        self.assertIn("nowEnabled: updated.autoStartEnabled", code)


if __name__ == "__main__":
    unittest.main()
