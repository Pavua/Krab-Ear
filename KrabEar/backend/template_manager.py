"""TemplateManager — управление текстовыми шаблонами быстрой вставки.

Позволяет хранить именованные шаблоны с поддержкой переменных {variable}.
Шаблоны сохраняются в {data_dir}/templates.json.
"""

from __future__ import annotations

import json
import logging
import os
import re
import threading
from pathlib import Path
from typing import Any

from backend.ipc_errors import IpcOperationalError

_log = logging.getLogger(__name__)

# Лимиты для защиты от раздувания данных
MAX_TEMPLATES = 200
MAX_TEMPLATE_NAME_LEN = 200
MAX_TEMPLATE_TEXT_LEN = 10_000

# Встроенные шаблоны (доступны всегда, можно переопределить)
_BUILTIN_TEMPLATES: list[dict[str, Any]] = [
    {
        "name": "greeting_ru",
        "text": "Здравствуйте, {name}! Рады вас приветствовать.",
        "category": "greeting",
        "builtin": True,
    },
    {
        "name": "farewell_ru",
        "text": "До свидания, {name}! Хорошего дня.",
        "category": "farewell",
        "builtin": True,
    },
    {
        "name": "email_signature",
        "text": "С уважением,\n{sender_name}\n{sender_title}",
        "category": "email",
        "builtin": True,
    },
]


