"""Каталог данных, созданный агентом/инсталлятором до backend, — новый профиль.

На чистой установке data-dir ВСЕГДА существует до первого старта backend: агент
кладёт туда ``agent.lock`` и свои логи, bootstrap — ``project_root``, установщик
launchd-юнита делает ``mkdir -p``. Факт «каталог создал не этот startup» ничего
не доказывает: без ``settings.json`` и без унаследованного состояния профиль
новый — startup обязан опубликовать начальную policy (privacy OFF, запись
настроек работает, появление истории её не меняет).

Любое другое содержимое без ``settings.json`` остаётся UNKNOWN (privacy ON).

Startup воспроизводится настоящим ``service.main()``: mkdir → configure_logging
→ claim сокета → ранний StateStore → init_sentry → build_service. Подменены
только модели/устройства, телеметрия, сигналы и цикл IPC-сервера.
"""

from __future__ import annotations

import contextlib
import json
import logging
import os
import subprocess
import sys
import tempfile
import threading
import types
import unittest
from pathlib import Path
from unittest import mock

PROJECT_ROOT = Path(__file__).resolve().parents[1]
REPO_ROOT = PROJECT_ROOT.parent
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend.shutdown_forensics import _MARKER as ALIVE_MARKER  # noqa: E402
from backend.state_store import (  # noqa: E402
    STARTUP_POLICY_INITIALIZED,
    STARTUP_POLICY_LEFT_UNKNOWN,
    PolicyState,
    StateStore,
    StateStoreSettingsCorruptError,
)

SECRET = "ЖИРАФКАНАРЕЙКА1202"

AGENT_FIRST_LAUNCH = ("agent.lock", "agent.log", "agent-recovery.log")

#: Каждый сценарий — то, что реально лежит в каталоге до первого старта backend.
PRE_BACKEND_PROFILES = {
    "mkdir -p установщика": (),
    "агент (dev/active)": AGENT_FIRST_LAUNCH,
    "DMG: агент + bootstrap": AGENT_FIRST_LAUNCH + ("project_root",),
    "HF-токен до установки": ("project_root", ".secrets"),
    # ensure_rest_api_key: отдельный REST-юнит стартовал раньше backend и на пустом
    # каталоге пометил установку REST-first (только с маркером его следы служебные).
    "REST-юнит раньше backend": AGENT_FIRST_LAUNCH + (
        ".rest_first_install", "rest_api_key", ".rest_api_key.lock"),
    "ротации логов агента": AGENT_FIRST_LAUNCH + (
        "agent.log.1", "agent.log.2", "agent.log.3", "agent-recovery.1.log"),
}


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


def _write(data_dir: Path, name: str) -> None:
    (data_dir / name).write_text("" if name == "agent.lock" else "synthetic\n", encoding="utf-8")


