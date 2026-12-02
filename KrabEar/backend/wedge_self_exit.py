"""K14: самовыход backend из тупика «все слоты IPC-воркеров зависли».

``IPCServer`` ограничивает число живых воркеров бизнес-запросов. Если все они
зависли навсегда, backend отвечает отказом на всё, включая ping, и сам по себе
это рестарт не запускает. Решение владельца 02.12.2026: в этом тупике backend
выходит сам (супервизор поднимет чистый процесс) — но никогда во время захвата
аудио.

Выход происходит только когда одновременно:

1. общий лимит слотов исчерпан, хотя бы один запрос не получил общий слот и ни
   один такой слот не освободился ``WEDGE_GRACE_SEC`` (любое освобождение
   начинает отсчёт заново; резерв управляющих методов в счёт не идёт);
2. процесс доказанно под launchd-job backend'а (``KeepAlive=true``) — иначе
   поднимать его некому;
3. бюджет самовыходов на диске не исчерпан (защита от петли рестартов);
4. допуск новых сессий удалось атомарно закрыть и проба захвата аудио пуста —
   и повторно пуста прямо перед выходом; неизвестное состояние = занято.

Монитор живёт в собственном демон-потоке и не пользуется пулом IPC-воркеров. Всё,
что трогает локи сервисов, берёт их только без ожидания. Тупик может сидеть и в
logging, поэтому поток монитора сам не логирует: записи уходят в ограниченную
очередь (``_OffThreadLog``).
"""

from __future__ import annotations

import faulthandler
import functools
import json
import logging
import math
import os
import queue
import sys
import threading
import time
from pathlib import Path
from typing import Any, Callable, Mapping

from backend.activity_diagnostics import live_audio_age_sec
from backend.maintenance_fence import activity_busy_reasons, fence_of
from backend.maintenance_fence import logger as fence_logger
from core.atomic_io import atomic_write_text

logger = logging.getLogger("KrabEar.Backend.WedgeSelfExit")

#: Label launchd-job backend'а (``launchagents/ai.krab.ear.backend.plist.template``).
LAUNCHD_LABEL = "ai.krab.ear.backend"

#: Сколько подряд не должен освобождаться ни один слот. Это 5 backstop-таймаутов
#: IPC (180 с) и в 7,5 раза больше самого долгого клиентского таймаута (120 с).
#: Легитимные операции длиннее бывают (STT до 1800 с, batch до 3600 с), но они
#: занимают единицы слотов: для срабатывания все 64 должны не вернуть НИ ОДНОГО
#: запроса 15 минут — даже ping.
WEDGE_GRACE_SEC = 900.0
#: Период проверки; он же период повторной пробы, пока выход чем-то удержан.
WEDGE_CHECK_INTERVAL_SEC = 15.0
#: Не больше стольких самовыходов за окно: если рестарт не лечит тупик, backend
#: остаётся жить и громко пишет в лог, а не крутится в петле.
WEDGE_MAX_EXITS = 3
WEDGE_WINDOW_SEC = 6 * 3600.0
#: Отличимый ненулевой код (70/73/75 уже заняты другими путями выхода).
WEDGE_EXIT_CODE = 86
#: Бюджет на лог, дамп стеков и flush телеметрии: они не смеют отменить выход.
WEDGE_REPORT_BUDGET_SEC = 5.0
#: Живой аудиопоток (субтитры, WS-стрим, ход телефонного STT) считается идущим,
#: пока с последнего куска не прошло столько секунд.
LIVE_AUDIO_HOLD_SEC = 120.0
#: Только времена самовыходов; пользовательских данных нет.
WEDGE_LEDGER_FILENAME = "wedge_self_exit.json"

#: Как часто повторять ERROR с той же причиной, пока выход удержан.
_REPEAT_LOG_SEC = 600.0
#: Сколько записей лога монитора ждут вывода; сверх этого — теряются.
_LOG_BACKLOG = 100


