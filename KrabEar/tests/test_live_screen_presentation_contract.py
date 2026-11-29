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
    def test_live_output_initializers_share_designated_setup(self):
        source = (SOURCES / "LiveOutputTextView.swift").read_text()
        # NSTextView.init(frame:) повторно входит в designated init подкласса.
        self.assertRegex(
            source,
            r"override init\(frame frameRect: NSRect, textContainer container: NSTextContainer\?\)\s*\{"
            r"\s*placeholderLabel = NSTextField\(wrappingLabelWithString: \"\"\)",
        )
        self.assertRegex(source, r"super\.init\(frame: frameRect, textContainer: \w+\)\s*setup\(\)")
        self.assertRegex(
            source,
            r"convenience init\(placeholder: String\)\s*\{"
            r"\s*self\.init\(frame: \.zero, textContainer: nil\)"
            r"\s*placeholderLabel\.stringValue = placeholder",
        )
        self.assertIn("private func setup()", source)
        self.assertIn("placeholderLabel.isHidden = !string.isEmpty", source)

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

    def test_font_walk_refreshes_translation_stream_before_leaving_its_subtree(self):
        source = (SOURCES / "HistoryPanelController+ApplyTheme+LiveTab.swift").read_text()
        # Роли принадлежат компоненту, но ранний выход без refresh замораживает размер.
        self.assertRegex(
            source,
            r"func visit\(_ view: NSView\)\s*\{\s*"
            r"(?:\s*//[^\n]*\n)*\s*"
            r"if let stream = view as\? TranslationStreamView\s*\{\s*"
            r"stream\.refreshTypography\(\)\s*return\s*\}",
        )

    def test_placeholder_is_not_persisted_in_call_output(self):
        source = (SOURCES / "HistoryPanelController.swift").read_text()
        self.assertIsNone(re.search(r'(?:callAssistOutputView|realtimeTextView)\.string = "[^"\n]+"', source))


if __name__ == "__main__":
    unittest.main()
