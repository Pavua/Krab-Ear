"""Интеграция транспорта "mlx" в STTRouter + валидатор настроек (W-A волны).

Без реальной библиотеки gigaam_mlx (py3.12 ubuntu-parity): адаптер MLX
конструируется лениво и не импортирует gigaam_mlx в __init__.
"""
import unittest
from unittest.mock import patch

from core.pipeline.stt_gigaam_mlx import GigaAMMLXAdapter
from core.stt_router import STTRouter


class _Settings:
    STT_GIGAAM_ENABLED = True
    STT_GIGAAM_MODE = "v3_e2e_rnnt"
    STT_GIGAAM_DEVICE = "cpu"
    STT_GIGAAM_TRANSPORT = "mlx"
    STT_GIGAAM_VENV_PYTHON = ""
    MLX_TRANSCRIBE_TIMEOUT_SEC = 120.0


class TestRouterMLXTransport(unittest.TestCase):
    def test_mlx_transport_returns_mlx_adapter(self):
        router = STTRouter(_Settings())
        adapter = router.get_gigaam_adapter()
        self.assertIsInstance(adapter, GigaAMMLXAdapter)
        # Кеш: повторный вызов возвращает тот же экземпляр.
        self.assertIs(router.get_gigaam_adapter(), adapter)

    def test_transport_change_recreates_adapter(self):
        settings = _Settings()
        router = STTRouter(settings)
        mlx_adapter = router.get_gigaam_adapter()
        self.assertIsInstance(mlx_adapter, GigaAMMLXAdapter)
        # subprocess → PyTorch-класс (или None при недоступном стеке),
        # но точно НЕ прежний MLX-экземпляр: fingerprint включает transport.
        settings.STT_GIGAAM_TRANSPORT = "subprocess"
        other = router.get_gigaam_adapter()
        self.assertIsNot(other, mlx_adapter)

    # --- K18 / STT-05: MLX_TRANSCRIBE_TIMEOUT_SEC входит в fingerprint кеша ---

    def test_watchdog_timeout_is_passed_to_adapter(self):
        settings = _Settings()
        settings.MLX_TRANSCRIBE_TIMEOUT_SEC = 77.0
        adapter = STTRouter(settings).get_gigaam_adapter()
        self.assertEqual(adapter._watchdog_timeout_sec, 77.0)

    def test_timeout_change_recreates_adapter_and_closes_old(self):
        settings = _Settings()
        router = STTRouter(settings)
        with patch.object(
            GigaAMMLXAdapter, "close", autospec=True, return_value=True
        ) as close_mock:
            first = router.get_gigaam_adapter()
            self.assertEqual(first._watchdog_timeout_sec, 120.0)
            settings.MLX_TRANSCRIBE_TIMEOUT_SEC = 240.0
            second = router.get_gigaam_adapter()
        self.assertIsNot(second, first)
        self.assertEqual(second._watchdog_timeout_sec, 240.0)
        close_mock.assert_called_once_with(first)

    def test_same_timeout_keeps_cached_adapter(self):
        settings = _Settings()
        router = STTRouter(settings)
        first = router.get_gigaam_adapter()
        settings.MLX_TRANSCRIBE_TIMEOUT_SEC = 120  # int == float: тот же fingerprint
        self.assertIs(router.get_gigaam_adapter(), first)

    def test_nan_timeout_falls_back_and_is_cache_stable(self):
        """NaN != NaN: без нормализации адаптер пересоздавался бы на каждый вызов."""
        settings = _Settings()
        settings.MLX_TRANSCRIBE_TIMEOUT_SEC = float("nan")
        router = STTRouter(settings)
        first = router.get_gigaam_adapter()
        self.assertEqual(first._watchdog_timeout_sec, 120.0)
        self.assertIs(router.get_gigaam_adapter(), first)

    def test_garbage_timeout_falls_back_to_default(self):
        settings = _Settings()
        settings.MLX_TRANSCRIBE_TIMEOUT_SEC = "не число"
        adapter = STTRouter(settings).get_gigaam_adapter()
        self.assertEqual(adapter._watchdog_timeout_sec, 120.0)

    def test_timeout_not_part_of_fingerprint_for_non_mlx_transport(self):
        """Для subprocess-транспорта таймаут MLX не должен пересоздавать адаптер."""
        settings = _Settings()
        settings.STT_GIGAAM_TRANSPORT = "subprocess"
        router = STTRouter(settings)
        with patch("core.pipeline.stt_gigaam.GigaAMAdapter") as adapter_cls:
            first = router.get_gigaam_adapter()
            settings.MLX_TRANSCRIBE_TIMEOUT_SEC = 999.0
            self.assertIs(router.get_gigaam_adapter(), first)
            self.assertEqual(adapter_cls.call_count, 1)

    def test_invalid_mode_degrades_to_none(self):
        settings = _Settings()
        settings.STT_GIGAAM_MODE = "no-such-mode"
        router = STTRouter(settings)
        self.assertIsNone(router.get_gigaam_adapter())

    def test_disabled_returns_none(self):
        settings = _Settings()
        settings.STT_GIGAAM_ENABLED = False
        router = STTRouter(settings)
        self.assertIsNone(router.get_gigaam_adapter())


class TestValidatorTransportEnum(unittest.TestCase):
    def test_mlx_accepted_and_garbage_fixed(self):
        from backend.settings_validator import _ENUM_FIELDS

        allowed = _ENUM_FIELDS["stt_gigaam_transport"]
        self.assertIn("mlx", allowed)
        self.assertIn("subprocess", allowed)
        # Первый элемент — безопасный дефолт при повреждённой настройке.
        self.assertEqual(allowed[0], "subprocess")

    def test_default_settings_have_transport_key(self):
        from core.config import DEFAULT_SETTINGS

        self.assertEqual(DEFAULT_SETTINGS.get("stt_gigaam_transport"), "subprocess")


if __name__ == "__main__":
    unittest.main(verbosity=2)
