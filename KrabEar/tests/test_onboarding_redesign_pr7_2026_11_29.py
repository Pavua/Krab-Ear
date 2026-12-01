"""PR 7 редизайна: шаги онбординга — токены шрифтов и высота листа по содержимому.

Source-контракт (комментарии вырезаются: проза упоминает прежние значения законно).
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

_SRC = Path(__file__).resolve().parents[2] / "native" / "KrabEarAgent" / "Sources" / "KrabEarAgent"
_STEPS = ("ModelDownloadStep.swift", "RecommendedSetupStep.swift", "WakeWordConsentStep.swift")


def _code(name: str) -> str:
    text = (_SRC / name).read_text(encoding="utf-8")
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"//[^\n]*", "", text)


class OnboardingStepsRedesignTests(unittest.TestCase):
    def test_no_literal_font_sizes(self) -> None:
        for name in _STEPS:
            self.assertNotRegex(_code(name), r"systemFont\(ofSize:\s*\d", name)

    def test_fonts_come_from_typography_tokens(self) -> None:
        for name in _STEPS:
            self.assertIn("KrabEarTheme.Typography.groupTitle", _code(name), name)
        self.assertIn("KrabEarTheme.Typography.bodyLarge", _code("ModelDownloadStep.swift"))
        self.assertIn("KrabEarTheme.Typography.captionLarge", _code("ModelDownloadStep.swift"))

    def test_sheet_height_follows_content(self) -> None:
        for name in _STEPS:
            code = _code(name)
            self.assertIn("OnboardingSheetLayout.fitHeight", code, name)
            self.assertIn("minimumSheetHeight", code, name)
            # ширина стека фиксирована, иначе перенос строк и высота не определены до показа
            self.assertRegex(code, r"stack\.widthAnchor\.constraint\(equalToConstant:", name)
            # низ не держит стек жёстко
            self.assertIn("bottomPin.priority = .defaultLow", code, name)

    def test_dynamic_steps_refit_after_state_change(self) -> None:
        self.assertGreaterEqual(_code("ModelDownloadStep.swift").count("refitSheet()"), 3)
        self.assertGreaterEqual(_code("RecommendedSetupStep.swift").count("refitSheet()"), 3)

    def test_helper_keeps_width_and_has_minimum(self) -> None:
        code = _code("OnboardingSheetLayout.swift")
        self.assertIn("max(minimum, needed)", code)
        self.assertIn("window.setContentSize(size)", code)


if __name__ == "__main__":
    unittest.main()