class _Fixture(unittest.TestCase):
    def setUp(self) -> None:
        # /tmp: путь Unix-сокета обязан остаться коротким.
        self._tmp = tempfile.TemporaryDirectory(prefix="preinst-", dir="/tmp")
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        env = mock.patch.dict(os.environ, {
            "KRAB_EAR_PRIVACY_AUDIT_DIR": str(self.root / "audit"),
            "KRAB_EAR_SETTINGS_BACKUP_DIR": str(self.root / "settings_backups"),
            "KRAB_EAR_EVENT_BRIDGE_ENABLED": "0",
            "KRAB_EAR_REST_IN_PROCESS_ENABLED": "0",
        })
        env.start()
        self.addCleanup(env.stop)

    def profile(self, name: str, entries: tuple[str, ...]) -> Path:
        data_dir = self.root / name
        data_dir.mkdir()  # агент/установщик создали каталог раньше backend
        for entry in entries:
            _write(data_dir, entry)
        return data_dir

    def run_main(self, data_dir: Path, session) -> list[dict]:
        """Настоящий startup backend; ``session(service)`` вместо цикла IPC."""
        import backend.service as svc_mod

        sentry_settings: list[dict] = []
        built: list = []
        real_build = svc_mod.build_service
        log_handlers: list[logging.Handler] = []

        def build(*args, **kwargs):
            built.append(real_build(*args, **kwargs))
            return built[-1]

        def transcriber(**_kwargs):
            engine = types.SimpleNamespace(
                quality_profile="balanced", current_model="fixture-model",
                _llm_rewriter=None, _settings_get=None,
                _resolve_diarization_device=lambda: "cpu", warmup=lambda: None,
            )
            return types.SimpleNamespace(engine=engine, _error_bus=None)

        with (
            mock.patch.object(svc_mod, "Transcriber", side_effect=transcriber),
            mock.patch.object(svc_mod, "AudioRecorder", return_value=types.SimpleNamespace(
                is_recording=False, start=lambda: None, stop=lambda: b"")),
            mock.patch.object(svc_mod, "Translator", return_value=types.SimpleNamespace()),
            # Как в проде: plist/агент задают KRAB_EAR_DATA_DIR тем же каталогом.
            mock.patch.object(svc_mod.settings, "DATA_DIR", data_dir),
            mock.patch.object(svc_mod.settings, "LLM_ENABLED", False),
            mock.patch.object(svc_mod.settings, "REST_IN_PROCESS_ENABLED", False),
            mock.patch.object(svc_mod, "build_service", side_effect=build),
            mock.patch.object(svc_mod, "init_sentry",
                              side_effect=lambda **kw: sentry_settings.append(kw["settings"])),
            mock.patch.object(svc_mod, "install_signal_handlers"),
            mock.patch.object(svc_mod, "get_release_string", return_value="krab-ear@test"),
            mock.patch.object(svc_mod.signal, "signal"),
            # configure_logging настоящий (создаёт backend.log); root-логгер не трогаем.
            mock.patch.object(svc_mod.logging, "basicConfig",
                              side_effect=lambda **kw: log_handlers.extend(kw["handlers"])),
            mock.patch.object(svc_mod.IPCServer, "serve_forever",
                              side_effect=lambda *a, **kw: session(built[-1])),
            mock.patch.object(svc_mod, "_shutdown_backend",
                              side_effect=lambda service, *a: (
                                  service.close(), _finish_clean_shutdown(data_dir))),
            mock.patch("sys.argv", [
                "main", "--data-dir", str(data_dir),
                "--socket-path", str(data_dir / "krabear.sock")]),
        ):
            try:
                with _no_unclean_recovery(self):
                    svc_mod.main()
            finally:
                for handler in log_handlers:
                    if isinstance(handler, logging.FileHandler):
                        handler.close()
        return sentry_settings

    @staticmethod
    def call(service, method: str, params: dict) -> dict:
        return service.handle_request({"id": method, "method": method, "params": params})

    def ok(self, service, method: str, params: dict) -> dict:
        response = self.call(service, method, params)
        self.assertTrue(response.get("ok"), (method, response))
        return response["result"]

    @staticmethod
    def expire_settings_cache(service) -> None:
        service._settings_svc._cache_ts -= service._settings_svc._cache_ttl + 1

    def assert_all_readers(self, data_dir: Path, expected: bool) -> None:
        """Новые инстансы: StateStore, REST-хелпер, fallback-store облачных модулей."""
        import backend.cloud_rewriter as cloud_rewriter
        import backend.cloud_stt as cloud_stt
        import backend.rest_server as rest

        store = StateStore(data_dir)
        self.assertIs(store.load_settings()["privacy_mode_enabled"], expected)
        self.assertIs(store.load_settings(nowait=True)["privacy_mode_enabled"], expected)
        self.assertIs(store.call_privacy_mode(), expected)
        with mock.patch.object(
            rest, "_deps", return_value=types.SimpleNamespace(store=StateStore(data_dir)),
        ):
            self.assertIs(rest._privacy_mode_enabled(), expected)
        for module in (cloud_stt, cloud_rewriter):
            with (
                self.subTest(module=module.__name__),
                mock.patch.object(module, "_settings_fn", None),
                mock.patch.object(module, "_fallback_store_instance", None),
                mock.patch.object(module.settings, "DATA_DIR", data_dir),
            ):
                self.assertIs(module._load_settings()["privacy_mode_enabled"], expected)


