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

    def test_reused_stream_width_is_managed_with_other_live_rows(self):
        source = (SOURCES / "HistoryPanelController+ApplyTheme+LiveTab.swift").read_text()
        # Общий проход следует за вставкой; applyVisualTheme снимает эти связи до reparent.
        self.assertLess(source.index("addArrangedSubview(streamView)"), source.index("refreshLivePresentation()"))
        rows = re.search(r"for row in \[(.*?)\] as \[NSView\]", source, re.S)
        self.assertIsNotNone(rows)
        self.assertIn("translationStreamView", rows.group(1))
        width_pass = source[rows.end():source.index("NSLayoutConstraint.deactivate(liveOutputHeightConstraints)")]
        self.assertIn("row.widthAnchor.constraint(equalTo: stack.widthAnchor)", width_pass)
        self.assertIn("themeWidthConstraints.append(width)", width_pass)

    def test_stream_scroll_width_is_bound_after_insertion_into_card(self):
        source = (SOURCES / "TranslationStreamView.swift").read_text()
        pane = source[source.index("private func configurePane("):source.index("// MARK: - Capture button")]
        insertion = pane.index("card.contentStackView.addArrangedSubview(scroll)")
        self.assertRegex(
            pane[insertion:],
            r"scroll\.widthAnchor\.constraint\(equalTo: card\.contentStackView\.widthAnchor\)\.isActive = true",
        )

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
