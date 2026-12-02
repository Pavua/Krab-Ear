"""Пропавший settings.json у существующего профиля не равен privacy OFF.

Воспроизведение (throwaway-профиль, синтетика): новый профиль → записи в
истории → privacy ON → settings.json удалён → истёк TTL-кэш настроек. Policy
snapshot честно отвечал UNKNOWN (``get_settings`` показывал privacy ON, запись
настроек отвергалась), но ``StateStore.load_settings`` отдавал голые дефолты с
``privacy_mode_enabled=False`` — и все гейты, читающие настройки, открывались.

Контракт: неизвестное состояние приватности на существующем профиле = privacy
ON. Достоверно новый/пустой профиль остаётся на дефолтах.
"""

from __future__ import annotations

import contextlib
import json
import os
import sys
import tempfile
import threading
import types
import unittest
from pathlib import Path
from unittest import mock

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend.shutdown_forensics import _MARKER as ALIVE_MARKER  # noqa: E402
from backend.state_store import StateStore  # noqa: E402

SECRET = "ЗЕБРАСЕКРЕТКАНАРЕЙКА1202"

#: Методы из живого воспроизведения: каждый отдавал текст транскрипта.
LEAKING_METHODS = (
    ("search_history", {"query": SECRET, "limit": 20}),
    ("find_duplicates", {"similarity_threshold": 0.5, "limit": 50}),
    ("get_vocabulary_suggestions", {"limit": 20}),
    ("generate_daily_digest", {}),
    ("get_history_page", {"limit": 20}),
)


def _finish_clean_shutdown(data_dir: Path) -> None:
    """``service.close()`` alive-маркер не снимает — это делает ShutdownHandler.

    Без этого следующий старт запускает поток ``startup-recovery``, который
    пишет ``forensics/`` параллельно с удалением временного каталога.
    """
    (data_dir / ALIVE_MARKER).unlink(missing_ok=True)


@contextlib.contextmanager
def _no_unclean_recovery(case: unittest.TestCase):
    """Рестарт после штатной остановки не запускает фоновый сбор форензики."""
    collected: list = []
    with mock.patch("backend.shutdown_forensics.check_and_collect",
                    side_effect=lambda **kw: collected.append(kw) or "clean"):
        yield
        for thread in threading.enumerate():
            if thread.name == "startup-recovery":
                thread.join(10)
    case.assertEqual(collected, [], "старт принял остановленный backend за упавший")


def _build_service_without_audio(data_dir: Path, **kwargs):
    """Настоящие build_service/диспетчер без моделей, устройств и LLM."""
    from backend.service import build_service

    def transcriber(**_kwargs):
        engine = types.SimpleNamespace(
            quality_profile="balanced", current_model="fixture-model",
            _llm_rewriter=None, _settings_get=None,
            _resolve_diarization_device=lambda: "cpu", warmup=lambda: None,
        )
        return types.SimpleNamespace(engine=engine, _error_bus=None)

    with (
        mock.patch("backend.service.Transcriber", side_effect=transcriber),
        mock.patch("backend.service.AudioRecorder", return_value=types.SimpleNamespace(
            is_recording=False, start=lambda: None, stop=lambda: b"",
        )),
        mock.patch("backend.service.Translator", return_value=types.SimpleNamespace()),
        mock.patch("backend.service.settings.LLM_ENABLED", False),
    ):
        return build_service(data_dir, **kwargs)