class PreinstalledProfileStartupTest(_Fixture):
    def test_first_start_publishes_policy_and_partial_saves_work(self) -> None:
        for index, (label, entries) in enumerate(PRE_BACKEND_PROFILES.items()):
            with self.subTest(label):
                data_dir = self.profile(f"p{index}", entries)

                def first_run(service):
                    self.assertTrue((data_dir / "settings.json").is_file())
                    snapshot = service.store.read_plaintext_policy_snapshot()
                    self.assertIs(snapshot.state, PolicyState.KNOWN_OFF, snapshot)
                    self.assertIs(snapshot.privacy_mode_enabled, False, snapshot)
                    # Частичная запись — ровно то, что шлёт UI.
                    self.ok(service, "set_settings", {"privacy_mode_enabled": True})
                    self.expire_settings_cache(service)
                    self.assertTrue(self.ok(service, "get_settings", {})["privacy_mode_enabled"])
                    self.ok(service, "set_settings", {"privacy_mode_enabled": False})
                    service.store.add_history_item(text=f"{SECRET} первая диктовка")
                    self.expire_settings_cache(service)
                    found = self.ok(service, "search_history", {"query": SECRET, "limit": 5})
                    self.assertIn(SECRET, json.dumps(found, ensure_ascii=False))

                sentry = self.run_main(data_dir, first_run)
                # Ранний read до build_service: новый профиль не уходит в privacy ON.
                self.assertIs(sentry[0]["privacy_mode_enabled"], False)
                self.assert_all_readers(data_dir, False)

                def second_run(service):
                    self.expire_settings_cache(service)
                    self.assertFalse(service._cached_settings()["privacy_mode_enabled"])
                    self.ok(service, "set_settings", {"privacy_mode_enabled": True})

                self.run_main(data_dir, second_run)
                self.assert_all_readers(data_dir, True)

    def test_history_after_first_start_does_not_flip_empty_directory(self) -> None:
        """Раньше пустой каталог читался OFF до первой записи, потом молча ON."""
        data_dir = self.profile("empty", ())

        def run(service):
            before = service._cached_settings()["privacy_mode_enabled"]
            service.store.add_history_item(text=f"{SECRET} запись")
            self.expire_settings_cache(service)
            self.assertEqual(before, service._cached_settings()["privacy_mode_enabled"])
            self.assertFalse(before)

        self.run_main(data_dir, run)
        self.assert_all_readers(data_dir, False)


class FreshImportTest(_Fixture):
    """Подмена ``DATA_DIR`` после импорта не видит записей самого импорта."""

    def test_import_writes_nothing_before_startup_decides(self) -> None:
        data_dir = self.profile("import", AGENT_FIRST_LAUNCH)
        env = dict(os.environ)
        env["KRAB_EAR_DATA_DIR"] = str(data_dir)  # как в plist: задан ДО импорта
        env["PYTHONPATH"] = os.pathsep.join(
            filter(None, (str(PROJECT_ROOT), env.get("PYTHONPATH"))))
        result = subprocess.run(
            [sys.executable, "-c",
             "import backend.service as s; print(s.settings.DATA_DIR)"],
            env=env, capture_output=True, text=True, timeout=120,
        )
        self.assertEqual(result.returncode, 0, result.stderr[-2000:])
        self.assertEqual(result.stdout.strip().splitlines()[-1], str(data_dir))
        self.assertEqual(
            sorted(p.name for p in data_dir.iterdir()), sorted(AGENT_FIRST_LAUNCH))


