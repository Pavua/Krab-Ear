"""K2: реальные границы действий без боевых данных, сети и моделей."""
from concurrent.futures import ThreadPoolExecutor
from io import BytesIO
from types import SimpleNamespace

import pytest

from backend import error_actions, lm_studio_lifecycle

_REAL_UNLOAD = lm_studio_lifecycle.unload_model_async


@pytest.fixture(autouse=True)
def isolated_home(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("KRAB_EAR_SETTINGS_BACKUP_DIR", str(tmp_path / "backups"))
    from core import config

    # HOME не обновляет путь, вычисленный при импорте; hot reload меняет singleton.
    monkeypatch.setattr(config, "_SETTINGS_JSON_FILE", tmp_path / "settings.json")
    monkeypatch.setattr(config, "reload_settings_from_json", lambda *a, **k: 0)


@pytest.mark.parametrize("url_settings", [{}, {"llm_base_url": ""}, {"llm_base_url": None}])
def test_unload_without_base_url_reaches_rest_request(url_settings, monkeypatch):
    """Пустой URL не должен отключать REST-ветку настоящего lifecycle."""
    settings = {"llm_brain_model": "test/model", **url_settings}
    service = SimpleNamespace(cached_settings=lambda: settings)
    monkeypatch.setattr(error_actions, "current_lease_holder", lambda: None)
    monkeypatch.setattr(error_actions, "unload_model_async", _REAL_UNLOAD)
    requests = []

    def open_request(request, **kwargs):
        requests.append((request.get_method(), request.full_url))
        response = BytesIO(b"{}")
        response.status = 200
        return response

    monkeypatch.setattr(lm_studio_lifecycle._SAFE_OPENER, "open", open_request)
    monkeypatch.setattr(
        lm_studio_lifecycle, "_try_cli",
        lambda *args: pytest.fail("REST-выгрузка не должна уходить в CLI"),
    )

    class InlineThread:
        """Выполняем воркер только при start(), без фонового потока."""

        def __init__(self, *, target, **kwargs):
            self.target = target

        def start(self):
            self.target()

    monkeypatch.setattr(lm_studio_lifecycle.threading, "Thread", InlineThread)
    result = error_actions.handle_action("unload_lm_studio_model", settings_service=service)
    assert result == {"executed": True, "reason": None, "side_effect": "unload_requested:test/model"}
    assert requests == [("POST", "http://localhost:1234/api/v0/models/test%2Fmodel/unload")]


@pytest.mark.parametrize("action_id", [["open_logs"], {"a": 1}, [], {}, 123, True, None])
def test_invalid_action_id_returns_refusal(action_id):
    result = error_actions.handle_action(action_id)
    assert result["executed"] is False
    assert "invalid action_id type" in result["reason"]
    assert result["side_effect"] is None


@pytest.fixture
def real_settings(tmp_path):
    from backend.settings_service import SettingsService
    from backend.state_store import StateStore

    store = StateStore(tmp_path / "data")
    store.save_settings({"llm_rewrite_enabled": True, "quality_profile": "max", "cleanup_profile": "strict"})
    return store, SettingsService(store)


def test_settings_action_does_not_reload_global_config(real_settings, tmp_path, monkeypatch):
    """Сохранение в StateStore не читает глобальный конфиг и не меняет singleton."""
    from core import config

    # При сломанной изоляции останавливаемся ДО любого hot reload.
    assert config._SETTINGS_JSON_FILE == tmp_path / "settings.json"
    config._SETTINGS_JSON_FILE.write_text('{"llm_model": "isolation-regression"}', encoding="utf-8")
    before = config.settings.model_dump()

    def reject_config_read(*args, **kwargs):
        pytest.fail("SettingsService не должен читать глобальный settings.json")

    monkeypatch.setattr(config, "open", reject_config_read, raising=False)
    store, service = real_settings
    result = error_actions.handle_action("disable_rewriter", settings_service=service)

    assert result == {"executed": True, "reason": None, "side_effect": "settings_updated"}
    assert type(store)(store.data_dir).load_settings()["llm_rewrite_enabled"] is False
    assert config.settings.model_dump() == before


@pytest.mark.parametrize(
    "action_id,key,expected",
    [("disable_rewriter", "llm_rewrite_enabled", False),
     ("switch_to_balanced_profile", "quality_profile", "balanced")],
)
def test_settings_action_persists_effect(real_settings, action_id, key, expected):
    store, service = real_settings
    result = error_actions.handle_action(action_id, settings_service=service)
    assert result["executed"] is True
    # Новый экземпляр читает диск, а не TTL-кэш SettingsService.
    assert type(store)(store.data_dir).load_settings()[key] == expected
    assert store.load_settings()["cleanup_profile"] == "strict"


def test_concurrent_settings_actions_share_real_store(real_settings):
    store, service = real_settings
    actions = ["disable_rewriter", "switch_to_balanced_profile"] * 25
    with ThreadPoolExecutor(max_workers=4) as pool:
        results = list(pool.map(lambda action: error_actions.handle_action(action, settings_service=service), actions))
    assert all(result["executed"] is True for result in results)
    saved = type(store)(store.data_dir).load_settings()
    assert saved["llm_rewrite_enabled"] is False
    assert saved["quality_profile"] == "balanced"
    assert saved["cleanup_profile"] == "strict"


def test_retry_real_store_reports_missing_capability(real_settings):
    store, service = real_settings
    before = store.history_path.read_bytes()
    result = error_actions.handle_action("retry_history_save", settings_service=service, store=store)
    assert result == {"executed": False, "reason": "not_implemented", "side_effect": None}
    assert store.history_path.read_bytes() == before