class _Fixture(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="lost-settings-")
        self.addCleanup(self._tmp.cleanup)
        root = Path(self._tmp.name)
        self.data_dir = root / "profile"  # ещё не существует: новый профиль
        env = mock.patch.dict(os.environ, {
            "KRAB_EAR_PRIVACY_AUDIT_DIR": str(root / "audit"),
            "KRAB_EAR_SETTINGS_BACKUP_DIR": str(root / "settings_backups"),
            "KRAB_EAR_EVENT_BRIDGE_ENABLED": "0",
        })
        env.start()
        self.addCleanup(env.stop)

    def build(self):
        service = _build_service_without_audio(self.data_dir)
        self.addCleanup(service.close)
        return service

    @staticmethod
    def call(service, method: str, params: dict) -> dict:
        response = service.handle_request(
            {"id": method, "method": method, "params": params})
        assert response.get("ok"), (method, response)
        return response["result"]

    @staticmethod
    def expire_settings_cache(service) -> None:
        """Эквивалент ожидания 5с TTL без sleep."""
        service._settings_svc._cache_ts -= service._settings_svc._cache_ttl + 1

    def seed_history(self, store) -> None:
        for suffix in ("первая", "вторая"):
            store.add_history_item(
                text=f"{SECRET} {suffix} запись про встречу с врачом")

    def assert_gated(self, service) -> None:
        for method, params in LEAKING_METHODS:
            with self.subTest(method=method):
                result = self.call(service, method, dict(params))
                self.assertNotIn(SECRET, json.dumps(result, ensure_ascii=False))
                self.assertEqual(result.get("reason"), "privacy_mode_active", result)


class LostSettingsOnRunningBackendTest(_Fixture):
    def _lose_settings(self, privacy_before: bool):
        service = self.build()
        self.seed_history(service.store)
        self.call(service, "set_settings", {"privacy_mode_enabled": privacy_before})
        (self.data_dir / "settings.json").unlink()
        self.expire_settings_cache(service)
        return service

    def test_new_profile_is_not_forced_into_privacy_mode(self) -> None:
        service = self.build()
        self.seed_history(service.store)
        self.expire_settings_cache(service)
        self.assertFalse(service._cached_settings()["privacy_mode_enabled"])
        found = self.call(service, "search_history", {"query": SECRET, "limit": 20})
        self.assertIn(SECRET, json.dumps(found, ensure_ascii=False))
        # Запись настроек на новом профиле продолжает работать.
        self.call(service, "set_settings", {"quality_profile": "balanced"})

    def test_removed_settings_keeps_gates_closed_after_privacy_on(self) -> None:
        self.assert_gated(self._lose_settings(privacy_before=True))

    def test_removed_settings_is_unknown_even_if_privacy_was_off(self) -> None:
        self.assert_gated(self._lose_settings(privacy_before=False))

    def test_get_settings_and_gates_agree(self) -> None:
        service = self._lose_settings(privacy_before=False)
        self.assertTrue(self.call(service, "get_settings", {})["privacy_mode_enabled"])
        self.assertTrue(service._cached_settings()["privacy_mode_enabled"])
        self.assertTrue(service._get_runtime_setting("privacy_mode_enabled", False))
        self.assertFalse((self.data_dir / "settings.json").exists())

    def test_restart_on_profile_without_settings_stays_gated(self) -> None:
        first = self.build()
        self.seed_history(first.store)
        first.close()
        _finish_clean_shutdown(self.data_dir)
        (self.data_dir / "settings.json").unlink()
        with _no_unclean_recovery(self):
            second = self.build()
        self.assertEqual(self.call(second, "ping", {})["status"], "ok")
        self.assert_gated(second)
        self.assertFalse((self.data_dir / "settings.json").exists())


