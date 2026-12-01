"""PR 6a «Live перевод»: контракт исходников потока перевода (без сборки Swift).

Поведение (раскладка, шрифты, рамка) проверяет Swift-тест `LiveTabSourceContractTests`.
Здесь — дешёвые запреты на регресс, которые гоняются в backend-tests:
старые мелкие токены, приглушение альфой, оверрайд рамки карточки, пропавшие
accessibilityLabel.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

_SRC = Path(__file__).resolve().parents[2] / "native" / "KrabEarAgent" / "Sources" / "KrabEarAgent"
_FILES = ("TranslationStreamView.swift", "GlossaryAwareTextView.swift")


def _code(name: str) -> str:
    """Исходник без комментариев (проза упоминает запрещённое законно)."""
    text = (_SRC / name).read_text(encoding="utf-8")
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"//[^\n]*", "", text)


class LiveTabRedesignContractTests(unittest.TestCase):
    def test_sources_present(self) -> None:
        for name in _FILES:
            self.assertTrue((_SRC / name).is_file(), name)

    def test_no_legacy_small_typography_tokens(self) -> None:
        # `\b` после имени: `bodyLarge`/`captionLarge` не совпадают, `body`/`caption` — да.
        legacy = re.compile(r"Typography\.(body|caption|captionMedium|monospace)\b")
        for name in _FILES:
            hits = [m.group(0) for m in legacy.finditer(_code(name))]
            self.assertEqual(hits, [], f"{name}: мелкие токены 13/11 pt вместо bodyLarge/captionLarge")

    def test_no_dimming_alpha_and_no_card_border_override(self) -> None:
        code = _code("TranslationStreamView.swift")
        self.assertNotIn("withAlphaComponent", code, "приглушение альфой роняет контраст подписей")
        self.assertNotIn("NSColor.white", code, "белая рамка невидима на светлой теме")
        self.assertIsNone(
            re.search(r"layer\?\.border(Width|Color)", code),
            "рамку карточки задаёт ThemeCardView (1 pt, токен border), оверрайд запрещён",
        )

    def test_no_font_literal_below_minimum(self) -> None:
        code = _code("TranslationStreamView.swift")
        for m in re.finditer(r"ofSize:\s*(\d+(?:\.\d+)?)", code):
            self.assertGreaterEqual(float(m.group(1)), 12.0, m.group(0))

    def test_accessibility_labels_kept(self) -> None:
        code = (_SRC / "TranslationStreamView.swift").read_text(encoding="utf-8")
        for label in ("Захват системного звука", "Длительность захвата"):
            self.assertIn(f'setAccessibilityLabel("{label}")', code)
        self.assertIn("text.setAccessibilityLabel(title)", code)


if __name__ == "__main__":
    unittest.main()
