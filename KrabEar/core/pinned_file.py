"""Открытие проверенного пути без перехода по симлинкам (TOCTOU-защита).

Типовой обработчик сначала делает `resolve()` и проверяет allowlist, а потом
открывает файл по пути ещё раз. Между проверкой и открытием можно подменить
последний компонент или каталог на пути симлинком и прочитать файл вне
проверенного места. `open_pinned_regular_file` обходит канонический путь от
корня с O_NOFOLLOW на каждом компоненте: подмена любого компонента
симлинком даёт ELOOP/ENOTDIR → ValueError.

Чего это НЕ гарантирует: идентичность inode с моментом проверки. Если внутри
проверенного пути файл заменили ОБЫЧНЫМ файлом (rename) или хардлинком на
другой inode, откроется новый файл — он лежит по тому же разрешённому пути.
Для такой подмены нужен доступ на запись в сам проверенный каталог
(data_dir/home), то есть защита только от ухода ЗА пределы allowlist.

Общий помощник для A07 (audio_analytics_service, #2329) и P2-02
(bulk_reprocess, 28.11).
"""

from __future__ import annotations

import errno
import os
import stat
from pathlib import Path


def open_pinned_regular_file(resolved: Path, *, label: str, max_bytes: int | None = None) -> int:
    """Открывает канонический путь на чтение и возвращает fd обычного файла.

    Args:
        resolved: уже канонический путь (resolve() снял симлинки на момент проверки).
        label: префикс сообщений об ошибках («audio analytics», «bulk_reprocess»).
        max_bytes: необязательный предел размера по fstat.

    Raises:
        ValueError: путь подменён симлинком после проверки, это не обычный файл
            (FIFO/каталог/устройство) или файл больше `max_bytes`.
        OSError: прочие ошибки открытия (FileNotFoundError, PermissionError, ...).

    O_NONBLOCK — чтобы FIFO не подвесил поток на open(); не-обычные файлы
    отклоняются по fstat. Вызывающий владеет fd и закрывает его ровно один раз.
    """
    nofollow = os.O_RDONLY | os.O_NOFOLLOW | getattr(os, "O_CLOEXEC", 0)
    dir_fd = os.open(resolved.anchor or os.sep, nofollow | os.O_DIRECTORY)
    try:
        try:
            for part in resolved.parts[1:-1]:
                child = os.open(part, nofollow | os.O_DIRECTORY, dir_fd=dir_fd)
                os.close(dir_fd)
                dir_fd = child
            fd = os.open(resolved.name, nofollow | os.O_NONBLOCK, dir_fd=dir_fd)
        except OSError as exc:
            if exc.errno in (errno.ELOOP, errno.ENOTDIR):
                raise ValueError(
                    f"{label}: путь {resolved!s} изменился после проверки (симлинк)"
                ) from exc
            raise
    finally:
        os.close(dir_fd)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise ValueError(f"{label}: {resolved!s} — не обычный файл")
        if max_bytes is not None and st.st_size > max_bytes:
            raise ValueError(
                f"{label}: файл {resolved!s} больше предела "
                f"{max_bytes // (1024 * 1024)} МБ"
            )
        return fd
    except BaseException:
        os.close(fd)
        raise
