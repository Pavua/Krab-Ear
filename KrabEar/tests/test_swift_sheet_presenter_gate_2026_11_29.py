"""Гейт: sheet показывается только через шов `AlertSheetPresentation.presenter`.

Прямой `alert.beginSheetModal(...)` в обход шва обходит тихий показчик тестов:
sheet на скрытом окне заставляет AppKit вывести окно на экран владельца.
Единственное место прямого вызова — `AppKitAlertSheetPresenter` в AlertHelpers.swift.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

_SOURCES = Path(__file__).resolve().parents[2] / "native" / "KrabEarAgent" / "Sources"
_ALLOWLIST = {"AlertHelpers.swift"}
_CALL = re.compile(r"\.beginSheetModal\(")


def _strip_comments(code: str) -> str:
    """Убирает блочные и строчные комментарии (проза их упоминает законно)."""
    code = re.sub(r"/\*.*?\*/", "", code, flags=re.DOTALL)
    return re.sub(r"//[^\n]*", "", code)


class SheetPresenterGateTests(unittest.TestCase):
    def test_no_direct_begin_sheet_modal_outside_helper(self) -> None:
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
                offenders.append(f"{path.name}:{line}")
        self.assertEqual(
            offenders,
            [],
            "прямой beginSheetModal мимо AlertSheetPresentation.presenter: "
            f"{offenders}",
        )

    def test_allowlisted_helper_still_owns_the_call(self) -> None:
        """Гейт не должен тихо ослепнуть: в хелпере вызовы на месте."""
        code = _strip_comments(
            (_SOURCES / "KrabEarAgent" / "AlertHelpers.swift").read_text(encoding="utf-8")
        )
        self.assertEqual(len(_CALL.findall(code)), 2)


if __name__ == "__main__":
    unittest.main()
