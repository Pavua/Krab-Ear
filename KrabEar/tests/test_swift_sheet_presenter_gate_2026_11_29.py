"""Гейт: sheet показывается только через шов `AlertSheetPresentation.presenter`.

Прямой `alert.beginSheetModal(...)` или `parent.beginSheet(window)` в обход шва
обходит тихий показчик тестов: sheet на скрытом окне заставляет AppKit вывести
окно на экран владельца. Единственное место прямых вызовов —
`AppKitAlertSheetPresenter` в AlertHelpers.swift.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

_SOURCES = Path(__file__).resolve().parents[2] / "native" / "KrabEarAgent" / "Sources"
_ALLOWLIST = {"AlertHelpers.swift"}
# NSAlert/NSSavePanel: beginSheetModal; NSWindow: beginSheet / beginCriticalSheet.
# `\s*` — пробел перед скобкой не должен прятать вызов.
_CALL = re.compile(r"\.(beginSheetModal|beginSheet|beginCriticalSheet)\s*\(")
# Сколько прямых вызовов обязан держать хелпер (alert + panel, window).
_HELPER_CALLS = {"beginSheetModal": 2, "beginSheet": 1}


def _strip_comments(code: str) -> str:
    """Убирает блочные и строчные комментарии (проза их упоминает законно)."""
    code = re.sub(r"/\*.*?\*/", "", code, flags=re.DOTALL)
    return re.sub(r"//[^\n]*", "", code)


class SheetPresenterGateTests(unittest.TestCase):
    def test_no_direct_sheet_calls_outside_helper(self) -> None:
        files = sorted(_SOURCES.rglob("*.swift"))
        # fail-closed: пустой список читается как успех
        self.assertGreater(len(files), 50, f"гейт не нашёл исходников в {_SOURCES}")
        offenders: list[str] = []
        for path in files:
            if path.name in _ALLOWLIST:
                continue
            code = _strip_comments(path.read_text(encoding="utf-8"))
            for match in _CALL.finditer(code):
                line = code.count("\n", 0, match.start()) + 1
                offenders.append(f"{path.name}:{line} {match.group(1)}")
        self.assertEqual(
            offenders,
            [],
            "прямой показ sheet мимо AlertSheetPresentation.presenter: "
            f"{offenders}",
        )

    def test_allowlisted_helper_still_owns_the_calls(self) -> None:
        """Гейт не должен тихо ослепнуть: в хелпере вызовы на месте."""
        code = _strip_comments(
            (_SOURCES / "KrabEarAgent" / "AlertHelpers.swift").read_text(encoding="utf-8")
        )
        found: dict[str, int] = {}
        for match in _CALL.finditer(code):
            found[match.group(1)] = found.get(match.group(1), 0) + 1
        self.assertEqual(found, _HELPER_CALLS)

    def test_pattern_catches_spacing_and_window_sheets(self) -> None:
        """Регэксп ловит все формы, а не только `beginSheetModal(`."""
        for src in (
            "alert.beginSheetModal(for: w) { _ in }",
            "parent.beginSheet(sheet, completionHandler: nil)",
            "parent.beginSheet (sheet) { _ in }",
            "w?.beginCriticalSheet(sheet)",
        ):
            self.assertIsNotNone(_CALL.search(src), src)
        self.assertIsNone(_CALL.search("presenter.presentWindowSheet(sheet, for: parent)"))


if __name__ == "__main__":
    unittest.main()
