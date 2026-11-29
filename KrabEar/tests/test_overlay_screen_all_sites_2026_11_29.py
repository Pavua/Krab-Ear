"""Оставшиеся оверлеи и панели — экран под курсором, не `NSScreen.main` (хвост PR 8).

`NSScreen.main` — экран с ключевым окном. При двух мониторах QuickEdit прижимался к рамке
чужого экрана (курсор на втором — панель на первом), а субтитры, Quick Capture и панель
встречи появлялись не там, куда смотрит владелец. Единое правило — `OverlayScreen.current`.

Source-контракт (комментарии вырезаются). `NSScreen.main` допустим только в OverlayScreen.swift.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

_SRC = Path(__file__).resolve().parents[2] / "native" / "KrabEarAgent" / "Sources"
_AGENT = _SRC / "KrabEarAgent"
_SITES = (
    "LiveSubtitlesOverlay.swift",
    "MeetingLivePanelController.swift",
    "QuickCapturePanelController.swift",
    "QuickEditOverlay.swift",
)
_ALLOWED = {"OverlayScreen.swift"}


def _strip(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"//[^\n]*", "", text)


def _code(name: str) -> str:
    return _strip((_AGENT / name).read_text(encoding="utf-8"))


class OverlayScreenAllSitesTests(unittest.TestCase):
    def test_sites_use_overlay_screen(self) -> None:
        for name in _SITES:
            self.assertNotIn("NSScreen.main", _code(name), name)
            self.assertIn("OverlayScreen.current(", _code(name), name)

    def test_quick_edit_clamps_to_cursor_screen(self) -> None:
        # курсор и рамка для зажима — с одного экрана
        self.assertIn("OverlayScreen.current(cursor: mouseLocation)", _code("QuickEditOverlay.swift"))

    def test_no_ns_screen_main_outside_helper(self) -> None:
        files = sorted(_SRC.rglob("*.swift"))
        # fail-closed: пустой список читается как успех
        self.assertGreater(len(files), 50, f"не найдены исходники в {_SRC}")
        offenders = [
            path.name
            for path in files
            if path.name not in _ALLOWED and "NSScreen.main" in _strip(path.read_text(encoding="utf-8"))
        ]
        self.assertEqual(offenders, [], "NSScreen.main мимо OverlayScreen.current")


if __name__ == "__main__":
    unittest.main()
