"""bulk_reprocess._load_audio: TOCTOU заголовок→чтение и потолок памяти ресемпла (28.11).

Класс дефекта тот же, что закрыт в #2329 (A07) и #2330 (F03) для аналитики:

B1 (TOCTOU). Раньше `sf.info(path)` проверял предел, затем `sf.read(path)` открывал
   файл ВТОРОЙ раз по пути. Подмена файла между открытиями обходила предел
   (замер разведки: 960 000 сэмплов при пределе 32 000). Теперь проверка заголовка
   и чтение идут на одном дескрипторе — `read_audio_capped(..., max_samples=...)`.
B2 (усиление памяти). `np.interp` строил `np.arange(n)` и `np.linspace` во float64 и
   отдавал float64: 5 мин 48 кГц моно давали +458 МБ RSS при декоде 55 МБ. Теперь
   ресемпл кусками в преаллоцированный float32-выход, побитово равный монолиту.

Все файлы синтетические и малые (машина владельца живёт с почти полным swap).
"""
from __future__ import annotations

import ast
import contextlib
import gc
import os
import sys
import tempfile
import tracemalloc
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

import numpy as np
import soundfile as sf

PROJECT_ROOT = Path(__file__).parent.parent
if str(PROJECT_ROOT) not in sys.path:
    sys.path.insert(0, str(PROJECT_ROOT))

from backend import bulk_reprocess as br  # noqa: E402
from backend.bulk_reprocess import BulkReprocessor  # noqa: E402

_SRC = PROJECT_ROOT / "backend" / "bulk_reprocess.py"


def _monolith(data: np.ndarray, sr: int) -> np.ndarray:
    """Прежняя формула ресемпла (до 28.11), приведённая к float32."""
    target_len = int(len(data) * 16000 / sr)
    return np.interp(
        np.linspace(0, len(data), target_len), np.arange(len(data)), data
    ).astype(np.float32)


def _write(path: str, samples: np.ndarray, sr: int, fmt: str = "FLAC") -> None:
    sf.write(path, samples, sr, format=fmt, subtype="PCM_16")


def _reprocessor(data_dir: str) -> BulkReprocessor:
    store = MagicMock()
    store.data_dir = data_dir
    store._lock = MagicMock(return_value=contextlib.nullcontext())
    return BulkReprocessor(store, MagicMock(), MagicMock())


