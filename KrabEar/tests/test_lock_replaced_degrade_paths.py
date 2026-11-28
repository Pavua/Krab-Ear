"""P02-04 rev3: отказ подменённого lock-файла не роняет ping и чтение настроек.

`StateStoreLockReplaced` отклоняет операцию до входа в тело. Пути, которые уже
деградируют на `StateStoreLockTimeout` (ping, `cached_settings`), обязаны
деградировать так же: ping не падает (иначе watchdog рвёт диктовку), настройки
отдают последнее известное значение или дефолты с приватностью ВКЛ.
"""
import time
from types import SimpleNamespace
from unittest.mock import MagicMock

from backend.health_check_service import HealthCheckService
from backend.models import DEFAULT_SETTINGS
from backend.settings_service import SettingsService
from backend.state_store import StateStoreLockReplaced


def _ping_service(store):
    settings_svc = MagicMock()
    settings_svc.cached_settings.return_value = {}
    return HealthCheckService(
        store=store,
        health_checker=MagicMock(),
        startup_diagnostics=MagicMock(),
        integrity_checker=MagicMock(),
        settings_svc=settings_svc,
        start_time=time.monotonic() - 5.0,
        app_version="test-lock-replaced",
        recorder=SimpleNamespace(is_recording=False),
    )


def test_ping_keeps_last_known_count_when_lock_replaced():
    store = MagicMock()
    store.count_active_items.return_value = 7
    svc = _ping_service(store)
    assert svc.handle_ping({})["history_count"] == 7
    store.count_active_items.side_effect = StateStoreLockReplaced("synthetic")
    assert svc.handle_ping({})["history_count"] == 7


def test_settings_cold_start_with_replaced_lock_forces_privacy_on():
    assert not DEFAULT_SETTINGS.get("privacy_mode_enabled", False)
    store = MagicMock()
    store.load_settings.side_effect = StateStoreLockReplaced("synthetic")
    result = SettingsService(store=store).cached_settings()
    assert result["privacy_mode_enabled"] is True


def test_settings_nowait_with_replaced_lock_keeps_known_value():
    store = MagicMock()
    store.load_settings.return_value = {"quality_profile": "max", "privacy_mode_enabled": False}
    svc = SettingsService(store=store)
    assert svc.cached_settings()["quality_profile"] == "max"
    svc._cache_ts = 0.0
    store.load_settings.side_effect = StateStoreLockReplaced("synthetic")
    assert svc.cached_settings(nowait=True)["quality_profile"] == "max"
