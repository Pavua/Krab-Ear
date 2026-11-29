"""PR 6b «Разговор с AI»: контракт исходников раскладки (без сборки Swift).

Запреты на регресс: мелкие токены 13/11 pt, жёсткая ширина подписей настроек (120 pt
обрезает текст 15 pt и множитель «Размер текста»), пропавшие accessibilityLabel.
Оверлей состояния (ConversationStatusOverlay) — PR 8, здесь не проверяется.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

_SRC = Path(__file__).resolve().parents[2] / "native" / "KrabEarAgent" / "Sources" / "KrabEarAgent"
_FILE = "ConversationViewController+UI.swift"


def _code() -> str:
    """Исходник без комментариев (проза упоминает запрещённое законно)."""
    text = (_SRC / _FILE).read_text(encoding="utf-8")
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"//[^\n]*", "", text)


class ConversationTabRedesignContractTests(unittest.TestCase):
    def test_source_present(self) -> None:
        self.assertGreater(len(_code()), 1000)

    def test_no_legacy_small_typography_tokens(self) -> None:
        legacy = re.compile(r"Typography\.(body|caption|captionMedium|monospace)\b")
        hits = [m.group(0) for m in legacy.finditer(_code())]
        self.assertEqual(hits, [], "мелкие токены 13/11 pt вместо bodyLarge/captionLarge")

    def test_status_is_group_title(self) -> None:
        self.assertRegex(_code(), r"styleLabel\(statusLabel,\s*font:\s*KrabEarTheme\.Typography\.groupTitle\)")

    def test_settings_labels_not_fixed_width(self) -> None:
        code = _code()
        self.assertIsNone(
            re.search(r"(lang|engine|brain|url)Label\.widthAnchor\.constraint\(equalToConstant", code),
            "фиксированные 120 pt обрезают подписи настроек при крупном тексте",
        )
        self.assertIn("greaterThanOrEqualToConstant: 120", code)
        self.assertIn("settingsLabelColumn", code)

    def test_no_font_literal_below_minimum(self) -> None:
        for m in re.finditer(r"ofSize:\s*(\d+(?:\.\d+)?)", _code()):
            self.assertGreaterEqual(float(m.group(1)), 12.0, m.group(0))

    def test_accessibility_labels_present(self) -> None:
        text = (_SRC / _FILE).read_text(encoding="utf-8")
        for label in (
            "Диалог с AI",
            "Уровень микрофона",
            "Режим мозга разговора",
            "Язык подсказки",
            "Движок разговора",
            "LLM-модель",
        ):
            self.assertIn(f'setAccessibilityLabel("{label}")', text, label)


if __name__ == "__main__":
    unittest.main()