class _OffThreadLog:
    """Лог монитора через очередь и отдельный демон-поток.

    ``emit`` не касается ни одного лока ``logging``: если зависший поток держит
    лок handler'а, встанет только поток вывода, а не монитор.
    """

    def __init__(self, backlog: int) -> None:
        self._queue: queue.Queue = queue.Queue(backlog)
        self._start_lock = threading.Lock()
        self._thread: threading.Thread | None = None

    def emit(
        self, target: logging.Logger, level: int, msg: str, *args: Any, exc_info: Any = None,
    ) -> None:
        if exc_info is True:
            exc_info = sys.exc_info()  # снять в потоке, где исключение
        try:
            self._ensure_thread()
            self._queue.put_nowait((target, level, msg, args, exc_info))
        except (queue.Full, RuntimeError):
            pass  # запись теряется: ждать здесь нельзя

    def _ensure_thread(self) -> None:
        with self._start_lock:
            if self._thread is None or not self._thread.is_alive():
                thread = threading.Thread(target=self._run, name="wedge-self-exit-log", daemon=True)
                thread.start()
                self._thread = thread

    def _run(self) -> None:
        while True:
            target, level, msg, args, exc_info = self._queue.get()
            try:
                target.log(level, msg, *args, exc_info=exc_info)
            except Exception:
                pass  # сбой handler'а не должен убить поток вывода
            finally:
                self._queue.task_done()

    def pending(self) -> int:
        return self._queue.qsize()

    def drain(self, timeout_sec: float) -> bool:
        """Дождаться вывода очереди (для тестов); False — не успела."""
        deadline = time.monotonic() + timeout_sec
        while self._queue.unfinished_tasks:
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.005)
        return True


_LOG = _OffThreadLog(_LOG_BACKLOG)
_log = functools.partial(_LOG.emit, logger)
_fence_log = functools.partial(_LOG.emit, fence_logger)


def is_launchd_supervised(
    environ: Mapping[str, str] | None = None,
    getppid: Callable[[], int] = os.getppid,
) -> bool:
    """True только для процесса, который launchd поднимет заново.

    Нужны оба признака: родитель — launchd (дочерний процесс Swift-агента и
    ручной запуск не проходят) и имя job именно backend'а (осиротевший ребёнок
    агента получает ppid 1, но чужое имя).
    """
    env = os.environ if environ is None else environ
    return getppid() == 1 and env.get("XPC_SERVICE_NAME") == LAUNCHD_LABEL


def _own_blockers(name: str, component: Any) -> list[str]:
    if component is None:
        return [f"{name}_unavailable"]
    try:
        reasons = component.self_exit_blockers()
        if not isinstance(reasons, list) or not all(isinstance(r, str) for r in reasons):
            raise TypeError("self_exit_blockers вернул не список строк")
    except Exception:
        _log(logging.WARNING, "wedge: проба %s не удалась", name, exc_info=True)
        return [f"{name}_unknown"]
    return reasons


def collect_capture_blockers(service: Any) -> list[str]:
    """Причины, по которым выход сейчас оборвал бы захват аудио (без ожидания).

    Намеренно не держат выход: пассивный wake-word, диагностика микрофона
    (≤5 с), журнал звонков Voice Gateway (звонок живёт там), SSE-подписки.
    """
    reasons = _own_blockers("recording", getattr(service, "_recording_core_svc", None))
    reasons += _own_blockers("call_stt", getattr(service, "_call_stt", None))
    reasons += activity_busy_reasons(
        ("meeting", getattr(service, "_meeting_svc", None)),
        ("call_assist", getattr(service, "_call_assist", None)),
    )
    age = live_audio_age_sec()
    if age is not None and age < LIVE_AUDIO_HOLD_SEC:
        reasons.append("live_audio_recent")
    return reasons


