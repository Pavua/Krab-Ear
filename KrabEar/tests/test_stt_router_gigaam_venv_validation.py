"""Tests for STTRouter.get_gigaam_adapter() STT_GIGAAM_VENV_PYTHON path validation.

Fix D1 (MED): validate STT_GIGAAM_VENV_PYTHON before passing to subprocess.Popen
to prevent arbitrary binary execution when a rogue IPC client or malicious
settings.json sets the value to a non-Python binary (e.g. /usr/bin/curl).

Rules validated:
  1. The lexical (absolute, non-symlink-followed) path must be inside the user's
     home directory.  We use Path.absolute() rather than Path.resolve() because
     venv Python binaries are often symlinks into Homebrew Cellar -- resolving
     them would incorrectly reject all venv pythons on macOS.
  2. The filename (basename) must be a known Python interpreter name.
  3. Empty / whitespace-only values -> None (no adapter) -- pre-existing behaviour.
"""

from __future__ import annotations

import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

_HERE = os.path.dirname(os.path.abspath(__file__))
_PROJECT_ROOT = os.path.dirname(_HERE)
if _PROJECT_ROOT not in sys.path:
    sys.path.insert(0, _PROJECT_ROOT)

from core.stt_router import STTRouter  # noqa: E402


# Helpers ------------------------------------------------------------------

_HOME = str(Path.home().absolute())


def _home_path(*parts: str) -> str:
    """Build an absolute path under the user's home directory."""
    return str(Path(_HOME, *parts))


# ---------------------------------------------------------------------------
# _validate_gigaam_venv_python is a @staticmethod -- test it directly.
# ---------------------------------------------------------------------------

