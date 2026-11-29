"""PR 6c «Автозвонки»: контракт исходников токенов шрифта и a11y (без сборки Swift).

Мелкие токены 13/11 pt и литерал 10 pt в CallAutomationController читались хуже
остальных разделов редизайна. Запрещаем возврат и требуем accessibilityLabel
у полей, которые без подписи VoiceOver читает как «текстовое поле».
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

_FILE = (
    Path(__file__).resolve().parents[2]
    / "native" / "KrabEarAgent" / "Sources" / "KrabEarAgent" / "CallAutomationController.swift"
)


def _raw() -> str:
    return _FILE.read_text(encoding="utf-8")


def _code() -> str:
    """Исходник без комментариев (проза упоминает запрещённое законно)."""
    text = re.sub(r"/\*.*?\*/", "", _raw(), flags=re.DOTALL)
    return re.sub(r"//[^\n]*", "", text)


class CallAutomationRedesignContractTests(unittest.TestCase):
    def test_source_present(self) -> None:
        self.assertGreater(len(_code()), 5000)

    def test_no_legacy_small_typography_tokens(self) -> None:
        legacy = re.compile(r"Typography\.(body|caption|captionMedium|monospace)\b")
        hits = [m.group(0) for m in legacy.finditer(_code())]
        self.assertEqual(hits, [], "мелкие токены 13/11 pt вместо bodyLarge/captionLarge")

    def test_no_font_literal_below_minimum(self) -> None:
        for m in re.finditer(r"ofSize:\s*(\d+(?:\.\d+)?)", _code()):
            self.assertGreaterEqual(float(m.group(1)), 12.0, m.group(0))

    def test_accessibility_labels_present(self) -> None:
        raw = _raw()
        for label in (
            "Провайдер звонков",
            "Номер телефона",
            "Цель звонка",
            "Транскрипт звонка",
            "Последние звонки",
        ):
            self.assertIn(f'setAccessibilityLabel("{label}")', raw, label)


if __name__ == "__main__":
    unittest.main()
