"""PR 6e: source-гейты общей сборки, ширин и читаемых шрифтов Live.

Динамическую раскладку и доступность проверяет LiveScreenSourceContractTests.
Здесь защищены границы первого прохода/пересборки, недоступные одному рендеру.
"""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
SOURCES = ROOT / "native/KrabEarAgent/Sources/KrabEarAgent"


class LivePresentationContractTests(unittest.TestCase):
    def test_both_passes_use_single_live_builder_without_legacy_widths(self):
        source = (SOURCES / "HistoryPanelController.swift").read_text()
        start = source.index("private func setupLiveTranslationTab(_ contentView: NSView)")
        end = source.index("private func setupHistoryTab", start)
        initial = source[start:end]
        self.assertIn("setupLiveTranslationTab()", initial)
        for control in ("toolsRow", "callAssistControlRow", "callAssistOutputScroll", "realtimeScroll"):
            self.assertNotIn(f"{control}.widthAnchor.constraint(equalTo: liveStack.widthAnchor)", initial)
        self.assertNotRegex(initial, r"heightAnchor.constraint\(equalToConstant: (110|132)\)")
        themed = source[source.index("func applyVisualTheme()"):]
        self.assertIn("setupLiveTranslationTab()", themed)

    def test_glossary_has_no_legacy_small_fonts(self):
        source = (SOURCES / "HistoryPanelController+GlossarySearch.swift").read_text()
        self.assertIsNone(re.search(r"Typography\.(body|caption)\b", source))

    def test_font_walk_skips_translation_stream_before_changing_fonts(self):
        source = (SOURCES / "HistoryPanelController+ApplyTheme+LiveTab.swift").read_text()
        # Ранний выход защищает и сам компонент, и все его вложенные роли.
        self.assertRegex(
            source,
            r"func visit\(_ view: NSView\)\s*\{\s*"
            r"(?:\s*//[^\n]*\n)*\s*"
            r"guard !\(view is TranslationStreamView\) else \{ return \}",
        )

    def test_placeholder_is_not_persisted_in_call_output(self):
        source = (SOURCES / "HistoryPanelController.swift").read_text()
        self.assertIsNone(re.search(r'(?:callAssistOutputView|realtimeTextView)\.string = "[^"\n]+"', source))


if __name__ == "__main__":
    unittest.main()