class ForeignContentStaysUnknownTest(_Fixture):
    """Список служебных артефактов точный: имя и тип файла, без шаблонов."""

    def _file(self, relative: str, text: str = "foreign\n"):
        def make(data_dir: Path) -> None:
            target = data_dir / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text, encoding="utf-8")
        return make

    def _foreign_cases(self) -> dict:
        def directory(name):
            return lambda data_dir: (data_dir / name).mkdir()

        def symlink(name):
            def make(data_dir: Path) -> None:
                target = self.root / f"outside-{data_dir.name}"
                target.write_text("", encoding="utf-8")
                (data_dir / name).symlink_to(target)
            return make

        return {
            "history": self._file("history.ndjson", '{"id":"x","text":"t"}\n'),
            "encrypted history": self._file("history.ndjson", "ENC1:fixture\n"),
            "vocabulary": self._file("vocabulary.txt"),
            "history backup": self._file("history.ndjson.bak"),
            "settings backup": self._file("settings.json.bak"),
            "secrets backup": self._file(".secrets.bak"),
            "backups dir": self._file("backups/backup_1/history.ndjson"),
            "recording": self._file("recordings/take.wav"),
            "empty recordings dir": directory("recordings"),
            "rest key temp leftover": self._file(".rest_api_key.tmp123"),
            # Старый профиль после purge: следы REST без маркера REST-first — не новизна.
            "rest key без маркера REST-first": self._file("rest_api_key"),
            "пустой temp_uploads без маркера REST-first": directory("temp_uploads"),
            "маркер REST-first — симлинк": lambda data_dir: (
                symlink(".rest_first_install")(data_dir), _write(data_dir, "rest_api_key")),
            "unlisted rotation": self._file("agent.log.4"),
            "look-alike": self._file("agent.log.bak"),
            "agent.lock is a directory": directory("agent.lock"),
            "project_root is a directory": directory("project_root"),
            "agent.log is a symlink": symlink("agent.log"),
            "backend.log is a directory": directory("backend.log"),
        }

    def test_foreign_content_keeps_privacy_on_and_refuses_partial_save(self) -> None:
        for index, (label, make) in enumerate(self._foreign_cases().items()):
            with self.subTest(label):
                data_dir = self.profile(f"f{index}", ("agent-recovery.log",))
                make(data_dir)
                store = StateStore(data_dir)
                self.assertEqual(
                    store.initialize_startup_plaintext_policy(new_profile=False),
                    STARTUP_POLICY_LEFT_UNKNOWN)
                self.assertTrue(store.load_settings()["privacy_mode_enabled"])
                self.assertTrue(StateStore(data_dir).call_privacy_mode())
                with self.assertRaises(StateStoreSettingsCorruptError):
                    store.save_settings({"privacy_mode_enabled": False})
                self.assertFalse((data_dir / "settings.json").exists())

    def test_real_startup_with_history_stays_gated(self) -> None:
        data_dir = self.profile("lost", AGENT_FIRST_LAUNCH)
        self._file("history.ndjson", json.dumps({"id": "x", "text": SECRET}) + "\n")(data_dir)

        def run(service):
            result = self.ok(service, "search_history", {"query": SECRET, "limit": 5})
            self.assertEqual(result.get("reason"), "privacy_mode_active", result)
            self.assertFalse(self.call(
                service, "set_settings", {"privacy_mode_enabled": False})["ok"])

        sentry = self.run_main(data_dir, run)
        self.assertIs(sentry[0]["privacy_mode_enabled"], True)
        self.assertFalse((data_dir / "settings.json").exists())

    def test_empty_existing_directory_is_initialised_by_the_store(self) -> None:
        store = StateStore(self.profile("bare", ()))
        self.assertEqual(
            store.initialize_startup_plaintext_policy(new_profile=False),
            STARTUP_POLICY_INITIALIZED)


class InstallArtifactNamesMatchTheirWritersTest(unittest.TestCase):
    """Переименование файла у писателя обязано ронять тест, а не privacy."""

    WRITERS = {
        "native/KrabEarAgent/Sources/KrabEarAgent/SingleInstanceGuard.swift":
            ('"agent.lock"',),
        "native/KrabEarAgent/Sources/KrabEarAgent/AgentLogger.swift":
            ('"agent.log"', "backupCount: Int = 3"),
        "native/KrabEarAgent/Sources/KrabEarAgent/AgentRecoveryLogger.swift":
            ('"agent-recovery.log"', '.appendingPathExtension("1.log")'),
        "scripts/bootstrap_backend.command": ('"$POINTER_DIR/project_root"',),
        "scripts/install_backend_launchagent.command":
            ('mkdir -p "$HOME/Library/Application Support/KrabEar"',
             '"$HOME/Library/Application Support/KrabEar/.secrets"'),
    }

    def test_writers_still_use_the_listed_names(self) -> None:
        for relative, needles in self.WRITERS.items():
            source = (REPO_ROOT / relative).read_text(encoding="utf-8")
            for needle in needles:
                with self.subTest(file=relative, needle=needle):
                    self.assertIn(needle, source)


if __name__ == "__main__":
    unittest.main()
