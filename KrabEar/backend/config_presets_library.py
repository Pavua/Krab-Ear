"""ConfigPresetsLibrary — библиотека шаблонов конфигурации Krab Ear.

Позволяет сохранять, экспортировать и применять именованные пресеты настроек.
Встроенные пресеты покрывают типовые сценарии использования.
Пользовательские пресеты сохраняются в {data_dir}/config_presets.json.
"""

from __future__ import annotations

import json
import logging
import threading
from copy import deepcopy
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from backend.ipc_errors import IpcOperationalError

logger = logging.getLogger("KrabEar.Backend.ConfigPresetsLibrary")

_PRESETS_FILE = "config_presets.json"

# Формат версии пресета — для совместимости при будущих изменениях схемы
_PRESET_FORMAT_VERSION = "1"


# ---------------------------------------------------------------------------
# Встроенные пресеты
# ---------------------------------------------------------------------------

_BUILTIN_PRESETS: dict[str, dict[str, Any]] = {
    "interview": {
        "name": "interview",
        "description": (
            "Интервью: максимальное качество, диаризация, формальная нормализация, авто-заголовок"
        ),
        "builtin": True,
        "settings_patch": {
            "quality_profile": "max",
            "cleanup_profile": "strict",
            "translation_mode": "off",
            "realtime_preview_enabled": True,
            "auto_paste": False,
            "diarization_enabled": True,
            "auto_title_enabled": True,
            "translation_style": "formal",
            "summary_style": "brief",
        },
    },
    "meeting": {
        "name": "meeting",
        "description": (
            "Митинг: сбалансированное качество, диаризация, формат bullet_points"
        ),
        "builtin": True,
        "settings_patch": {
            "quality_profile": "balanced",
            "cleanup_profile": "strict",
            "translation_mode": "off",
            "realtime_preview_enabled": True,
            "auto_paste": False,
            "diarization_enabled": True,
            "summary_style": "bullet_points",
        },
    },
    "voice_memo": {
        "name": "voice_memo",
        "description": (
            "Голосовая заметка: максимальное качество, без диаризации, краткое резюме"
        ),
        "builtin": True,
        "settings_patch": {
            "quality_profile": "max",
            "cleanup_profile": "soft",
            "translation_mode": "off",
            "realtime_preview_enabled": True,
            "auto_paste": True,
            "diarization_enabled": False,
            "summary_style": "brief",
        },
    },
    "language_practice": {
        "name": "language_practice",
        "description": (
            "Изучение языка: перевод включён, режим обучения, двуязычный экспорт"
        ),
        "builtin": True,
        "settings_patch": {
            "quality_profile": "balanced",
            "cleanup_profile": "soft",
            "translation_mode": "bilingual_ru_es",
            "translate_and_paste": True,
            "realtime_preview_enabled": True,
            "auto_paste": True,
            "diarization_enabled": False,
            "language_learning_mode": True,
            "export_format": "bilingual",
        },
    },
    "podcast": {
        "name": "podcast",
        "description": (
            "Подкаст: максимальное качество, диаризация, подробное резюме, экспорт в Obsidian"
        ),
        "builtin": True,
        "settings_patch": {
            "quality_profile": "max",
            "cleanup_profile": "strict",
            "translation_mode": "off",
            "realtime_preview_enabled": False,
            "auto_paste": False,
            "diarization_enabled": True,
            "summary_style": "detailed",
            "obsidian_export_enabled": True,
        },
    },
}


