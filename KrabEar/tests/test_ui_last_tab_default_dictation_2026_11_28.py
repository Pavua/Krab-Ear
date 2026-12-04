"""Q1 редизайна 2026-11: при первом запуске панель открывается на «Диктовке».

Решение владельца: умолчание `ui_last_tab` — "dictation" во всех местах сразу,
иначе одно забытое место вернёт «Историю» (агент и бэкенд разойдутся).
Сохранённое пользователем допустимое значение не трогаем — меняется только
умолчание первого запуска и фолбэк для мусорного значения.

Места: core/config.DEFAULT_SETTINGS, нормализация в SettingsService,
enum-фолбэк SettingsValidator, миграция 1.0→2.0, отчёт history_health_report.
Swift-сторона (Models.swift, PanelTab.from) — в KrabEarAgentTests.
"""

from __future__ import annotations

import ast
import tempfile
import unittest
from pathlib import Path
from unittest.mock import MagicMock

from backend.settings_service import SettingsService
from backend.settings_validator import _ENUM_FIELDS, _MIGRATIONS, SettingsValidator
from core.config import DEFAULT_SETTINGS

REPO_ROOT = Path(__file__).resolve().parents[2]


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


class TestDefaultIsDictation(unittest.TestCase):
    def test_config_default_is_dictation(self):
        self.assertEqual(DEFAULT_SETTINGS["ui_last_tab"], "dictation")

    def test_validator_enum_fallback_is_dictation(self):
        # validate() чинит недопустимое значение на allowed[0].
        self.assertEqual(_ENUM_FIELDS["ui_last_tab"][0], "dictation")
        fixed = SettingsValidator().validate({"ui_last_tab": "bogus"}).fixed
        self.assertEqual(fixed["ui_last_tab"], "dictation")

    def test_migration_adds_dictation_when_key_missing(self):
        ops = _MIGRATIONS[("1.0", "2.0")]
        self.assertIn(("add_default", "ui_last_tab", "dictation"), ops)
        migrated = SettingsValidator().migrate({}, "1.0", "2.0")
        self.assertEqual(migrated["ui_last_tab"], "dictation")

    def test_settings_service_normalizes_garbage_to_dictation(self):
        store = _make_store({"ui_last_tab": "history"})
        svc = SettingsService(store=store)
        svc.handle_set_settings({"ui_last_tab": "not_a_tab"})
        self.assertEqual(store._current["ui_last_tab"], "dictation")

    def test_health_report_fallback_is_dictation(self):
        src = (REPO_ROOT / "scripts" / "history_health_report.py").read_text(encoding="utf-8")
        defaults = [
            node.args[1].value
            for node in ast.walk(ast.parse(src))
            if isinstance(node, ast.Call)
            and isinstance(node.func, ast.Attribute)
            and node.func.attr == "get"
            and len(node.args) == 2
            and isinstance(node.args[0], ast.Constant)
            and node.args[0].value == "ui_last_tab"
            and isinstance(node.args[1], ast.Constant)
        ]
        self.assertEqual(defaults, ["dictation"])


class TestSavedValueIsKept(unittest.TestCase):
    """Пользователь уже выбрал вкладку — смена умолчания её не перетирает."""

    def test_migration_keeps_saved_history(self):
        migrated = SettingsValidator().migrate({"ui_last_tab": "history"}, "1.0", "2.0")
        self.assertEqual(migrated["ui_last_tab"], "history")

    def test_validator_keeps_saved_history(self):
        result = SettingsValidator().validate({"ui_last_tab": "history"})
        self.assertEqual(result.fixed["ui_last_tab"], "history")
        self.assertEqual(result.warnings, [])

    def test_settings_service_keeps_saved_history_on_unrelated_write(self):
        store = _make_store({"ui_last_tab": "history"})
        svc = SettingsService(store=store)
        svc.handle_set_settings({"auto_paste": False})
        self.assertEqual(store._current["ui_last_tab"], "history")


if __name__ == "__main__":
    unittest.main()