class TestValidateGigaamVenvPython(unittest.TestCase):
    """Unit tests for STTRouter._validate_gigaam_venv_python."""

    def _call(self, path: str):
        return STTRouter._validate_gigaam_venv_python(path)

    # --- Accepted cases ---

    def test_python3_inside_home_accepted(self):
        path = _home_path(".venv_krab_ear_gigaam", "bin", "python3")
        result = self._call(path)
        self.assertIsNotNone(result, f"Expected acceptance for path inside home: {path}")

    def test_python_basename_inside_home_accepted(self):
        path = _home_path("venv", "bin", "python")
        self.assertIsNotNone(self._call(path))

    def test_python312_basename_inside_home_accepted(self):
        path = _home_path(".venvs", "py312", "bin", "python3.12")
        self.assertIsNotNone(self._call(path))

    def test_python311_basename_inside_home_accepted(self):
        path = _home_path("venv", "bin", "python3.11")
        self.assertIsNotNone(self._call(path))

    def test_python310_basename_inside_home_accepted(self):
        path = _home_path("bin", "python3.10")
        self.assertIsNotNone(self._call(path))

    def test_returns_string(self):
        """Return value must be str, not Path or None for valid input."""
        path = _home_path(".venv_krab_ear_gigaam", "bin", "python3")
        result = self._call(path)
        self.assertIsInstance(result, str)

    def test_returned_path_is_absolute(self):
        path = _home_path(".venv_krab_ear_gigaam", "bin", "python3")
        result = self._call(path)
        self.assertIsNotNone(result)
        self.assertTrue(os.path.isabs(result), f"Expected absolute path, got: {result}")

    # --- Rejected cases: wrong basename ---

    def test_curl_rejected(self):
        path = "/usr/bin/curl"
        self.assertIsNone(self._call(path))

    def test_bash_inside_home_rejected(self):
        """Even inside home, a non-Python binary is rejected."""
        path = _home_path("bin", "bash")
        self.assertIsNone(self._call(path))

    def test_arbitrary_script_inside_home_rejected(self):
        path = _home_path(".local", "bin", "malicious.sh")
        self.assertIsNone(self._call(path))

    def test_python_with_extra_suffix_rejected(self):
        """'python3.12.exe' is not in the allowed set."""
        path = _home_path("bin", "python3.12.exe")
        self.assertIsNone(self._call(path))

    def test_wget_inside_home_rejected(self):
        path = _home_path("bin", "wget")
        self.assertIsNone(self._call(path))

    # --- Rejected cases: outside home ---

    def test_system_python_rejected(self):
        """System /usr/bin/python3 is outside home."""
        self.assertIsNone(self._call("/usr/bin/python3"))

    def test_opt_homebrew_python_rejected(self):
        """/opt/homebrew/bin/python3 is outside home."""
        self.assertIsNone(self._call("/opt/homebrew/bin/python3"))

    def test_tmp_python_rejected(self):
        """/tmp/python3 is outside home."""
        self.assertIsNone(self._call("/tmp/python3"))

    def test_sibling_prefix_attack_rejected(self):
        """Classic sibling-prefix attack: /home/user_evil vs /home/user.

        A path whose string starts with _HOME but is NOT a subdirectory
        must be rejected.
        """
        # e.g. /Users/pablito_evil/bin/python3 — starts with /Users/pablito
        # but is NOT relative to /Users/pablito.
        evil_path = _HOME + "_evil" + "/bin/python3"
        result = self._call(evil_path)
        self.assertIsNone(result, f"Sibling-prefix path should be rejected: {evil_path}")

    # --- Edge cases ---

    def test_empty_string_does_not_crash(self):
        # Even if resolved cwd is inside home, basename '' is not in valid set.
        result = self._call("")
        self.assertIsNone(result)

    def test_relative_path_rejected_regardless_of_cwd(self):
        """Не-абсолютный ввод отвергается: иначе итог зависит от cwd (K18/STT-08)."""
        home_cwd = _HOME
        old_cwd = os.getcwd()
        try:
            os.chdir(home_cwd)
            self.assertIsNone(self._call("python3"))
            self.assertIsNone(self._call("venv/bin/python3"))
            self.assertIsNone(self._call("./venv/bin/python3"))
        finally:
            os.chdir(old_cwd)

    def test_tilde_prefix_rejected(self):
        """'~' не раскрывается — строка не абсолютна, значит отвергается."""
        self.assertIsNone(self._call("~/.venv_krab_ear_gigaam/bin/python3"))

    def test_nul_byte_rejected(self):
        self.assertIsNone(self._call(_home_path("venv", "bin", "python3\x00x")))

    def test_non_string_rejected(self):
        self.assertIsNone(self._call(None))  # type: ignore[arg-type]
        self.assertIsNone(self._call(123))  # type: ignore[arg-type]

    # --- K18 / STT-08: обход через '..' (Path.absolute() не схлопывает) ---

    def test_dotdot_escape_from_home_rejected(self):
        """~/../../tmp/evil/python3 лексически «внутри home», фактически нет."""
        path = _home_path("..", "..", "tmp", "evil", "python3")
        self.assertIsNone(self._call(path), path)

    def test_dotdot_in_middle_rejected(self):
        path = _home_path("venv", "..", "..", "..", "tmp", "python3")
        self.assertIsNone(self._call(path), path)

    def test_dotdot_that_stays_inside_home_also_rejected(self):
        """Даже «безобидный» '..' внутри home отвергаем: канонический ввод без '..'."""
        path = _home_path("a", "..", "venv", "bin", "python3")
        self.assertIsNone(self._call(path), path)

    def test_dotdot_before_basename_rejected(self):
        path = _home_path("venv", "bin", "..", "bin", "python3")
        self.assertIsNone(self._call(path), path)

    def test_dotdot_as_last_component_rejected(self):
        path = _home_path("venv", "bin", "python3", "..")
        self.assertIsNone(self._call(path), path)

    def test_dotdot_at_start_of_absolute_path_rejected(self):
        """/../tmp/x/python3 тоже отвергается (вне home и с '..')."""
        self.assertIsNone(self._call("/../tmp/evil/python3"))

    def test_dotdot_from_absolute_outside_back_into_home_rejected(self):
        """/tmp/../Users/<me>/venv/bin/python3: лексически вне home, плюс '..'."""
        path = "/tmp/.." + _HOME + "/venv/bin/python3"
        self.assertIsNone(self._call(path), path)

    def test_dotdot_dir_name_lookalike_accepted(self):
        """Каталог '..venv' или 'a..b' — НЕ компонент '..': легитимно, принимаем."""
        self.assertIsNotNone(self._call(_home_path("..venv", "bin", "python3")))
        self.assertIsNotNone(self._call(_home_path("a..b", "bin", "python3")))

    def test_redundant_slashes_and_dot_components_still_accepted(self):
        """'.' и '//' pathlib схлопывает лексически безопасно — легитимный ввод проходит."""
        path = _HOME + "//.venv_krab_ear_gigaam/./bin/python3"
        result = self._call(path)
        self.assertEqual(result, _home_path(".venv_krab_ear_gigaam", "bin", "python3"))

    # --- Симлинки: политика лексическая (resolve() не вводим) ---

    def test_symlink_leaf_pointing_outside_home_accepted(self):
        """Легитимная раскладка Homebrew: ~/venv/bin/python3 -> /opt/homebrew/...

        Лексический путь внутри HOME — принимается и возвращается как есть,
        без разыменования (resolve() сломал бы именно этот случай).
        """
        with tempfile.TemporaryDirectory() as home_d, tempfile.TemporaryDirectory() as out_d:
            home = Path(home_d).resolve()
            target = Path(out_d).resolve() / "python3.12"
            target.write_text("#!/bin/sh\n")
            bindir = home / "venv" / "bin"
            bindir.mkdir(parents=True)
            link = bindir / "python3"
            link.symlink_to(target)
            with patch("pathlib.Path.home", return_value=home):
                result = STTRouter._validate_gigaam_venv_python(str(link))
            self.assertEqual(result, str(link))

    def test_symlink_inside_home_to_inside_home_accepted(self):
        with tempfile.TemporaryDirectory() as home_d:
            home = Path(home_d).resolve()
            real = home / "real" / "bin"
            real.mkdir(parents=True)
            (real / "python3").write_text("#!/bin/sh\n")
            (home / "venv").symlink_to(home / "real")
            path = home / "venv" / "bin" / "python3"
            with patch("pathlib.Path.home", return_value=home):
                self.assertEqual(
                    STTRouter._validate_gigaam_venv_python(str(path)), str(path)
                )

    def test_dotdot_rejected_even_when_file_exists_via_symlink(self):
        """Реальный побег: файл вне home существует, путь с '..' всё равно отвергается."""
        with tempfile.TemporaryDirectory() as root_d:
            root = Path(root_d).resolve()
            home = root / "home" / "user"
            home.mkdir(parents=True)
            evil = root / "evil"
            evil.mkdir()
            (evil / "python3").write_text("#!/bin/sh\n")
            escaping = home / ".." / ".." / "evil" / "python3"
            self.assertTrue(escaping.exists())  # ОС разыменует '..' именно туда
            with patch("pathlib.Path.home", return_value=home):
                self.assertIsNone(STTRouter._validate_gigaam_venv_python(str(escaping)))


