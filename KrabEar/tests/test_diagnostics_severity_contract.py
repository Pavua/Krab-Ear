"""Статический контракт общей severity-палитры Swift без запуска AppKit."""
import re
from pathlib import Path

SOURCES = Path(__file__).resolve().parents[2] / "native/KrabEarAgent/Sources/KrabEarAgent"


def source(name):
    text = (SOURCES / name).read_text(encoding="utf-8")
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"//[^\n]*", "", text)


def test_severity_color_has_one_theme_definition_and_both_consumers():
    theme = source("KrabEarTheme.swift")
    diagnostics = source("DiagnosticsTabView.swift")
    toast = source("ErrorToastView.swift")
    definitions = re.findall(r"func\s+severityColor\s*\(", theme + diagnostics + toast)
    assert len(definitions) == 1
    assert re.search(r"static func severityColor\(for severity: String\) -> NSColor", theme)
    for consumer in (diagnostics, toast):
        assert "KrabEarTheme.severityColor(for:" in consumer
        assert ".systemYellow" not in consumer
        assert ".systemOrange" not in consumer
    assert "enum SeverityColor" not in diagnostics


def test_severity_words_symbols_and_text_tokens_are_shared():
    theme = source("KrabEarTheme.swift")
    for severity, word, symbol in [
        ("info", "Инфо", "info.circle"),
        ("warn", "Внимание", "exclamationmark.triangle"),
        ("error", "Ошибка", "xmark.octagon"),
        ("critical", "Критично", "xmark.octagon.fill"),
    ]:
        assert re.search(rf'case "{severity}":\s*return "{word}"', theme)
        assert re.search(rf'case "{severity}":\s*return "{symbol}"', theme)
    assert "case \"error\", \"critical\": return Colors.dangerText" in theme
    assert "return Colors.warningText" in theme
    for token in ("successText", "warningText", "dangerText"):
        assert f"static var {token}: NSColor" in theme
    for filename in ("DiagnosticsTabView.swift", "ErrorToastView.swift"):
        consumer = source(filename)
        assert "KrabEarTheme.severityLabel(for:" in consumer
        assert "KrabEarTheme.severitySymbolName(for:" in consumer


def test_diagnostics_preserves_accessible_severity_cells_and_critical_emphasis():
    diagnostics = source("DiagnosticsTabView.swift")
    theme = source("KrabEarTheme.swift")
    assert 'NSUserInterfaceItemIdentifier("chip_\\(id)")' in diagnostics
    assert 'NSUserInterfaceItemIdentifier("severity_cell")' in diagnostics
    assert "label.setAccessibilityLabel(word)" in diagnostics
    assert "btn.setAccessibilityLabel(label)" in diagnostics
    assert 'severity == "critical" ? Typography.captionBold : Typography.captionStrong' in theme
    assert 'layer?.borderWidth = severity == "critical" ? 1 : 0' in diagnostics
    assert 'case "error", "critical": return Colors.dangerSoft' in theme