class ExitLedger:
    """Персистентный бюджет самовыходов. Любое сомнение = выходить нельзя.

    Без ``StateStore``-лока: его может держать зависший воркер. Писатель один —
    монитор единственного (flock сокета) backend'а.
    """

    def __init__(
        self,
        path: Path,
        *,
        wall_clock: Callable[[], float] = time.time,
        max_exits: int = WEDGE_MAX_EXITS,
        window_sec: float = WEDGE_WINDOW_SEC,
    ) -> None:
        self.path = Path(path)
        self._wall_clock = wall_clock
        self.max_exits = int(max_exits)
        self.window_sec = float(window_sec)
        self._reserved: float | None = None

    def _load(self) -> tuple[list[float], str | None]:
        try:
            raw = self.path.read_bytes()
        except FileNotFoundError:
            return [], None
        except OSError:
            return [], "ledger_unreadable"
        try:
            payload = json.loads(raw.decode("utf-8"))
            if payload["schema"] != 1 or not isinstance(payload["exits"], list):
                raise ValueError("неизвестный формат")
            exits = []
            for item in payload["exits"]:
                if type(item) not in (int, float) or not math.isfinite(item):
                    raise ValueError("некорректная отметка")
                exits.append(float(item))
        except (ValueError, TypeError, KeyError, OverflowError, RecursionError):
            return [], "ledger_corrupt"
        return exits, None

    def _write(self, exits: list[float]) -> None:
        # Без fsync каталога: рестарт процесса файл переживает и так, а
        # debug-лог этого fsync пошёл бы с потока монитора.
        atomic_write_text(self.path, json.dumps({"schema": 1, "exits": exits}), fsync_dir=False)

    def _recent(self, exits: list[float]) -> list[float]:
        now = self._wall_clock()
        # abs: прыжок часов назад не должен «омолаживать» отметки навсегда.
        return [stamp for stamp in exits if abs(now - stamp) < self.window_sec]

    def refusal(self) -> str | None:
        """Причина запрета выхода или None. Битый файл заменяется «бюджет исчерпан»,
        чтобы защита восстановилась сама через окно."""
        exits, error = self._load()
        if error == "ledger_corrupt":
            try:
                self._write([self._wall_clock()] * self.max_exits)
            except OSError:
                _log(logging.WARNING, "wedge: битый ledger не удалось переписать", exc_info=True)
        if error:
            return error
        if len(self._recent(exits)) >= self.max_exits:
            return "budget_exhausted"
        return None

    def reserve(self) -> str | None:
        """Записать выход ДО него самого. None — записано, можно выходить."""
        self._reserved = None
        refusal = self.refusal()
        if refusal:
            return refusal
        exits, error = self._load()
        if error:
            return error
        stamp = self._wall_clock()
        try:
            self._write(self._recent(exits) + [stamp])
        except OSError:
            _log(logging.WARNING, "wedge: ledger не записывается", exc_info=True)
            return "ledger_unwritable"
        self._reserved = stamp
        return None

    def cancel(self) -> None:
        """Вернуть бронь отменённого выхода (без брони — ничего). Сбой записи
        оставляет бюджет потраченным: это безопасная сторона."""
        stamp, self._reserved = self._reserved, None
        if stamp is None:
            return
        exits, error = self._load()
        if error or stamp not in exits:
            return
        exits.remove(stamp)
        try:
            self._write(exits)
        except OSError:
            _log(logging.WARNING, "wedge: бронь выхода не снята с ledger", exc_info=True)