class ConfigPresetsLibrary:
    """Библиотека конфигурационных пресетов с поддержкой кастомных пресетов.

    Встроенные пресеты: interview, meeting, voice_memo, language_practice, podcast.
    Кастомные пресеты сохраняются в {data_dir}/config_presets.json.

    Если передан settings_svc, handle_apply_config_preset атомарно сохраняет
    настройки через него (merge + save + after_save_hooks), аналогично
    apply_profile_preset в SettingsService.
    """

    def __init__(self, data_dir: str | Path, settings_svc: Any = None) -> None:
        self._data_dir = Path(data_dir)
        self._presets_path = self._data_dir / _PRESETS_FILE
        self._lock = threading.Lock()
        self._custom: dict[str, dict[str, Any]] = {}
        self._settings_svc = settings_svc
        self._load_error: IpcOperationalError | None = None
        self._load()

    # ------------------------------------------------------------------
    # Персистентность
    # ------------------------------------------------------------------

    def _load(self) -> None:
        """Загружает только целую коллекцию; при сбое запрещает последующие записи."""
        try:
            raw = self._presets_path.read_bytes()
        except FileNotFoundError:
            self._custom = {}
            self._load_error = None
            return
        except OSError:
            self._load_error = IpcOperationalError("Не удалось прочитать config_presets.json; запись запрещена")
            return
        try:
            loaded = json.loads(raw)
            if not isinstance(loaded, dict) or not isinstance(loaded.get("presets"), dict):
                raise ValueError("Неверный формат коллекции")
            custom = loaded["presets"]
            if any(not isinstance(preset, dict) or preset.get("name") != name
                   or not isinstance(preset.get("settings_patch"), dict)
                   for name, preset in custom.items()):
                raise ValueError("Неверный формат записи")
        except (ValueError, UnicodeError, RecursionError):
            self._load_error = IpcOperationalError("Повреждён config_presets.json; запись запрещена")
            from core.atomic_io import atomic_write_bytes
            backup = self._presets_path.with_suffix(".json.corrupt")
            try:
                if not backup.exists():
                    atomic_write_bytes(backup, raw)
            except OSError:
                logger.warning("Не удалось сохранить .corrupt-копию config_presets.json")
            return
        self._custom = custom
        self._load_error = None

    def _require_loaded(self) -> None:
        """Повторяет неудавшееся чтение: временная ошибка не требует рестарта."""
        if self._load_error is not None:
            self._load()
            if self._load_error is not None:
                raise self._load_error

    def _save(self, custom: dict[str, dict[str, Any]] | None = None) -> None:
        """Сохраняет кастомные пресеты в файл."""
        from core.atomic_io import atomic_write_text
        if self._load_error is not None:
            raise self._load_error
        self._data_dir.mkdir(parents=True, exist_ok=True)
        payload = {
            "version": _PRESET_FORMAT_VERSION,
            "presets": self._custom if custom is None else custom,
        }
        atomic_write_text(
            self._presets_path,
            json.dumps(payload, ensure_ascii=False, indent=2)
        )

    # ------------------------------------------------------------------
    # Публичный API
    # ------------------------------------------------------------------

    @staticmethod
    def get_built_in_presets() -> dict[str, dict[str, Any]]:
        """Возвращает словарь встроенных пресетов (копия)."""
        return deepcopy(_BUILTIN_PRESETS)

    def list_presets(self) -> list[dict[str, Any]]:
        """Возвращает список всех пресетов (встроенные + кастомные).

        Каждый элемент: {name, description, builtin, settings_patch}.
        """
        with self._lock:
            self._require_loaded()
            result: list[dict[str, Any]] = []
            for name, preset in _BUILTIN_PRESETS.items():
                result.append(deepcopy(preset))
            for name, preset in self._custom.items():
                result.append(deepcopy(preset))
            return result

    def apply_preset(self, name: str) -> dict[str, Any]:
        """Возвращает settings_patch для именованного пресета.

        Raises:
            KeyError: если пресет не найден.
        """
        name = self._validate_name(name)
        with self._lock:
            if name in _BUILTIN_PRESETS:
                return deepcopy(_BUILTIN_PRESETS[name]["settings_patch"])
            self._require_loaded()
            if name in self._custom:
                patch = self._custom[name]["settings_patch"]
                if not patch:
                    raise ValueError("settings_patch не может быть пустым")
                return deepcopy(patch)
            available = list(_BUILTIN_PRESETS.keys()) + list(self._custom.keys())
            raise KeyError(
                f"Пресет '{name}' не найден. Доступные: {', '.join(available)}"
            )

    def create_preset(
        self,
        name: str,
        description: str,
        settings_patch: dict[str, Any],
    ) -> dict[str, Any]:
        """Создаёт или обновляет кастомный пресет.

        Args:
            name: уникальное имя пресета (не может совпадать с именами встроенных).
            description: описание пресета.
            settings_patch: словарь настроек для применения.

        Returns:
            Созданный пресет.

        Raises:
            ValueError: если имя пустое, конфликтует с встроенным пресетом
                        или settings_patch не является словарём.
        """
        name = self._validate_name(name)
        if name in _BUILTIN_PRESETS:
            raise ValueError(
                f"Имя '{name}' зарезервировано встроенным пресетом. Выберите другое имя."
            )
        if not isinstance(settings_patch, dict):
            raise ValueError("settings_patch должен быть словарём")
        if not settings_patch:
            raise ValueError("settings_patch не может быть пустым")

        preset: dict[str, Any] = {
            "name": name,
            "description": str(description).strip(),
            "builtin": False,
            "created_at": datetime.now(timezone.utc).isoformat(),
            "settings_patch": deepcopy(settings_patch),
        }

        with self._lock:
            self._require_loaded()
            custom = {**self._custom, name: preset}
            self._save(custom)
            self._custom = custom

        logger.info("Пресет '%s' создан/обновлён", name)
        return deepcopy(preset)

    @staticmethod
    def _validate_name(name: str) -> str:
        """Не превращаем null/число/bool в имя другого пресета."""
        if not isinstance(name, str) or not name.strip():
            raise ValueError("Имя пресета должно быть непустой строкой")
        return name.strip()

    def export_preset(self, name: str) -> str:
        """Экспортирует пресет в JSON-строку для передачи/сохранения.

        Raises:
            KeyError: если пресет не найден.
        """
        name = self._validate_name(name)
        with self._lock:
            self._require_loaded()
            if name in _BUILTIN_PRESETS:
                preset = deepcopy(_BUILTIN_PRESETS[name])
            elif name in self._custom:
                preset = deepcopy(self._custom[name])
            else:
                available = list(_BUILTIN_PRESETS.keys()) + list(self._custom.keys())
                raise KeyError(
                    f"Пресет '{name}' не найден. Доступные: {', '.join(available)}"
                )

        envelope = {
            "format_version": _PRESET_FORMAT_VERSION,
            "exported_at": datetime.now(timezone.utc).isoformat(),
            "preset": preset,
        }
        return json.dumps(envelope, ensure_ascii=False, indent=2)

    def import_preset(self, json_str: str) -> dict[str, Any]:
        """Импортирует пресет из JSON-строки.

        Валидирует структуру и сохраняет как кастомный пресет.

        Returns:
            Импортированный пресет.

        Raises:
            ValueError: если JSON невалиден или структура некорректна.
        """
        try:
            envelope = json.loads(json_str)
        except json.JSONDecodeError as exc:
            raise ValueError(f"Невалидный JSON: {exc}") from exc

        if not isinstance(envelope, dict):
            raise ValueError("JSON должен содержать объект верхнего уровня")

        # Поддерживаем как envelope-формат ({format_version, preset}), так и прямой пресет
        if "preset" in envelope:
            preset_data = envelope["preset"]
        else:
            preset_data = envelope

        if not isinstance(preset_data, dict):
            raise ValueError("Данные пресета должны быть объектом")

        name = preset_data.get("name")
        name = self._validate_name(name)

        settings_patch = preset_data.get("settings_patch")
        if not isinstance(settings_patch, dict):
            raise ValueError("Поле 'settings_patch' обязательно и должно быть словарём")

        description = str(preset_data.get("description", "")).strip()

        return self.create_preset(
            name=name,
            description=description,
            settings_patch=settings_patch,
        )

    def delete_preset(self, name: str) -> bool:
        """Удаляет кастомный пресет.

        Returns:
            True если пресет был удалён, False если не найден.

        Raises:
            ValueError: если попытка удалить встроенный пресет.
        """
        name = self._validate_name(name)
        if name in _BUILTIN_PRESETS:
            raise ValueError(f"Встроенный пресет '{name}' нельзя удалить")

        with self._lock:
            self._require_loaded()
            if name not in self._custom:
                return False
            custom = dict(self._custom)
            del custom[name]
            self._save(custom)
            self._custom = custom

        logger.info("Пресет '%s' удалён", name)
        return True

    # ------------------------------------------------------------------
    # IPC handlers
    # ------------------------------------------------------------------

    def handle_list_config_presets(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC: список всех конфигурационных пресетов."""
        return {"presets": self.list_presets()}

    def handle_apply_config_preset(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC: атомарно применить пресет — merge patch в текущие настройки и сохранить.

        Если settings_svc доступен, мержит патч в текущие настройки, сохраняет через
        settings_svc.handle_set_settings (единый вызов, аналог apply_profile_preset).
        Без settings_svc возвращает только settings_patch (режим совместимости).

        Params:
            name (str): имя пресета.
        """
        name = self._validate_name(params.get("name", ""))
        if not name:
            raise ValueError("Параметр 'name' обязателен для apply_config_preset")
        # Поколение очистки берётся до чтения пресета: прочитанное до неё не пишется.
        purge_generation = (
            self._settings_svc.purge_generation() if self._settings_svc is not None else None)
        patch = self.apply_preset(name)

        if self._settings_svc is not None:
            # Атомарное применение: делегируем handle_set_settings, который
            # выполняет merge, save_settings, invalidate_cache и after_save_hooks.
            save_result = self._settings_svc.handle_set_settings(
                patch, purge_generation=purge_generation)
            logger.info("Пресет '%s' применён атомарно (%d ключей)", name, len(patch))
            return {
                "name": name,
                "settings_patch": patch,
                "applied": True,
                "saved": save_result,
            }

        # Режим без settings_svc: вернуть только патч (caller делает второй set_settings)
        logger.warning(
            "apply_config_preset '%s': settings_svc недоступен, возвращаем только patch",
            name,
        )
        return {"name": name, "settings_patch": patch, "applied": False}

    def handle_delete_config_preset(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC: удалить кастомный пресет.

        Params:
            name (str): имя пресета.
        """
        name = self._validate_name(params.get("name", ""))
        if not name:
            raise ValueError("Параметр 'name' обязателен для delete_config_preset")
        deleted = self.delete_preset(name)
        return {"name": name, "deleted": deleted}

    def handle_export_config_preset(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC: экспортировать пресет в JSON-строку.

        Params:
            name (str): имя пресета.
        """
        name = self._validate_name(params.get("name", ""))
        if not name:
            raise ValueError("Параметр 'name' обязателен для export_config_preset")
        json_str = self.export_preset(name)
        return {"name": name, "json": json_str}

    def handle_import_config_preset(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC: импортировать пресет из JSON-строки.

        Params:
            json (str): JSON-строка пресета (envelope или прямой объект).
        """
        json_str = params.get("json")
        if not json_str or not str(json_str).strip():
            raise ValueError("Параметр 'json' обязателен для import_config_preset")
        preset = self.import_preset(str(json_str))
        return {"preset": preset}

    def handle_create_config_preset(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC: создать кастомный пресет.

        Params:
            name (str): имя пресета.
            description (str): описание.
            settings_patch (dict): патч настроек.
        """
        name = self._validate_name(params.get("name", ""))
        description = str(params.get("description", "")).strip()
        settings_patch = params.get("settings_patch")

        if not name:
            raise ValueError("Параметр 'name' обязателен для create_config_preset")
        if not isinstance(settings_patch, dict):
            raise ValueError("Параметр 'settings_patch' обязателен и должен быть объектом")

        preset = self.create_preset(name=name, description=description, settings_patch=settings_patch)
        return {"preset": preset}
