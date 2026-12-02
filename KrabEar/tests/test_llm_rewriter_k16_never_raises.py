"""K16-11: LLMRewriter никогда не поднимает исключение из HTTP-слоя.

`requests` кодирует значения заголовков в latin-1: ключ LM Studio с кириллицей
или «умной» кавычкой даёт UnicodeEncodeError (НЕ RequestException). Раньше он
уходил из rewrite()/fix_punctuation_only()/_summarize_studio() в
engine.transcribe, и диктовка возвращалась пустой. Теперь любое исключение
POST нормализуется в ConnectionError -> fallback_reason=connection_error +
record_failure (и освобождение пробы).

Без сети; HTTP-слой подменён. Имя файла с префиксом `test_llm_rewriter_`.
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

PROJECT_ROOT = Path(__file__).resolve().parents[1]
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend.llm_rewriter import LLMRewriter  # noqa: E402

_EXCEPTIONS = (
    UnicodeEncodeError("latin-1", "ключ", 0, 1, "ordinal not in range(256)"),
    RuntimeError("boom"),
    OSError("x"),
)

_TEXT = "это достаточно длинный текст для правки рерайтером"


def _make_rewriter(exc: BaseException) -> LLMRewriter:
    rw = LLMRewriter(
        base_url="http://127.0.0.1:1/v1",
        api_key="",
        model="test-model",
        circuit_fail_threshold=3,
        circuit_initial_reset_sec=60,
    )
    rw._session.post = MagicMock(side_effect=exc)
    return rw


class NeverRaisesTest(unittest.TestCase):
    def test_rewrite_normalizes_exceptions(self):
        for exc in _EXCEPTIONS:
            with self.subTest(exc=type(exc).__name__):
                rw = _make_rewriter(exc)
                result = rw.rewrite(_TEXT)
                self.assertFalse(result.ok)
                self.assertEqual(result.fallback_reason, "connection_error")
                self.assertGreaterEqual(rw._circuit._consecutive_failures, 1)
                self.assertIn(type(exc).__name__, rw._last_error or "")

    def test_fix_punctuation_only_normalizes_exceptions(self):
        for exc in _EXCEPTIONS:
            with self.subTest(exc=type(exc).__name__):
                rw = _make_rewriter(exc)
                self.assertIsNone(rw.fix_punctuation_only(_TEXT))
                self.assertGreaterEqual(rw._circuit._consecutive_failures, 1)

    def test_summarize_studio_normalizes_exceptions(self):
        for exc in _EXCEPTIONS:
            with self.subTest(exc=type(exc).__name__):
                rw = _make_rewriter(exc)
                with patch(
                    "backend.lm_studio_lifecycle.probe_loaded_chat_models",
                    return_value=None,
                ):
                    result = rw._summarize_studio(_TEXT)
                self.assertFalse(result.ok)
                self.assertEqual(result.fallback_reason, "connection_error")
                self.assertGreaterEqual(rw._circuit._consecutive_failures, 1)

    def test_rewrite_503_retry_exception_is_normalized(self):
        rw = LLMRewriter(
            base_url="http://127.0.0.1:1/v1", api_key="", model="m",
            circuit_fail_threshold=3, circuit_initial_reset_sec=60,
        )
        busy = MagicMock()
        busy.status_code = 503
        busy.text = "loading"
        rw._session.post = MagicMock(side_effect=[busy, _EXCEPTIONS[0]])
        rw._shutdown_event = MagicMock()
        rw._shutdown_event.wait.return_value = False  # без реального ожидания 10 с
        result = rw.rewrite(_TEXT)
        self.assertFalse(result.ok)
        self.assertEqual(result.fallback_reason, "connection_error")

    def test_real_requests_stack_unicode_header_does_not_raise(self):
        """Контроль на настоящем requests: ключ с кириллицей, закрытый порт."""
        rw = LLMRewriter(
            base_url="http://127.0.0.1:9/v1", api_key="ключ-с-кириллицей", model="m",
            timeout_sec=2.0, circuit_fail_threshold=3, circuit_initial_reset_sec=60,
        )
        result = rw.rewrite(_TEXT)
        self.assertFalse(result.ok)
        self.assertEqual(result.fallback_reason, "connection_error")
        self.assertIsNone(rw.fix_punctuation_only(_TEXT))

    def test_half_open_probe_released_after_exception(self):
        rw = _make_rewriter(RuntimeError("boom"))
        rw._circuit.record_failure()
        rw._circuit.record_failure()
        rw._circuit.record_failure()  # OPEN
        rw._circuit._current_reset_sec = 0
        result = rw.rewrite(_TEXT)  # проба HALF_OPEN -> исключение -> failure
        self.assertEqual(result.fallback_reason, "connection_error")
        self.assertEqual(rw._circuit.state, "open")
        self.assertFalse(rw._circuit._half_open_probe_in_flight)


if __name__ == "__main__":
    unittest.main()
