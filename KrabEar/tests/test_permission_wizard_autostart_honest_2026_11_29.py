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
        self.assertEqual(len(re.findall(r"settledAutostart\(requested:", code)), 3)  # 2 вызова + определение

    def test_wizard_tells_owner_when_autostart_failed(self) -> None:
        code = _code("PermissionWizard.swift")
        self.assertIn("showAutostartFailure(requested:", code)


if __name__ == "__main__":
    unittest.main()
