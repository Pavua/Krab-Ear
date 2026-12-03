# NOW — что делать сейчас (Krab Ear)

## Решение 2026-12-02 — самовыход зависшего backend (K14, #2418)

- Реализовано в ветке #2418 (до мержа нужен независимый гейт); пункты «#2418 ждёт решения» в срезе волны 2 ниже этим сняты.
- Решение владельца: если все 64 слота IPC-воркеров заняты, запросы отклоняются (остановка и наблюдение захвата и `ping` идут через отдельный резерв) и 900 с не освобождается ни один слот, backend выходит сам с кодом 86 (`backend/wedge_self_exit.py`) — только под launchd-job `ai.krab.ear.backend` и никогда во время захвата аудио (запись, остановка без доказанного spill, встреча, call assist, ход телефонного STT, живой аудиопоток за последние 120 с; неизвестно = занято). Не чаще 3 раз за 6 ч (`wedge_self_exit.json`), дальше только ERROR в лог. В прочих режимах запуска (дочерний процесс агента, ручной запуск) выхода нет, нужен ручной рестарт. При выкате проверить в логе строку `wedge self-exit: включён, процесс под launchd`.

## Оперативный срез — 2026-12-03 (волна 2, парная работа: приватность, запись, дизайн G1–G7)

- **Влито** в `codex/krab-ear-v2` (база на момент среза `bd237ce9`), все через squash после гейта пары или независимого Opus на точный SHA:
  - диагностика и звонки: #2438 (журнал ошибок), #2440 (ошибки «Вмешаться» строкой), #2444 (не набирать второй платный звонок), #2448 (ключ Voice Gateway только на подтверждённый адрес);
  - приватность и записи: #2439 (явный ремонт privacy UNKNOWN + баннер), #2441 (массовое удаление по ID), #2442 (`maintenance_fence_*` в резерве), #2445 (самоостановка рекордера не блокирует диктовку), #2446 (`owner_revision`), #2447 (F04: privacy посреди встречи останавливает Core, звук остаётся на диске без распознавания), #2452 (worker встречи не принимает запись диктовки за свою);
  - «Стекло + Фокус»: #2443 и #2449 (G1: токены, кнопка «Системного» `#0068da` / `#419cff`; в экранах пока не используются), документы #2450, #2451, #2453 (спеки экранов, «Все действия» G6, настроения G7, ремонт приватности B5).
- **Выкат:** на прод ничего не выкатывалось (release `8ce48366`). #2445 и #2447 выкатывать вместе (privacy под встречей). Живая приёмка новой базы не проводилась; Swift локально не собирался.
- **Решения владельца 02–03.12:** кнопка «Системного» синяя; наборы разделов «Простой» / «Полный»; дизайн-рекомендации Fable принимаются (траты, выкат и внешние действия не входят); F04 «Оставить звук»; в тупике «копии настроек не читаются» второго пути ремонта нет до отдельного ревью безопасности.
- **Открыто:** (1) хвосты гейтов #2445–#2447: поздний STT после purge (`terminal_cache_epoch`), тост при невставленной диктовке, повторная проверка владения записью в `_tick_blocked` (speaker-окно), orphan-finalize поток, преждевременное `meeting.finalizing`; (2) хвосты #2448: тесты могут пройти вхолостую, `127.0.0.1:8090` как «подтверждённый», тестовый хук в проде; (3) docs-PR Fable: состояние `unknown_missing_revision` в спеке B5 (UNKNOWN, не ремонтируется, запись разрешена), развилка B5 §7 закрыть как «нет, пока»; (4) код экранов G2–G8 по спекам не начат; (5) ⌘1–⌘3 истории перехватываются в `HistoryPanelController.swift` (чтение Fable, не проверено); (6) запрещённый файл `main+HotkeyRecording.swift` — решение владельца.
- Это срез source/PR: на прод-launchd ничего не выкатывалось, живая приёмка не проводилась.

## Оперативный срез — 2026-12-02 (волна 2: находки ревью, a11y, приватность)

- **Влито** в `codex/krab-ear-v2` после `7c823ca0`:
  - a11y A1–A4: #2404, #2405, #2406, #2423;
  - звонки, встречи, live-субтитры: #2407, #2408, #2409, #2413, #2422 (`a207e184`), #2427;
  - бэкап, экспорт, архив, снимки: #2412, #2415, #2419, #2420, #2421, #2424, #2426, #2431;
  - LLM, LM Studio, STT: #2410, #2411, #2414, #2416, #2425;
  - события, audit log, скрипты, тесты: #2417, #2428, #2430, #2432, #2433;
  - приватность: #2429 (`5538bcbc`).
