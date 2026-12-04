"""PR 5b редизайна 2026-11: раздел «Настройки» (ui_last_tab = "settings").

Белый список ui_last_tab живёт в трёх местах: Swift `PanelTab`, нормализация в
SettingsService и enum SettingsValidator. Без бэкенд-части раздел не
восстанавливается после перезапуска: валидатор переписывает значение на
"dictation" с WARNING при каждом set_settings. Тест держит все три списка
одинаковыми — разбором исходников (AST для Python, регулярка по enum Swift).
"""

from __future__ import annotations

import ast
import re
import tempfile
import unittest
from pathlib import Path
from unittest.mock import MagicMock

from backend.settings_service import SettingsService
from backend.settings_validator import _ENUM_FIELDS, SettingsValidator

REPO_ROOT = Path(__file__).resolve().parents[2]
SWIFT_PANEL = REPO_ROOT / "native/KrabEarAgent/Sources/KrabEarAgent/HistoryPanelController.swift"
SERVICE_SRC = REPO_ROOT / "KrabEar/backend/settings_service.py"


def _make_store(saved: dict) -> MagicMock:
    """Фиктивный store: load возвращает сохранённое, save его подменяет."""
    store = MagicMock()
    # E02: барьеру «запись ↔ очистка» нужен настоящий каталог данных (живёт, пока жив мок).
    store._data_tmp = tempfile.TemporaryDirectory()
    store.data_dir = Path(store._data_tmp.name)
    current = dict(saved)
    store.load_settings.side_effect = lambda *_a, **_kw: dict(current)

    def _save(s: dict, **_kwargs) -> dict:
        current.clear()
        current.update(s)
        return dict(s)

    store.save_settings.side_effect = _save
    store._current = current
    return store


def _swift_panel_tabs() -> set[str]:
    """rawValue всех case в `enum PanelTab: String` агента."""
    src = SWIFT_PANEL.read_text(encoding="utf-8")
    start = src.index("enum PanelTab: String {")
    body = src[start:src.index("static func from(settingsValue:", start)]
    return set(re.findall(r'case\s+\w+\s*=\s*"([a-z_]+)"', body))


def _service_whitelist() -> set[str]:
    """Константы множества в `settings.get("ui_last_tab") not in {...}`."""
    tree = ast.parse(SERVICE_SRC.read_text(encoding="utf-8"))
    found: list[set[str]] = []
    for node in ast.walk(tree):
        if not (isinstance(node, ast.Compare) and len(node.ops) == 1 and isinstance(node.ops[0], ast.NotIn)):
            continue
        left = node.left
        if not (
            isinstance(left, ast.Call)
            and isinstance(left.func, ast.Attribute)
            and left.func.attr == "get"
            and left.args
            and isinstance(left.args[0], ast.Constant)
            and left.args[0].value == "ui_last_tab"
        ):
            continue
        right = node.comparators[0]
        if isinstance(right, ast.Set):
            found.append({e.value for e in right.elts if isinstance(e, ast.Constant)})
    if len(found) != 1:
        raise AssertionError(f"ожидался один белый список ui_last_tab в settings_service, найдено {len(found)}")
    return found[0]


class TestSettingsSectionAccepted(unittest.TestCase):
    def test_validator_keeps_settings(self):
        result = SettingsValidator().validate({"ui_last_tab": "settings"})
        self.assertEqual(result.fixed["ui_last_tab"], "settings")

    def test_settings_service_keeps_settings(self):
        store = _make_store({"ui_last_tab": "dictation"})
        svc = SettingsService(store=store)
        svc.handle_set_settings({"ui_last_tab": "settings"})
        self.assertEqual(store._current["ui_last_tab"], "settings")

    def test_garbage_still_falls_back_to_dictation(self):
        self.assertEqual(SettingsValidator().validate({"ui_last_tab": "settingz"}).fixed["ui_last_tab"], "dictation")
        store = _make_store({"ui_last_tab": "settings"})
        SettingsService(store=store).handle_set_settings({"ui_last_tab": "settingz"})
        self.assertEqual(store._current["ui_last_tab"], "dictation")


class TestThreeWhitelistsAgree(unittest.TestCase):
    def test_swift_validator_and_service_match(self):
        swift = _swift_panel_tabs()
        self.assertIn("settings", swift)
        self.assertEqual(len(swift), 8, swift)
        self.assertEqual(set(_ENUM_FIELDS["ui_last_tab"]), swift)
        self.assertEqual(_service_whitelist(), swift)

    def test_validator_fallback_stays_dictation(self):
        self.assertEqual(_ENUM_FIELDS["ui_last_tab"][0], "dictation")


if __name__ == "__main__":
    unittest.main()