class _TmpDirCase(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = self._tmp.name
        self.rep = _reprocessor(self.tmp)

    def tearDown(self) -> None:
        self._tmp.cleanup()


# ---------------------------------------------------------------------------
# 1. TOCTOU: подмена файла между открытием и чтением
# ---------------------------------------------------------------------------

class TestHeaderAndReadOnOneDescriptor(_TmpDirCase):
    LIMIT = 32_000

    def test_swap_after_first_open_does_not_bypass_limit(self) -> None:
        """Файл подменяется 60-секундным сразу после ПЕРВОГО открытия.

        До фикса: sf.info видел 1 с (16 000 ≤ 32 000), sf.read открывал путь заново и
        декодировал подменённый файл целиком — 960 000 сэмплов. После фикса чтение
        идёт с того же дескриптора, что и проверка, поэтому прочитан исходный файл.
        """
        target = os.path.join(self.tmp, "rec.flac")
        big = os.path.join(self.tmp, "big.flac")
        _write(target, np.zeros(16_000, dtype=np.float32), 16_000)
        _write(big, np.zeros(60 * 16_000, dtype=np.float32), 16_000)

        real_soundfile = sf.SoundFile
        opened: list[str] = []

        class _SwapAfterFirstOpen(real_soundfile):  # type: ignore[misc, valid-type]
            def __init__(self, file, *args, **kwargs):
                super().__init__(file, *args, **kwargs)
                opened.append(str(file))
                if len(opened) == 1:
                    # Окно гонки: заголовок уже прочитан, путь указывает на другой файл.
                    os.replace(big, target)

        with patch.object(br, "MAX_AUDIO_FRAMES", self.LIMIT), \
                patch("soundfile.SoundFile", _SwapAfterFirstOpen):
            try:
                data = self.rep._load_audio(target)
            except ValueError:
                data = None  # отказ тоже допустим: предел не обойдён

        self.assertTrue(opened, "файл вообще не открывался — тест ничего не проверил")
        if data is not None:
            self.assertLessEqual(
                len(data), self.LIMIT,
                f"TOCTOU: прочитано {len(data)} сэмплов при пределе {self.LIMIT}",
            )
        self.assertEqual(len(opened), 1, f"файл открыт {len(opened)} раз(а) по пути: {opened}")


# ---------------------------------------------------------------------------
# 2. Сжатый файл сверх предела — отказ ДО декодирования (сохранение свойства W21)
# ---------------------------------------------------------------------------

class TestCompressedOverLimitRefusedBeforeDecode(_TmpDirCase):
    def test_flac_silence_over_limit_never_decoded(self) -> None:
        path = os.path.join(self.tmp, "silence.flac")
        frames = 10 * 48_000  # 480 000 кадров тишины: на диске единицы КБ
        _write(path, np.zeros(frames, dtype=np.float32), 48_000)
        self.assertLess(os.path.getsize(path), 64 * 1024, "тишина во FLAC должна быть сжатой")

        real_read = sf.SoundFile.read
        reads: list[int] = []

        def _spy_read(self_, *args, **kwargs):
            reads.append(1)
            return real_read(self_, *args, **kwargs)

        gc.collect()
        tracemalloc.start()
        try:
            with patch.object(br, "MAX_AUDIO_FRAMES", frames - 1), \
                    patch.object(sf.SoundFile, "read", _spy_read):
                with self.assertRaises(ValueError):
                    self.rep._load_audio(path)
            _, peak = tracemalloc.get_traced_memory()
        finally:
            tracemalloc.stop()

        self.assertEqual(reads, [], "PCM декодировался до отказа")
        decoded_bytes = frames * 4
        self.assertLess(peak, decoded_bytes // 4, f"пик {peak} Б при декоде {decoded_bytes} Б")

    def test_stereo_counts_frames_times_channels(self) -> None:
        path = os.path.join(self.tmp, "stereo.flac")
        _write(path, np.zeros((1001, 2), dtype=np.float32), 16_000)  # 2002 сэмпла
        with patch.object(br, "MAX_AUDIO_FRAMES", 2001):
            with self.assertRaises(ValueError):
                self.rep._load_audio(path)
        with patch.object(br, "MAX_AUDIO_FRAMES", 2002):
            self.assertEqual(len(self.rep._load_audio(path)), 1001)


# ---------------------------------------------------------------------------
# 3. Выход float32 и пик памяти ресемпла
# ---------------------------------------------------------------------------

class TestResampleOutputAndPeak(_TmpDirCase):
    def _sine_48k(self, seconds: int) -> str:
        path = os.path.join(self.tmp, "sine48k.wav")
        t = np.arange(seconds * 48_000, dtype=np.float32) / 48_000
        _write(path, (0.3 * np.sin(2 * np.pi * 440 * t)).astype(np.float32), 48_000, fmt="WAV")
        return path

    def test_resampled_output_is_float32(self) -> None:
        out = self.rep._load_audio(self._sine_48k(1))
        self.assertEqual(out.dtype, np.float32)
        self.assertEqual(len(out), 16_000)

    def test_peak_is_bounded_by_input_plus_output_not_float64_copies(self) -> None:
        """Пик ≈ декод (float32) + выход (float32) + O(кусок), а не ~6× декода.

        Монолит держал одновременно arange(n) f64, fp→f64, linspace f64 и выход f64:
        около 6× байтов декода. Кусок уменьшен, чтобы на 20-секундном файле было видно
        границу «вход + выход», а не размер куска.
        """
        seconds = 20
        path = self._sine_48k(seconds)
        decoded_bytes = seconds * 48_000 * 4
        gc.collect()
        tracemalloc.start()
        try:
            with patch.object(br, "_RESAMPLE_CHUNK", 4096):
                out = self.rep._load_audio(path)
            _, peak = tracemalloc.get_traced_memory()
        finally:
            tracemalloc.stop()
        self.assertEqual(out.dtype, np.float32)
        self.assertLess(
            peak, int(2.5 * decoded_bytes),
            f"пик {peak / 2**20:.1f} МиБ при декоде {decoded_bytes / 2**20:.1f} МиБ",
        )


# ---------------------------------------------------------------------------
# 3b. Потолок ВЫХОДА ресемпла (ревью #2332, P2-01)
# ---------------------------------------------------------------------------

def _min_n_for_target(sr: int, target: int) -> int:
    """Наименьшее n, при котором int(n * 16000 / sr) >= target."""
    n = max(target * sr // 16_000 - 2, 0)
    while int(n * 16_000 / sr) < target:
        n += 1
    return n


class TestResampleOutputCap(unittest.TestCase):
    """Вход мал (проходит read_audio_capped), но низкий sample_rate раздувает выход.

    WAV на 100 Гц с 1M кадров давал target_len = 160M float32 (640 МБ), при sr=1 —
    терабайты. Выход моно, предел тот же MAX_AUDIO_FRAMES; отказ — ДО аллокации.
    """

    LIMIT = 1000

    def _spy_empty(self):
        real_empty = np.empty
        calls: list[object] = []

        def _spy(shape, *args, **kwargs):
            calls.append(shape)
            return real_empty(shape, *args, **kwargs)

        return calls, patch("numpy.empty", _spy)

    def test_low_sample_rate_refused_before_output_allocation(self) -> None:
        data = np.zeros(100, dtype=np.float32)  # 100 сэмплов на 10 Гц → 160 000 точек
        calls, spy = self._spy_empty()
        with patch.object(br, "MAX_AUDIO_FRAMES", self.LIMIT), spy:
            with self.assertRaises(ValueError):
                br._resample_to_16k_chunked(data, 10, chunk=64)
        self.assertEqual(calls, [], f"выход аллоцирован до отказа: {calls}")

    def test_low_sample_rate_wav_refused_via_load_audio(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "lowsr.wav")
            # 50 кадров на 100 Гц: вход 50 ≤ 1000, выход 8000 > 1000.
            sf.write(path, np.zeros(50, dtype=np.float32), 100, format="WAV", subtype="PCM_16")
            calls, spy = self._spy_empty()
            with patch.object(br, "MAX_AUDIO_FRAMES", self.LIMIT), spy:
                with self.assertRaises(ValueError):
                    _reprocessor(tmp)._load_audio(path)
        self.assertNotIn(8000, calls, f"выход 8000 точек аллоцирован: {calls}")

    def test_legal_rates_pass_exactly_at_limit_and_refuse_above(self) -> None:
        limit = 4_800
        for sr in (8_000, 16_000, 44_100, 48_000):
            with self.subTest(sr=sr):
                n_at = _min_n_for_target(sr, limit)
                n_over = _min_n_for_target(sr, limit + 1)
                self.assertEqual(int(n_at * 16_000 / sr), limit)
                with patch.object(br, "MAX_AUDIO_FRAMES", limit):
                    out = br._resample_to_16k_chunked(
                        np.zeros(n_at, dtype=np.float32), sr, chunk=1_000)
                    self.assertEqual((len(out), out.dtype), (limit, np.float32))
                    with self.assertRaises(ValueError):
                        br._resample_to_16k_chunked(
                            np.zeros(n_over, dtype=np.float32), sr, chunk=1_000)


# ---------------------------------------------------------------------------
# 4. Побитовая эквивалентность кусков монолиту
# ---------------------------------------------------------------------------

def _bits_equal(got: np.ndarray, expected: np.ndarray) -> bool:
    """Побитово: np.array_equal не различает +0.0/−0.0 и считает NaN ≠ NaN (P3-01)."""
    if got.dtype != np.float32 or expected.dtype != np.float32 or got.shape != expected.shape:
        return False
    return bool(np.array_equal(np.ascontiguousarray(got).view(np.uint32),
                               np.ascontiguousarray(expected).view(np.uint32)))


def _special_signal(n: int, rng: np.random.Generator, with_nan: bool) -> np.ndarray:
    """Шум со вставками ±0.0, ±Inf, субнормальных (и NaN, если with_nan)."""
    data = rng.standard_normal(n).astype(np.float32)
    tiny = np.finfo(np.float32).smallest_subnormal
    specials = [0.0, -0.0, np.inf, -np.inf, tiny, -tiny, 3 * tiny]
    if with_nan:
        specials.append(np.nan)
    specials_arr = np.array(specials, dtype=np.float32)
    idx = rng.integers(0, n, size=max(n // 7, 1))
    data[idx] = specials_arr[rng.integers(0, len(specials_arr), size=len(idx))]
    # Серии подряд: ровные участки -0.0 и пара Inf рядом (ветка NaN-фолбэка interp).
    if n >= 8:
        data[1:4] = -0.0
        data[5:7] = np.inf
    return data


class TestChunkedEqualsMonolithBitwise(unittest.TestCase):
    def test_matrix(self) -> None:
        rng = np.random.default_rng(20261128)
        mismatches = []
        for sr in (8_000, 11_025, 22_050, 44_100, 48_000, 96_000):
            for n in (1, 2, 3, 7, 101, 997, 4_801, 48_001):
                data = rng.standard_normal(n).astype(np.float32)
                expected = _monolith(data, sr)
                for chunk in (1, 3, 64, 1_000, 1 << 18):
                    got = br._resample_to_16k_chunked(data, sr, chunk=chunk)
                    if not _bits_equal(got, expected):
                        mismatches.append((sr, n, chunk))
        self.assertEqual(mismatches, [])

    def test_signed_zero_inf_subnormal_nan_bitwise(self) -> None:
        """±0.0, ±Inf, субнормальные и NaN — побитово как у монолита.

        NaN включён: сравнение идёт внутри одного процесса (кусок против монолита на
        той же numpy), и обе ветки считают одну формулу interp на тех же значениях,
        поэтому payload совпадает. Проверено на py3.14/numpy 2.4.4 и py3.12/numpy 2.5.5
        (pre_merge_py312_check).
        """
        rng = np.random.default_rng(42)
        mismatches = []
        for with_nan in (False, True):
            for sr in (8_000, 22_050, 48_000):
                for n in (8, 101, 4_801):
                    data = _special_signal(n, rng, with_nan)
                    with np.errstate(invalid="ignore"):
                        expected = _monolith(data, sr)
                        for chunk in (1, 7, 1_000):
                            got = br._resample_to_16k_chunked(data, sr, chunk=chunk)
                            if not _bits_equal(got, expected):
                                mismatches.append((with_nan, sr, n, chunk))
        self.assertEqual(mismatches, [])

    def test_all_negative_zero_keeps_sign_bits(self) -> None:
        data = np.full(97, -0.0, dtype=np.float32)
        for sr in (8_000, 48_000):
            self.assertTrue(_bits_equal(br._resample_to_16k_chunked(data, sr, chunk=5),
                                        _monolith(data, sr)))

    def test_target_len_multiple_of_chunk_and_single_point(self) -> None:
        rng = np.random.default_rng(7)
        # 48 000 → 16 000 точек: ровно 250 кусков по 64 (хвоста нет).
        data = rng.standard_normal(48_000).astype(np.float32)
        self.assertTrue(_bits_equal(br._resample_to_16k_chunked(data, 48_000, chunk=64),
                                    _monolith(data, 48_000)))
        # target_len == 1: linspace(0, n, 1) == [0.0]
        data = rng.standard_normal(5).astype(np.float32)
        got = br._resample_to_16k_chunked(data, 48_000, chunk=64)
        self.assertEqual(got.shape, (1,))
        self.assertTrue(_bits_equal(got, _monolith(data, 48_000)))
        # target_len == 0: пустой float32
        got = br._resample_to_16k_chunked(data[:2], 48_000, chunk=64)
        self.assertEqual((got.shape, got.dtype), ((0,), np.float32))

    def test_empty_input_raises_on_any_numpy(self) -> None:
        """Пустой вход — явный ValueError.

        Монолит зависел от версии numpy: 2.4 бросал ValueError (пустой xp), 2.5
        возвращал пустой массив (поймано py312-харнессом). Отказ закреплён явно.
        """
        empty = np.zeros(0, dtype=np.float32)
        with self.assertRaises(ValueError):
            br._resample_to_16k_chunked(empty, 48_000, chunk=64)

    def test_stereo_file_matches_old_pipeline(self) -> None:
        """Через _load_audio: стерео 44.1 кГц → моно → 16 кГц, побитово как раньше."""
        rng = np.random.default_rng(3)
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "st.wav")
            sf.write(path, (0.2 * rng.standard_normal((44_101, 2))).astype(np.float32),
                     44_100, format="WAV", subtype="FLOAT")
            decoded, _ = sf.read(path, dtype="float32", always_2d=False)
            expected = _monolith(decoded.mean(axis=1), 44_100)
            with patch.object(br, "_RESAMPLE_CHUNK", 1_000):
                got = _reprocessor(tmp)._load_audio(path)
        self.assertTrue(_bits_equal(got, expected))


# ---------------------------------------------------------------------------
# 5. Структурный гард (AST): одно открытие, предел передан явно, ресемпл кусками
# ---------------------------------------------------------------------------

def _call_name(node: ast.Call) -> str:
    f = node.func
    if isinstance(f, ast.Attribute):
        base = f.value.id if isinstance(f.value, ast.Name) else "?"
        return f"{base}.{f.attr}"
    if isinstance(f, ast.Name):
        return f.id
    return "?"


class TestStructuralGuard(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        tree = ast.parse(_SRC.read_text(encoding="utf-8"))
        cls.funcs = {
            n.name: n for n in ast.walk(tree)
            if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef))
        }

    def _calls(self, fn_name: str) -> list[ast.Call]:
        return [n for n in ast.walk(self.funcs[fn_name]) if isinstance(n, ast.Call)]

    def test_load_audio_opens_file_once_via_capped_reader(self) -> None:
        names = [_call_name(c) for c in self._calls("_load_audio")]
        for banned in ("sf.info", "soundfile.info", "sf.read", "soundfile.read", "sf.SoundFile"):
            self.assertNotIn(banned, names, f"_load_audio снова зовёт {banned}")
        capped = [c for c in self._calls("_load_audio") if _call_name(c) == "read_audio_capped"]
        self.assertEqual(len(capped), 1, names)
        kw = {k.arg: k.value for k in capped[0].keywords}
        self.assertIn("max_samples", kw, "предел должен передаваться явно")
        self.assertIsInstance(kw["max_samples"], ast.Name)
        self.assertEqual(kw["max_samples"].id, "MAX_AUDIO_FRAMES")

    def test_load_audio_has_no_monolithic_interp(self) -> None:
        names = [_call_name(c) for c in self._calls("_load_audio")]
        self.assertFalse([n for n in names if n.endswith(".interp")], names)
        self.assertIn("_resample_to_16k_chunked", names)

    def test_interp_runs_only_inside_chunk_loop(self) -> None:
        fn = self.funcs["_resample_to_16k_chunked"]
        loops = [n for n in ast.walk(fn) if isinstance(n, (ast.For, ast.While))]
        in_loop = {id(c) for lp in loops for c in ast.walk(lp) if isinstance(c, ast.Call)}
        interps = [c for c in ast.walk(fn)
                   if isinstance(c, ast.Call) and _call_name(c).endswith(".interp")]
        self.assertTrue(interps, "ресемпл без np.interp?")
        self.assertTrue(all(id(c) in in_loop for c in interps),
                        "np.interp вызван вне цикла по кускам (монолит вернулся)")


if __name__ == "__main__":
    unittest.main()