class TemplateManager:
    """Управляет текстовыми шаблонами быстрой вставки.

    Шаблоны хранятся в {data_dir}/templates.json как список объектов.
    Поддерживает переменную подстановку вида {variable_name}.
    """

    def __init__(self, data_dir: Path | str) -> None:
        self._data_dir = Path(data_dir)
        self._file = self._data_dir / "templates.json"
        self._lock = threading.Lock()
        self._data_dir.mkdir(parents=True, exist_ok=True)

    # ------------------------------------------------------------------
    # Внутренние хелперы
    # ------------------------------------------------------------------

    def _load(self, *, for_write: bool = False) -> list[dict[str, Any]]:
        """Загружает шаблоны из файла. Возвращает объединение builtin + user."""
        return self._load_with_status(for_write=for_write)[0]

    def _load_with_status(self, *, for_write: bool = False) -> tuple[list[dict[str, Any]], bool]:
        """Возвращает список и признак неполного чтения одного снимка."""
        user_templates: list[dict[str, Any]] = []
        incomplete = False
        try:
            raw = self._file.read_text(encoding="utf-8")
            data = json.loads(raw)
            if not isinstance(data, list):
                raise ValueError("Неверный формат шаблонов")
            if for_write and any(not isinstance(t, dict) for t in data):
                raise ValueError("Неверный формат шаблона")
            if for_write and any(not isinstance(t.get("name"), str) for t in data):
                raise ValueError("Неверное имя сохранённого шаблона")
            if for_write and any(t.get("builtin", False) for t in data):
                raise ValueError("В пользовательском файле найден встроенный шаблон")
            incomplete = any(not isinstance(t, dict) for t in data)
            user_templates = [t for t in data if isinstance(t, dict)]
            if not for_write:
                incomplete = incomplete or any(
                    not isinstance(t.get("name"), str) for t in user_templates
                )
                user_templates = [
                    t for t in user_templates if isinstance(t.get("name"), str)
                ]
        except FileNotFoundError as exc:
            try:
                self._file.lstat()
            except FileNotFoundError:
                pass  # Первый запуск: записи в каталоге нет.
            except OSError as stat_exc:
                if for_write:
                    raise IpcOperationalError(
                        "Не удалось проверить шаблоны; изменение отменено"
                    ) from stat_exc
                _log.warning("Не удалось проверить templates.json; показаны встроенные шаблоны")
                incomplete = True
            else:
                if for_write:
                    raise IpcOperationalError(
                        "Не удалось прочитать шаблоны; изменение отменено"
                    ) from exc
                _log.warning("Не удалось прочитать templates.json; показаны встроенные шаблоны")
                incomplete = True
        except (OSError, ValueError, UnicodeError, RecursionError) as exc:
            if for_write:
                raise IpcOperationalError(
                    "Не удалось прочитать шаблоны; изменение отменено"
                ) from exc
            _log.warning("Не удалось прочитать templates.json; показаны встроенные шаблоны")
            incomplete = True

        # Builtin-шаблоны добавляются только если нет пользовательского с тем же именем
        user_names = {t.get("name") for t in user_templates}
        result = list(user_templates)
        for bt in _BUILTIN_TEMPLATES:
            if bt["name"] not in user_names:
                result.append(dict(bt))
        return result, incomplete

    def _save_user(self, templates: list[dict[str, Any]]) -> None:
        """Сохраняет только пользовательские (не builtin) шаблоны атомарно.

        W24 (LOW, data-loss): direct write_text truncates the file before writing;
        a crash or disk-full mid-write would produce a corrupt/empty JSON file that
        _load() cannot parse, silently discarding all user templates.
        Atomic pattern: write to sibling .tmp → fsync → os.replace (rename).
        """
        user_only = [t for t in templates if not t.get("builtin", False)]
        content = json.dumps(user_only, ensure_ascii=False, indent=2)
        tmp = self._file.with_suffix(".json.tmp")
        try:
            with open(tmp, "w", encoding="utf-8") as fh:
                fh.write(content)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, self._file)
        except Exception:
            tmp.unlink(missing_ok=True)
            raise

    # ------------------------------------------------------------------
    # Публичный API
    # ------------------------------------------------------------------

    def get_templates(self) -> list[dict[str, Any]]:
        """Возвращает все шаблоны (builtin + пользовательские)."""
        with self._lock:
            return self._load()

    def add_template(
        self,
        name: str,
        text: str,
        category: str = "general",
    ) -> dict[str, Any]:
        """Добавляет или обновляет шаблон.

        Args:
            name: Уникальное имя шаблона (латиница/цифры/подчёркивание).
            text: Текст шаблона. Поддерживает {variable} подстановку.
            category: Категория шаблона (greeting, farewell, email, general и т.д.).

        Returns:
            Созданный/обновлённый объект шаблона.
        """
        name = name.strip()
        text = text.strip()
        category = category.strip() or "general"

        if not name:
            raise ValueError("Имя шаблона не может быть пустым")
        if not text:
            raise ValueError("Текст шаблона не может быть пустым")
        if not re.match(r"^[\w\-]+$", name):
            raise ValueError(f"Имя шаблона содержит недопустимые символы: {name!r}")
        if len(name) > MAX_TEMPLATE_NAME_LEN:
            raise ValueError(
                f"Имя шаблона слишком длинное: {len(name)} > {MAX_TEMPLATE_NAME_LEN} символов"
            )
        if len(text) > MAX_TEMPLATE_TEXT_LEN:
            raise ValueError(
                f"Текст шаблона слишком длинный: {len(text)} > {MAX_TEMPLATE_TEXT_LEN} символов"
            )

        template: dict[str, Any] = {
            "name": name,
            "text": text,
            "category": category,
            "builtin": False,
        }

        with self._lock:
            templates = self._load(for_write=True)
            # Заменяем существующий или добавляем новый
            updated = False
            for i, t in enumerate(templates):
                if t.get("name") == name:
                    templates[i] = template
                    updated = True
                    break
            if not updated:
                # Проверяем лимит только при добавлении нового шаблона
                user_count = sum(1 for t in templates if not t.get("builtin", False))
                if user_count >= MAX_TEMPLATES:
                    raise ValueError(
                        f"Превышен лимит пользовательских шаблонов: максимум {MAX_TEMPLATES}"
                    )
                templates.append(template)
            self._save_user(templates)
            _log.debug("Шаблон %r %s", name, "обновлён" if updated else "добавлен")
            return dict(template)

    def remove_template(self, name: str) -> bool:
        """Удаляет шаблон по имени.

        Args:
            name: Имя шаблона для удаления.

        Returns:
            True если шаблон найден и удалён, False если не найден.
        """
        name = name.strip()
        with self._lock:
            templates = self._load(for_write=True)
            before = len(templates)
            templates = [t for t in templates if t.get("name") != name]
            if len(templates) == before:
                return False
            self._save_user(templates)
            _log.debug("Шаблон %r удалён", name)
            return True

    def purge_all(self) -> bool:
        """Полностью удаляет ВСЕ пользовательские шаблоны (privacy-purge / wipe-all).

        W1771 GAP-2: пользовательские шаблоны хранят свободный текст ``text``
        без какой-либо фильтрации — email-подписи с реальными именами/телефонами,
        приветствия с {name}-плейсхолдерами вокруг настоящих имён. Это PII, и
        templates.json обязан исчезать при полной очистке данных (ранее файл был
        ошибочно в allowlist как «app config»). Встроенные (builtin) шаблоны при
        этом не теряются — они зашиты в коде и снова появятся при следующем
        ``_load()``; на диске удаляется только пользовательский слой.

        Удаляет файл templates.json под ``_lock`` (in-memory-кэша у менеджера нет —
        он читает с диска при каждом обращении, так что отдельно «очищать RAM»
        не требуется). Вызывается ТОЛЬКО из handle_purge_all_data. Идемпотентен.

        Returns:
            True если файл существовал и был удалён, False если его не было.
        """
        with self._lock:
            existed = self._file.exists()
            self._file.unlink(missing_ok=True)
            if existed:
                _log.info("purge_all: templates.json удалён (privacy-purge)")
            return existed

    def apply_template(
        self,
        name: str,
        variables: dict[str, str] | None = None,
    ) -> str:
        """Применяет шаблон с подстановкой переменных.

        Args:
            name: Имя шаблона.
            variables: Словарь переменных для подстановки {key} → value.

        Returns:
            Готовый текст с подставленными переменными.

        Raises:
            KeyError: Если шаблон с таким именем не найден.
        """
        with self._lock:
            templates = self._load()

        target: dict[str, Any] | None = None
        for t in templates:
            if t.get("name") == name:
                target = t
                break
        if target is None:
            raise KeyError(f"Шаблон не найден: {name!r}")

        text: str = target["text"]
        if variables:
            text = re.sub(
                r'\{(\w+)\}',
                lambda m: str(variables[m.group(1)]) if m.group(1) in variables else m.group(0),
                text,
            )
        return text

    # ------------------------------------------------------------------
    # IPC handlers
    # ------------------------------------------------------------------

    def handle_get_templates(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC: возвращает список всех шаблонов."""
        with self._lock:
            templates, incomplete = self._load_with_status()
        result: dict[str, Any] = {"templates": templates}
        if incomplete:
            result["templates_incomplete"] = True
        return result

    def handle_add_template(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC: добавляет или обновляет шаблон."""
        name = params.get("name", "")
        if not isinstance(name, str):
            raise ValueError("Имя шаблона должно быть строкой")
        name = name.strip()
        text = str(params.get("text", "")).strip()
        category = str(params.get("category", "general")).strip()
        template = self.add_template(name=name, text=text, category=category)
        return {"template": template}

    def handle_remove_template(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC: удаляет шаблон по имени."""
        name = str(params.get("name", "")).strip()
        removed = self.remove_template(name)
        return {"removed": removed, "name": name}

    def handle_apply_template(self, params: dict[str, Any]) -> dict[str, Any]:
        """IPC: применяет шаблон с переменными."""
        name = str(params.get("name", "")).strip()
        variables = params.get("variables") or {}
        if not isinstance(variables, dict):
            variables = {}
        text = self.apply_template(name=name, variables=variables)
        return {"text": text, "name": name}
