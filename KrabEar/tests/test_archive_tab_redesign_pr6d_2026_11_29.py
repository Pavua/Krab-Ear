"""PR 6d «Архив»: контракт исходников токенов шрифта, высоты строки и a11y (без сборки Swift).

Текст строки архива 15 pt с отступами 8 pt не помещается в штатные 24 pt высоты строки
NSTableView — без автовысоты он обрезается. Приглушение иконки альфой запрещено
(контраст), декоративные иконки скрыты от VoiceOver.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

_FILE = (
    Path(__file__).resolve().parents[2]
    / "native" / "KrabEarAgent" / "Sources" / "KrabEarAgent" / "ArchiveTabViewController.swift"
)


def _raw() -> str:
    return _FILE.read_text(encoding="utf-8")


def _code() -> str:
    """Исходник без комментариев (проза упоминает запрещённое законно)."""
    text = re.sub(r"/\*.*?\*/", "", _raw(), flags=re.DOTALL)
    return re.sub(r"//[^\n]*", "", text)


class ArchiveTabRedesignContractTests(unittest.TestCase):
    def test_source_present(self) -> None:
        self.assertGreater(len(_code()), 3000)

    def test_no_legacy_small_typography_tokens(self) -> None:
        legacy = re.compile(r"Typography\.(body|caption|captionMedium|monospace)\b")
        hits = [m.group(0) for m in legacy.finditer(_code())]
        self.assertEqual(hits, [], "мелкие токены 13/11 pt вместо bodyLarge/captionLarge")

    def test_no_dimming_alpha(self) -> None:
        self.assertNotIn("withAlphaComponent", _code(), "приглушение альфой роняет контраст")

    def test_rows_size_themselves(self) -> None:
        self.assertIn("tableView.usesAutomaticRowHeights = true", _code())

    def test_accessibility(self) -> None:
        raw = _raw()
        self.assertIn('setAccessibilityLabel("Архив записей")', raw)
        self.assertGreaterEqual(raw.count("setAccessibilityElement(false)"), 2)


if __name__ == "__main__":
    unittest.main()