class WedgeSelfExitMonitor:
    """Собственный демон-поток, решающий, пора ли backend'у выйти самому."""

    def __init__(
        self,
        server: Any,
        service: Any,
        data_dir: Path,
        *,
        supervised: bool,
        clock: Callable[[], float] = time.monotonic,
        wall_clock: Callable[[], float] = time.time,
        exit_fn: Callable[[int], None] | None = None,
        flush_fn: Callable[[], None] | None = None,
        dump_fn: Callable[[], None] | None = None,
        grace_sec: float = WEDGE_GRACE_SEC,
        interval_sec: float = WEDGE_CHECK_INTERVAL_SEC,
        report_budget_sec: float = WEDGE_REPORT_BUDGET_SEC,
    ) -> None:
        self._server = server
        self._service = service
        self._supervised = bool(supervised)
        # monotonic на macOS не идёт во сне: сон ноутбука не съедает grace.
        self._clock = clock
        self._ledger = ExitLedger(Path(data_dir) / WEDGE_LEDGER_FILENAME, wall_clock=wall_clock)
        self._exit_fn = exit_fn
        self._flush_fn = flush_fn
        self._dump_fn = dump_fn or (lambda: faulthandler.dump_traceback(all_threads=True))
        self._grace_sec = float(grace_sec)
        self._interval_sec = float(interval_sec)
        self._report_budget_sec = float(report_budget_sec)
        # (число освобождений слотов, когда эпизод замечен впервые)
        self._episode: tuple[int, float] | None = None
        self._last_log: tuple[str, float] | None = None
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None

    def start(self) -> None:
        logger.info(
            "wedge self-exit: %s (grace=%.0fs, не чаще %d раз за %.0f ч)",
            "включён, процесс под launchd" if self._supervised
            else f"выход выключен: процесс не под launchd-job {LAUNCHD_LABEL}",
            self._grace_sec, self._ledger.max_exits, self._ledger.window_sec / 3600,
        )
        self._thread = threading.Thread(target=self._run, name="wedge-self-exit", daemon=True)
        self._thread.start()

    def stop(self, timeout_sec: float = 1.0) -> None:
        self._stop.set()
        thread = self._thread
        if thread is not None and thread is not threading.current_thread():
            thread.join(timeout=timeout_sec)

    def _run(self) -> None:
        while not self._stop.wait(self._interval_sec):
            try:
                self.tick()
            except Exception:
                _log(logging.ERROR, "wedge self-exit: проверка упала", exc_info=True)

    def tick(self) -> str:
        """Одна проверка; возвращает принятое решение (для тестов и диагностики)."""
        if self._stop.is_set() or self._server.is_stopping():
            return "server_stopping"
        state = self._server.worker_slot_state()
        if state.overflows <= 0:
            self._episode = None
            self._last_log = None
            return "no_wedge"
        # Переполнение без освобождений: слоты всё ещё заняты, даже если клиенты
        # перестали стучаться, — поэтому дальше монитор идёт сам.
        now = self._clock()
        if self._episode is None or self._episode[0] != state.releases:
            self._episode = (state.releases, now)
            self._last_log = None
        stalled = now - self._episode[1]
        if stalled < self._grace_sec:
            return "waiting"
        if not self._supervised:
            return self._held("unsupervised", "перезапустить некому, нужен ручной рестарт", state, stalled)
        refusal = self._ledger.refusal()
        if refusal:
            return self._held(refusal, "защита от петли рестартов, нужен ручной разбор", state, stalled)
        return self._probe_and_exit(state, stalled)

    def _probe_and_exit(self, state: Any, stalled: float) -> str:
        fence = fence_of(self._service)
        if fence is None:
            return self._held("capture_active", "fence_unavailable", state, stalled)
        # Закрытие допуска и проба атомарны: новая запись/встреча/звонок не
        # стартует между «никто не пишет» и выходом.
        closed = fence.close_if_quiet(
            lambda: collect_capture_blockers(self._service), log=_fence_log,
        )
        if not closed.get("ok"):
            busy = ",".join(closed.get("busy_reasons") or []) or str(closed.get("reason"))
            return self._held("capture_active", busy, state, stalled)
        exiting = False
        try:
            if self._episode_over(state):
                return "episode_ended"
            refusal = self._ledger.reserve()
            if refusal:
                return self._held(refusal, "выход не записан в ledger", state, stalled)
            self._report(state, stalled)
            # Отчёт занимает до report_budget_sec, а живой поток и ход звонка
            # fence не спрашивают: перепроверяем прямо перед выходом.
            blockers = collect_capture_blockers(self._service)
            if self._episode_over(state):
                _log(logging.WARNING, "wedge: самовыход отменён — слот освободился или идёт shutdown")
                return "episode_ended"
            if blockers:
                return self._held("capture_active", ",".join(blockers), state, stalled)
            exiting = True
            # service.close() не зовём — он ждёт ровно те ресурсы, что держат
            # зависшие воркеры. Маркер runtime_alive остаётся: следующий старт
            # честно сообщит unclean-выход.
            (self._exit_fn or os._exit)(WEDGE_EXIT_CODE)
            return "exit"
        finally:
            if not exiting:
                self._ledger.cancel()
                fence.reopen(closed.get("token"), log=_fence_log)

    def _episode_over(self, state: Any) -> bool:
        current = self._server.worker_slot_state()
        return (self._stop.is_set() or self._server.is_stopping()
                or current.releases != state.releases or current.overflows <= 0)

    def _held(self, decision: str, detail: str, state: Any, stalled: float) -> str:
        key = f"{decision}:{detail}"
        now = self._clock()
        if self._last_log is None or self._last_log[0] != key or now - self._last_log[1] >= _REPEAT_LOG_SEC:
            self._last_log = (key, now)
            _log(
                logging.ERROR,
                "IPC-воркеры в тупике, самовыход удержан: %s (%s); limit=%d overflows=%d stalled=%.0fs",
                decision, detail, state.limit, state.overflows, stalled,
            )
        return decision

    def _report(self, state: Any, stalled: float) -> None:
        """Улики перед выходом в отдельном потоке с ограниченным ожиданием."""
        def report() -> None:
            try:
                # Стеки (файлы и функции, без данных) — улика, где именно зависли.
                # Первыми и мимо logging: тупик может сидеть в его локах.
                self._dump_fn()
            except Exception:
                _log(logging.WARNING, "wedge: дамп стеков не удался", exc_info=True)
            logger.error(
                "IPC-воркеры в тупике: начинаю самовыход backend с кодом %d без Python-finalize, "
                "launchd поднимет чистый процесс; limit=%d overflows=%d stalled=%.0fs",
                WEDGE_EXIT_CODE, state.limit, state.overflows, stalled,
            )
            if self._flush_fn is not None:
                try:
                    self._flush_fn()
                except Exception:
                    logger.debug("wedge: flush телеметрии упал", exc_info=True)

        # Зависший handler лога или транспорт телеметрии не должен оставить
        # процесс в тупике; не запустившийся отчёт выход тоже не отменяет.
        try:
            reporter = threading.Thread(target=report, name="wedge-self-exit-report", daemon=True)
            reporter.start()
            reporter.join(self._report_budget_sec)
        except Exception:
            _log(logging.WARNING, "wedge: отчёт перед выходом не запустился", exc_info=True)