class LostSettingsStoreContractTest(_Fixture):
    """Читатели флага вне BackendService: REST (отдельный процесс), телефония."""

    def _assert_privacy(self, store: StateStore, expected: bool) -> None:
        self.assertIs(store.load_settings()["privacy_mode_enabled"], expected)
        self.assertIs(store.load_settings(nowait=True)["privacy_mode_enabled"], expected)
        self.assertIs(store.call_privacy_mode(), expected)

    def _profile_with_history(self) -> None:
        owner = StateStore(self.data_dir)
        owner.initialize_startup_plaintext_policy(new_profile=True)
        self.seed_history(owner)
        owner.settings_path.unlink()

    def test_second_process_sees_unknown_as_privacy_on(self) -> None:
        self._profile_with_history()
        self._assert_privacy(StateStore(self.data_dir), True)

    def test_instance_that_created_directory_forgets_novelty_after_seeing_settings(self) -> None:
        reader = StateStore(self.data_dir)  # этот инстанс создал каталог
        writer = StateStore(self.data_dir)
        writer.initialize_startup_plaintext_policy(new_profile=True)
        self.assertFalse(reader.load_settings()["privacy_mode_enabled"])
        self.seed_history(writer)
        writer.settings_path.unlink()
        self._assert_privacy(reader, True)

    def test_non_owner_readers_do_not_trust_that_they_saw_profile_empty(self) -> None:
        """Fallback-store облачных модулей (процесс REST) создал каталог первым,
        а историю без settings.json накопил уже другой процесс."""
        import backend.cloud_rewriter as cloud_rewriter
        import backend.cloud_stt as cloud_stt

        for module in (cloud_stt, cloud_rewriter):
            with self.subTest(module=module.__name__):
                data_dir = self.data_dir.with_name(module.__name__)
                with (
                    mock.patch.object(module, "_settings_fn", None),
                    mock.patch.object(module, "_fallback_store_instance", None),
                    mock.patch.object(module.settings, "DATA_DIR", data_dir),
                ):
                    self.assertFalse(module._load_settings()["privacy_mode_enabled"])
                    self.seed_history(StateStore(data_dir))
                    self.assertTrue(module._load_settings()["privacy_mode_enabled"])

    def test_empty_existing_directory_keeps_defaults(self) -> None:
        self.data_dir.mkdir()
        self._assert_privacy(StateStore(self.data_dir), False)

    def test_foreign_state_without_history_is_unknown(self) -> None:
        self.data_dir.mkdir()
        (self.data_dir / "settings_leftover.bak").write_text("x", encoding="utf-8")
        self._assert_privacy(StateStore(self.data_dir), True)

    def test_dangling_settings_symlink_is_unknown(self) -> None:
        self.data_dir.mkdir()
        (self.data_dir / "settings.json").symlink_to(self.data_dir / "nowhere")
        self._assert_privacy(StateStore(self.data_dir), True)

    def test_history_evidence_needs_no_directory_scan(self) -> None:
        """Hot path (ping): непустой журнал решает без обхода каталога."""
        self._profile_with_history()
        store = StateStore(self.data_dir)
        with mock.patch("backend.state_store.os.scandir",
                        side_effect=AssertionError("directory scan")):
            self.assertTrue(store.load_settings(nowait=True)["privacy_mode_enabled"])

    def test_rest_privacy_helper_follows_the_store(self) -> None:
        import backend.rest_server as rest

        self._profile_with_history()
        deps = types.SimpleNamespace(store=StateStore(self.data_dir))
        with mock.patch.object(rest, "_deps", return_value=deps):
            self.assertTrue(rest._privacy_mode_enabled())
            self.assertTrue(rest._privacy_mode_enabled(nowait=True))


class MainStartupSentryPrivacyTest(unittest.TestCase):
    """main() читает настройки до build_service: на новом профиле в каталоге уже
    лежит lock сокета — это не унаследованное состояние."""

    def test_socket_lock_alone_does_not_force_privacy_on_new_profile(self) -> None:
        with tempfile.TemporaryDirectory(prefix="lost-settings-main-") as tmp:
            data_dir = Path(tmp) / "profile"
            data_dir.mkdir()
            (data_dir / "backend.log").write_text("boot\n", encoding="utf-8")
            lock = data_dir / "krabear.sock.lock"
            lock.touch()
            store = StateStore(data_dir, startup_owned_lock_path=lock)
            self.assertFalse(store.load_settings()["privacy_mode_enabled"])

    def test_main_passes_owned_lock_to_early_store(self) -> None:
        import inspect

        import backend.service as service_mod

        source = inspect.getsource(service_mod.main)
        early = source[source.index("_early_store = StateStore"):source.index("init_sentry(")]
        self.assertIn("startup_owned_lock_path", early)


if __name__ == "__main__":
    unittest.main()