- **Приватность (#2429):** профиль без `settings.json`, который не является новым, читается как «неизвестно» → тексты закрыты. «Новый» = каталога нет, он пуст или содержит только служебные файлы агента/установщика (точный белый список). **До любой раздачи приложения** нужен путь ремонта: установка, где backend уже работал без `settings.json`, получает privacy ON без выхода из UI; туда же — `rest_api_key` в белый список.
- **Тесты:** голый `--noconftest` не использовать: он отключает изоляцию Keychain и privacy audit. #2433 добавил защиту в продукте, но неполную (ловит только `subprocess.Popen` и тесты своего дерева), запрет сохраняется. Тестовый рестарт backend в одном процессе обязан имитировать штатную остановку (`service.close()` не снимает `runtime_alive.marker`).
- **Открыто:** #2418 (K14, IPC-сервер) — HOLD, нужно решение о самовосстановлении после 64 зависших запросов.
- **Хвосты из гейтов:** сбой `remove_item` после purge отвечает `complete:true` (`archive_manager.py`); `remove_agent.command` не ждёт фактического выхода процесса; purge удаляет открытые `audit_*.ndjson`; часть тестов читает настройки из боевого data-dir и ходит на `127.0.0.1:8090`; отказ в sheet K12-C перекрывает экстренную остановку звонка; «Нет ошибок — всё работает» при сбое чтения ошибок; K16-09; явный тест нештатного рестарта без `settings.json`; bridge smoke падает и на базе.
- **Решения владельца ждут:** #2418; K13 R-03 (бэкап берёт не все журналы); `ErrorReporter` без производителей; A5/A6 и закладки (требуют запрещённых scope файлов); A1 Escape/фокус на критическом тосте; A2 более тёмные success/warning; сделать ли `Swift agent build` required.
- **Изолированный смок** (временный backend на временном каталоге, системные команды заглушены) на коде `5538bcbc` (дерево `27c0c7d4`; следующий #2422 меняет только Swift): `e2e_ipc_smoke.py` 44/44, `e2e_privacy_gates.py` 43/43, сценарии «`settings.json` удалён / повреждён» — 21 вызов без утечек. Backend при смоке спрашивает Keychain о наличии ключа истории (`find-generic-password` без `-w`): без заглушки `security` в `PATH` этот запрос уходит в настоящий Keychain.
- Это срез source/PR: ничего из перечисленного на прод-launchd не выкатывалось; живая приёмка новой базы не проводилась.

## Оперативный срез — 2026-12-01 (вечер, после ChatGPT-ревью пакетов 01–16)

- **Влито** в `codex/krab-ear-v2` на `7c823ca0`: #2387 (полный Swift suite в обоих CI, guard fail-closed), #2388–#2391 (K1 сниппеты/пресеты, K2 error_actions, HF-токен/hotkey focus), #2392 K4 импорт, #2393 K3 пагинация истории, #2394 K6 Quick Capture, #2395 флак Paste, #2396 K10 IPCWire, #2397 K8a lifecycle агента, #2398 K5a сниппеты/пресеты UI, #2399 K8b установщики backend/REST LaunchAgent, #2400 K5b панели, #2402 K5c шаблоны/вебхуки, #2401 K7 закладки. Карта и хвосты P3 — `.coordination/review-map/KARTA_ear.md`.
- **CI:** #2387 влит (раньше значился draft «не вливать»): Swift гоняет полный suite, новые тест-классы в фильтры не добавлять. Не required: `swift-build`, `Swift agent build` (required только `backend-tests`) — проверять вручную; предложено владельцу сделать `Swift agent build` required. Потолок `VGSessionWatcherTests:345` растёт со временем. macOS-джобы бывают отменены без логов («not acquired by Runner of type hosted», capacity macOS arm64) — `gh run rerun <run> --failed` по одному.
- **Открыто:** K11 (парсер холодного старта) у сессии ec98e9; Glass+Focus G1 не реализован; PR 9 «значок без мигания» — нужно решение владельца (`main+HealthMonitor.swift` запрещён scope); ручная проверка фокуса HF-токена (#2390) владельцем не сделана; a11y sweep и живая приёмка (read-only сначала) не проведены.
- Это срез source/PR, не подтверждение установки или живой приёмки: ничего из перечисленного не выкатывалось на прод-launchd.

## Оперативный срез — 2026-12-01

- **Влито** в `codex/krab-ear-v2` на `950d6098`: волна 2 — #2374–#2385 (план, 6e–6h, «Диагностика», дизайн-система и остаток PR 9; PR/SHA — [таблица §3](design/REDESIGN_2026-11.md#3-план-по-экранам-один-экран--один-pr-от-origincodexkrab-ear-v2)); #2386 — `executed:false`, некорректный ответ и IPC-ошибка больше не проходят молча в тосте и «Диагностике».
- **Направление «Стекло + Фокус»** принято как документ: #2384 / `086daca5`, [спека](design/GLASS_FOCUS_DIRECTION_2026-11.md). Новый вид ещё не реализован; по принятому решению включается настройкой, по умолчанию выключен до готовности всех восьми разделов.
- **CI:** открыт draft [#2387](https://github.com/Pavua/Krab-Ear/pull/2387) — зонд полного Swift suite, **не вливать**. На `950d6098` 202 из 283 XCTest-классов вне фильтров обоих CI; nightly-workflow отсутствует, несмотря на комментарии в YAML.
- **Открыто:** у `.focusHFTokenSetting` / `.focusHotkeyTab` нет production-получателей — выделена карточка `FOR_CODEX_focus_receivers_2026-12-01.md`, worktree `ear-focus-1201`. Значок без мигания не сделан: таймер в `main+HealthMonitor.swift`, правка запрещена текущим scope; нужно отдельное решение владельца (#2385).
- Это срез source/PR, не подтверждение установки или живой приёмки. Срезы ниже — исторические; баны и политика brain остаются в силе.

## Оперативный срез — 2026-11-29

- **Влито** в `codex/krab-ear-v2` (база `fc932628`): охота на «ложный успех» в UI (в т.ч.) — #2360/#2362 (онбординг и «Все настройки» по подтверждённой записи), #2361/#2363/#2367 (автозапуск по факту launchd, откат plist), #2364 (ключ VG), #2365/#2366 (Realtime), #2368, #2372 (откат контролов, строка статуса), #2371/#2373 (SSE «Live перевод» по окну + реконнект); CI: #2369/#2370 (Swift-тесты LaunchAgentManager/PermissionWizard/RedesignTokens в PR-фильтре).
- **Редизайн** (`docs/design/REDESIGN_2026-11.md` §3): влито PR 0–3, 5, 7, 8 и первый проход PR 6 (#2352–#2355). Осталось: второй проход PR 6 (6e–6h, план `PR6_SCREENS_PLAN_2026-11.md`, #2374), PR 4 (довести «Диагностику»), PR 9 (остаток после #2358: замер холодного старта, значок без мигания, гейты sync IPC).
- **Дизайн-система:** единой на три проекта нет (Ear — `KrabEarTheme.swift`; веб-панель Краба — `src/web/v4/liquid-glass.css`; диаграммный язык — `DESIGN_SYSTEM_V1.md` в Краб). Выбор модели и запуск — за владельцем.
- **Не проверялось на Mac:** SSE при показе панели и реконнект, автозапуск QuickStart. Живые проверки разрешены владельцем (read-only сначала; мутирующие — по safe-процедуре).
- Записи ниже ранее 29.11 — исторические.

## Оперативный срез — 2026-11-24 (вечер)

- **Влито** в `codex/krab-ear-v2`: #2228, #2230 (G3-P02-02 аудит purge), #2231 (audio-01 ср.1), #2232 (audio-02), #2233 (KEG2-09 maintenance-fence), #2234 (audio-03), #2235 (audio-04), #2237 (audio-06), #2229 (memory-02…07 + Swift ok-контракты).
- **Открыто:** #2236 (M04-05 legacy restore; ретаргетнут на основную ветку, конфликт после squash #2229 — Opus сливает базу), #2238 (онбординг wake word: `.failed` вместо ложного «включено», G3-P04-03), #2239 (P04-01/02: ключ и verify_chain аудит-журнала), #2240 (Диагностика на всю ширину + `WakeWordStormBreaker`), #2241 (P04-05/07/10: restore_verdict fail-closed, запись циклом, PurgeScheduler), #2243 (скрипт записи голоса для wake word + замер krab_ru).
- **Wake word «Краб» не работает по существу:** `krab_ru.onnx` даёт score 1.0 на тишине (88% кадров), `krab_ru_v2` — на шуме 82%; позитивы обучения только синтез Silero. Это и вызывало цикл «Голосовой шлюз недоступен» + мерцание окна (срабатывание каждые ~3 с → «Разговор с AI»). Держать wake word на `hey_jarvis` или выключенным. Нужен датасет голоса владельца (`scripts/record_wake_dataset.py`) и дообучение с проверкой на тишине/шуме до установки — см. `wake_word_models/README.md` §8a. Записи грока найти не удалось (личные записи «Торревьеха», «Recording …» — не датасет, не трогать).
- **Ждёт стороны Voice Gateway:** VG на `127.0.0.1:8090` отвечает «bad response from the server» на WS подключение разговора.
- **Приватность (ChatGPT privacy-04/05):** отчёты получены 24.11 (UNVERIFIED в `.remember/CHATGPT_privacy04_05_UNVERIFIED.md`); закрыто P04-01/02/05/07/10 (#2239, #2241), у Opus в работе аудитор purge (05-01/02/05/06/10); Swift P04-04, P04-12/13 — за основной сессией.
- **Решения владельца (не менялись):** (а) молчаливый fallback микрофона; (б) включить `recording_owner_enforce`; (в) закрыть старые draft-PR codex #2165–#2187; (г) KEG2-20; (д) показывать `complete:false` из delete в Swift; (е) визуальный редизайн приложения (Gemini не оплачен — делаем на Claude).
- Выкат прода — только `scripts/safe_backend_restart.command`, отдельным шагом после мержей; агент (Swift) пересобирается и перезапускается отдельно.
- Карта: `/Users/pablito/Antigravity_AGENTS/.coordination/review-map/KARTA_ear.md` + `python3 rollup.py` (Ear 48%). Handoff: `.remember/HANDOFF_2026-11-24_ear_sonnet.md`.

## Оперативный срез — 2026-11-22

- Влито в `codex/krab-ear-v2`: #2222–#2225, #2226 (срезы ревью `tests-01…10`), #2227 (`CLAUDE.md` 109→29 КБ, подробности в `docs/claude/*.md`).
- Открыто: #2228 — продакшн-правки приватности по G3-privacy-01…03 (гейт `get_history_stats`, честный статус `index_item` и purge-аудита, лог vault без `$HOME`); #2207 — журнал звонков (шифрование, `goal_text` скрыт в privacy).
- Следующее по очереди: остатки G3-privacy-01…03, G3-memory-01…08, G3-audio-01…06, сверка «не сверено», Swift-пункты (E06-04/07, F08, F12, P03-02).
- **Карта исправлений по ревью** (общая для всех проектов, вне git): `/Users/pablito/Antigravity_AGENTS/.coordination/review-map/` — `README.md` (правила), `KARTA_<проект>.md`, `rollup.py` → `KARTA_ALL.md` с процентами. Каждая сессия правит только свой файл; ЗАКРЫТО — только с номером PR/коммита.
- Подробный handoff для следующей сессии: `.remember/HANDOFF_2026-11-22_ear_claude.md` (локально, не в git).
- Ниже — прежние записи; они не отражают состояние на 22.11.

## Source update — 2026-11-05: warning batch provenance

ErrorBus retains original warning timestamps in reserved Sentry extras
`warn_batch.first_error_at` / `last_error_at` (UTC range) and `flushed_at`.
This distinguishes delayed delivery from a newly occurring warning without
changing batching, outbound caps, dedupe or IPC. Four causal regression
cases, 52 named Python3.12 tests, standard no-MLX parity and independent
source review passed. This source change does not qualify a runtime rollout;
the admission/drain and shutdown gates below remain in force.

Обновлено **04.11.2026**. Текущий поток — единый Python release candidate
`codex/ear-release-compose-1104` на базе `6e2043fb` (#2159).
[Релизная карточка и гейты](superpowers/plans/2026-11-04-coordinated-python-release.md).

## Четыре исходных source-фикса и релизная регрессия

- [#2160](https://github.com/Pavua/Krab-Ear/pull/2160), `be9f8a71`:
  MemoryConductor закрывает admission и атомарно регистрирует/запускает workers
  относительно stop. [Карточка](superpowers/plans/2026-11-04-conductor-worker-stop.md).
- [#2161](https://github.com/Pavua/Krab-Ear/pull/2161), `2c1d95a5`:
  startup/downloader используют общий config + непустые выбранные веса predicate.
  Это наличие файлов, не inference readiness.
  [Карточка](superpowers/plans/2026-11-04-mlx-whisper-cache-readiness.md).
- [#2162](https://github.com/Pavua/Krab-Ear/pull/2162), код `50c3adaa`, HEAD `1acf605c`:
  engine error-result даёт REST 503 до history/metrics, privacy403 приоритетен,
  легитимная тишина200 сохранена. [Карточка](superpowers/plans/2026-11-04-rest-error-status.md).
- [#2163](https://github.com/Pavua/Krab-Ear/pull/2163), код `bdba89be`, HEAD `c8cee205`:
  CI-helper удерживает session leader до group-kill/reap, cleanup при parent death
  и исключениях, guards PID/PGID/SID, fd, SIGCHLD и status protocol.
  [Карточка](superpowers/plans/2026-11-04-ci-group-ownership.md).
- Дополнительный phonetic fix: curated seed мигрирует однократно, удалённая
  запись не возвращается при чтении; backend и REST сериализуют запись через
  bounded flock. 54 теста на каждой из Python 3.12/3.14, независимое source GO.
  [Карточка](superpowers/plans/2026-11-04-phonetic-seed-migration.md).

## Runtime и release gates

- До нового cutover Python runtime остаётся `5a09e630`; Swift app в каноническом
  dirty checkout не пересобирается и WIP не меняется.
- 04.11 отдельно разрешены и выполнены pinned turbo weights recovery и один
  ES REST speech probe: HTTP200/actual MLX turbo/0.617s, REST PID/epoch прежние.
  [Факты и пределы](superpowers/plans/2026-11-04-turbo-cache-recovery.md).
  Это не global drain и не Ear PSTN acceptance. Старое тихое окно истекло.
- Владелец отдельно разрешил draft PR/CI, затем передал через текущий Gateway
  scope merge/deploy готовых исправлений и повторный сложный звонок после
  стабильности. Звонок единолично диспетчеризует Gateway после совместного GO.
- Пока release HOLD: exact source/combined/post-merge CI, whole runtime-diff review,
  Sentry/readiness, свежие Main FINISH и Gateway STT pause, recording/meeting idle,
  passive Swift supervision, staged plist backups и rollback ещё надо подтвердить.
  Применять существующий safe cutover; health200 не доказывает idle/drain.

## Исторический snapshot 03.11

Далее старые PID, статусы октябрьских worktrees и HOLD — исторические указатели,
не текущий runtime read-back или разрешение общаться со старыми чатами.

Обновлено: **2026-11-03** — база догнана до HEAD колеи `#2158`/`f6afd456`;
волна lifecycle/agent/backend 02–03.11 (#2153–#2158). Python runtime не перезапускался.
Одна страница: база, деплой-блокеры, активные потоки, баны.
Журнал волн — [`ROADMAP-2026H2.md`](ROADMAP-2026H2.md), не очередь. Как работать —
[`EXECUTOR_PLAYBOOK.md`](EXECUTOR_PLAYBOOK.md).

## База и runtime snapshot (source 2026-11-03, runtime read-back 03.11)

- Репозиторий: [Pavua/Krab-Ear](https://github.com/Pavua/Krab-Ear)
- **Source-колея:** `origin/codex/krab-ear-v2` @ **`f6afd456`** — PR [#2158](https://github.com/Pavua/Krab-Ear/pull/2158)
  (AST-тесты после EventBus detach). Хвост 02–03.11 после [#2152](https://github.com/Pavua/Krab-Ear/pull/2152)/`6d881004`:
  [#2153](https://github.com/Pavua/Krab-Ear/pull/2153) NOW → `d9471793`,
  [#2154](https://github.com/Pavua/Krab-Ear/pull/2154) agent recovery log → `6bb76e0c`,
  [#2155](https://github.com/Pavua/Krab-Ear/pull/2155) flock → `14e40251`,
  [#2156](https://github.com/Pavua/Krab-Ear/pull/2156) MemoryConductor stop-driver → `250b3c56`,
  [#2157](https://github.com/Pavua/Krab-Ear/pull/2157) EventBus detach on close → `b225aeaf`,
  [#2158](https://github.com/Pavua/Krab-Ear/pull/2158) → `f6afd456`.
  Golden/WER 02.11 (не дублировать): [#2142](https://github.com/Pavua/Krab-Ear/pull/2142)–[#2151](https://github.com/Pavua/Krab-Ear/pull/2151)
  — см. [#2153](https://github.com/Pavua/Krab-Ear/pull/2153). Предки 30.10: [#2141](https://github.com/Pavua/Krab-Ear/pull/2141)/`839e75f4`.
- **Split runtime (prod ≠ колея):** **Python** **`5a09e630`**, PID **1390**
  (`ear-release-5a09e630`, data-dir prod) — без рестарта с 02.11; **03.11** IPC `ping` ok,
  `is_recording=false`. **Swift-агент** PID **65661** (`.app` в каноне); бэкенд PID не менялся.
  Фиксы агента #2154/#2155 и backend #2156–#2158 в source-колее — **Python deploy 0%**,
  пересборка `.app` только по отдельному idle-окну владельца.
- Промежуточные точки колеи (29.10): `16552643` (#2136) — база всех октябрьских worktree-потоков.
- **Канонический чекаут:** ветка `chore/agent-parity-0928`, ДЕРЕВО ГРЯЗНОЕ (чужой WIP:
  бинарники `Krab Ear.app`, Sparkle, `native/runtime`, untracked). Чужой WIP не трогать;
  новые работы — только в owned worktree (`~/.codex/worktrees/<slug>`).
- Полный STT/звонковый smoke 03.11 не делался; сверка: git + `ps` + IPC ping (см. выше).
- Main Krab Q2 (:8080) — **не Ear**: [`ANTIGRAVITY_HANDOFF/2026-09-05-krab-8080-model-routing.md`](../ANTIGRAVITY_HANDOFF/2026-09-05-krab-8080-model-routing.md).

## Деплой — 0%. Блокеры (все три обязательны, ни один не закрыт)

1. **STT-only пауза Gateway:** draft PR VG **#551 не слит** (срок допуска исправлен,
   CI/ревью зелёные, но реальных допусков нет). Live ACK паузы ОТСУТСТВУЕТ — Gateway
   держит admission HOLD; старые disabled/404-статусы исторические, перепроб не проводился.
2. **FINISH/drain от Main:** подтверждённого завершения фоновых задач старого процесса нет;
   общий REST/server drain ACK не доказан (пробелы pre-admission ownership / nested Future
   tracking — их закрывает `ear-owned-subtree-1030`, см. ниже).
3. **Main сам на HOLD:** отсутствует обязательный `krab-runtime-qualification`. Не подменять
   синтетическими проверками и НЕ ОБХОДИТЬ.
- Условие владельца (29.10, не спрашивать повторно): принятый legacy Ear-stop риск — только
  после конца диктовки + реальной координированной STT-only паузы Gateway, с откатом.
  Clone, модели, OrbStack защищены; это не разрешение на рестарты/config VG.

## Активные потоки — параллельные Codex-сессии в worktrees (ЗАНЯТЫ, НЕ ДУБЛИРОВАТЬ)

- **ear-rest-owned-compose-1030** — root принял `fae4ec51` (11 unit + H1/H2); объединение
  `c77`+`fae` → `139d228f` (20 REST-сценариев, 57 методов, вкл. `503` с живой дочерней
  задачей). ASR/полный drain не подтверждены; выкат `22a3c0e3` здесь же помечен отменённым.
- **ear-owned-subtree-1030** — ветка от `f100ced`; причинный RED нашёл чужой Future →
  weakref-binding в `follow_future`; GREEN U1–U11 (11 PASS); H1/H2 Flask/engine готовятся.
- **ear-rest-dative-compose-1030** — REST HTTP200→503 + дательные даты (`c77aac34`,
  20 REST / 18 workers / 43 текстовых теста); `REST_NESTED_DESIGN` + `NEGATIVE_TEST_PLAN`
  согласованы с Gateway; публикация/выкат HOLD; новые запуски ждут Main FINISH.
- **ear-rest-contract-integration-1029** — Stage A реального Flask-импорта DONE
  (`6d02fe73`: 401/401/403, изоляция без рабочих потоков); Stage B (upload→executor→503)
  ждёт ревью и нового START Main.
- **ear-e2-e5-causal-1030** — JOIN-контракт переводчика (43 сценария) + изолированный
  Ear E2/E5 `0dd7eaba` на `139d`; локальный Whisper CPU без сети квалифицирован.
- **ear-date-boundaries-1030** — нормализаторы в PR #2137 (`f100ced4`); ограничение
  дат без пунктуации перед временем/другой датой уже описано в
  [`2026-10-30-normalizer-contracts.md`](superpowers/plans/2026-10-30-normalizer-contracts.md)
  — не открытый хвост.
- **ear-normalizers-public-1030** — публикация и слив #2137 выполнены 30.10; Main/Gateway/
  координатор уведомлены.
- **ear-full-lifecycle-1029** — **DONE в колее 03.11** (хвосты закрыты, поток не дублировать):
  export `close()` (`9d9be174`), log health (`173e86c9`), MemoryConductor stop-driver
  ([#2156](https://github.com/Pavua/Krab-Ear/pull/2156)), EventBus listener detach on
  `BackendService.close()` ([#2157](https://github.com/Pavua/Krab-Ear/pull/2157)/[#2158](https://github.com/Pavua/Krab-Ear/pull/2158)).
- **ear-aggregate-offline-1029** — offline-агрегат wiring (`91a9b714`, 84 component/cache
  cases + 2 lifecycle, ревью GO); полный backend import/конструктор НЕ квалифицирован.

## Ждёт внешнего ревью (Gateway)

- **JOIN translator** — контракт и тест-план на 43 сценария готовы.
- **Ear E2/E5** (`0dd7eaba`, база `139d228f`) — запуск ждёт ревью Gateway.

## Задачи владельца

- **Golden Set** — **записан** владельцем 02.11: `record_golden.py --dry-run` → **50/50**
  WAV в `~/Library/Application Support/KrabEar/golden/` (речь, не тишина). WER-прогон
  `scripts/wer_eval.py` — по решению владельца (не блокер кода; харнесс #2152 в колее).
  Чек-лист: [`2026-10-30-golden-set-wer-checklist.md`](superpowers/plans/2026-10-30-golden-set-wer-checklist.md).
- **Решение по деплой-окну:** условия (конец диктовки + STT-only пауза Gateway + Main FINISH)
  не выполнены; пока решения нет — выкат 0%, staged `22a3` не кандидат без перепроверки.

## Docs-export — НЕ ОПУБЛИКОВАНО

- Ветка `codex/ear-instruction-docs-public-export-1030` @ `479c41d3` (11 файлов),
  независимое privacy review **CLEAR**. Публикация требует отдельной квалификации
  disclosure: legitimate author/committer с личным email остаётся в Git metadata;
  нужны fresh base и history. До квалификации — не публиковать.

## CI-изоляция — cutover СДЕЛАН (read-back 2026-09-26, без изменений в октябре)

- В публичном `Pavua/Krab-Ear` — **0 self-hosted раннеров**; PR/push CI идёт на
  GitHub-hosted `macos-latest` (disposable).
- Единственный self-hosted раннер `krab-ear-m4max-private` в приватном
  `Pavua/Krab-CI-Control`: только MLX/Metal-гейт по exact SHA доверенной колеи.
  Красный private MLX gate — сигнал расследования, не подмена PR CI.

## Политика LM Studio / brain (владелец 2026-09-05, в силе)

**15+ ГБ local** — один слот экосистемы (обычно `gemma-4-26b-a4b-it@4bit`), не «второй»
Ear-only 27B. Ear `llm_brain_model` = `qwen/qwen3.6-27b` — lease/unload/OOM-UI,
`llm_brain_preload_on_stop=False`. Пустой каталог Studio ≠ «Studio недоступен»
(пусто → extractive, без autoload, #1999). **Сначала LM Studio**, без преждевременного
`lms load`; **`enforce_brain` — никогда**. Живые флаги (не трогать без владельца):
`llm_rewrite_enabled=False`, `cloud_rewriter_enabled=False`,
`llm_brain_preload_on_stop=False`, `memory_conductor_enforce*=False`,
`mlx_oom_auto_unload_enabled=True`.

## Контекст (коротко)

- Телефония только через Voice Gateway; REST-контракт паузы/503 — в потоках `-1029/-1030`
  выше, не строить заново.
- W4/F1 STT-лексика в проде с 18.09 (`35b32bab`): hotwords 43, phonetic 11/31;
  live-добор выполнен. Golden Set записан 02.11; формальный WER до/после — по решению
  владельца (`wer_eval.py`, харнесс #2152).
- **A5.2a** — DONE source-only (26.09, #2052, в прод не задеплоено). **A5.2b** —
  DONE в source и ВЛИТО в колею: b1 #2056/`4971c24a`, b2 #2058/`96554b75`,
  b3 #2060/`7afa21da`, integrity #2066/#2068/#2069. Лог-долг
  `A5_2B_CALLER_SUCCESS_LOG_DEBT` закрыт `3a253bc52` (честный startup-лог
  refused vs complete). Runtime-активации НЕТ — `history_encryption_enabled` OFF.
  Спека `2026-09-24-a5-history-at-rest-design.md` и хендофф
  `2026-09-25-a5-lifecycle-start.md` в силе; очередь сместилась на нормализаторы/REST.
- Инцидент Glovo (26.09) закрыт: вариант C (whisper-поле в Call Observer, #2054) в колее;
  вариант B (TG-бот) — спека в VG-репо, правки отдельной сессией.
- GigaAM `confidence=0.9` (#1985) — ретрай по уверенности для RU мёртв; решение за владельцем.
- Не включать: `REST_IN_PROCESS_ENABLED`, `semantic_search` / SenseVoice / Voxtral на этой
  машине, `history_encryption_enabled`.
- История деплоев сентября (6561a030 → 5cab7988 → 35b32bab → e004ba3d, W4/F1, R1-табло/F5/F2
  с флагами OFF) — в `ROADMAP-2026H2.md`, здесь не актуальна.
- **Брошенные WIP разобраны 30.10, все три SUPERSEDED (НЕ восстанавливать):**
  `codex/ear-paste-async-20261016` (async paste CI2099 — колея реализовала шире:
  весь `PasteService` `@MainActor`-async + seam `modifierKeysDown` + оба теста,
  `598087333`), `feat/a53-card-a-authorizer` (A5.3 slice 3 — все поверхности
  покрыты CAS-коммитом; «уникальный» auto-repair settings.json колея осознанно
  отвергла no-write-дизайном, тест `test_integrity_repair_does_not_reset_unknown_to_defaults`
  ожидает `fixed==0`) и `codex/ear-a5-lifecycle` (ahead-коммит `9db5162e` — два docs-файла,
  байт-в-байт уже в колее через A5.2a #2052; весь план пройден дальше: A5.2 задеплоена
  `84deb513`, A5.3 закрыт, A5.4 в проде 10.10 — уникального кода ноль). Worktrees и ветки
  удалены; a53-diff заархивирован в `docs/audit/2026-10-30-superseded-wip-a53-card-a-authorizer.patch`.

## Не делать

- **Не дублировать и не перезапускать активные потоки `-1030`/`-1029` из worktrees**
  (девять перечисленных выше) — ими заняты параллельные Codex-сессии; перед любой работой
  сверять, не ведётся ли она уже.
- **Не обходить Main HOLD** (отсутствует `krab-runtime-qualification`) и не подменять его
  синтетическими прогонами.
- **Не публиковать Ear docs-export (`479c41d3`)** без отдельной disclosure-квалификации
  (личный email в Git metadata).
- **Не выкатывать `22a3c0e3`** как кандидата без свежей перепроверки — runtime уже
  `5a09e630`.
- Не чекаутить `audit/*`, не мержить PR #1875 (`krab_ru` hard-negatives).
- Не строить заново C2/C3; не «чинить» HealthMonitor sticky-hang заново.
- Не `REST_IN_PROCESS_ENABLED`; не голый `launchctl kickstart -k` под запись —
  `scripts/safe_backend_restart.command`.
- Не запускать собранный `KrabEarAgent` из воркера. Не `git add -A`.
- Не коммитить `wake_word_models/hard_negatives_raw/tts_phrases.json`.
- Не трогать Main Krab runtime / VG `.env`. Не второй EventBridge. Не wake word на SSE.
- **Никогда** `memory_conductor_enforce*` / `enforce_brain`. Не дообучать `krab_ru` синтетикой.
- Не трогать чужой WIP в каноническом чекауте (`chore/agent-parity-0928`).