# ---------------------------------------------------------------------------
# Integration: get_gigaam_adapter() rejects bad venv_python and returns None
# ---------------------------------------------------------------------------

class _FakeSettings:
    STT_GIGAAM_ENABLED: bool = True
    STT_GIGAAM_MODE: str = "rnnt"
    STT_GIGAAM_DEVICE: str = "cpu"
    STT_GIGAAM_TRANSPORT: str = "subprocess"
    STT_GIGAAM_VENV_PYTHON: str = ""


def _make_settings(**overrides) -> _FakeSettings:
    s = _FakeSettings()
    for k, v in overrides.items():
        setattr(s, k, v)
    return s


class TestGetGigaamAdapterVenvValidation(unittest.TestCase):
    """Integration: get_gigaam_adapter() rejects invalid STT_GIGAAM_VENV_PYTHON."""

    def _router(self, venv_python: str) -> STTRouter:
        return STTRouter(_make_settings(STT_GIGAAM_VENV_PYTHON=venv_python))

    def test_curl_returns_none(self):
        """/usr/bin/curl must be rejected -- adapter is None."""
        router = self._router("/usr/bin/curl")
        result = router.get_gigaam_adapter()
        self.assertIsNone(result)

    def test_system_python3_returns_none(self):
        """/usr/bin/python3 (outside home) must be rejected."""
        router = self._router("/usr/bin/python3")
        result = router.get_gigaam_adapter()
        self.assertIsNone(result)

    def test_opt_homebrew_python_returns_none(self):
        """Homebrew python outside home must be rejected."""
        router = self._router("/opt/homebrew/bin/python3")
        result = router.get_gigaam_adapter()
        self.assertIsNone(result)

    def test_valid_home_path_passes_validation(self):
        """A valid home-relative python3 path passes the validation layer.

        We verify this independently of whether GigaAMAdapter is importable.
        """
        valid_path = _home_path(".venv_krab_ear_gigaam", "bin", "python3")
        validated = STTRouter._validate_gigaam_venv_python(valid_path)
        self.assertIsNotNone(
            validated,
            f"Valid home-relative python3 path should pass validation: {valid_path}",
        )

    def test_dotdot_traversal_returns_none_and_does_not_construct_adapter(self):
        """K18/STT-08: ~/../../tmp/evil/python3 не доходит до GigaAMAdapter/Popen."""
        evil = _home_path("..", "..", "tmp", "evil", "python3")
        router = self._router(evil)
        with patch("core.pipeline.stt_gigaam.GigaAMAdapter") as adapter_cls:
            result = router.get_gigaam_adapter()
        self.assertIsNone(result)
        adapter_cls.assert_not_called()

    def test_dotdot_hot_reload_drops_previous_adapter(self):
        """Горячая смена на путь с '..' закрывает старый адаптер и возвращает None."""
        settings = _make_settings(
            STT_GIGAAM_VENV_PYTHON=_home_path(".venv_krab_ear_gigaam", "bin", "python3")
        )
        router = STTRouter(settings)
        with patch("core.pipeline.stt_gigaam.GigaAMAdapter") as adapter_cls:
            first = router.get_gigaam_adapter()
            self.assertIs(first, adapter_cls.return_value)
            settings.STT_GIGAAM_VENV_PYTHON = _home_path("..", "..", "tmp", "evil", "python3")
            self.assertIsNone(router.get_gigaam_adapter())
            self.assertEqual(adapter_cls.call_count, 1)

    def test_valid_path_is_passed_to_adapter_unchanged(self):
        valid = _home_path(".venv_krab_ear_gigaam", "bin", "python3")
        router = self._router(valid)
        with patch("core.pipeline.stt_gigaam.GigaAMAdapter") as adapter_cls:
            result = router.get_gigaam_adapter()
        self.assertIs(result, adapter_cls.return_value)
        self.assertEqual(adapter_cls.call_args.kwargs["venv_python_path"], valid)

    def test_disabled_gigaam_returns_none_regardless(self):
        """When STT_GIGAAM_ENABLED=False, adapter is None regardless of venv path."""
        router = STTRouter(_make_settings(
            STT_GIGAAM_ENABLED=False,
            STT_GIGAAM_VENV_PYTHON="/usr/bin/python3",
        ))
        self.assertIsNone(router.get_gigaam_adapter())

    def test_empty_venv_python_does_not_crash(self):
        """Empty STT_GIGAAM_VENV_PYTHON means no explicit venv override -- no exception."""
        router = STTRouter(_make_settings(STT_GIGAAM_VENV_PYTHON=""))
        # Validation is skipped for empty values (pre-existing logic).
        # The method may return an adapter or None depending on whether
        # GigaAMAdapter is importable in the current venv -- either is fine.
        result = router.get_gigaam_adapter()
        self.assertIsInstance(result, (type(None), object))


if __name__ == "__main__":
    unittest.main()
