"""K19 P2-03: повреждённая строка audit log не обрезает результат запроса (02.12.2026).

``get_audit_log`` читал файл целиком в UTF-8 и ловил только ``JSONDecodeError``:
- один битый байт (в том числе оборванный посреди символа хвост) прятал ВЕСЬ файл;
- строка с валидным не-объектом (``123``, ``[]``) уходила в результат, а при
  ``method_filter`` ``entry.get`` падал и обрывал чтение файла;
- слишком большое число или глубокая вложенность (``ValueError``/``RecursionError``)
  тоже обрывали файл.
Ответ при этом выглядел успешным. Контракт: пропускается только повреждённая строка,
о пропуске есть одно предупреждение без содержимого строки. Только tmp-каталоги.
"""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

PACKAGE_ROOT = Path(__file__).resolve().parents[1]
if str(PACKAGE_ROOT) not in sys.path:
    sys.path.insert(0, str(PACKAGE_ROOT))

from backend.audit_logger import AuditLogger

LOGGER_NAME = "KrabEar.Backend.AuditLogger"


def _line(method: str) -> bytes:
    return json.dumps({"method": method, "success": True}).encode("utf-8")


class DamagedAuditLinesTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self._tmp.name)
        self.audit = AuditLogger(data_dir=self.dir)

    def tearDown(self) -> None:
        self.audit.close()
        self._tmp.cleanup()

    def _write(self, *lines: bytes, date: str = "2026-12-01", tail: bytes = b"\n") -> None:
        (self.dir / f"audit_{date}.ndjson").write_bytes(b"\n".join(lines) + tail)

    def _methods(self, **kwargs) -> list[str]:
        return [e["method"] for e in self.audit.get_audit_log(**kwargs)]

    def _check_damaged(self, damaged: bytes) -> None:
        """Соседние записи возвращаются обе, с фильтром и без; пропуск виден в логе."""
        self._write(_line("a"), damaged, _line("b"))
        with self.assertLogs(LOGGER_NAME, level="WARNING"):
            self.assertEqual(self._methods(), ["b", "a"])
        with self.assertLogs(LOGGER_NAME, level="WARNING"):
            self.assertEqual(self._methods(method_filter="a"), ["a"])

    def test_number_line(self) -> None:
        self._check_damaged(b"123")

    def test_null_line(self) -> None:
        self._check_damaged(b"null")

    def test_list_line(self) -> None:
        self._check_damaged(b"[1, 2]")

    def test_string_line(self) -> None:
        self._check_damaged(b'"text"')

    def test_broken_json_line(self) -> None:
        self._check_damaged(b'{"method": ')

    def test_oversized_integer_line(self) -> None:
        self._check_damaged(b"9" * 5000)

    def test_deeply_nested_line(self) -> None:
        self._check_damaged(b"[" * 200_000)

    def test_invalid_utf8_line(self) -> None:
        self._check_damaged(b'{"method": "\xff"}')

    def test_tail_torn_inside_multibyte_character(self) -> None:
        torn = '{"method": "я'.encode("utf-8")[:-1]
        self._write(_line("a"), _line("b"), torn, tail=b"")
        with self.assertLogs(LOGGER_NAME, level="WARNING"):
            self.assertEqual(self._methods(), ["b", "a"])

    def test_older_files_still_follow_damaged_newer_file(self) -> None:
        self._write(_line("old"), date="2026-11-30")
        self._write(b"\xff\xfe", _line("new"))
        with self.assertLogs(LOGGER_NAME, level="WARNING"):
            self.assertEqual(self._methods(), ["new", "old"])

    def test_warning_reports_count_without_line_content(self) -> None:
        self._write(_line("a"), b'"SECRET-PAYLOAD"', b"\xff")
        with self.assertLogs(LOGGER_NAME, level="WARNING") as captured:
            self._methods()
        self.assertEqual([r.levelname for r in captured.records], ["WARNING"])
        message = captured.records[0].getMessage()
        self.assertTrue(message.endswith(": 2"), message)
        self.assertNotIn("SECRET-PAYLOAD", message)

    def test_healthy_log_is_silent_and_keeps_non_ascii(self) -> None:
        self.audit.log_request("метод", {"ключ": 1}, {"ok": True}, 1.0)
        self._write(_line("a") + b"\r", b"", date="2000-01-01")
        with self.assertNoLogs(LOGGER_NAME, level="WARNING"):
            self.assertEqual(self._methods(), ["метод", "a"])


if __name__ == "__main__":
    unittest.main()
