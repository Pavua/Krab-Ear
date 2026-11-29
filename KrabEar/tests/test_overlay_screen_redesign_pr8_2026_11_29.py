"""PR 8 редизайна: тосты и оверлеи — экран под курсором, не `NSScreen.main`.

Source-контракт (комментарии вырезаются). NSScreen.main допустим только внутри OverlayScreen
как запасной вариант, когда курсор вне всех экранов.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

_SRC = Path(__file__).resolve().parents[2] / "native" / "KrabEarAgent" / "Sources" / "KrabEarAgent"
_SITES = (
    "BackendToast.swift",
    "ConversationStatusOverlay.swift",
    "ErrorToastView.swift",
    "RealtimeOverlayController.swift",
)


def _code(name: str) -> str:
    text = (_SRC / name).read_text(encoding="utf-8")
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"//[^\n]*", "", text)


class OverlayScreenRedesignTests(unittest.TestCase):
    def test_sites_do_not_use_ns_screen_main(self) -> None:
        for name in _SITES:
            self.assertNotIn("NSScreen.main", _code(name), name)

    def test_sites_use_overlay_screen(self) -> None:
        for name in _SITES:
            self.assertIn("OverlayScreen.current(", _code(name), name)

    def test_helper_prefers_cursor_screen_then_main(self) -> None:
        code = _code("OverlayScreen.swift")
        self.assertIn("NSEvent.mouseLocation", code)
        self.assertIn("return main ?? screens.first", code)
        self.assertIn(".contains(cursor)", code)


if __name__ == "__main__":
    unittest.main()
