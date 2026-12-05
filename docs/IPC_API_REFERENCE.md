# Krab Ear IPC API Reference

Unix socket JSON-RPC protocol. Default socket paths:
- **Production (launchd):** `~/Library/Application Support/KrabEar/krabear.sock`
- **Dev standalone:** `~/.krab_ear_data/backend.sock`

**Request format:** `{"id": "req-1", "method": "...", "params": {...}}`  
**Success response:** `{"id": "req-1", "ok": true, "result": {...}}`  
**Error response:** `{"id": "req-1", "ok": false, "error": {"code": "...", "message": "..."}}`

Live handler count: **285** (from `awk 'NR>=905&&NR<=1250' KrabEar/backend/service.py | grep -cE '"[a-z_]+":\s*(self\._|lambda)'`).  
Source of truth: `service.py` lookup table (lines 905–1233) + delegated service modules.  
Regen: Wave 745 (2026-05-26) — replaces 840-line stub doc with ~58% drift. Documented: **289 handlers** across 44 categories.

---

## Перегрузка backend: лимит воркеров и резерв (K14)

Каждый запрос исполняет отдельный воркер; одновременно живых — не больше 64,
включая брошенные после backstop-таймаута (180 с) и всё ещё не вышедшие. Когда
общие слоты заняты, запрос отклоняется сразу и не выполняется:

`{"id": "req-1", "ok": false, "error": {"code": "internal_error", "message": "backend перегружен: слишком много незавершённых запросов"}}`

Чтобы захват можно было остановить и увидеть, у управляющих методов есть резерв:
`ping`, `stop_recording`, `get_recording_state`, `meeting_stop`,
`get_meeting_live_state`, `stop_call_assist`, `get_call_assist_state`,
`live_subs_stop`. При занятых общих слотах каждому из них доступны ещё 2
собственных (всего не больше 80 воркеров); когда заняты и они, ответ тот же.
Прочие методы резервом не пользуются, поэтому успешный `ping` не означает, что
остальные запросы принимаются. Лимит одновременных соединений (64) отдельный:
сверх него соединение закрывается без ответа, резерв на него не действует.

Если ни один общий слот не освобождается 900 с и захвата аудио нет, backend под
launchd сам выходит с кодом 86 (не чаще 3 раз за 6 ч), см.
`KrabEar/backend/wedge_self_exit.py`.

---

## Категории / Categories

- [A5.3 — согласие на файловый plaintext export](#a53--согласие-на-файловый-plaintext-export)

1. [Recording](#recording)
2. [History — CRUD](#history--crud)
3. [History — Search & Filter](#history--search--filter)
4. [History — Tags & Favorites](#history--tags--favorites)
5. [History — Export](#history--export)
6. [History — Annotations & Enrichment](#history--annotations--enrichment)
7. [History — Backup & Restore](#history--backup--restore)
8. [History — Deduplication & Integrity](#history--deduplication--integrity)
9. [Settings & Profile Presets](#settings--profile-presets)
10. [Translation](#translation)
11. [Glossary & Vocabulary](#glossary--vocabulary)
12. [STT Management](#stt-management)
13. [Audio — Devices & Analysis](#audio--devices--analysis)
14. [Audio Import & Transcription Queue](#audio-import--transcription-queue)
15. [LLM / Rewriter](#llm--rewriter)
16. [Call Assist](#call-assist)
17. [Call Automation (Phase 3)](#call-automation-phase-3)
18. [Live Subtitles (Phase 2)](#live-subtitles-phase-2)
19. [Apple Integration](#apple-integration)
20. [Sentry / Observability / Error Bus](#sentry--observability--error-bus)
21. [Health, Diagnostics & Metrics](#health-diagnostics--metrics)
22. [Analytics & Trends](#analytics--trends)
23. [Collections & Chains](#collections--chains)
24. [Bookmarks](#bookmarks)
25. [Sharing & Webhooks](#sharing--webhooks)
26. [Transcript Versioning](#transcript-versioning)
27. [Paste Formatter & App Memory](#paste-formatter--app-memory)
28. [Templates & Quick Phrases](#templates--quick-phrases)
29. [Plugins & Feature Flags](#plugins--feature-flags)
30. [Speaker Manager](#speaker-manager)
31. [Semantic Search](#semantic-search)
32. [Scheduled Recordings](#scheduled-recordings)
33. [Obsidian Sync](#obsidian-sync)
34. [Playback Tracker](#playback-tracker)
35. [Search History](#search-history)
36. [Archive Manager](#archive-manager)
37. [Text Processing](#text-processing)
38. [Event Replay](#event-replay)
39. [Config Presets Library](#config-presets-library)
40. [Data Migrator](#data-migrator)
41. [Model Cache Manager](#model-cache-manager)
42. [Wake Word](#wake-word)
43. [TTS](#tts)
44. [Launch Readiness (2026-06-27)](#launch-readiness-2026-06-27)
45. [Event-мост IPC→REST (2026-07-07)](#event-мост-ipcrest-2026-07-07)
46. [Misc](#misc)

---

## A5.3 — согласие на файловый plaintext export

Это trusted-client consent protocol для файловых производных истории и явно
включённого Quick Capture → Obsidian. Same-UID клиент, прошедший существующую
transport authentication, может вызвать grant напрямую: RPC не доказывает
клик человека. Supported Swift вызывает grant только после async sheet;
скрипты не получают grant автоматически. Clipboard и диктовка — отдельная policy.

Все результаты ниже находятся в обычном IPC `result`. Отказ политики имеет
`{ok:false, reason}` без `capability`, `receipt`, успешного `path` или `file`.
Причины: `plaintext_confirmation_required`, `plaintext_session_expired`,
`plaintext_policy_unavailable`, `privacy_mode_active`.

### `get_plaintext_export_policy`

Params: `{}`. Result: `{ok:true, epoch, policy_generation, encryption_enabled,
privacy_mode_enabled, allowed_without_grant}`.

### `grant_plaintext_export_session`

Params: `{app_session_id, expected_epoch, expected_policy_generation}`.
Result: `{ok:true, capability, epoch, policy_generation}`.

### `revoke_plaintext_export_session`

Params: `{app_session_id, epoch, capability}`. Result: `{ok:true}`;
неизвестная/чужая capability — no-op.

### `validate_plaintext_export`

Params: `{app_session_id, epoch, capability?, expected_policy_generation,
operation_seq, sink_kind}`. Result: `{ok:true, receipt, epoch,
policy_generation, operation_seq, sink_kind}`.

`app_session_id` — canonical lowercase UUID на запуск Swift, `epoch` — 64
lowercase hex символа (32 случайных bytes на BackendService), generation —
неотрицательное целое, sequence — положительное целое. Bool вместо целого
не принимается. Capability и receipt — opaque RAM-only bearer strings.

Policy читается заново из согласованного дискового снимка. Любая supported
settings запись получает новую revision, даже при неизменных bool; старое
согласие отзывается. UNKNOWN возвращает явный отказ и `encryption_enabled:null`,
`privacy_mode_enabled:null`, `allowed_without_grant:false`, никогда ложный OFF.
Grant проверяет ожидаемые epoch/generation после refresh под тем же authorizer
lock. Изменение во время sheet требует нового явного подтверждения.

Допустимые локальные `sink_kind`: `history-md`, `history-ndjson`,
`history-selected`, `history-action-items`, `history-meeting-report`,
`history-stats-report`, `history-pdf`, `history-html`. Неизвестный sink отклоняется. Backend
file writers получают отдельный namespace:
`plaintext_export:{app_session_id,epoch,capability,expected_policy_generation}`;
`operation_seq` в этот namespace не добавляется. Серверные записи не расходуют
Swift high-water и не возвращают backend receipt. Отсутствующий namespace
допустим только при свежем KNOWN_OFF; переданный null, неполный, лишний или
устаревший context отвергается. Имя sink выбирает серверный writer.

Card B подключает этот context к файловым history/selected/SRT/JSON/CSV/HTML
(включая `generate_html_report`), batch/Obsidian и трём timeline-экспортам,
`run_obsidian_sync`, `prepare_share` и прямым низкоуровневым writers. Render-only
и clipboard варианты не требуют файлового consent; их privacy gates сохраняются.
Автоматический scheduler при ON всегда отказывает, даже при активном ручном grant.

Каждая отдельная запись, включая sharing index с полным content, получает свежую
проверку. Initial precheck не разрешает следующие файлы. При отзыве во время
пакета уже разрешённые файлы сохраняются, дальнейшие не создаются; ответ содержит
`reason` и `partial:true`, если часть выполнена. Batch возвращает точные `files`;
Obsidian — счётчики записанных файлов и не продвигает cursor поверх ошибок;
sharing при сохранённом payload и отказе индекса возвращает `written_file_count:1`.
Scheduler partial сохраняет `path` разрешённого файла, не продолжая pruning или
запись schedule. Такой partial отличается от первоначального отказа без файлов.

`revoke_share_link` также может переписать индекс с текстом остальных пакетов:
при ON требуется namespace, при privacy ON он отказывает даже с grant. Отказ
возвращается явно и не выдаётся за успешный отзыв; TTL продолжает ограничивать
чтение пакетов. Сохранение отзыва без plaintext-перезаписи требует отдельного
изменения хранения индекса и не реализовано в Card B.

После SavePanel/renderer callback Swift фиксирует destination + immutable content
и только затем запрашивает validation. Сервер завершает разрешение в
`validate_for_write` до отправки ответа: revoke до validation запрещает запись,
после validation позволяет закончить ровно эту одну запись. Повторный/меньший
sequence отклоняется и при OFF. Receipt потребляется локальным coordinator
ровно один раз, не передаётся следующему writer и не является session grant.
Неопределённый результат IPC означает отсутствие локальной записи.

Чтение policy/history/settings не создаёт grants. Privacy ON запрещает выдачу
и validation даже при encryption OFF. Закрытие BackendService очищает RAM и
запрещает повторную выдачу. Grant/receipt/session ID не должны попадать в
настройки, бэкапы, diagnostics или логи; internal policy revision не secret.
Это source-контракт, а не подтверждение rollout, live E2E или encryption ON.

## Recording

| Метод | Описание |
|---|---|
| `ping` | Liveness check, возвращает uptime и состояние записи |
| `start_recording` | Начать захват микрофона |
| `stop_recording` | Остановить захват, запустить STT, сохранить в историю |
| `get_recording_state` | Текущее состояние записи и preview текст |
| `set_paste_status` | Обновить статус вставки для элемента истории |
| `handshake` | Инициализация соединения Swift→backend |
| `report_reconnect` | Телеметрия переподключения |
| `report_paste_failure` | Репорт ошибки вставки из Swift |
| `report_hotkey_conflict` | Репорт конфликта хоткея из Swift |

### `ping`
*(service.py → health_check_service.py)*  
Liveness check. Используется `HealthMonitor.swift` (3-секундный тик).  
Нет параметров.  
Returns: `{status, service, version, uptime_sec, is_recording, history_count}`

**Пример:**
```json
Request:  {"id":"1","method":"ping","params":{}}
Response: {"id":"1","ok":true,"result":{"status":"ok","service":"krab-ear-backend","version":"2.0.4","uptime_sec":3721,"is_recording":false,"history_count":142}}
```

### `get_ipc_timing`
*(service.py → ipc_timing.py, source-only: требует отдельного релиза)*

Метаданные этапов одного диагностического IPC-вызова. Для opt-in задайте новый
`id = "ear-diag-" + uuid4().hex` на **каждый** `ping`, `get_recording_state` или
`get_meeting_live_state`; `params` должны быть пустыми. Обычный ответ этих методов
не изменяется. Произвольные ID/методы, непустые params и дополнительные поля
не трассируются. Signing-поля `signature`, `timestamp`, `nonce` допускаются;
ID, совпадающий с auth-значением, не трассируется.

Query: `{"id":"query-1","method":"get_ipc_timing","params":{"request_id":"ear-diag-0123456789abcdef0123456789abcdef"}}`.
Применяются обычные signing/throttle checks; query не выполняет audit I/O.

Returns: `{schema:1, owner_pid, owner_epoch, request_id, known, state, events,
method?}`. Каждый event содержит только `{stage, utc_ns, monotonic_ns}`.
`utc_ns` — Unix epoch nanoseconds для сопоставления с клиентом;
`monotonic_ns` — для разниц времени **в одном процессе/эпохе**. Часы UTC могут
скакать. Время `accepted` начинается после возврата `accept()`, не измеряет
предшествующее ожидание в kernel backlog. Connection/decode, submit/worker,
handler, post-handler privacy/audit, serialize/send разделены. Время внутри
handler не разделено на конкретные locks.

Состояния: `partial` (этапы ещё идут), `complete` (вернулся `sendall`),
`send_failed`, `backstop_timeout`, `incomplete` (`known=false`: потеря этапа,
overflow или повтор ID), `not_found` (нет/вытеснен/не принят, `known=false`),
`contended` (`known=false`: snapshot не стал ждать collector-lock).
`complete` не доказывает получение ответа клиентом, успех handler или завершение
STT/GPU/фоновых задач. После backstop поздний worker не превращает timeout в
успех. Для независимых повторов всегда используйте новый ID.

Буфер process-local: максимум64 ID ×24 этапа, без persistent storage, logging
и background writer. После fork/restart новая epoch и пустой буфер.
Если collector-lock занят при приёме opt-in ID, нельзя исключить пропущенный
duplicate: все сохранённые и последующие trace этой epoch становятся
`incomplete/known=false`. Сами доступные этапы сохраняются для анализа.
Вытеснение очищает список событий даже у ещё работающего worker.
Параметры, текст, response, exception и auth values в буфер не попадают. Это advisory
наблюдение, **не** admission/unload/drain grant. До отдельного разрешённого
релиза текущий runtime не обязан знать этот метод; source-тесты его не заменяют.

### `start_recording`
*(service.py → recording_core_service.py)*  
Начать захват микрофона.  
Нет параметров.  
Returns: `{status: "recording" | "already_recording", is_recording, duration_sec, preview_text}`

**Пример:**
```json
Request:  {"id":"2","method":"start_recording","params":{}}
Response: {"id":"2","ok":true,"result":{"status":"recording","is_recording":true,"duration_sec":0.0,"preview_text":""}}
```

**Самоостановка рекордера (02.12.2026).** Если рекордер сам снял захват
(потолок длительности, пропали кадры микрофона, исключение воркера), а клиент
stop не прислал, следующий `start_recording` финализирует это поколение G1 тем
же конвейером, что `stop_recording` (STT → история), и сразу запускает G2.
Хвост G1 идёт в фоне; результат — terminal-replay `stop_recording` с token G1
(пока идёт — `stop_in_progress`). Без доказательства смерти воркера (жив или
был `recorder_timeout`) ответ прежний: `recorder_stopping` с token G1.
Встреча при самоостановке сама вызывает Core stop со своим token и revision;
`meeting.finished` несёт `item_id` отчёта.

**Немедленная финализация диктовки (05.12.2026).** Диктовку (owner
`dictation`) тот же конвейер финализирует сразу после самоостановки, без
ожидания start/stop, но только при доказанно выключенном privacy (неизвестное
состояние = включён; тогда G1 остаётся активной и ждёт stop, как прежде).
Terminal-ответ такой G1 не подчиняется обычным лимитам replay (300 с, 3 записи)
до первого получившего его `stop_recording` или следующего поколения, но не
дольше 30 минут; после выдачи он живёт ещё обычные 300 с. Replay под privacy
закрыт, `purge_all_data` стирает ответ, рестарт backend его теряет — тогда
текст остаётся только в истории.

### `stop_recording`
*(service.py → recording_core_service.py)*  
Остановить запись, запустить STT pipeline (Whisper → cleanup → diarization → translate → LLM rewrite → paste → save).  
Исключение (F04, 02.12.2026): поколение владельца `meeting` при включённом privacy
(чтение fail-closed) STT не проходит. Ответ `{ok: true, status: "privacy_held",
is_recording: false, privacy_mode_active: true, audio_kept, duration_sec, text: "",
history_id: null, generation_token}`; аудио остаётся на диске (spill `rescue/`
и/или копия `failed_recordings/`) до `purge_all_data` (подробно — `meeting_stop`).
Диктовка под privacy транскрибируется как обычно.

**Спасательная копия звука (04.12.2026).** `failed_recordings/<hex>.wav` (0600,
только аудио, STT по нему не запускается) пишется до STT; под privacy (включён или
неизвестен) — только если spill на диске не подтверждён как полный. Копия
удаляется, когда запись в history подтверждена, spill держит всё аудио или
результат отброшен как дубликат; при `debug_keep_dictation_wav` без privacy она
вместо этого переносится в `debug_duration_wav/`. Иначе (`stt_failed`,
`persist_failed`, `empty_text`, `finalization_failed` после STT) копия остаётся до
`purge_all_data`, а ответ несёт относительный `audio_recovery_path` (при неполной
записи копии путь не отдаётся). Guard'ы тишины/фоновой речи копию не создают.

**История ждёт ремонта приватности (04.12.2026).** Когда новые записи отложены
(см. `repair_privacy_policy`, «Записи истории до ремонта»), расшифровка всё равно
отдаётся: `status: "ok"`, `text`, `history_id: null`, `ts: null`,
`warning: "privacy_repair_required"`. `STT_FINAL` не публикуется, приходит
уведомление `history.privacy_repair_required`, спасательная копия звука и spill
остаются (`audio_recovery_path`, как выше).

Params (все опциональные, fallback на runtime settings):

| Param | Type | Default | Description |
|---|---|---|---|
| `quality_profile` | string | `"balanced"` | `"fast"`, `"balanced"`, `"max"` |
| `cleanup_profile` | string | `"soft"` | `"soft"`, `"strict"` |
| `lang_hint` | string | null | ISO 639-1 language hint |
| `translation_mode` | string | from settings | `"off"`, `"ru_to_es"`, `"es_to_ru"`, `"en_to_ru"`, `"auto"`, `"bilingual_ru_es"` |
| `translate_and_paste` | bool | from settings | Вставить переведённый текст |
| `stop_tail_trim_ms` | int | `180` | Обрезать N мс с конца аудио (0–1200) |

Returns: `{status, text, original_text, translated_text, translation_status, translation_mode, source_lang, target_lang, history_id, ts, duration_sec, silence_detected, background_guard_rejected, ...}`  
Статусы: `"ok"`, `"empty_audio"`, `"empty_text"`, `"already_stopped"`

### `get_recording_state`
*(service.py → recording_core_service.py)*  
Текущее состояние записи и preview текст.  
Нет параметров.  
Returns: `{is_recording, owner, generation_token, start_request_id, owner_revision, finalizing_count, is_finalizing, duration_sec, preview_text, audio_rms, elapsed_sec, session_id}`

`owner_revision` (02.12.2026, F01) — CAS-ревизия активного поколения, та же,
что в ответе `start_recording`; `null`, если активного поколения нет. Нужна
клиенту, потерявшему ответ start: совпадение token + owner + revision доказывает,
что запись его, и её можно остановить token-bound stop.

`is_recording` описывает физический захват. После его остановки STT/history
могут продолжаться: `finalizing_count` — целое число таких поколений,
`is_finalizing` — boolean `finalizing_count > 0`. Активная G2 и finalizing G1
могут существовать одновременно. Owner/token/start request и count снимаются
под одним lifecycle-lock. Признак финализации не содержит текста или токенов G1.

Клиент безопасного рестарта требует физический idle, null owner/token/start request,
exact integer count0 и exact boolean false. Отсутствующее или неоднозначное
поле старого backend означает UNKNOWN/HOLD, а не разрешение рестарта.
Приватность продолжает скрывать `preview_text`; activity-поля сохраняют схему.

### `set_paste_status`
*(service.py)*  
Обновить результат вставки для элемента истории (сообщает backend успех/ошибку paste).  
Params: `{id}` (str, required), `{paste_status}` (str: `"ok"` | `"failed"`)  
Returns: `{updated, id, paste_status}`

### `handshake`
*(service.py)*  
Swift→backend инициализация при подключении. Обмен версиями и capabilities.  
Params: `{agent_version?, capabilities?}`  
Returns: `{backend_version, protocol_version, capabilities}`

### `report_reconnect`
*(service.py)*  
Swift→backend телеметрия переподключения. Публикует `ipc.reconnect` info event
(severity=info, `actionable=false`).  
Отправитель — `IPCReconnectTelemetry.report` (Swift), вызываемый из ОБОИХ путей
восстановления `main+IPCRecovery.swift` (`callWithRecovery` и
`callAsyncWithRecovery`) после успешного повтора вслед за `restartIfDead()`.
Best-effort: сбой отправки не влияет на восстановленный вызов.  
Params: `{attempts, duration_ms}` — оба int; `attempts` = число повторов до успеха
(recovery-путь делает ровно один), `duration_ms` = время от первой неудачи до успеха.  
Returns: `{ok: true}`

> 🔴 До 2026-08-08 метод не вызывался НИКОГДА: телеметрия жила внутри
> IPCClient.callWithReconnect (без бэктиков — метод удалён), у которого не было ни
> одного продового call site с рождения (Phase C C.2, PR #367). Документированный
> ранее параметр `reason` не существовал ни в одном отправителе и ни в хендлере —
> справочник исправлен по факту `_handle_report_reconnect`.

### `report_paste_failure`
*(service.py)*  
Репорт из Swift когда paste не удался (AX denied / app unsupported).  
Params: `{reason, app_bundle_id?, error_code?}`  
Returns: `{ok: true}`

### `report_hotkey_conflict`
*(service.py)*  
Репорт из Swift когда `RegisterEventHotKey` возвращает `eventHotKeyExistsErr`.  
Params: `{hotkey_description?}`  
Returns: `{ok: true}`

---

## History — CRUD

| Метод | Описание |
|---|---|
| `get_history_page` | Страница истории с фильтрами |
| `get_history_item` | Полные детали записи по ID |
| `add_history_item` | Добавить запись вручную |
| `delete_history_item` | Мягкое удаление по ID (tombstone) |
| `cleanup_old_history` | Удалить записи старше N дней |
| `compact_history` | Уплотнить NDJSON, удалить tombstone |
| `import_history_ndjson` | Импорт из внешнего NDJSON файла |

### `get_history_page`
*(history_service.py)*
Страница истории с cursor-based pagination и фильтрами статуса/времени.
Params: `{cursor?, limit?, paste_status?, translation_mode?, translation_status?, from_ts?, to_ts?}`; `limit` по умолчанию `50`.
Returns: `{items: [...], next_cursor: str | null, restore_pending: bool}`.

При privacy mode: `{items: [], next_cursor: null, reason: "privacy_mode_active"}`;
поле `restore_pending` в этой ветке отсутствует. При незавершённом restore обычный
ответ сохраняет доступные `items` и содержит `restore_pending: true` вместе с
`reason: "restore_pending"`. Это предупреждение о возможном смешанном состоянии,
а не отказ в чтении. Клиент должен учитывать `reason`/`restore_pending`, не
приравнивая такой ответ к обычной пустой истории.


### `get_history_item`
*(history_service.py)*  
Возвращает полные детали одной записи истории по ID.  
Params: `{id}` (str, required)  
Returns: HistoryItem object (все поля включая speaker_turns, action_items, tags)

### `add_history_item`
*(history_service.py)*  
Вручную добавить запись в историю.  
Params: `{text, ts?, lang?, duration_sec?, paste_status?, ...}`  
Returns: полный dict добавленной записи (`item.to_dict()`) — содержит `id`, `ts`, `text`, `lang`, `duration_sec`, `paste_status` и прочие поля HistoryItem (не только `{id, ts}`).
Пока история ждёт ремонта приватности — ошибка `error.code = "privacy_repair_required"`, запись не создаётся.

### `delete_history_item`
*(history_service.py)*  
Мягкое удаление записи (tombstone в NDJSON; реальная запись остаётся до compact).  
Params: `{id}` (str, required)  
Returns: `{deleted: true}`; при неполном каскаде — `+ complete: false, reason` (`semantic_index_cleanup_failed` | `cascade_cleanup_failed`)

### `cleanup_old_history`
*(history_service.py)*  
Удаляет записи истории старше указанного числа дней (tombstone).  
Params: `{older_than_days}` (int, по умолчанию 90) — записи с ts старше N дней удаляются  
Returns: `{deleted_count, remaining}`  
Неполное удаление (follow-up #2229 F6): если эмбеддинг не удалён надёжно (`SnapshotNotPersistedError` — вернётся после рестарта), ответ дополняется `complete: false`, `reason` (`semantic_index_cleanup_failed`) и `incomplete_ids`. При полном удалении этих ключей нет.

### `compact_history`
*(history_service.py)*  
Уплотнить NDJSON файл — удалить tombstones, переписать активные записи.  
Нет params.  
Returns: `{ok, before_count, after_count}`

### `import_history_ndjson`
*(history_service.py)*  
Импортирует историю из внешнего NDJSON файла с merge (дубли по ID пропускаются).  
Params: `{path}` (str, absolute path)  
Returns: `{imported, skipped, errors}`

---

## History — Search & Filter

| Метод | Описание |
|---|---|
| `search_history` | Полнотекстовый поиск |
| `fuzzy_search` | Нечёткий поиск |
| `search_with_highlights` | Поиск с подсветкой совпадений |
| `search_by_speaker` | Фильтр по спикеру диаризации |
| `filter_by_confidence` | Фильтр по STT confidence |
| `get_history_overview` | Обзорный срез истории |
| `get_history_stats` | Размер файлов и счётчики |
| `get_history_statistics` | Агрегированная статистика |
| `word_frequency_analysis` | Частотный анализ слов |
| `find_duplicates` | Поиск дублей по текстовому сходству |
| `get_clipboard_history` | Последние N вставленных транскрипций |
| `repaste_item` | Повторная вставка элемента clipboard |
| `get_storage_info` | Размер файлов данных |
| `get_transcripts_path` | Путь к папке транскриптов |

### `search_history`
*(history_service.py)*  
Полнотекстовый поиск по транскрипциям.  
Params: `{query, limit?, date_from?, date_to?, lang?}`  
Returns: `{items: [...], total}`

### `fuzzy_search`
*(history_service.py)*  
Нечёткий поиск по истории транскрипций (approximate string matching).  
Params: `{query, limit?, threshold?}` (threshold: float 0–1, default 0.7)  
Returns: `{items: [...], scores: [...]}`

### `search_with_highlights`
*(history_service.py)*  
Поиск по истории с подсветкой совпадений в результатах.  
Params: `{query, limit?}`  
Returns: `{items: [{...item, highlights: [...]}], total}`

### `search_by_speaker`
*(history_service.py)*  
Возвращает записи истории, в которых участвует указанный спикер.  
Params: `{speaker_id}` (str)  
Returns: `{items: [...]}`

### `filter_by_confidence`
*(history_service.py)*  
Возвращает записи истории, отфильтрованные по STT confidence score.  
Params: `{min_confidence?, max_confidence?, limit?}` (float 0–1)  
Returns: `{items: [...]}`

### `get_history_overview`
*(history_service.py)*  
Возвращает обзорный срез истории для панели управления.  
Params: `{limit?}` (опционально)  
Returns: `{total, recent: [...], oldest_ts, newest_ts, avg_duration_sec}`

### `get_history_stats`
*(history_service.py)*  
Возвращает состояние журналов истории и оценку размера.  
Нет params.  
Returns: `{active_count, deleted_count, file_size_bytes, ...}`  
Privacy mode: все счётчики и размеры = 0, `reason: "privacy_mode_active"` (как у `get_history_overview`).

### `get_history_statistics`
*(history_service.py)*  
Агрегирует статистику по всем активным записям истории за один проход.  
Params: `{date_from?, date_to?}`  
Returns: `{total_recordings, total_duration_sec, total_words, avg_confidence, languages: {...}, ...}`

### `word_frequency_analysis`
*(history_service.py)*  
Анализирует частоту слов по истории транскрипций.  
Params: `{limit?, lang?, date_from?, date_to?}`  
Returns: `{words: [{word, count}, ...], total_unique}`

### `find_duplicates`
*(history_service.py)*  
Находит дублирующиеся транскрипции в истории по текстовому сходству.  
Params: `{threshold?, limit?}` (threshold: float 0–1)  
Returns: `{groups: [[id1, id2, ...], ...], total_groups}`

### `get_clipboard_history`
*(history_service.py)*  
Возвращает последние N вставленных транскрипций из in-memory clipboard_history (≤20).  
Нет params.  
Returns: `{items: [{id, text, ts}, ...]}`

### `repaste_item`
*(history_service.py)*  
Находит текст по history_id в clipboard_history и возвращает для повторной вставки.  
Params: `{id}` (str)  
Returns: `{text, id}`

### `get_storage_info`
*(history_service.py)*  
Возвращает информацию о размере файлов данных Krab Ear.  
Нет params.  
Returns: `{history_bytes, settings_bytes, transcripts_dir_bytes, total_bytes}`

### `get_transcripts_path`
*(history_service.py)*  
Возвращает путь к папке транскриптов и создаёт её при необходимости.  
Нет params.  
Returns: `{path}` (str, абсолютный путь)

---

## History — Tags & Favorites

| Метод | Описание |
|---|---|
| `add_tag` | Добавить тег к записи |
| `remove_tag` | Удалить тег из записи |
| `get_tags` | Теги конкретной записи |
| `search_by_tag` | Записи с указанным тегом |
| `list_all_tags` | Все уникальные теги с count |
| `toggle_favorite` | Переключить флаг избранного |
| `get_favorites` | Все избранные записи |
| `is_favorite` | Проверить, находится ли запись в избранном |

### `add_tag`
*(history_service.py)*  
Добавляет тег к записи истории.  
Params: `{id, tag}` (str, str)  
Returns: `{ok, id, tags: [...]}`

### `remove_tag`
*(history_service.py)*  
Удаляет тег из записи истории.  
Params: `{id, tag}` (str, str)  
Returns: `{ok, id, tags: [...]}`

### `get_tags`
*(history_service.py)*  
Возвращает все теги для конкретной записи.  
Params: `{id}` (str)  
Returns: `{id, tags: [...]}`

### `search_by_tag`
*(history_service.py)*  
Возвращает записи истории с указанным тегом.  
Params: `{tag}` (str)  
Returns: `{items: [...], total}`

### `list_all_tags`
*(history_service.py)*  
Возвращает все уникальные теги с количеством использований.  
Нет params.  
Returns: `{tags: [{tag, count}, ...]}`

### `toggle_favorite`
*(history_service.py)*  
Переключает флаг избранного для записи истории.  
Params: `{id}` (str)  
Returns: `{id, is_favorite}`

### `get_favorites`
*(history_service.py)*  
Возвращает все избранные записи, отсортированные по времени (новые первыми).  
Нет params.  
Returns: `{items: [...]}`

### `is_favorite`
*(history_service.py)*  
Проверяет, находится ли запись в избранном.  
Params: `{id}` (str)  
Returns: `{id, is_favorite}`

---

## History — Export

| Метод | Описание |
|---|---|
| `export_history` | Экспорт в Markdown |
| `export_history_srt` | Экспорт в формат SRT субтитров |
| `export_history_csv` | Экспорт в CSV |
| `export_history_json` | Экспорт в JSON |
| `export_history_markdown` | Экспорт в Markdown (явный) |
| `export_obsidian` | Экспорт в Obsidian-совместимый Markdown |
| `export_html_report` | Экспорт в автономный HTML отчёт |
| `generate_html_report` | Алиас для Swift UI Analytics Dashboard |
| `batch_export` | Пакетный экспорт в нескольких форматах |
| `export_selected_items` | Экспорт выбранных записей (multi-select) |

### `export_history`
*(history_service.py)*  
Экспортирует всю историю в формате Markdown с метаданными и диаризацией.  
Params: `{date_from?, date_to?, limit?}`  
Returns: `{content}` (str, Markdown)

### `export_history_srt`
*(history_service.py)*  
Экспортирует запись истории в формате SRT-субтитров (по speaker_turns).  
Params: `{id}` (str)  
Returns: `{content}` (str, SRT)

### `export_history_csv`
*(history_service.py)*  
Экспорт истории в CSV формат.  
Params: `{date_from?, date_to?}`  
Returns: `{content}` (str, CSV)

### `export_history_json`
*(history_service.py)*  
Экспортирует историю транскрипций в структурированный JSON.  
Params: `{date_from?, date_to?, limit?}`  
Returns: `{content}` (str, JSON)

### `export_history_markdown`
*(history_service.py)*  
Экспортирует историю транскрипций в формате Markdown.  
Params: `{date_from?, date_to?}`  
Returns: `{content}` (str, Markdown)

### `export_obsidian`
*(history_service.py)*  
Экспортирует транскрипции в формат Obsidian-совместимого Markdown с YAML frontmatter.  
Params: `{date_from?, date_to?}`  
Returns: `{content}` (str)

### `export_html_report`
*(history_service.py)*  
Экспортирует историю транскрипций в автономный HTML-отчёт с аналитикой.  
Params: `{date_from?, date_to?}` (опциональные)  
Returns: `{content}` (str, HTML)

### `generate_html_report`
*(history_service.py)*  
Возвращает `{ok, html, path, reason?}` для Analytics Dashboard. Swift запрашивает HTML без записи на стороне backend. Запись выбранного файла проходит через свежую проверку разрешения для `history-html`.
_(documented in history_service.py)_

### `batch_export`
*(history_service.py)*  
Экспортирует историю в нескольких форматах одновременно.  
Params: `{formats: ["json","csv","srt",...], date_from?, date_to?}`  
Returns: `{exports: {format: content, ...}}`


### `export_selected_items`
*(service.py → history_service.py)*  
Экспортирует только указанные записи (multi-select); privacy_mode → отказ.  
Params: `{item_ids, format?, save_to_file?}` — `markdown` (default) или `srt`  
Returns: `{ok, content, entries, path, reason?}`

---

## History — Annotations & Enrichment

| Метод | Описание |
|---|---|
| `set_annotation` | Сохранить заметку к записи |
| `get_annotation` | Получить заметку |
| `search_annotations` | Полнотекстовый поиск по заметкам |
| `enrich_recording` | Авто-заполнение метаданных записи |
| `auto_summarize_batch` | LLM резюме для пакета транскрипций |
| `list_summary_profiles` | Список профилей резюмирования |
| `add_summary_profile` | Добавить профиль резюмирования |
| `generate_auto_title` | Автоматический заголовок |

### `set_annotation`
*(history_service.py)*  
Сохраняет текстовую заметку к записи истории.  
Params: `{id, note}` (str, str)  
Returns: `{ok, id}`

### `get_annotation`
*(history_service.py)*  
Возвращает заметку для записи истории.  
Params: `{id}` (str)  
Returns: `{id, note}` (note может быть null)

### `search_annotations`
*(history_service.py)*  
Полнотекстовый поиск по пользовательским заметкам.  
Params: `{query, limit?}`  
Returns: `{items: [...]}`

### `enrich_recording`
*(metadata_enricher.py)*  
Авто-заполняет поля метаданных: language, sentence_count, word_count, keywords.  
Params: `{id}` (str)  
Returns: `{ok, id, enriched_fields: {...}}`

### `auto_summarize_batch`
*(history_service.py)*  
Генерирует ОДНО сводное LLM-резюме для пакета транскрипций (агрегат, не per-item).  
Params: `{ids?: [...], limit?, profile?}` — пустой/невалидный `ids` → `ok=False`.  
Returns: `{summary, key_points: [...], items_processed, total_words, llm, fallback, error, profile}`  
*(не per-item `summaries` — это единый дайджест по всему пакету.)*

### `list_summary_profiles`
*(history_service.py)*  
Возвращает список всех профилей резюмирования (встроенных + кастомных).  
Нет params.  
Returns: `{profiles: [{name, description, prompt_template}, ...]}`

### `add_summary_profile`
*(history_service.py)*  
Добавляет или заменяет кастомный профиль резюмирования.  
Params: `{name, description, prompt_template}`  
Returns: `{ok, name}`

### `generate_auto_title`
*(service.py)*  
Генерирует автоматический заголовок для транскрибации эвристически.  
Params: `{id?, text?}` — одно из двух required  
Returns: `{title}` (str)

---

## History — Backup & Restore

| Метод | Описание |
|---|---|
| `backup_history` | Создать резервную копию (при encryption ON — encrypted snapshot) |
| `restore_history` | Восстановить из резервной копии (OFF — legacy `copy2`; ON — только из encrypted-снимка, A5.2b2) |
| `list_backups` | Список резервных копий (legacy) + снимки отдельным списком |
| `configure_auto_export` | Настроить расписание авто-экспорта |
| `list_auto_exports` | Список файлов авто-экспорта |
| `get_auto_backup_status` | Статус авто-резервного копирования |
| `get_export_schedule_status` | Статус расписания авто-экспорта |

### `backup_history`
*(history_service.py)*  
Создаёт timestamped-резервную копию `history.ndjson` и `settings.json`.  
Нет params.  
Returns: `{path, size_bytes, ts}`

### `restore_history`
*(history_service.py)*  
Восстанавливает историю из резервной копии (текущий файл заменяется).  
Params: `{backup_path, restore_settings?}`  
Returns (legacy, OFF-профиль): `{ok: true, history_committed: true, restored_entries, backup_date,
transaction_id, pre_restore_backup, filtered_out_lines, semantic_reindex_required}` либо
`{ok: false, reason, restored_entries: 0, backup_date: "unknown", pending?, pre_restore_backup?,
history_committed: false, semantic_reindex_required}` (протокольный отказ legacy-транзакции).

**`restore_settings=true` — только при известной политике приватности** (решение
владельца 04.12). Пока политика неизвестна, весь запрос отклоняется ошибкой
`error.code = "privacy_policy_unknown"`: до докачки и любой записи истории, без
страховочной копии, нового ключа и изменения маркера purge; политика проверяется
повторно под тем же store-lock, что и запись. `restore_settings=false` работает
по прежним правилам и сам политику не меняет. Докатка ранее прерванной
транзакции с настройками из неизвестной политики профиль не выводит (см.
«Докатка legacy» ниже).

Пока история ждёт ремонта приватности (`repair_privacy_policy`, «Записи истории
до ремонта»), восстановление записей отклоняется ошибкой
`error.code = "privacy_repair_required"`.

**Два пути, выбираются по текущей `history_encryption_enabled`.**

**1) OFF-профиль — legacy-бэкап, транзакционно (M04-05, 2026-11-24).** Вместо
`copy2` поверх живых файлов — commit-протокол A5.2b2: проверка всех строк бэкапа
и живого ledger до первой записи (битая/ENC1 строка → `reason:
"legacy_backup_unreadable"`, живые файлы целы); журнал, которого нет в бэкапе, =
пустой; tombstones = бэкап ∪ живые (удалённое после бэкапа не воскресает), строки
истории/статусов с ID из ledger (tombstones ∪ purged) не пишутся; страховочная
копия `backups/backup_prerestore_*` (видна в `list_backups`) → staging → durable
маркер `COMMITTING` (`kind: legacy_plaintext`) → замены (settings последним) →
read-back → `COMMITTED`. Сбой после маркера → `{ok:false, pending:true}`;
следующая точка обслуживания докатывает те же байты из staging (sha256 сверяется
с маркером).

Настройки при докатке: staged `settings.json` записывается, только если живая
политика известна и живой файл побайтно равен копии до restore (замены ещё не
было) или staging (замена уже прошла), то есть после краха его никто не менял.
Иначе (в том числе при отсутствующем или повреждённом файле) живые настройки
остаются, журналы докатываются, а в `warnings` вердикта есть
`settings_not_rolled_forward`. Такая докатка, как и докатка транзакции без
settings, пишет plaintext-журналы только при доказанной живой policy OFF, а
если транзакция несла настройки, ещё и при известной политике приватности.
Иначе отказ `snapshot_policy_mismatch`, живые файлы не меняются, restore
остаётся незавершённым: новые backup и restore ждут (после выключения
шифрования и ремонта неизвестной политики докатка проходит), а диктовка,
`set_settings` и полная очистка работают; очистка удаляет и staging.
Семантический индекс после restore очищается, `semantic_search_status.needs_reindex`
= true до полной перестройки.

Статусы истории и индекса раздельные (ревью EAR2236-RESTORE-QUAL, C):
`history_committed` — журналы зафиксированы (COMMITTED); `semantic_reindex_required`
— индекс обнулён и durable-флаг перестройки стоит (`false` при успехе = сбой сброса
индекса, история при этом уже зафиксирована; при отказе до маркера = «не
требуется»: история не менялась). Searcher не загружен → индекс обнуляется на диске.

Докатка legacy (B): точка обслуживания может прийти не сразу после краха
(auto_backup выключен / privacy ON), процесс в это окно работает. Поэтому staging
объединяется с ТЕКУЩИМ живым ledger (удаления и purge окна не отменяются), а
записи окна, которых нет ни в staging, ни в pre-restore копии, переносятся
(H1, как у encrypted-ветки). Вердикт докатки (`restore_recovery`) несёт
`records_carried`, `delta_records_carried` (строки статусов окна = хвост живого
журнала после базы — pre-restore байтов или байтов staging; переносятся по
порядку, с повторами и без дедупа: статус-дельта без времени, last-write-wins;
база не найдена → весь журнал окна + warning `status_window_base_unknown`),
`records_excluded_deleted`, `records_unparsable`, `warnings` и
`semantic_reindex_required`. Нет pre-restore копии → переносится всё, чего нет в
staging, warning `prerestore_copy_unavailable`. Staging без маркера (kill до
маркера) убирает следующий restore под тем же lock.

Исторически (до M04-05) — legacy `copy2`. Принимает **только
legacy-бэкапы** (`backup_*`, `auto_backup_*`). Каталоги encrypted snapshot'ов,
dot-prefixed (в т.ч. `backups/.staging/`) и любые другие имена отклоняются с
`reason: "unsupported_backup_format"` **до первой копии** — legacy `copy2` поверх
живой истории затирал бы её шифротекстом.

A5.3: если `restore_settings: true` и в бэкапе есть `settings.json`, исходный
файл обязан содержать оба флага `history_encryption_enabled` и
`privacy_mode_enabled` как JSON boolean. Неполная/некорректная пара отклоняется
до копирования истории. До первой записи также проверяются размер конечного
JSON и запрет OFF при наличии ENC1 в будущем наборе журналов. Настройки
сохраняются общим commit с новой внутренней ревизией.

**2) ON-профиль — A5.2b2, восстановление из encrypted-снимка.** Принимает **только**
каталоги снимков (`classify_backup_dir` → `snapshot`). Перед первой заменой
проверяется: контейнмент, манифест известной версии, полный набор из 10 имён
реестра, size + sha256 каждого файла и расшифровка **каждой** строки; под тем же
`history.lock` собирается **объединение** текущих `history_tombstones.ndjson` и
`history_purged_ids.ndjson`, записи из снимка с ID из объединения исключаются из
истории и из дельт, а в выходной ledger пишется само объединение (старый снимок
не может его уменьшить). Далее: pre-restore снимок текущего состояния →
durable `COMMITTING` **до первой замены** → замены → read-back всех 10 →
`COMMITTED`. `COMMITTED` недостижим без read-back.

Params: `{backup_path, restore_settings?}`  
Returns (успех, ON): 
`{ok: true, reason: null, encrypted: true, state: "COMMITTED", transaction_id, snapshot_path, pre_restore_snapshot, restored_entries, backup_date, ledger_blocked, filtered_out}`

- `pre_restore_snapshot` — путь снимка состояния **до** restore (страховка для
  ручного решения владельца; автоматического отката из него нет).
  ⚠️ **Страховка не переживает privacy purge**: `handle_purge_all_data` удаляет
  ключ шифрования из Keychain (иначе выживший AES-ключ расшифровывает pre-purge
  бэкапы), после чего все довенные снимки, включая этот, становятся
  нерасшифровываемыми.
- `restored_entries` — честный счёт активных записей после restore.
- `filtered_out` — сколько записей снимка вычеркнуто по deletion ledger.
- `ledger_blocked` — размер объединения tombstones ∪ purged.
- `backup_date` — `created_at` снимка (UTC ISO-8601), а не имя каталога.

**Отказы (все — до первой записи в живые журналы):**

| `reason` | Когда |
|---|---|
| `restore_settings_unsupported_at_on` | `restore_settings: true` — settings не восстанавливаются никогда (молчание не считается согласием) |
| `history_encryption_operation_unavailable` | ON + legacy-каталог (гейт A5.2a) либо ON при недоступном ключе |
| `unsupported_backup_format` | каталог не снимок (staging, постороннее имя) |
| `snapshot_requires_encryption_on` | снимок ENC1, а текущая политика OFF (тихая расшифровка означала бы понижение policy) |
| `snapshot_policy_mismatch` | снимок снят при `policy_at_capture=off` либо содержит plaintext-строки |
| `snapshot_crypto_unavailable` | ключ недоступен |
| `snapshot_manifest_invalid` | неизвестный формат/версия манифеста, нечитаемый манифест, набор ≠ 10 имён |
| `snapshot_readback_failed` | size/sha256 не совпали, файл отсутствует, лишний файл в снимке |
| `snapshot_line_tampered` | ENC1-строка не расшифровывается (чужой ключ или tamper) |
| `snapshot_ledger_malformed` / `snapshot_ledger_unreadable` | текущий deletion ledger повреждён или не читается |
| `snapshot_record_malformed` | строка снимка не разбирается как JSON-объект |
| `snapshot_recovery_pending` | на диске есть незавершённый restore (после неудачной докачки): блокируются **все** операции с историей — backup любого вида и restore любой ветки, включая OFF/legacy `copy2` |
| `snapshot_pending_operation` | есть незавершённая транзакция снимка (b1) |
| `snapshot_outside_backups_root` | путь вне `data_dir/backups` (вызывающий получает `RuntimeError`, как и раньше) |
| `snapshot_source_symlink` | symlink на пути к снимку или к ledger-журналу |
| `snapshot_stale_staging` | указан неопубликованный staging, а не снимок |
| `snapshot_committed_unverified` | recovery нашёл COMMITTED-маркер restore и убрал staging (`ok: true`, `pending: false`), но живые журналы не подтвердили маркер: `warnings` — `committed_marker_mismatch:<файл…>` / `committed_marker_without_valid_evidence` / `committed_marker_reverify_failed` (после COMMITTED журналы могли легитимно измениться) |
| `snapshot_committed_cleanup_failed` | сверка COMMITTED прошла, но staging убрать не удалось: `warnings` — `committed_staging_cleanup_failed:<тип ошибки>`; сначала снимается только файл маркера (бэкапы идут, `pending: false`), остаток каталога убирает privacy purge; `pending: true`, если и маркер снять не вышло (следующий recovery повторит). При одновременном расхождении журналов приоритет у `snapshot_committed_unverified` |
| `snapshot_policy_unavailable` | флаг политики не читается (fail-closed: доказать ON не смогли) либо политика изменилась под lock |
| `snapshot_destination_exists` | каталог назначения/staging уже существует (в т.ч. transaction_id занят) |
| `snapshot_prepared_missing` | recovery: каталог незавершённой транзакции исчез с диска |
| `snapshot_identity_mismatch` | recovery: каталог по пути `target_snapshot` из restore-маркера — уже не тот снимок (хэш манифеста не совпал с зафиксированным в маркере `target_manifest_sha256`); докатка не выполняется, маркер остаётся (`pending: true`), живые журналы не меняются. Маркер прежней версии без этого поля не блокируется: докатка идёт с `warnings: ["marker_without_snapshot_identity"]` |
| `snapshot_source_unreadable` | файл журнала/снимка не читается или не UTF-8 |
| `snapshot_fsync_failed` | сбой записи/fsync: маркер, staging-файлы или каталог |
| `snapshot_permissions_failed` | не удалось выставить приватные права (0700/0600) |
| `snapshot_apply_failed` | сбой замены живых журналов (файл уже мог быть заменён частью) |
| `snapshot_insufficient_space` | **превентивный disk-guard (A5.2b3)**: на целевом томе меньше места, чем нужно на снимок + страховку. Отказ **до** первой записи — ни staging, ни pre-restore снимка, ни замены журналов; `pending: false` |

При отказе по протоколу **после** durable `COMMITTING` (замена/фиксация/чтение)
на диске остаётся restore-маркер, авто-отката нет, и обслуживание блокируется до
разбора: следующий вызов точки обслуживания докатывает проверенный снимок либо,
если докачка невозможна, оставляет маркер и fail-closed причину.

Поля успешного ответа (проверено по коду, M3/N3/N4):

| Поле | Значение |
|---|---|
| `restored_entries` | строки **восстановленной `history.ndjson`**; `null` — значение неизвестно (см. `warnings`) |
| `restored_entries_verified` | `true` — пересчитано живым стором после COMMITTED; `false` — счётчик был недоступен |
| `restored_entries_source` | `store_count` / `snapshot_lines` / `unknown` |
| `filtered_out_lines` | **строки** (по всем 10 журналам: история + дельты), вычеркнутые по deletion ledger |
| `ledger_blocked` | размер объединения tombstones ∪ purged |
| `records_carried` | H1: сколько записей перенесено из окна pending (только на пути докачки) |
| `records_at_risk` | H1: сколько записей НЕ перенесено — удалённых в окне или неразрешимых |
| `records_excluded_deleted` | из них: удалены в окне pending (перенос не отменяет запрет resurrection) |
| `records_unparsable` | из них: не читаются/не разбираются (попадают и в `warnings`) |
| `warnings` | машинно-читаемый список (например, `restored_entries_unverified`) |

`restored_entries` **никогда** не берётся из значения, не прошедшего проверку:
значение, прочитанное с диска (COMMITTED-маркер в recovery), проверяется на тип,
диапазон и правдоподобие, иначе возвращается 0 с громким предупреждением.

**Recovery (A5.2b2, без отдельного IPC-метода).** Точки входа — **обслуживание**,
а не конструктор `StateStore` (у фасада пять точек создания, а докачка шла до
инициализации Sentry/ErrorBus): `backup_history`, `restore_history`,
`list_backups` (read-only вердикт) и авто-бэкап-цикл. При наличии
restore-маркера вызывается докачка (повторная верификация снимка → применение →
read-back → `COMMITTED`); маркера нет — вызов мгновенно возвращает `None` и ключ
не запрашивается. Целевой снимок берётся из маркера «как записан», поэтому
подмена каталога на symlink после crash отклоняется до докачки.

При невозможности докачки — fail-closed: никакого отката в plaintext, никакого
нового ключа, обычное обслуживание (backup) не стартует, причина
машинно-читаема, путь pre-restore снимка остаётся в ответе.

Вердикт читаем двумя существующими способами (отдельного диагностического
IPC-метода нет — `service.py` в бане волны, это долг):

- `list_backups.restore_recovery` — read-only, всегда актуален (считывается с
  маркера, ничего не пишет и не докатывает);
- `get_auto_backup_status.restore_recovery` + `restore_pending` +
  `blocked_by_pending` — то же плюс влияет на «backup недоступен»;
- `get_diagnostics.restore` (`{restore_pending, restore_recovery}`) — тот же
  сигнал в диагностике (`health_check_service.restore_pending_status`, один
  `iterdir`, без lock'а и без ключа). Причины: `snapshot_recovery_pending` (живой
  маркер), `snapshot_manifest_invalid`/`snapshot_readback_failed` (маркер есть, но
  повреждён), `restore_pending_unknown` (**проверку выполнить не удалось** —
  fail-closed: лучше ложная тревога, чем молчаливое «всё хорошо»).

Пока маркер есть, вердикт читается с диска. После докачки маркера уже нет — и
тогда поверхности показывают **вердикт последней попытки** (что сделано, сколько
записей перенесено, путь страховки): иначе «произошло восстановление» было бы
известно только из логов. Признак `pending` при этом ВСЕГДА берётся с диска.

Форма вердикта: `{ok, pending, reason, state, transaction_id, snapshot_dir,
pre_restore_snapshot, restored_entries, rolled_forward, stale_staging,
extra_markers, snapshot_pending}`. `restored_entries` здесь — из маркера, с
проверкой (см. выше), и 0 означает «непригодно», а не «пусто».

### `list_backups`
*(history_service.py)*  
Возвращает список доступных резервных копий с метаданными.  
Нет params.  
Returns: `{backups: [{path, backup_date, entries, size_mb}, ...], encrypted_snapshots: [{path, restorable, reason}, ...], restore_recovery: {...} | null}`

`backups` содержит **только legacy-копии** (`backup_*`, `auto_backup_*`).
Оборванные авто-копии (`auto_backup_*` без `backup_meta.json`) в список не
попадают, `restore_history` отклоняет их (`unsupported_backup_format`), на диске
они остаются; их число — `get_auto_backup_status.incomplete_backups`.
`restore_recovery` — A5.2b2, read-only вердикт о незавершённом restore (см. выше);
`null`, если маркера нет.

`encrypted_snapshots` (A5.2b1) — снимки нового протокола (`snapshot_*`,
`snapshot_prerestore_*`). Поле `restorable: false` и
`reason: "unsupported_backup_format"` в нём означают «не legacy-копия, не
восстанавливается через `copy2`», а не «восстановление невозможно»: при ON
`restore_history` восстанавливает из этих каталогов (A5.2b2). Поле
восстанавливаемости в UI ещё не обновлено — см. остаток волны.
Каталоги dot-prefixed (в т.ч. приватный staging `backups/.staging/`) в списки не
попадают: восстанавливать из них нечего, а `restore_history` их отклоняет.

### `configure_auto_export`
*(service.py)*  
Настраивает расписание авто-экспорта транскрипций.  
Params: `{enabled, interval_sec?, format?, output_dir?}`  
Returns: `{ok, config}`

### `list_auto_exports`
*(service.py)*  
Список файлов авто-экспорта.  
Нет params.  
Returns: `{exports: [...]}`


### `get_auto_backup_status`
*(service.py → auto_backup.py)*  
Статус авто-резервного копирования: включено, последний/следующий бэкап, счётчики.  
Нет params.  
Returns: `{enabled, last_backup_ts, next_backup_ts, total_backups, incomplete_backups, encrypted_snapshots, interval_hours, max_copies, backups_dir, encryption_on, encryption_operation_unavailable, skipped_reason, last_backup_kind, last_refusal_reason, restore_pending, restore_recovery, blocked_by_pending, disk_space}`

Поля A5.2b2 (B2): `restore_pending` — на диске есть незавершённый restore;
`blocked_by_pending` — обычное обслуживание заблокировано (незавершённый restore
**или** незавершённая транзакция снимка b1), и это же делает
`encryption_operation_unavailable: true`; `restore_recovery` — read-only вердикт
(см. `restore_history`). Причина отказа цикла больше не теряется за общим
`history_encryption_operation_unavailable`: конкретные коды протокола
(например, `snapshot_recovery_pending`) доходят до `skipped_reason` как есть.

Поля наблюдаемости (важно: backend startup и RecordingCore **игнорируют**
результат `check_and_backup`, поэтому причина любого отказа обязана быть видна
здесь):

| Поле | Смысл |
|---|---|
| `total_backups` | только legacy-копии `auto_backup_*` (прежнее значение, не расширяно) |
| `incomplete_backups` | сколько из них оборваны (без `backup_meta.json`) и не восстанавливаются |
| `encrypted_snapshots` | число снимков `auto_snapshot_*` (A5.2b1) |
| `encryption_on` | прочитанный флаг `history_encryption_enabled` |
| `encryption_operation_unavailable` | `true`, если последний цикл **отказал** по политике/протоколу **или** есть незавершённая опубликованная транзакция снимка (её разбирает A5.2b2) |
| `skipped_reason` | машино-читаемая причина: `history_encryption_operation_unavailable`, `snapshot_recovery_pending` |
| `last_backup_kind` | `encrypted_snapshot` / `legacy_plaintext` / `null` — что реально было последним |
| `last_refusal_reason` | причина последнего отказа; переживает рестарт (sidecar `backups/.last_result.json`) |
| `disk_space` | A5.2b3: свободное место по целевым томам (см. ниже). Это **сведения, а не отказ**: при успешном бэкапе поле заполнено, а `skipped_reason`/`last_refusal_reason`/`encryption_operation_unavailable` остаются пустыми |

Долг A5.2a закрыт: `encryption_operation_unavailable` больше не выводится из
одного лишь флага. При ON, когда backup ЖИВ (снимок только что зафиксирован),
поле `false`; при реальном отказе (например, недоступный ключ) — `true`, и
причина видна в `skipped_reason`/`last_refusal_reason`. Эти два сценария
различаются, смешивать их нельзя.

#### A5.2b3 — disk-guard и retention снимков нового протокола

**Превентивный disk-guard.** Перед фазой prepare (и при создании снимка, и при
restore) место на целевом томе проверяется **до первой записи**: ни mkdir staging,
ни pre-restore снимок, ни замена журналов. Отказ —
`snapshot_insufficient_space` с `pending: false` («начали и упали» не бывает).

Порог — **измеренный, а не оценочный**: точный размер бандла ENC1 после
шифрования (`estimate_snapshot_bytes`, построчный проход без ключа) × `copies` ×
запас `1.1`, с полом 64 КБ для крошечных наборов. Уже ENC1-строки переносятся
байт-в-байт, поэтому для полностью зашифрованного профиля порог — это ≈1.1× от
размера журналов (прежний «×1.4 × 1.5 = 2.1×» отказывал даже при 2.0× свободного
места, то есть блокировал бэкапы в нормальном состоянии диска; ревью NIT-2).
Открытая строка растёт ровно на `SENTINEL + base64(nonce+ciphertext+tag)` — на
реальных диктовках это 1.40–1.42× для длинных RU/ES строк и заметно больше для
«микро»-строк, поэтому усреднённый коэффициент врал бы в обе стороны.

`copies` — столько копий действительно пишется в этот каталог: 1 для снимка,
2 для `data_dir` в restore (приватный staging + tmp-копия каждого журнала рядом с
живым), 1 для pre-restore снимка. Пол 64 КБ в тексте отказа отделён от реального
требования («это ПОЛ гарда … реальный расчёт по набору — N байт»).

Место спрашивается у **целевого** тома (`backups` может быть symlink на другой
том; `data_dir` с restore-staging — другой filesystem). Не удалось определить
свободное место (ошибка ФС) — тоже отказ: «место неизвестно» ≠ «место есть».
Причину и место видно в `skipped_reason` и `disk_space`; причина отказа, в
отличие от числа байт, переживает рестарт (sidecar).

**Retention** вызывается только ПОСЛЕ успешного снимка и никогда при отказе.
Семейства и лимиты считаются **отдельно** (три независимых бюджета):

| Семейство | Каталоги | Лимит |
|---|---|---|
| `manual` | `snapshot_<ts>` | `max(3 × max_copies, 21)` — **свой бюджет**, не `max_copies` |
| `auto` | `auto_snapshot_<ts>` | `max_copies` |
| `prerestore` | `snapshot_prerestore_<stamp>` | 3 (константа `PRERESTORE_KEEP`) |

Ручные снимки намеренно не следуют за `max_copies`: этот параметр описывает
авто-цикл, и его применение к ручным бэкапам тихо меняло бы ручное хранение
вслед за настройкой авто. Пол 21 — это три недели ежедневных ручных бэкапов при
типовом `max_copies=7`. Кандидатом на удаление считается только каталог, который
**действительно является снимком** (есть `snapshot_manifest.json`), а не просто
назван как снимок: каталог владельца с именем `snapshot_*` retention не тронет.

Retention сериализован с restore: он выполняется под тем же flock'ом
(`history.lock`) и пропускается, если в `data_dir` есть каталог
restore-staging — **в том числе ещё без маркера** (окно между чтением снимка и
записью маркера). Сбой удаления одного каталога останавливает проход целиком:
строгий порядок «старые → новые», битый старый снимок не должен вытесняться
свежими.

Жёсткие границы (закреплены тестами):

- при живом pending restore **не удаляется ничего** — его pre-restore снимок это
  страховка незавершённой операции (проверяется и до прохода, и перед каждым
  удалением: restore может начаться прямо посреди него);
- legacy `backup_*` / `auto_backup_*` при ON **не удаляются никогда** — там могут
  лежать plaintext-копии, инвентаризация которых принадлежит A5.2c и решению
  владельца; `backups/.staging/` и посторонние имена — тоже;
- OFF-профиль в это поле не заходит: прежнее поведение (legacy `copy2` +
  `_prune_old_backups`) не меняется ни в чём.

**`disk_space`** (одинаковый в `get_auto_backup_status` и `get_diagnostics`):

```json
{"checked_at": "…", "journals_bytes": 12345,
 "targets": {"backups": {"path": "…/backups", "queried": "…", "free_bytes": 1,
                         "total_bytes": 2, "error": null},
             "data":    {"path": "…", "free_bytes": 1, "total_bytes": 2, "error": null}}}
```

`required_bytes_one_copy` в отчёте НЕТ намеренно: точное требование требует
прохода по журналам, а статус зовётся из UI часто. Требование живёт в тексте
отказа и в логе гарда.

`free_bytes: null` + `error` = «определить не удалось» (не «место кончилось»);
пустой `targets` = не удалось построить отчёт вовсе. Оба состояния диагностика
показывает как есть и не подменяет нулём.

### `backup_history`
*(history_service.py)*  
Создаёт резервную копию истории. При `history_encryption_enabled=true` создаётся
**encrypted snapshot** всех десяти управляемых журналов с durable-манифестом
(каталог `backups/snapshot_<ts>`, все строки `ENC1:`), а не legacy
plaintext-копия. Восстановление из снимков — A5.2b2.  
Нет params.  
Returns: `{backup_path, size_mb, entries, ok, reason, encrypted, state, transaction_id}`

### `get_export_schedule_status`
*(service.py → export_scheduler.py)*  
Статус расписания авто-экспорта.  
Нет params.  
Returns: `{enabled, format, interval_hours, output_dir, last_export_ts, next_export_ts, total_exports}`

---

## History — Deduplication & Integrity

| Метод | Описание |
|---|---|
| `check_duplicate` | Проверить одну транскрипцию на дублирование |
| `run_deduplication` | Полное сканирование истории на дубли |
| `get_dedup_stats` | Статистика дедупликатора |
| `check_integrity` | Проверка целостности данных |
| `repair_integrity` | Исправление проблем целостности |
| `merge_recordings` | Объединить записи истории в одну |
| `preview_merge` | Предпросмотр объединения без записи |

### `check_duplicate`
*(service.py)*  
Проверяет, является ли текст дубликатом существующей записи в истории.  
Params: `{text, threshold?}` (float 0–1, default 0.9)  
Returns: `{is_duplicate, matched_id?, similarity?}`

### `run_deduplication`
*(service.py)*  
Сканирует всю историю и возвращает отчёт о дублирующихся транскрипциях.  
Params: `{threshold?, auto_delete?}`  
Returns: `{groups: [...], total_groups, deleted?}`

### `get_dedup_stats`
*(service.py)*  
Возвращает статистику дедупликатора за текущую сессию.  
Нет params.  
Returns: `{checked, duplicates_found, chars_saved}`

### `check_integrity`
*(health_check_service.py)*  
Проверяет целостность файлов данных Krab Ear (history.ndjson, settings.json).  
Нет params.  
Returns: `{ok, issues: [...], checked_files}`

### `repair_integrity`
*(service.py)*  
Исправляет автоматически устраняемые проблемы целостности данных.  
Нет params.  
Returns: `{fixed, skipped, details}`. Ремонт NDJSON пропускается при неизвестной политике, включённой приватности или шифровании, а также при наличии записей ENC1.


### `merge_recordings`
*(service.py → recording_merger.py)*  
Объединяет несколько записей истории в одну новую.  
Params: `{item_ids, delete_originals?, separator?}` — минимум 2 ID  
Returns: словарь новой записи истории + `merged_from, deleted_originals, deleted_ids, skipped_protected_ids`  
Неполное удаление (follow-up #2229 F6): если эмбеддинг не удалён надёжно (`SnapshotNotPersistedError` — вернётся после рестарта) или другой вторичный каскад упал, ответ дополняется `complete: false`, `reason` (`semantic_index_cleanup_failed` | `cascade_cleanup_failed`) и `incomplete_ids`. При полном удалении этих ключей нет.

### `preview_merge`
*(service.py → recording_merger.py)*  
Предпросмотр объединённой записи без сохранения; privacy_mode → отказ.  
Params: `{item_ids, separator?}`  
Returns: `{preview: true, merged_from, item_count, ...}`

---

## Settings & Profile Presets

| Метод | Описание |
|---|---|
| `get_settings` | Все текущие настройки |
| `set_settings` | Обновить настройки (partial) |
| `apply_profile_preset` | Применить пресет профиля |
| `list_profile_presets` | Список пресетов профилей |
| `get_notification_preferences` | Настройки уведомлений |
| `set_notification_preferences` | Обновить уведомления |
| `export_settings` | Экспорт в JSON файл |
| `import_settings` | Импорт из JSON файла |
| `list_settings_backups` | Список rolling бэкапов |
| `restore_settings_backup` | Восстановить из бэкапа |
| `create_manual_settings_backup` | Ручной бэкап настроек |
| `get_voice_gateway_credential` | VG URL + нередактированный API-ключ |
| `repair_privacy_policy` | Явный ремонт неизвестной политики приватности |

### `get_settings`
*(settings_service.py)*  
Возвращает текущие настройки. Для privacy берётся свежий снимок политики под блокировкой. При неизвестной политике ответ содержит `privacy_mode_enabled=true`. Только подтверждённый OFF возвращает строку `live_subs_policy_epoch` для захвата системного аудио. Метка обозначает период непрерывно разрешённого захвата и сохраняется при обычной записи настроек. Политика экспорта получает новую ревизию при каждой записи.
Нет params.  
Returns: словарь настроек внутри `result`. Поля состояния политики:
`privacy_policy_state` (`"known"` / `"unknown"`), `privacy_policy_reason` (машинная причина UNKNOWN или `null`) и `privacy_policy_repairable`. Последнее поле показывает, может ли помочь `repair_privacy_policy`.

### `repair_privacy_policy`
*(settings_service.py → StateStore.repair_privacy_policy)*  
Явное действие владельца для профиля с неизвестной политикой: нет `settings.json` или файл не задаёт политику. Итог ремонта — всегда privacy ON. Выключить приватность владелец потом может обычным переключателем.

Шифрование истории ремонт не угадывает. Оно включается, если есть хоть одно доказательство: ENC1 в журналах, нерегулярный или непроверяемый журнал, encrypted snapshot в `backups/`, флаг ON в выбранной или любой другой копии настроек, флаг ON в самом битом `settings.json` (даже обрезанном), ключ в keystore (read-only проба без чтения секрета), запись `.purge-encryption-evidence`, оставленная privacy-purge (свидетельством считается любой узел на этом имени, даже непроверяемый; следующая успешная запись настроек его убирает). При ON ключ обязан быть доступен. Выключено — только если доказательств нет и ключа доказуемо нет; если наличие ключа определить не удалось, ремонт отказывает.

**Новый ключ** ремонт создаёт только после полной очистки, подтвердившей уничтожение прежнего (запись `ENC1 KEY_DESTROYED` в свидетельстве), когда keystore прямо отвечает «ключа нет», а в журналах, `backups/` и staging восстановления нет ни `ENC1`, ни encrypted snapshot, ни непроверяемого (симлинк, нечитаемый или не UTF-8 файл). Недоступный keystore, неподтверждённое удаление и платформа без keystore новый ключ не разрешают. В этом случае намерение пишется в аудит до создания ключа.

**Записи истории до ремонта (04.12.2026).** Новые записи истории не пишутся, ни открыто, ни с новым ключом, пока одновременно: политика приватности неизвестна; остался признак очистки (`.purge-encryption-evidence`, признак, который текущий процесс не смог записать, или незавершённый intent очистки, перед которой этот же процесс не доказал, что шифрования быть не могло); в читаемых настройках нет явного boolean `history_encryption_enabled`. Явный флаг действует по обычным правилам. Строки из одного `id` (удаления, ledger) пишутся. Отказ писателей — `error.code = "privacy_repair_required"`; диктовка отдаёт текст (см. `stop_recording`); миграция шифрования ничего не переписывает и ключ не создаёт. Состояние снимает ремонт или настройки с явной парой флагов.

Прочие настройки берутся из самой новой настоящей копии `settings_backups/`: явная пара флагов и действительная ревизия policy. Синтетические снимки без ревизии не выбираются; при неизвестной policy `set_settings` снимок `before_set` не создаёт. Секреты из копий не восстанавливаются, настройки, закреплённые env, из копии не берутся. Если подходящей копии нет, берутся дефолты. Копия с битым содержимым пропускается. Копия сверх предела чтения (16 МиБ) не читается и базой не становится, но считается возможным признаком шифрования: ремонт не подтверждает «шифрование выключено», а очистка сохраняет признак и продолжается; если каталог копий или копию нельзя прочитать (права, не обычный файл) или перечисленная копия исчезла во время чтения, ремонт отказывает: последняя целая копия неизвестна. Очистка, идущая во время ремонта или начавшаяся после его старта, тоже отменяет запись: прочитанное до очистки после неё не появляется.

Строгий аудит намерения `privacy_policy_repair_intent` пишется до записи; если он не подтверждён, ничего не пишется. Затем битый `settings.json` сохраняется рядом как `settings.json.corrupt-<UTC>` (0600; privacy-purge их удаляет), запись о копии синхронизируется в каталоге, и только потом записываются настройки. Старые копии сверх пяти удаляются только после успешной записи. После записи — `privacy_policy_repaired` (его исход в `completion_audit`). При сбое до замены файла — `privacy_policy_repair_failed`; если файл уже заменён, но fsync каталога не прошёл, — `privacy_policy_repair_commit_unknown` (новые настройки видимы, долговечность не подтверждена; ответ — ошибка IPC). Уже известная политика не переписывается.

Params: `{confirm: true}`. Значение строго JSON `true`, иначе ошибка.  
Returns:
- `{ok: true, already_known: true}`;
- `{ok: true, previous_reason, history_encryption_enabled, encryption_evidence, source, completion_audit}`, где `source` — `"defaults"` или `"backup:<id>"`; при создании нового ключа добавляется `new_history_key: true`;
- `{ok: false, reason}`, где `reason` — одно из:
  - `not_repairable` (симлинк, нерегулярный или нечитаемый файл, ошибка провайдера);
  - `encryption_unavailable`;
  - `encryption_state_unknown`;
  - `backups_unreadable` (каталог копий или копия не читаются либо копия исчезла);
  - `timeline_purge_in_progress` (идёт очистка или она случилась после старта ремонта; повторить);
  - `plaintext_policy_unavailable` (очистка не завершена: сначала успешный `purge_all_data`);
  - `audit_unconfirmed`.

### `set_settings`
*(settings_service.py)*  
Обновляет одно или несколько полей настроек. Принимает любое подмножество.  
Params: `{key: value, ...}`  
Returns: сохранённый словарь настроек с редактированными секретами.

A5.3: переданные privacy/encryption-флаги принимаются только как JSON boolean;
строки и числа не нормализуются в разрешающий `false`. Непереданные флаги
сохраняются. Для восстановления неизвестной policy нужна явная пара обоих
флагов (`restore_settings_backup`, `import_settings` и `restore_history` с
`restore_settings=true` этого не делают: при неизвестной политике они
отказывают). Конфликт ревизии означает отказ без записи: сначала перечитать настройки.

### `apply_profile_preset`
*(settings_service.py)*  
Применяет пресет настроек профиля, сохраняет и сбрасывает кэш.  
Params: `{preset_name}` — `"default"`, `"meeting"`, `"translation"`, `"call_recording"`  
Returns: `{ok, preset_name, applied_settings: {...}}`

### `list_profile_presets`
*(settings_service.py)*  
Возвращает список доступных пресетов профилей с описаниями и значениями.  
Нет params.  
Returns: `{presets: [{name, description, settings}, ...]}`

### `get_notification_preferences`
*(settings_service.py)*  
Возвращает текущие настройки уведомлений из хранилища настроек.  
Нет params.  
Returns: `{notify_confidence_warn, notify_errors, notify_restart, ...}`

### `set_notification_preferences`
*(settings_service.py)*  
Обновляет настройки уведомлений. Принимает любое подмножество полей.  
Params: `{notify_confidence_warn?, notify_errors?, ...}`  
Returns: `{ok}`

### `export_settings`
*(settings_service.py)*  
Экспортирует текущие настройки в JSON-файл, исключая чувствительные поля (API ключи).  
Params: `{path}` (str, absolute path)  
Returns: `{ok, path, excluded_fields: [...]}`

### `import_settings`
*(settings_service.py)*  
Импортирует настройки из JSON-файла, объединяя с текущими.
Params: `{file}` (str)
Returns: `{imported, skipped, errors}`

**Только при известной политике приватности** (решение владельца 04.12): иначе
`error.code = "privacy_policy_unknown"` — файл не читается и ничего не пишется,
даже с явной парой флагов. Политика проверяется повторно под одним store-lock с
записью. Выход — тот же, что у `restore_settings_backup`.

Требования A5.3 к исходным policy-флагам и конфликтам ревизии те же, что у
`set_settings`; неоднозначный JSON с повторяющимися ключами отклоняется.

### `list_settings_backups`
*(settings_service.py)*  
Возвращает список бэкапов настроек, от новых к старым.  
Нет params.  
Returns: `{backups: [{name, ts, reason}, ...]}`

### `restore_settings_backup`
*(settings_service.py)*  
Восстанавливает настройки из указанного бэкапа и сохраняет их.  
Params: `{backup_id}` (str)
Returns: `{restored_settings, backup_id, warning?, dropped_fields?}`;
секреты в `restored_settings` редактируются.

**Только при известной политике приватности** (решение владельца 04.12). Пока
`privacy_policy_state` равен `"unknown"` (по любой причине, включая отсутствие
`settings.json` или ревизии), ответ — ошибка `error.code =
"privacy_policy_unknown"`: ничего не пишется, копия «до восстановления» не
создаётся, ротация копий не запускается. Политика проверяется до чтения копии и
повторно под одним store-lock с записью. Выход из неизвестной политики —
`repair_privacy_policy`; после него восстановление снова доступно. Исключение:
если оба флага на месте и недостаёт только ревизии, ремонт отвечает
`not_repairable`, а ревизию добавляет стартовая миграция при перезапуске backend.

A5.3: полный restore требует обоих исходных policy-флагов типа JSON boolean
до миграции/нормализации. Отсутствующий или некорректный флаг означает отказ,
а не восстановление значения по умолчанию. Успешная запись получает новую
внутреннюю ревизию; ревизия из бэкапа не переносится.

### `create_manual_settings_backup`
*(settings_service.py)*  
Создаёт ручной бэкап текущих настроек с произвольной причиной.  
Params: `{reason?}` (str)  
Returns: `{ok, backup_name}`


### `get_voice_gateway_credential`
*(service.py → settings_service.py)*  
Узкоскоуповый нередактированный источник VG-креденшела (URL + API-ключ) для прямого WS из Swift.  
Нет params.  
Returns: `{ok, voice_gateway_url, voice_gateway_api_key}`

---

## Translation

| Метод | Описание |
|---|---|
| `translate_text` | Перевод текста |
| `translate_selection` | Перевод выделенного текста из любого приложения |
| `clear_translation_cache` | Очистить LRU-кэш переводов |

### `translate_text`
*(translation_service.py)*  
Отдельная IPC-команда перевода текста для UI и будущих workflow.  
Params: `{text, mode?}` — mode: `"ru_to_es"`, `"es_to_ru"`, `"en_to_ru"`, `"auto"`, `"bilingual_ru_es"`  
Returns: `{translated, source_lang, target_lang, mode}`

### `translate_selection`
*(translation_service.py)*  
Переводит выделенный текст из любого приложения (Phase 2A workflow — Cmd+Shift+T).  
Params: `{text, mode?}`  
Returns: `{translated, source_lang, target_lang}`


### `clear_translation_cache`
*(service.py)*  
Очищает персистентный LRU-кэш переводов: in-memory и `translation_cache.json`.  
Нет params.  
Returns: `{ok, entries_cleared}`

---

## Glossary & Vocabulary

| Метод | Описание |
|---|---|
| `set_translation_glossary_item` | Добавить/обновить пару глоссария |
| `remove_translation_glossary_item` | Удалить пару из глоссария |
| `get_glossary_suggestions` | Предложения для глоссария из истории |
| `suggest_medical_glossary_terms` | Мед. термины auto-learn |
| `apply_glossary_suggestions` | Применить выбранные предложения |
| `export_glossary_csv` | Экспорт глоссария в CSV |
| `import_glossary_csv` | Импорт CSV в глоссарий |
| `get_vocabulary_suggestions` | Предложения для STT vocabulary |
| `get_smart_vocabulary_suggestions` | Умные предложения vocabulary из паттернов |
| `add_stt_hotword` | Добавить STT hotword |
| `remove_stt_hotword` | Удалить STT hotword |
| `list_stt_hotwords` | Список STT hotwords |
| `add_hotword` | Добавить триггерное слово |
| `remove_hotword` | Удалить триггерное слово |
| `get_hotwords` | Список триггерных слов |
| `check_hotwords` | Проверить текст на триггерные слова |
| `add_phonetic_entry` | Добавить/обновить запись фонетического словаря |
| `list_phonetic_entries` | Все записи фонетического словаря |
| `remove_phonetic_entry` | Удалить запись фонетического словаря |
| `get_auto_glossary` | Auto-glossary из кэша (privacy-gate) |
| `refresh_auto_glossary` | Пересчитать auto-glossary из истории |

### `set_translation_glossary_item`
*(translation_service.py)*  
Добавляет/обновляет одну пару глоссария перевода (`source→target`).  
Params: `{source, target, lang_pair?}`  
Returns: `{ok, glossary_size}`

### `remove_translation_glossary_item`
*(translation_service.py)*  
Удаляет одну пару из глоссария перевода.  
Params: `{source}` (str)  
Returns: `{ok, removed}`

### `get_glossary_suggestions`
*(translation_service.py)*  
Анализирует историю переводов и предлагает пары `source→target` для глоссария.  
Params: `{limit?}`  
Returns: `{suggestions: [{source, target, confidence}, ...]}`

### `suggest_medical_glossary_terms`
*(glossary_auto_learn.py)*  
Мед. домен auto-learn: предлагает пары ES↔RU из истории переводов.  
Params: `{limit?}`  
Returns: `{suggestions: [{source, target, domain}, ...]}`

### `apply_glossary_suggestions`
*(glossary_auto_learn.py)*  
Применяет выбранные мед. термины в `translation_glossary`.  
Params: `{suggestions: [{source, target}]}`  
Returns: `{ok, applied}`

### `export_glossary_csv`
*(service.py)*  
Экспортирует `translation_glossary` в CSV-строку.  
Нет params.  
Returns: `{csv}` (str)

### `import_glossary_csv`
*(service.py)*  
Импортирует CSV в `translation_glossary` (merge или replace).  
Params: `{csv, mode?}` — mode: `"merge"` | `"replace"`, default `"merge"`  
Returns: `{ok, imported, skipped}`

### `get_vocabulary_suggestions`
*(translation_service.py)*  
Анализирует историю транскрибаций и предлагает слова для STT vocabulary.  
Params: `{limit?}`  
Returns: `{suggestions: [{word, frequency}, ...]}`

### `get_smart_vocabulary_suggestions`
*(service.py)*  
Предложения для словаря STT на основе паттернов использования.  
Params: `{limit?}`  
Returns: `{suggestions: [{word, score, reason}, ...]}`

### `add_stt_hotword`
*(stt_management_service.py)*  
Добавляет термин в список STT hotwords (используются в initial_prompt Whisper).  
Params: `{word}` (str)  
Returns: `{hotwords: [...], truncated}` — список, который РЕАЛЬНО сохранил `set_settings` (после нормализации). Если слова в сохранённом списке нет — ошибка `stt_hotword не сохранён`, а не ложный успех.

### `remove_stt_hotword`
*(stt_management_service.py)*  
Удаляет термин из списка STT hotwords.  
Params: `{word}` (str)  
Returns: `{hotwords: [...]}` — сохранённый список; если слово осталось — ошибка `stt_hotword не удалён`.

### `list_stt_hotwords`
*(stt_management_service.py)*  
Возвращает текущий список STT hotwords.  
Нет params.  
Returns: `{hotwords: [...], total}`

### `add_hotword`
*(hotword_detector.py)*  
Добавляет горячее слово для отслеживания в транскрипциях.  
Params: `{word}` (str)  
Returns: `{ok}`

### `remove_hotword`
*(hotword_detector.py)*  
Удаляет горячее слово.  
Params: `{word}` (str)  
Returns: `{ok}`

### `get_hotwords`
*(hotword_detector.py)*  
Список горячих слов для детектора.  
Нет params.  
Returns: `{hotwords: [...]}`

### `check_hotwords`
*(hotword_detector.py)*  
Проверяет текст на наличие горячих слов.  
Params: `{text}` (str)  
Returns: `{found: [...], count}`


### `add_phonetic_entry`
*(service.py → phonetic_vocab_service.py)*  
Добавляет или обновляет запись фонетического словаря (canonical + варианты).  
Params: `{canonical, variants}` — обе обязательны  
Returns: `{ok, canonical, variants}`

### `list_phonetic_entries`
*(service.py → phonetic_vocab_service.py)*  
Возвращает все записи фонетического словаря.  
Нет params.  
Returns: `{ok, entries: [{canonical, variants}, ...]}`

### `remove_phonetic_entry`
*(service.py → phonetic_vocab_service.py)*  
Удаляет запись фонетического словаря по canonical.  
Params: `{canonical}` (обязателен)  
Returns: `{ok, canonical, removed}`

### `get_auto_glossary`
*(service.py)*  
Возвращает текущий auto-glossary из кэша без пересчёта; privacy_mode → пустой список.  
Нет params.  
Returns: `{ok, terms, count, from_cache}`

### `refresh_auto_glossary`
*(service.py)*  
Принудительно пересчитывает auto-glossary из истории транскрибаций (privacy-gate).  
Params: `{window_days?, top_n?}` (default 7 / 30)  
Returns: `{ok, terms, count, refreshed}`

---

## STT Management

### `transcribe_ephemeral_call`

Телефонный запрос Voice Gateway к единственному владельцу GigaAM. Параметры:
`request_id` (идентификатор внутри подписанных params), `audio_wav_b64`
(PCM16 mono WAV, 8/16 кГц, ≤25 с), `language="ru"`, `deadline_monotonic`
(абсолютный monotonic-дедлайн этого хоста, остаток ≤25 с). Полный JSON-конверт
с подписью/newline ограничен 1 MiB; этот предел дополнительно ограничивает
длительность 16 кГц WAV после base64.

Ответ `result`: `status=ok|busy|not_ready|timeout|privacy_mode|closing|error`,
`text` (пустой при отказе), `reason` при известной причине. Успех несёт фактические
`engine`, `adapter`, `mode`, `model`, `transport`, `language`, `confidence` и
`confidence_source`. GigaAM confidence имеет источник `constant`.

Поддержан только уже загруженный subprocess-адаптер: холодная модель и другие
транспорты дают `not_ready`, занятая диктовка — `busy`. Lazy-load, история,
перевод и диаризация не запускаются. Privacy проверяется строго в owner до
admission и перед ответом; повреждённые настройки закрывают доступ. Истёкший
клиентский deadline не убивает worker: owner дочитывает поздний ответ и удаляет
WAV, сохраняя pin/занятость. Shutdown закрывает admission; незаконченный drain
возвращает `False` и сохраняет используемый transcriber.

REST использует метод только для `request_profile=voice_gateway_call`
и `language=ru`. Сокет: `KRAB_EAR_SOCKET`, иначе стандартный endpoint native
BackendService в `~/Library/Application Support/KrabEar/krabear.sock`.
IPC-подпись берётся из `IPC_SIGNING_ENABLED/IPC_SIGNING_SECRET`; параметры формы
её не меняют. Отказ privacy/подписи/IPC throttle → HTTP 403 без fallback;
throttle выполняется до проверки privacy владельцем. Model busy/not-ready →503,
timeout →504. Auto/ES/EN идут общим STT, но всегда без history, диаризации,
prompt-контекста владельца и multipass. Предварительный бюджет профиля — 8 с;
включение Gateway требует отдельной runtime qualification.

| Метод | Описание |
|---|---|
| `warmup_stt` | Ручной STT warmup |
| `unload_stt_model` | Подтвердить освобождение GigaAM owner (не всех STT-моделей) |
| `get_stt_residency` | Наблюдательный nonwarming snapshot собственного backend STT owner |
| `warmup_rewriter` | Ручной LLM warmup probe |
| `select_model` | Умный выбор STT модели |
| `get_stt_routing_decision` | Debug: результат scored adapter selection |
| `list_normalization_profiles` | Список профилей нормализации текста |
| `add_normalization_profile` | Добавить профиль нормализации текста |
| `apply_normalization_profile` | Применить профиль нормализации к тексту |
| `remove_normalization_profile` | Удалить профиль нормализации текста |
| `list_stt_engines` | Все известные STT-движки (включая отключённые) |
| `list_voice_commands` | Справочник голосовых команд диктовки |

### `warmup_stt`
*(stt_management_service.py)*  
Ручной запуск STT warmup — полезен после смены профиля или модели.  
Нет params.  
Returns: `{ok, model, duration_ms}`

### `unload_stt_model`
*(stt_management_service.py)*  
Подтверждает освобождение GigaAM owner. Busy/inflight/call pin или неподтверждённый
cleanup дают `unloaded:false`; cache сохраняется до подтверждённого close.
Manual unload поддержан GigaAM PyTorch/subprocess owner с явным idle/cleanup
контрактом; MLX/unsupported owner отклоняется ДО destructive close, с сохранением
model/executor/cache. Lifecycle close этим API не меняется.
`unloaded:true` означает подтверждённое освобождение/отсутствие этого owner,
не замер освобождённой RAM и не выгрузку Whisper/pyannote/REST worker.
Нет params. Returns: `{unloaded: bool, error: str | null}`.

### `get_stt_residency`
*(stt_management_service.py)*
Только наблюдение собственного backend owner, без модели/worker creation,
MLX import, warmup, inference, history или Keychain. Нет params.
Returns: `{owner:"backend", owner_pid:int, configured:{profile,model}, whisper,
gigaam}`; при отсутствии engine: `{owner:"backend",state:"unavailable"}`.
GigaAM component snapshot: `{state,model,transport,pid,inflight}`; PyTorch owner
также `call_pins`, MLX inflight неизвестен (null). Whisper: `{configured_transport,
state,in_process,worker}`; оба observed owner имеют component schema и читаются
независимо от текущего флага, чтобы hot reload не скрыл retained model/child.
Aggregate precedence: busy→unknown→loaded→unloaded; unloaded требует обоих unloaded.
State: `unloaded|loaded|busy|unknown`. Whisper `model` выдаётся только для двух
точных публичных source-default IDs (`mlx-community/whisper-large-v3-mlx`,
`mlx-community/whisper-large-v3-turbo`); произвольные raw ID/имена/относительные
и абсолютные пути имеют неизвестное происхождение и дают null без FS/network
probe. Configured model отдельно от observed model.
Занятый lock даёт busy, live Whisper child без model metadata даёт unknown/null.
Это момент наблюдения, не атомарная гарантия готовности следующего запроса/звонка.

REST: существующий auth-gated `GET /v1/readiness` добавляет `stt_residency` с
`owner:"rest"` только после auth. Legacy `overall_ready`, `components` и HTTP
200/503 по наличию cache не меняются. Backend snapshot не сообщает состояние
отдельного REST процесса; child metadata protocol не расширялся.

### `warmup_rewriter`
*(service.py)*  
Ручной запуск LLM rewriter warmup probe (для кнопки "Load Model" в GUI).  
Нет params.  
Returns: `{ok, status, latency_ms}`

### `select_model`
*(stt_management_service.py)*  
Умный выбор STT-модели на основе условий записи (длительность, нагрузка, язык).  
Params: `{duration_hint_sec?, lang_hint?}`  
Returns: `{model, reason}`

### `get_stt_routing_decision`
*(stt_management_service.py)*  
Возвращает результат scored STT adapter selection для отладки.  
Params: `{lang?, duration_sec?}`  
Returns: `{adapters: [{name, score, reason}, ...], selected}`

### `list_normalization_profiles`
*(service.py)*  
Возвращает список всех профилей нормализации текста.  
Нет params.  
Returns: `{profiles: [{name, description}, ...]}`


### `add_normalization_profile`
*(service.py)*  
Добавляет пользовательский профиль нормализации текста.  
Params: `{name, rules?, description?, overwrite?}` — `name` обязателен  
Returns: `{profile: {...}}`

### `apply_normalization_profile`
*(service.py)*  
Применяет профиль нормализации к тексту.  
Params: `{text, profile_name}` — `profile_name` обязателен  
Returns: `{text, profile_name}`

### `remove_normalization_profile`
*(service.py)*  
Удаляет пользовательский профиль нормализации текста.  
Params: `{name}` (обязателен)  
Returns: `{removed, name}`

### `list_stt_engines`
*(service.py → stt_management_service.py)*  
Перечисляет все известные STT-движки, включая отключённые-но-установленные (для model-picker).  
Нет params.  
Returns: `{ok, engines: [{name, display_name, available, ...}, ...]}`

### `list_voice_commands`
*(service.py → stt_management_service.py)*  
Возвращает статический справочник голосовых команд диктовки.  
Params: `{language?}` — фильтр по языку (`"ru"`, `"es"`, `"en"`); без него — все языки  
Returns: `{ok, languages, commands: [{language, phrase, action, description}, ...]}`

---

## Audio — Devices & Analysis

| Метод | Описание |
|---|---|
| `list_audio_inputs` | Список аудиовходов для GUI пикера |
| `get_audio_devices` | Список аудиоустройств с деталями |
| `test_microphone` | Тест микрофона: RMS/peak |
| `check_mic_noise` | Pre-flight: RMS/peak + профиль фонового шума |
| `analyze_audio_quality` | Pre-flight анализ качества аудиофайла |
| `analyze_silence` | Обнаружение тишины в аудиофайле |
| `get_audio_info` | Метаданные аудиофайла |
| `get_waveform` | Waveform данные для GUI |
| `check_audio_duplicate` | Аудио-фингерпринтинг для обнаружения дублей |
| `profile_noise` | Профилирование фонового шума |
| `analyze_word_timing` | Анализ ритма речи по таймстемпам |
| `analyze_speech_pace` | Темп речи: WPM/CPM и категория |

### `list_audio_inputs`
*(service.py → recording_core_service.py)*  
Список доступных аудиовходов для GUI пикера.  
Нет params.  
Returns: `{inputs: [{index, name, channels, sample_rate}, ...]}`

### `get_audio_devices`
*(service.py → recording_core_service.py)*  
Список аудиоустройств с деталями (все входы sounddevice).  
Нет params.  
Returns: `{devices: [{index, name, channels, sample_rate, default}, ...]}`

### `test_microphone`
*(service.py)*  
Записывает короткий фрагмент аудио и возвращает RMS/peak уровни.  
Params: `{duration_sec?}` (default 2.0)  
Returns: `{rms, peak, ok}`  
Throttle: heavy (≤5/min — синхронная запись на IPC-треде).

### `check_mic_noise`
*(service.py → core.NoiseProfiler)*  
Pre-flight проверка микрофона: записывает короткий фрагмент и профилирует фоновый шум (надмножество `test_microphone`; `NoiseProfiler.profile()` по in-memory массиву, без временного файла).  
Params: `{duration_sec?}` (default 2.0, clamp ≤5.0)  
Returns: `{ok, rms, peak, noise: {noise_type, noise_level_db, snr_db, frequency_profile, recommendations, suitable_for_stt}, devices}`  
Throttle: heavy (≤5/min — запись + FFT на IPC-треде).

### `analyze_audio_quality`
*(audio_analytics_service.py)*  
Pre-flight анализ качества аудиофайла перед транскрипцией (RMS, SNR, clipping, silence ratio).  
Params: `{path}` (str, absolute path)  
Returns: `{rms, peak, snr_db, clipping_ratio, silence_ratio, recommendation}`

### `analyze_silence`
*(audio_analytics_service.py)*  
Обнаруживает участки тишины в аудиофайле.  
Params: `{path, threshold?}`  
Returns: `{silence_regions: [{start_sec, end_sec}], speech_ratio}`

### `get_audio_info`
*(audio_analytics_service.py)*  
Возвращает метаданные аудиофайла (длительность, sample_rate, channels, codec).  
Params: `{path}` (str)  
Returns: `{duration_sec, sample_rate, channels, codec, size_bytes}`

### `get_waveform`
*(audio_analytics_service.py)*  
Генерирует waveform-данные из аудиофайла для GUI-визуализации.  
Params: `{path, points?}` (int, default 200)  
Returns: `{waveform: [...], duration_sec}`

### `check_audio_duplicate`
*(audio_analytics_service.py)*  
Проверяет, являются ли два аудио-сигнала дубликатами по фингерпринту.  
Params: `{path1, path2, threshold?}`  
Returns: `{is_duplicate, similarity}`

### `profile_noise`
*(audio_analytics_service.py)*  
Профилирует фоновый шум в аудиофайле: тип, уровень, SNR, рекомендации.  
Params: `{path}` (str)  
Returns: `{noise_type, level_db, snr_db, recommendations: [...]}`

### `analyze_word_timing`
*(audio_analytics_service.py)*  
Анализирует ритм речи по пословным таймстемпам Whisper.  
Params: `{id}` (str, history_id) или `{segments: [...]}`  
Returns: `{wpm, hesitations: [...], pace_category}`


### `analyze_speech_pace`
*(service.py)*  
Анализирует темп речи по тексту и длительности аудио.  
Params: `{text, duration_sec}` (оба обязательны)  
Returns: `{words_per_minute, chars_per_minute, pace_category, word_count, char_count, duration_sec}`

---

## Audio Import & Transcription Queue

| Метод | Описание |
|---|---|
| `transcribe_paths` | Синхронная транскрипция файлов |
| `transcribe_paths_async` | Асинхронная транскрипция (job) |
| `get_transcribe_progress` | Прогресс job'а |
| `cancel_transcribe_job` | Отмена job'а |
| `preview_transcribe_paths` | Preview без сохранения |
| `enqueue_transcription` | Добавить в очередь транскрипции |
| `cancel_transcription` | Отменить задание по job_id |
| `get_queue_status` | Статус задания по job_id |
| `list_transcription_queue` | Список всех заданий очереди |
| `bulk_reprocess_cancel` | Отменить текущий bulk-reprocess |
| `bulk_reprocess_start` | Массовое перетранскрибирование истории |
| `bulk_reprocess_status` | Статус bulk-reprocess (cancel_event) |
| `estimate_batch_cost` | Оценка стоимости пакетного импорта |

### `transcribe_paths`
*(service.py → recording_core_service.py)*  
Синхронная транскрипция одного или нескольких аудиофайлов.  
Params: `{paths: [...], quality_profile?, lang_hint?, translation_mode?}`  
Returns: `{results: [{path, text, history_id, ...}]}`  
Если во время работы прошёл `purge_all_data`, возвращается
`{items: [], processed: 0, errors: [], skipped: "purged"}`: без истории,
Markdown, текста и побочных эффектов дедупликации.

### `transcribe_paths_async`
*(service.py → recording_core_service.py)*  
Асинхронная транскрипция файлов в фоновом job с прогрессом.  
Params: `{paths: [...], quality_profile?, lang_hint?}`  
Returns: `{job_id}` — используйте `get_transcribe_progress` для опроса.
Если `purge_all_data` прошёл между приёмом запроса и созданием job,
возвращается `{skipped: "purged"}` без job. Статусы `app.status` с именем
файла от job старого поколения после purge не публикуются.

### `get_transcribe_progress`
*(service.py → recording_core_service.py)*  
Опрос прогресса асинхронного job'а транскрипции.  
Params: `{job_id}` (str)  
Returns: `{job_id, status, progress_pct, results?, error?}`

### `cancel_transcribe_job`
*(service.py → recording_core_service.py)*  
Запрос отмены асинхронного job'а.  
Params: `{job_id}` (str)  
Returns: `{ok, job_id, status}`

### `preview_transcribe_paths`
*(service.py → recording_core_service.py)*  
Preview транскрипции файлов без сохранения в историю.  
Params: `{paths: [...], quality_profile?}`  
Returns: `{results: [{path, text, duration_sec}]}`

### `enqueue_transcription`
*(transcription_queue.py)*  
Добавляет аудиофайл в очередь транскрипции с приоритетом.  
Params: `{path, priority?}` (int 0–10, default 5)  
Returns: `{job_id, position}`

### `cancel_transcription`
*(transcription_queue.py)*  
Отменяет задание транскрипции по job_id.  
Params: `{job_id}` (str)  
Returns: `{ok, job_id}`

### `get_queue_status`
*(transcription_queue.py)*  
Статус задания транскрипции по job_id.  
Params: `{job_id}` (str)  
Returns: `{job_id, status, progress_pct, result?, error?}`

### `list_transcription_queue`
*(transcription_queue.py)*  
Список всех заданий очереди транскрипции.  
Нет params.  
Returns: `{jobs: [{job_id, path, status, priority, created_at}, ...]}`


### `bulk_reprocess_cancel`
*(service.py)*  
Запрашивает отмену текущего запуска BulkReprocessor.  
Нет params.  
Returns: `{ok}`

### `bulk_reprocess_start`
*(service.py)*  
Запускает массовое перетранскрибирование истории с текущими настройками STT.  
Params: `{only_low_confidence?, threshold?, dry_run?, task_id?}` (default True / 0.7 / False)  
Returns: `{total, reprocessed, skipped, errors, cancelled}`

### `bulk_reprocess_status`
*(service.py)*  
Возвращает статус BulkReprocessor: активен ли cancel_event.  
Нет params.  
Returns: `{cancel_requested}`

### `estimate_batch_cost`
*(service.py)*  
Суммарная оценка вычислительных затрат по списку файлов пакетного импорта.  
Params: `{files: [{duration_sec, quality, features}, ...]}`  
Returns: суммарные затраты по всем файлам

---

## LLM / Rewriter

| Метод | Описание |
|---|---|
| `list_llm_models` | Список моделей из LM Studio |
| `probe_llm_http` | Ping LM Studio HTTP endpoint |
| `get_brain_lease_status` | Кто держит LM Studio brain-лиз (B3) |
| `get_last_llm_diff` | Последний word-level diff от rewriter'а |
| `extract_action_items` | Извлечение задач из транскрипта |
| `batch_extract_action_items` | Пакетное извлечение |
| `get_pending_action_items` | Items без action_items |
| `summarize_text` | Lightweight summary текста |
| `summarize_item` | LLM summary элемента истории |

### `list_llm_models`
*(service.py)*  
Возвращает список моделей доступных в LM Studio через `/api/v1/models`.  
Нет params.  
Returns: `{models: [{id, name, ...}]}`

### `probe_llm_http`
*(service.py → health_check_service.py)*  
Однократный ping LM Studio HTTP endpoint. Возвращает `reachable`, `latency_ms`, `model`.  
Нет params.  
Returns: `{reachable, latency_ms, model?, error?}`

### `get_brain_lease_status`
*(service.py → health_check_service.py)*  
B3 (2026-07-19): кто держит кросс-процессный LM Studio brain-лиз
(`~/.openclaw/lm_studio_brain.lock`, см. `backend/brain_lease.py`). Только
флаги/числа — без privacy-гейта; абсолютный lock_path наружу не отдаётся.
Все ключи присутствуют в обоих состояниях (schema-parity); при `held=false`
поля владельца — null. Та же сводка доступна как секция `brain_lease`
в `get_diagnostics`.  
Нет params.  
Returns: `{ok, enabled, held, owner|null, pid|null, acquired_ts|null, exp_ts|null, seconds_left|null}`

### `get_last_llm_diff`
*(service.py)*  
Возвращает последний word-level diff от LLM rewriter'а (для debug панели).  
Нет params.  
Returns: `{diff: [{op, text}, ...], before, after}`

### `extract_action_items`
*(service.py)*  
Извлекает задачи/решения/вопросы из транскрипта по item_id через LLM.  
Params: `{id}` (str)  
Returns: `{tasks: [...], decisions: [...], questions: [...], priority_tags: [...]}`

### `batch_extract_action_items`
*(service.py)*  
Пакетное извлечение задач/решений/вопросов для нескольких item_id.  
Params: `{ids: [...]}`  
Returns: `{results: [{id, tasks, decisions, questions}], failed: [...]}`

### `get_pending_action_items`
*(service.py)*  
Возвращает все items у которых `action_items=None` (ещё не анализировались).  
Нет params.  
Returns: `{items: [...]}`

### `summarize_text`
*(text_processing_service.py)*  
Локальный lightweight-summary для длинных транскриптов.  
Params: `{text, max_sentences?}`  
Returns: `{summary}`

### `summarize_item`
*(text_processing_service.py)*  
LLM-summary для элемента истории по ID.  
Params: `{id}` (str)  
Returns: `{summary, id}`

---

## Call Assist

| Метод | Описание |
|---|---|
| `start_call_assist` | Запустить сессию ассистента звонка |
| `stop_call_assist` | Остановить сессию |
| `get_call_assist_state` | Текущее состояние |
| `call_assist_diagnostics` | Диагностика и explain-пакет |
| `call_assist_summary` | Summary текущей сессии |
| `call_assist_quick_phrase` | Отправить быструю фразу |
| `list_call_assist_quick_phrases` | Библиотека быстрых фраз |
| `call_assist_cost_estimate` | Оценка telephony+AI стоимости |
| `call_assist_timeline` | Timeline текущей сессии |
| `call_assist_timeline_stats` | Статистика timeline |
| `call_assist_timeline_summary` | Summary timeline |
| `call_assist_timeline_export` | Экспорт timeline |
| `call_assist_timeline_clear` | Очистить timeline |
| `call_assist_timeline_to_history` | Сохранить timeline в историю |
| `call_assist_list_templates` | Список шаблонов быстрых реплик |
| `call_assist_add_template` | Добавить шаблон |
| `call_assist_remove_template` | Удалить шаблон |
| `call_assist_template` | Отправить шаблонную реплику |
| `call_assist_cost_report` | Detailed cost report |

### `start_call_assist`
*(call_assist_service.py)*  
Запускает сессию ассистента звонка с интеграцией Voice Gateway.  
Params: `{session_id?, lang?}`  
Returns: `{ok, session_id, state}`

### `stop_call_assist`
*(call_assist_service.py)*  
Останавливает текущую сессию ассистента звонка.  
Params: `{auto_summary?, summary_max_items?}`.  
Returns: итоговое состояние `{active:false, status:"stopped", session_id, gateway_session_id, summary_status, summary?, summary_history_id?, gateway_stop_status, ...}`; на уже idle-сервисе — `{active:false, status:"idle", ...}`.  
Повтор (R3 шаг 2, 2026-11-07): после завершённого stop возвращается тот же итог с `replayed:true` (без новой записи summary и без повторного POST в Gateway); пока первый stop ещё идёт — `{status:"stopped", stop_in_progress:true}` (повторить позже).

### `get_call_assist_state`
*(call_assist_service.py)*  
Возвращает текущее состояние сессии call assist.  
Нет params.  
Returns: `{active, session_id?, state?}`

### `call_assist_diagnostics`
*(call_assist_service.py)*  
Возвращает diagnostics и explain-пакет почему перевод не появился.  
Нет params.  
Returns: `{state, gateway_connected, last_error?, explain}`

### `call_assist_summary`
*(call_assist_service.py)*  
Запрашивает summary текущей звонковой сессии.  
Нет params.  
Returns: `{summary, duration_sec, phrase_count}`

### `call_assist_quick_phrase`
*(call_assist_service.py)*  
Отправляет быструю фразу на перевод/озвучку в Voice Gateway.  
Params: `{phrase, lang?}`  
Returns: `{ok, translated?}`

### `list_call_assist_quick_phrases`
*(call_assist_service.py)*  
Возвращает библиотеку быстрых фраз из Voice Gateway.  
Нет params.  
Returns: `{phrases: [{id, text, category}, ...]}`

### `call_assist_cost_estimate`
*(call_assist_service.py)*  
Считает оценку telephony+AI стоимости через Voice Gateway.  
Params: `{country?, duration_min?}`  
Returns: `{estimated_cost_usd, breakdown}`

### `call_assist_timeline`
*(call_assist_service.py)*  
Возвращает timeline текущей звонковой сессии.  
Нет params.  
Returns: `{timeline: [{ts, speaker, text, translated?}, ...]}`

### `call_assist_timeline_stats`
*(call_assist_service.py)*  
Статистика timeline (счётчики реплик, спикеры).  
_(documented in call_assist_service.py)_

### `call_assist_timeline_summary`
*(call_assist_service.py)*  
Summary timeline текущей сессии.  
_(documented in call_assist_service.py)_

### `call_assist_timeline_export`
*(call_assist_service.py)*  
Экспорт timeline в текстовый формат.  
_(documented in call_assist_service.py)_

### `call_assist_timeline_clear`
*(call_assist_service.py)*  
Очищает timeline текущей сессии.  
_(documented in call_assist_service.py)_

### `call_assist_timeline_to_history`
*(call_assist_service.py)*  
Сохраняет экспорт timeline в историю Krab Ear.  
Params (все необязательные): `{format: "md"|"ndjson", limit, include_summary, include_stats, max_tasks, request_id}`.  
`request_id` (str, ≤128) — ключ намерения «сохранить» (R3, 2026-11-07): повтор с тем же ключом не создаёт дубль. Id записи детерминирован (`StateStore.add_history_item_once`, uuid5).  
Returns: `{ok, gateway_session_id, format, history_id, chars, summary_included, stats_included, receipt?}`; `receipt` есть только при `request_id`: `created` | `existing` (возвращена ранее записанная) | `deleted` (запись по ключу удалена или purge — `ok:false`, `history_id:null`, ничего не пишется).  
Privacy mode: `{ok:false, privacy_mode_active:true, history_id:null}`.

### `call_assist_list_templates`
*(call_assist_service.py)*  
Возвращает локальные шаблоны быстрых реплик.  
Нет params.  
Returns: `{templates: [{name, text}, ...]}`

### `call_assist_add_template`
*(call_assist_service.py)*  
Сохраняет пользовательский шаблон фразы.  
Params: `{name, text}`  
Returns: `{ok, name}`

### `call_assist_remove_template`
*(call_assist_service.py)*  
Удаляет шаблон по имени.  
Params: `{name}` (str)  
Returns: `{ok, removed}`

### `call_assist_template`
*(call_assist_service.py)*  
Отправляет быстрый шаблон в сессию через Gateway.  
Params: `{name}` (str)  
Returns: `{ok, text, translated?}`

### `call_assist_cost_report`
*(call_assist_service.py)*  
Считает usage-показатели и вызывает Gateway cost estimate для текущей сессии.  
Нет params.  
Returns: `{cost_usd, duration_sec, phrases, breakdown}`

---

## Call Automation (Phase 3)

| Метод | Описание |
|---|---|
| `call_session_create` | Создать звонковую сессию |
| `call_session_get` | Получить сессию по id |
| `call_session_list` | Список сессий |
| `call_session_update_status` | Переход статуса сессии |
| `call_session_add_transcript` | Добавить реплику в транскрипт |
| `call_session_end` | Завершить сессию |
| `call_estimate_cost` | Оценить стоимость звонка |
| `call_check_auto_end` | Проверить правила авто-завершения |
| `call_intervene` | Оператор берёт управление (бот молчит) |
| `call_resume_bot` | Вернуть управление боту |
| `call_start` | Инициировать исходящий звонок через VG |

### `call_session_create`
*(call_session_service.py)*  
Создаёт новую звонковую сессию.  
Params: `{provider?, phone_number?, lang?, direction?}`  
Returns: `{session_id, status, created_at}`

### `call_session_get`
*(call_session_service.py)*  
Возвращает полную запись сессии по id.  
Params: `{session_id}` (str)  
Returns: CallSession object

### `call_session_list`
*(call_session_service.py)*  
Возвращает список звонковых сессий.  
Params: `{status?, limit?}`  
Returns: `{sessions: [...]}`

### `call_session_update_status`
*(call_session_service.py)*  
Применяет переход статуса звонковой сессии.  
State machine: `idle→dialing→connected→talking→ending→completed/failed`  
Params: `{id, status}`  
Returns: `{session_id, status}`.  
Для звонка Voice Gateway (непустой `gateway_session_id`) терминальные статусы `completed`/`failed` напрямую запрещены: ответ `{ok: false, error: "gateway_terminal_via_end_only", message}` — такой звонок завершается только через `call_session_end` (он кладёт линию в шлюзе). Остальные переходы и журнальные сессии без линии не затронуты.

### `call_session_add_transcript`
*(call_session_service.py)*  
Добавляет реплику в транскрипт сессии.  
Params: `{session_id, speaker, text, ts?}`  
Returns: `{ok, entry_index}`

### `call_session_end`
*(call_session_service.py)*  
Завершает звонковую сессию: переводит в COMPLETED, вычисляет duration/cost.  
Params: `{id, reason?, cost_usd?, failed?}`; `failed` — только bool или строка `"true"`/`"false"`, иное — `ValueError`.  
Returns: `{session_id, status, duration_sec, cost_usd, end_reason}`.  
Отказы в payload (`ok: false`): `hangup_failed` и коды шлюза (hangup не подтверждён, журнал не закрыт), `call_provider_unavailable`, `journal_unavailable` (журнал не прочитан: звонок не завершён, повторить), `{ok: false, reason: "invalid_state_transition", current_state}` (код лежит в поле `reason`, не `error`).

### `call_estimate_cost`
*(call_cost_estimator.py)*  
Оценить стоимость звонка по провайдеру и стране до набора.  
Params: `{provider?, country_code?, duration_min?}`  
Returns: `{estimated_cost_usd, per_minute_rate, currency}`

### `call_check_auto_end`
*(call_auto_end.py)*  
Проверить правила автоматического завершения для текущей сессии.  
Params: `{session_id}`  
Returns: `{should_end, reason?, elapsed_sec}`


### `call_intervene`
*(service.py → call_session_service.py)*  
Оператор берёт управление: бот замолкает (`bot_active=False`) — **только локальный флаг в памяти процесса**, к Voice Gateway метод не обращается (K12-A).  
Params: `{session_id}` (обязателен)  
Returns: журнальная сессия без линии — `{ok: true, session_id, bot_active: false, scope: "local_only"}`; живой звонок шлюза (непустой `gateway_session_id`) — честный отказ `{ok: false, error: "gateway_agent_control_unavailable", session_id, message}`, флаг не меняется. Неизвестная сессия — `KeyError`.

### `call_resume_bot`
*(service.py → call_session_service.py)*  
Возвращает управление боту (`bot_active=True`) — только локальный флаг, к Voice Gateway не обращается (K12-A).  
Params: `{session_id}` (обязателен)  
Returns: `{ok: true, session_id, bot_active: true, scope: "local_only"}` для журнальной сессии без линии; для живого звонка шлюза — `{ok: false, error: "gateway_agent_control_unavailable", session_id, message}`.

### `call_start`
*(service.py → call_session_service.py)*  
Инициирует исходящий звонок через провайдера (Voice Gateway) и заводит запись журнала.  
Params: `{phone, goal_text, prompt?}` — `phone` (E.164) и `goal_text` обязательны  
Returns: `{ok, session_id, gateway_session_id, call_id, status}`
Отказы в payload (`ok: false`): `privacy_mode`, `call_provider_unavailable`, коды шлюза при наборе. Если звонок набран, но запись журнала не удалась, а компенсационный hangup не подтверждён, — `{ok: false, error: "gateway_dial_unknown", reason: "hangup_unconfirmed", gateway_session_id, session_id ("" если журнальная запись не создана), message}`: линия могла остаться живой, повторно не набирать, проверить активные звонки в Voice Gateway. Если hangup подтверждён, исходная ошибка журнала пробрасывается как исключение.

---

## Live Subtitles (Phase 2)

| Метод | Описание |
|---|---|
| `live_subs_ingest` | Потоковая STT+translate (частый вызов) |
| `live_subs_stop` | Остановка с финальным flush или сбросом буфера |

### `live_subs_ingest`
*(live_subs_service.py)*  
Принимает base64 PCM 16 kHz chunk от ScreenCaptureKit. Аккумулирует ≥3 с, затем Whisper STT → translate → emits `live_subs.result` via EventBus.  
Перед захватом клиент получает `live_subs_policy_epoch` через `get_settings` и передаёт ту же метку с каждым чанком. Смена вкладки сохраняет метку. После включения приватности, восстановления настроек или восстановления известной политики из UNKNOWN требуется новый захват. Если настройки записал старый бэкенд, клиент получает метку его текущей ревизии.

Params: `{audio_chunk, live_subs_policy_epoch, sample_rate?, target_lang?, is_final?}`. Поле `audio_chunk` содержит base64 PCM.

Returns: `{status, buffer_duration_sec, ...}`. При неизвестной политике или устаревшей/отсутствующей метке возвращает `{ok: true, skipped: true, reason}`.

### `live_subs_stop`
*(live_subs_service.py)*  
Обычная остановка завершает обработку накопленного буфера с ограниченным ожиданием.

Params: `{discard?, live_subs_policy_epoch?}`. Метка от прежнего захвата защищает текущий буфер от запоздалой команды stop. Только JSON `true` сбрасывает буфер и инвалидирует поколение без запуска новой транскрипции. Это используется при включении приватности.

Returns: `{status: "stopped", flushed, discarded?, skipped?, reason?}`

---

## Apple Integration

| Метод | Описание |
|---|---|
| `send_to_telegram` | Отправить в Telegram через Krab userbot |
| `list_telegram_chats` | Список доступных чатов Telegram |
| `create_apple_note` | Создать заметку в Apple Notes |
| `create_apple_reminder` | Создать напоминание в Reminders |
| `create_calendar_event` | Создать событие в Calendar |
| `send_imessage` | Отправить iMessage/SMS |
| `get_calendar_link` | Сохранённое Calendar-событие записи |
| `link_to_calendar_event` | Связать запись с событием Calendar.app |
| `search_by_calendar_event` | Поиск записей по названию события |

### `send_to_telegram`
*(apple_integration_service.py)*  
Отправляет текст в Telegram через main Krab userbot (`POST /api/notify`).  
Params: `{text, chat_id?, history_id?}`  
Returns: `{ok, message_id?}`

### `list_telegram_chats`
*(apple_integration_service.py)*  
Возвращает список доступных чатов через main Krab userbot.  
Нет params.  
Returns: `{chats: [{id, name, type}, ...]}`

### `create_apple_note`
*(apple_integration_service.py)*  
Создаёт заметку в Apple Notes через osascript.  
Params: `{title, text, folder?}`  
Returns: `{ok, note_id?}`

### `create_apple_reminder`
*(apple_integration_service.py)*  
Создаёт напоминание в Apple Reminders через osascript.  
Params: `{text, due_date?, list?}`  
Returns: `{ok}`

### `create_calendar_event`
*(apple_integration_service.py)*  
Создаёт событие в Apple Calendar через osascript.  
Params: `{title, start_date, end_date?, notes?, calendar?}`  
Returns: `{ok}`

### `send_imessage`
*(apple_integration_service.py)*  
Отправляет сообщение через iMessage/SMS через Messages.app (osascript).  
Params: `{recipient, text}` — recipient: phone number или email  
Returns: `{ok}`


### `get_calendar_link`
*(service.py)*  
Возвращает сохранённое событие Calendar для записи истории или None.  
Params: `{history_item_id}` (обязателен)  
Returns: `{ok, calendar_event: dict | None}`

### `link_to_calendar_event`
*(service.py)*  
Явно связывает запись истории с активным событием Calendar.app; disabled/privacy/TCC — soft-fail.  
Params: `{history_item_id, at_time?}` — `history_item_id` обязателен  
Returns: `{ok, calendar_event, skipped, reason}`

### `search_by_calendar_event`
*(service.py)*  
Ищет записи, связанные с событием Calendar, по подстроке в названии.  
Params: `{event_title}` — пустая строка = все  
Returns: `{ok, results: [{item_id, calendar_event}, ...]}`

---

## Sentry / Observability / Error Bus

| Метод | Описание |
|---|---|
| `list_recent_errors` | Ring-буфер KrabError: последние N |
| `clear_recent_errors` | Очистить ring-буфер |
| `handle_error_action` | Выполнить actionable действие |
| `send_diagnostics_to_sentry` | Отправить ошибки в Sentry |
| `get_error_report` | Последние ошибки из ErrorReporter |
| `get_error_stats` | Счётчики ошибок по компоненту/типу |
| `get_privacy_audit_log` | Privacy audit log |
| `clear_privacy_audit_log` | Удалить файл privacy audit log |
| `get_audit_log` | Последние записи IPC audit log |

### `list_recent_errors`
*(service.py)*  
Возвращает до `limit` последних KrabError из ring-буфера ErrorBus.  
Params: `{limit?}` (default 200), `since_seq?` (int)  
Returns: `{errors: [{code, message_user, message_debug, component, timestamp, severity, ...}, ...], latest_seq: int}`

**Поллинг-контракт (2026-07-05)**: SSE между IPC-бэкендом и REST-сервером не
работает (два раздельных `EventBus`, см. `ErrorBus.push()` в `error_bus.py`) —
native-агент вместо SSE опрашивает этот метод (`ErrorBusPoller.swift`, интервал
2s, тот же паттерн что `wake_word_status`/`WakeWordPoller`). Передавая
`since_seq` (последний увиденный `latest_seq`), вызывающая сторона получает
только НОВЫЕ ошибки (`seq > since_seq`), не полный backlog. Без `since_seq`
поведение прежнее (полный ring-буфер), `latest_seq` добавлен в ответ всегда
(harmless addition, обратная совместимость с `DiagnosticsTabView.swift` /
`main+StatusMenu.swift`, которые не передают `since_seq`).

### `clear_recent_errors`
*(service.py)*  
Очищает ring-буфер и dedupe-состояние ErrorBus.  
Нет params.  
Returns: `{cleared}` (int — количество удалённых)

### `handle_error_action`
*(service.py)*  
Выполняет actionable-действие по `action_id` из toast/diagnostics кнопки.  
Params: `{action_id}` — например `"open_privacy_settings"`, `"disable_rewriter"`  
Returns: `{ok, action_id, result?}`

### `send_diagnostics_to_sentry`
*(service.py)*  
Отправляет последние N ошибок в Sentry — последние 20 как breadcrumbs, остальные в extras.  
Params: `{limit?}` (default 50)  
Returns: `{ok, sent}`

### `get_error_report`
*(error_reporter.py)*  
Последние N ошибок из ring-буфера ErrorReporter.  
Params: `{limit?}`  
Returns: `{errors: [...]}`

### `get_error_stats`
*(error_reporter.py)*  
Счётчики ошибок по компоненту, типу и временным окнам.  
Нет params.  
Returns: `{by_component: {...}, by_type: {...}, last_1min, last_5min, last_1h}`

### `get_privacy_audit_log`
*(service.py)*  
Возвращает последние записи privacy audit log (NDJSON, без контента транскрипций).  
Params: `{limit?}`  
Returns: `{entries: [{event, ts, mode}, ...]}`

### `clear_privacy_audit_log`
> 🔴 Намеренно удалён из IPC dispatch (W957 SECURITY, `service.py:3167`): существует только как внутренний хендлер, по сокету недоступен. Не добавлять обратно.

*(service.py)*  
Удаляет файл privacy audit log. Идемпотентен.  
Нет params.  
Returns: `{ok, deleted}`


### `get_audit_log`
*(service.py)*  
Возвращает последние записи IPC audit log для операторов/отладки; privacy_mode → пусто с reason.  
Params: `{days_back?, limit?}` (default 7, range 1–90 / 200)  
Returns: `{ok, entries: [{ts, method, params_keys, success, duration_ms}, ...], reason?}`

---

## Health, Diagnostics & Metrics

| Метод | Описание |
|---|---|
| `health_check` | Агрегированный health check |
| `get_diagnostics` | Комплексная диагностика |
| `get_startup_diagnostics` | Результаты startup проверок |
| `get_metrics_dashboard` | Снимок метрик реального времени |
| `get_memory_stats` | RSS/VSZ по процессам |
| `get_system_info` | CPU, RAM, диск, GPU |
| `get_usage_stats` | Ежедневная статистика использования |
| `get_recording_stats` | Кумулятивная статистика записей |
| `get_shutdown_status` | Статус последнего graceful shutdown |
| `get_throttle_stats` | Статистика IPC throttle |
| `estimate_recording_cost` | Оценка вычислительной стоимости записи |
| `get_daily_cost_summary` | Сводка вычислительных расходов |
| `get_disk_status` | Статус дискового пространства (сейчас) |
| `get_storage_breakdown` | Разбивка диска по компонентам |
| `get_memory_ledger` | Леджер дирижёра памяти + диагностика |

### `health_check`
*(health_check_service.py)*  
Агрегированный health check всех ключевых подсистем бэкенда.  
Нет params.  
Returns: `{ok, components: {disk, ipc, stt_model, history}, overall}`

### `get_diagnostics`
*(health_check_service.py)*  
Возвращает комплексную диагностику: системная информация, STT, LLM, история и кэш настроек.  
Нет params.  
Returns: `{restore: {...}, disk_space: {...}, system: {...}, stt: {...}, llm: {...}, history: {...}, settings_cache: {...}}`

`restore` — вердикт о незавершённом restore (A5.2b2), `disk_space` — свободное
место по целевым томам (A5.2b3, формат в разделе `get_auto_backup_status`).

### `get_startup_diagnostics`
*(health_check_service.py)*  
Возвращает результаты диагностики при старте бэкенда (все readiness checks).  
Нет params.  
Returns: `{checks: [{name, ok, message?, duration_ms}], overall_ok}`

### `get_metrics_dashboard`
*(service.py)*  
Снимок метрик реального времени: сессия, LLM, call_assist, конфиг.  
Нет params.  
Returns: `{session: {...}, llm: {...}, call_assist: {...}, config: {...}, uptime_sec}`

### `get_memory_stats`
*(service.py)*  
Возвращает RSS/VSZ для backend, agent и worker процессов через psutil.  
Нет params.  
Returns: `{backend: {rss_mb, vsz_mb, pid}, agent: {...}?, workers: [...]}`

### `get_system_info`
*(service.py)*  
Возвращает информацию о системных ресурсах: CPU, RAM, диск, GPU.  
Нет params.  
Returns: `{cpu_pct, ram_mb, ram_total_mb, disk_free_gb, gpu_available}`

### `get_usage_stats`
*(service.py)*  
Возвращает ежедневную статистику использования: записи, длительность, слова.  
Params: `{days?}` (default 7)  
Returns: `{days: [{date, recordings, duration_sec, words}], totals}`

### `get_recording_stats`
*(service.py)*  
Возвращает кумулятивную статистику записей: длительность, языки, LLM, диаризация.  
Нет params.  
Returns: `{total_recordings, total_duration_sec, languages: {...}, llm_used_pct, diarization_used_pct}`

### `get_shutdown_status`
*(service.py)*  
Возвращает статус последнего graceful shutdown.  
Нет params.  
Returns: `{clean, last_shutdown_time?, reason?}`

### `get_throttle_stats`
*(service.py)*  
Возвращает статистику IPC throttle: вызовы, отклонения по методу.  
Нет params.  
Returns: `{methods: {method: {calls, rejected, rate}}, total_rejected}`

### `estimate_recording_cost`
*(service.py)*  
Оценка вычислительной стоимости обработки записи (CPU time, memory, disk).  
Params: `{duration_sec, quality_profile?, with_llm?}`  
Returns: `{cpu_sec, memory_mb_peak, disk_mb, breakdown}`

### `get_daily_cost_summary`
*(service.py)*  
Сводка вычислительных расходов за сегодня.  
Нет params.  
Returns: `{date, total_recordings, total_cpu_sec, total_disk_mb}`


### `get_disk_status`
*(service.py)*  
Возвращает текущий статус дискового пространства (немедленная проверка, 60-с кэш).  
Нет params.  
Returns: `{free_space_gb, total_space_gb, data_dir_mb, history_mb, transcripts_mb, level, history_large, last_check_ts}`

### `get_storage_breakdown`
*(service.py)*  
Возвращает разбивку использования диска по компонентам хранилища.  
Нет params.  
Returns: `{ndjson_mb, transcripts_mb, audio_mb, total_mb, oldest_item_age_days}`

### `get_memory_ledger`
*(service.py)*  
Витрина дирижёра памяти: леджер (nowait) + диагностика кондуктора.  
Нет params.  
Returns: `{ok, ledger, conductor, activity, lease_observation}`

Additive diagnostics (2026-10-21): `activity` schema1 содержит `owner:"backend"`,
`owner_pid`, `owner_epoch` (UUID инкарнации процесса), `advisory:true`,
`generation:null`, `generation_known:false`, `components:{recording,meeting}` и
`coverage:{complete:false,tracked,untracked}`. Component state — `idle|busy|unknown`;
owner state — только `busy|unknown`, пока warmup/batch/прочие admission не покрыты.
Recording учитывает active generation, finalizing count и capture worker; meeting —
setup/stopping/recovery/session/retained worker. Contended lock или ошибка → unknown
без ожидания. Тексты, аудио, токены поколений и settings не читаются этими helpers.

`lease_observation` — отдельное read-only наблюдение общего lease: `held|expired|empty|absent`
с known:true либо `contention|replaced|malformed|unreadable|unavailable` с known:false.
Это качество наблюдения: expired/noholder не означает завершения inference. Legacy lease
API сохраняет прежнюю семантику. Чтение bounded64KiB, без создания файла/parent/записи.

REST: auth-gated `GET /v1/readiness` добавляет те же `activity`/`lease_observation`.
Owner `rest`, component `native_stt` учитывает reservations, queued, inflight, unknown
и собственную generation с `generation_scope:"native_stt_after_singleflight"`.
HTTP504/disconnect не снимает reservation: finally внешнего transcriber callable,
Future completion либо подтверждённый cancel-before-start завершают её.
`completion_scope:"transcriber_callable"` ограничивает known:true/idle внешними вызовами,
а не физическим завершением native/GPU-работы. Вложенные adapter futures после timeout
и WS translation/emit после STT-участка явно перечислены в coverage.untracked как
`nested_adapter_futures` и `ws_translation_emit`. Учитываются POST и STT-участки native WS;
pending WS windows до admission остаются вне tracked subset. Metadata cap256, overflow
делает coverage_lost:true; false означает сохранность token-учёта, не полноту coverage.
Owner generation остаётся unknown; это не drain/eviction grant
и не новая readiness-модель. `stt_residency`/overall_ready сохраняют отдельный смысл.

---

## Analytics & Trends

| Метод | Описание |
|---|---|
| `get_analytics_dashboard` | Комплексный дашборд аналитики |
| `get_sentiment_trends` | Тренды тональности за N дней |
| `analyze_quality_trends` | Тренды качества распознавания |
| `get_topic_timeline` | Таймлайн смен тем разговора |
| `get_activity_calendar` | GitHub-style activity calendar |
| `get_recording_insights` | Эвристические инсайты по записям |
| `compare_periods` | Сравнение двух периодов |
| `get_keyword_cloud` | Данные облака ключевых слов |
| `generate_daily_digest` | Ежедневный дайджест транскрипций |
| `generate_stats_report` | Полный Markdown отчёт статистики |
| `generate_mini_stats_report` | Краткий 5-строчный отчёт |
| `get_timeline_view` | Группировка истории по временным блокам |
| `get_learning_stats` | Статистика изучения языков |
| `get_daily_insight` | Один релевантный инсайт за сегодня |

### `get_analytics_dashboard`
*(analytics_service.py)*  
Комплексный дашборд всех метрик аналитики за один вызов.  
Params: `{days?}` (default 30)  
Returns: `{sentiment, quality, keywords, activity, usage, recording_stats}`

### `get_sentiment_trends`
*(analytics_service.py)*  
Анализирует тренды тональности транскрипций за последние N дней.  
Params: `{days?}` (default 30)  
Returns: `{trend: "improving"|"stable"|"declining", daily: [...], avg_sentiment}`

### `analyze_quality_trends`
*(audio_analytics_service.py)*  
Анализирует тренды качества распознавания за последние N дней.  
Params: `{days?}` (default 30)  
Returns: `{trend, daily: [{date, avg_confidence, count}]}`
Ошибка чтения истории → `{ok: false, reason: "history_unavailable"}` (не пустой отчёт; G3-audio-01 A11).

### `get_topic_timeline`
*(service.py)*  
Таймлайн смен тем разговора из истории транскрибаций.  
Params: `{limit?}`  
Returns: `{timeline: [{topic, ts, keywords: [...]}]}`

### `get_activity_calendar`
*(analytics_service.py)*  
GitHub-style activity calendar данные за последние N месяцев.  
Params: `{months?}` (default 3)  
Returns: `{days: [{date, count, duration_sec}], max_count}`

### `get_recording_insights`
*(service.py)*  
Генерирует эвристические инсайты по записям за последние N дней.  
Params: `{days?}` (default 7)  
Returns: `{insights: [{title, description, type}]}`

### `compare_periods`
*(analytics_service.py)*  
Сравнивает статистику двух временных периодов.  
Params: `{period1_start, period1_end, period2_start, period2_end}` (плоские ISO-даты, все required)  
Returns: `{period1: {recordings, duration_sec, words, avg_confidence}, period2: {...}, recordings_change_pct, ...}`

### `get_keyword_cloud`
*(analytics_service.py)*  
Генерирует данные облака ключевых слов из истории транскрипций.  
Params: `{limit?, days?}`  
Returns: `{words: [{word, count, weight, font_size}]}`

### `generate_daily_digest`
*(service.py)*  
Генерирует ежедневный дайджест транскрипций за указанную дату.  
Params: `{date?}` (ISO 8601, default today)  
Returns: `{digest}` (str, Markdown)

### `generate_stats_report`
*(service.py)*  
Генерирует полный Markdown-отчёт статистики использования за период.  
Params: `{days?}` (default 30)  
Returns: `{report}` (str, Markdown)

### `generate_mini_stats_report`
*(service.py)*  
Генерирует краткий 5-строчный Markdown-отчёт состояния.  
Нет params.  
Returns: `{report}` (str)

### `get_timeline_view`
*(analytics_service.py)*  
Группирует историю транскрипций по временным блокам UTC. Метка со смещением
сначала переводится в UTC. Метка без зоны трактуется как UTC.
Params: `{group_by="day", limit=500, include_heatmap=false, heatmap_days=30}`.
`group_by` принимает `"hour"`, `"day"` или `"week"` (с понедельника).
Returns: `{blocks, total_blocks, group_by}` с опциональным `activity_heatmap` в UTC.
Блоки отсортированы по возрастанию, пустые интервалы пропущены.
Поля блока: `start_time`, `end_time` (исключая границу), `items_count`,
`total_duration_sec` (сумма длительностей аудио), `total_words`, `languages`, `summary_text`.

### `get_learning_stats`
*(service.py)*  
Статистика прогресса изучения языков (двуязычные пары, flashcard stats).  
Нет params.  
Returns: `{languages: {...}, flashcards: {...}, vocab_size}`


### `get_daily_insight`
*(service.py)*  
Возвращает один наиболее релевантный инсайт за сегодня; privacy_mode → пусто.  
Нет params.  
Returns: `{insight: dict | None, privacy_mode}`

---

## Collections & Chains

| Метод | Описание |
|---|---|
| `create_collection` | Создать коллекцию/папку |
| `delete_collection` | Удалить коллекцию |
| `list_collections` | Список всех коллекций |
| `add_to_collection` | Добавить запись в коллекцию |
| `remove_from_collection` | Удалить запись из коллекции |
| `get_collection_items` | Записи из коллекции |
| `start_chain` | Начать цепочку связанных записей |
| `add_to_chain` | Добавить запись в цепочку |
| `end_chain` | Завершить цепочку |
| `get_chain` | Получить цепочку с деталями |
| `list_chains` | Список цепочек |
| `merge_chain_text` | Объединённый текст цепочки |
| `unlink_recording_from_chain` | Убрать запись из цепочки |
| `rename_collection` | Переименовать коллекцию |

### `create_collection`
*(collection_manager.py)*  
Создать коллекцию/папку для организации истории.  
Params: `{name, description?}`  
Returns: `{collection_id, name}`

### `delete_collection`
*(collection_manager.py)*  
Удалить коллекцию (записи истории не удаляются).  
Params: `{collection_id}` (str)  
Returns: `{ok, collection_id}`

### `list_collections`
*(collection_manager.py)*  
Список всех коллекций.  
Нет params.  
Returns: `{collections: [{collection_id, name, count}, ...]}`

### `add_to_collection`
*(collection_manager.py)*  
Добавить запись истории в коллекцию.  
Params: `{collection_id, item_id}`  
Returns: `{ok}`

### `remove_from_collection`
*(collection_manager.py)*  
Удалить запись из коллекции.  
Params: `{collection_id, item_id}`  
Returns: `{ok}`

### `get_collection_items`
*(collection_manager.py)*  
Получить записи истории из коллекции.  
Params: `{collection_id, page?, page_size?}`  
Returns: `{items: [...], total}`

### `start_chain`
*(recording_chain.py)*  
Начать цепочку связанных записей (напр. длинное совещание по частям).  
Params: `{name?, description?}`  
Returns: `{chain_id}`

### `add_to_chain`
*(recording_chain.py)*  
Добавить запись истории в цепочку.  
Params: `{chain_id, item_id}`  
Returns: `{ok}`

### `end_chain`
*(recording_chain.py)*  
Завершить цепочку.  
Params: `{chain_id}` (str)  
Returns: `{ok, chain_id, item_count}`

### `get_chain`
*(recording_chain.py)*  
Получить цепочку с деталями.  
Params: `{chain_id}` (str)  
Returns: `{chain_id, name, items: [...], created_at, ended_at?}`

### `list_chains`
*(recording_chain.py)*  
Список цепочек.  
Нет params.  
Returns: `{chains: [{chain_id, name, item_count, status}]}`

### `merge_chain_text`
*(recording_chain.py)*  
Объединённый текст всех записей цепочки.  
Params: `{chain_id}` (str)  
Returns: `{text, item_count, total_duration_sec}`

### `unlink_recording_from_chain`
*(recording_chain.py)*  
Убирает запись из цепочки без удаления записи.  
Params: `{chain_id, item_id}`  
Returns: `{ok}`


### `rename_collection`
*(service.py → collection_manager.py)*  
Переименовывает коллекцию (новое имя непустое и уникальное).  
Params: `{old_name, new_name}` (оба обязательны)  
Returns: `{name, description, created_at, item_count}`

---

## Bookmarks

| Метод | Описание |
|---|---|
| `add_bookmark` | Создать закладку |
| `list_bookmarks` | Закладки для item_id |
| `list_all_bookmarks` | Все активные закладки |
| `delete_bookmark` | Удалить закладку |
| `jump_to_bookmark` | Перейти к закладке |

### `add_bookmark`
*(bookmarks.py)*  
Создать закладку для текущей записи.  
Params: `{item_id, position_sec, label?}`  
Returns: `{bookmark_id, item_id, position_sec}`

### `list_bookmarks`
*(bookmarks.py)*  
Список закладок для конкретного item_id.  
Params: `{item_id}` (str)  
Returns: `{bookmarks: [{bookmark_id, position_sec, label, ts}]}`

### `list_all_bookmarks`
*(bookmarks.py)*  
Все активные закладки.  
Нет params.  
Returns: `{bookmarks: [...]}`

### `delete_bookmark`
*(bookmarks.py)*  
Удалить закладку (tombstone).  
Params: `{bookmark_id}` (str)  
Returns: `{ok}`

### `jump_to_bookmark`
*(bookmarks.py)*  
Перейти к закладке — получить данные для навигации плеера. Эмитит `playback.seek`.  
Params: `{bookmark_id}` (str)  
Returns: `{item_id, position_sec, label?}`

---

## Sharing & Webhooks

| Метод | Описание |
|---|---|
| `prepare_share` | Подготовить пакет для шаринга |
| `list_shared` | Список пакетов шаринга |
| `get_shared` | Получить пакет по share_id |
| `revoke_share_link` | Отозвать пакет шаринга |
| `register_webhook` | Зарегистрировать webhook |
| `unregister_webhook` | Отменить webhook |
| `list_webhooks` | Список webhook-ов |

### `prepare_share`
*(sharing_manager.py)*  
Подготовить пакет для шаринга транскрипций (создаёт share_id + token).  
Params: `{ids: [...], include_metadata?}`  
Returns: `{share_id, token, expires_at?}`

### `list_shared`
*(sharing_manager.py)*  
Список сохранённых пакетов шаринга.  
Нет params.  
Returns: `{shares: [{share_id, created_at, item_count}]}`

### `get_shared`
*(sharing_manager.py)*  
Получить пакет шаринга по share_id.  
Params: `{share_id}` (str)  
Returns: `{share_id, items: [...], created_at}`

### `revoke_share_link`
*(sharing_manager.py)*  
Отозвать пакет шаринга по токену (share_id). Пакет становится недоступным.  
Params: `{share_id}` (str)  
Returns: `{ok, share_id}`

### `register_webhook`
*(webhook_manager.py)*  
Зарегистрировать webhook URL для событий IPC.  
Params: `{url, events: [...], secret?}`  
Returns: `{webhook_id, url, events}`

### `unregister_webhook`
*(webhook_manager.py)*  
Отменить регистрацию webhook.  
Params: `{webhook_id}` (str)  
Returns: `{ok, webhook_id}`

### `list_webhooks`
*(webhook_manager.py)*  
Список зарегистрированных webhook-ов.  
Нет params.  
Returns: `{webhooks: [{webhook_id, url, events, active}]}`

---

## Transcript Versioning

| Метод | Описание |
|---|---|
| `save_transcript_version` | Сохранить новую версию текста |
| `get_transcript_versions` | Все версии транскрипции |
| `revert_transcript_version` | Откат к указанной версии |

### `save_transcript_version`
*(transcript_versioning.py)*  
Сохранить новую версию текста транскрипции (append-only).  
Params: `{item_id, text, reason?}`  
Returns: `{version_id, item_id, version_number}`

### `get_transcript_versions`
*(transcript_versioning.py)*  
Получить все версии транскрипции по item_id.  
Params: `{item_id}` (str)  
Returns: `{versions: [{version_id, version_number, ts, reason?, preview}]}`

### `revert_transcript_version`
*(transcript_versioning.py)*  
Откат транскрипции к указанной версии.  
Params: `{item_id, version_id}`  
Returns: `{ok, item_id, reverted_to_version}`

---

## Paste Formatter & App Memory

| Метод | Описание |
|---|---|
| `format_for_paste` | Форматировать текст под целевое приложение |
| `list_paste_formatters` | Список доступных форматтеров |
| `get_paste_profile_for_app` | Профиль вставки для bundle_id |
| `record_paste_app_profile` | Сохранить профиль для приложения |
| `list_app_profiles` | Список сохранённых профилей |
| `delete_app_profile` | Удалить профиль приложения |
| `cleanup_stale_app_profiles` | Удалить устаревшие профили |

### `format_for_paste`
*(core/paste_formatter.py)*  
Форматирует текст под целевое приложение.  
Params: `{text, app_name?, bundle_id?, formatter?}`  
Returns: `{formatted_text, formatter_used}`

### `list_paste_formatters`
*(core/paste_formatter.py)*  
Список всех доступных форматтеров вставки.  
Нет params.  
Returns: `{formatters: [{name, description, apps: [...]}, ...], total}`

### `get_paste_profile_for_app`
*(paste_app_memory.py)*  
Возвращает сохранённый профиль вставки для bundle_id.  
Params: `{bundle_id}` (str)  
Returns: `{profile?, bundle_id}`

### `record_paste_app_profile`
*(paste_app_memory.py)*  
Сохраняет ассоциацию bundle_id → paste profile.  
Params: `{bundle_id, profile}` (str, str)  
Returns: `{ok, bundle_id, profile}`

### `list_app_profiles`
*(paste_app_memory.py)*  
Список всех сохранённых ассоциаций приложение → профиль.  
Нет params.  
Returns: `{profiles: [{bundle_id, profile, last_used}]}`

### `delete_app_profile`
*(paste_app_memory.py)*  
Удалить профиль приложения.  
Params: `{bundle_id}` (str)  
Returns: `{ok, deleted}`

### `cleanup_stale_app_profiles`
*(paste_app_memory.py)*  
Удаляет устаревшие записи профилей приложений.  
Нет params.  
Returns: `{ok, deleted_count}`

---

## Templates & Quick Phrases

| Метод | Описание |
|---|---|
| `get_templates` | Список шаблонов быстрой вставки |
| `add_template` | Добавить шаблон |
| `remove_template` | Удалить шаблон |
| `apply_template` | Применить шаблон с переменными |

### `get_templates`
*(template_manager.py)*  
Список всех шаблонов быстрой вставки текста.  
Нет params.  
Returns: `{templates: [{name, text, variables: [...]}]}`

### `add_template`
*(template_manager.py)*  
Добавляет или обновляет шаблон текста.  
Params: `{name, text}` — text может содержать `{{variable}}` плейсхолдеры  
Returns: `{ok, name}`

### `remove_template`
*(template_manager.py)*  
Удаляет шаблон по имени.  
Params: `{name}` (str)  
Returns: `{ok, removed}`

### `apply_template`
*(template_manager.py)*  
Применяет шаблон с подстановкой переменных.  
Params: `{name, variables?: {var: value}}`  
Returns: `{text}` — текст с подставленными переменными

---

## Plugins & Feature Flags

| Метод | Описание |
|---|---|
| `list_plugins` | Список обнаруженных плагинов |
| `get_plugin_info` | Информация о плагине |
| `unload_plugin` | Полная выгрузка плагина |
| `get_feature_flags` | Все feature-флаги |
| `set_feature_flag` | Установить значение флага |

### `list_plugins`
*(plugin_system.py)*  
Список обнаруженных плагинов с метаданными.  
Нет params.  
Returns: `{plugins: [{name, version, loaded, path}, ...]}`

### `get_plugin_info`
*(plugin_system.py)*  
Информация о конкретном плагине.  
Params: `{name}` (str)  
Returns: `{name, version, description, loaded, capabilities}`

### `unload_plugin`
*(plugin_system.py)*  
Полная выгрузка плагина из памяти.  
Params: `{name}` (str)  
Returns: `{ok, name}`

### `get_feature_flags`
*(feature_flags.py)*  
Получить все feature-флаги с описаниями.  
Нет params.  
Returns: `{flags: [{name, enabled, description}, ...]}`

### `set_feature_flag`
*(feature_flags.py)*  
Установить значение feature-флага.  
Params: `{flag_name, enabled}` (str, bool)  
Returns: `{ok, flag_name, enabled}`

---

## Speaker Manager

| Метод | Описание |
|---|---|
| `set_speaker_alias` | Назначить псевдоним спикеру |
| `get_speaker_aliases` | Список псевдонимов |
| `remove_speaker_alias` | Удалить псевдоним |
| `register_speaker` | Зарегистрировать голосовой отпечаток |
| `list_speaker_fingerprints` | Список отпечатков (privacy-gate) |
| `delete_speaker_fingerprint` | Удалить голосовой отпечаток |
| `get_speaker_statistics` | Per-speaker статистика (privacy-gate) |

### `set_speaker_alias`
*(speaker_manager.py)*  
Назначить псевдоним для спикера диаризации.  
Params: `{speaker_id, alias}` (str, str)  
Returns: `{ok, speaker_id, alias}`

### `get_speaker_aliases`
*(speaker_manager.py)*  
Список псевдонимов спикеров.  
Нет params.  
Returns: `{aliases: [{speaker_id, alias}, ...]}`

### `remove_speaker_alias`
*(speaker_manager.py)*  
Удалить псевдоним спикера.  
Params: `{speaker_id}` (str)  
Returns: `{ok, speaker_id}`


### `register_speaker`
*(service.py → speaker_manager.py)*  
Регистрирует голосовой отпечаток (embedding) спикера.  
Params: `{name?, embedding}` — `embedding` (list[float]) обязателен  
Returns: `{speaker_id, name}`

### `list_speaker_fingerprints`
*(service.py → speaker_manager.py)*  
Список голосовых отпечатков с псевдонимами; в privacy_mode → пусто с reason.  
Нет params.  
Returns: `{speakers: [{speaker_id, name, embedding_dim}, ...], count, reason?}`

### `delete_speaker_fingerprint`
*(service.py → speaker_manager.py)*  
Удаляет голосовой отпечаток спикера.  
Params: `{speaker_id}` (обязателен)  
Returns: `{speaker_id, deleted}`

### `get_speaker_statistics`
*(service.py → speaker_statistics.py)*  
Per-speaker статистика (слова/длительность/confidence) из истории; privacy-gate.  
Нет params.  
Returns: словарь speaker_statistics (см. `analyze_speakers`)

---

## Semantic Search

| Метод | Описание |
|---|---|
| `semantic_search` | Семантический поиск через embeddings |
| `semantic_search_status` | Статус семантического поиска |
| `semantic_search_reindex` | Переиндексировать всю историю |
| `semantic_search_reset` | Сбросить ошибку загрузки модели |

### `semantic_search`
*(service.py)*  
Семантический поиск по истории транскрипций через embeddings (`multilingual-e5-base`).  
Params: `{query, limit?}` (str, int default 10)  
Returns: `{results: [{id, score, text_preview}, ...]}`

### `semantic_search_status`
*(service.py)*  
Возвращает статус семантического поиска: модель, индекс.  
Нет params.  
Returns: `{model, indexed_count, index_size_mb, status}`

### `semantic_search_reindex`
*(service.py)*  
Переиндексирует всю историю транскрипций.  
Нет params.  
Returns: `{ok, indexed}`


### `semantic_search_reset`
*(service.py → search_and_analysis_service.py)*  
Сбрасывает зафиксированную ошибку загрузки SentenceTransformer для повторной попытки.  
Нет params.  
Returns: `{reset, previous_error}`

---

## Scheduled Recordings

| Метод | Описание |
|---|---|
| `schedule_recording` | Запланировать запись |
| `cancel_scheduled_recording` | Отменить запланированную запись |
| `list_scheduled_recordings` | Список запланированных записей |

### `schedule_recording`
*(recording_scheduler.py)*  
Запланировать запись на определённое время.  
Params: `{start_at, duration_sec?, quality_profile?, note?}` — start_at: ISO 8601  
Returns: `{schedule_id, start_at, duration_sec}`

### `cancel_scheduled_recording`
*(recording_scheduler.py)*  
Отменить запланированную запись.  
Params: `{schedule_id}` (str)  
Returns: `{ok, schedule_id}`

### `list_scheduled_recordings`
*(recording_scheduler.py)*  
Список запланированных записей.  
Нет params.  
Returns: `{schedules: [{schedule_id, start_at, duration_sec, status}]}`

---

## Obsidian Sync

| Метод | Описание |
|---|---|
| `configure_obsidian_sync` | Настроить Obsidian vault |
| `run_obsidian_sync` | Синхронизировать с vault |
| `get_obsidian_sync_status` | Статус синхронизации |

### `configure_obsidian_sync`
*(obsidian_sync.py)*  
Настроить Obsidian vault для синхронизации транскрипций.  
Params: `{vault_path, folder?, incremental?}`  
Returns: `{ok, vault_path}`

### `run_obsidian_sync`
*(obsidian_sync.py)*  
Синхронизировать записи истории с Obsidian vault как .md файлы с YAML frontmatter.  
Params: `{force?}` (bool, default false — incremental)  
Returns: `{ok, synced, skipped, errors}`

### `get_obsidian_sync_status`
*(obsidian_sync.py)*  
Статус синхронизации с Obsidian vault.  
Нет params.  
Returns: `{configured, vault_path?, last_sync_ts?, synced_count}`

---

## Playback Tracker

| Метод | Описание |
|---|---|
| `record_playback` | Зарегистрировать событие воспроизведения |
| `get_playback_stats` | Статистика воспроизведения записи |
| `get_most_replayed` | Топ N воспроизводимых записей |
| `get_never_played` | Записи без воспроизведений |

### `record_playback`
*(playback_tracker.py)*  
Зарегистрировать событие воспроизведения (play count, total listened).  
Params: `{item_id, duration_listened_sec?}`  
Returns: `{item_id, play_count, total_listened_sec, last_played, persisted}`; при сбое записи на диск `persisted: false, reason: "persist_failed"` (G3-audio-04 A04-09).

### `get_playback_stats`
*(playback_tracker.py)*  
Статистика воспроизведения записи.  
Params: `{item_id}` (str)  
Returns: `{item_id, play_count, total_listened_sec, last_played_ts}`

### `get_most_replayed`
*(playback_tracker.py)*  
Топ N наиболее часто воспроизводимых записей.  
Params: `{limit?}` (default 10)  
Returns: `{items: [{item_id, play_count, total_listened_sec}, ...]}`


### `get_never_played`
*(service.py → playback_tracker.py)*  
Записи истории, которые ни разу не воспроизводились; privacy-gate.  
Params: `{limit?}` (default 50)  
Returns: `{items, count}`

---

## Search History

| Метод | Описание |
|---|---|
| `get_recent_searches` | Последние поисковые запросы |
| `get_popular_searches` | Наиболее частые запросы |
| `clear_search_history` | Очистить историю запросов |

### `get_recent_searches`
*(search_history.py)*  
Последние поисковые запросы пользователя (для autocomplete).  
Params: `{limit?}` (default 10)  
Returns: `{searches: [{query, ts}, ...]}`

### `get_popular_searches`
*(search_history.py)*  
Наиболее частые поисковые запросы.  
Params: `{limit?}` (default 10)  
Returns: `{searches: [{query, count}, ...]}`

### `clear_search_history`
*(search_history.py)*  
Очищает всю историю поисковых запросов.  
Нет params.  
Returns: `{ok, deleted}`

---

## Archive Manager

| Метод | Описание |
|---|---|
| `archive_items` | Переместить записи в архив |
| `unarchive_items` | Восстановить из архива |
| `list_archived` | Список архивированных записей |
| `get_archive_stats` | Статистика архива |

### `archive_items`
*(archive_manager.py)*  
Переместить записи истории в отдельный `archive.ndjson` (lean main store).  
Params: `{item_ids: [...]}` (≤100)  
Returns: `{archived_count, archive_path, size_mb}` (ошибка — `{ok: false, reason}`)  
Неполное удаление (follow-up #2229 F6): если эмбеддинг не удалён надёжно (`SnapshotNotPersistedError` — вернётся после рестарта), ответ дополняется `complete: false`, `reason` (`semantic_index_cleanup_failed`) и `incomplete_ids`. При полном удалении этих ключей нет.

### `unarchive_items`
*(archive_manager.py)*  
Восстановить записи из архива в основную историю.  
Params: `{item_ids: [...]}` (≤ `_MAX_UNARCHIVE_BATCH`)  
Returns: `{unarchived_count, not_found, restored_ids, failed_ids, complete}` — итог по ID записей архива, а не по позиции: `restored_ids` — реально восстановленные, `failed_ids` — восстановление упало (запись осталась в архиве, можно повторить), `not_found` — нет в архиве. При `failed_ids` дополнительно `reason: "restore_failed"` и `complete: false`. Ошибка целиком — `{ok: false, reason}`; клиент не должен считать ответ без `restored_ids` успехом.  
K13-A: файл архива читается байтами построчно без усечения; нераспознанные/битые строки сохраняются как есть, перезапись только если хотя бы одна запись ушла из архива. Ошибка чтения архива — `{ok: false, reason: "archive_read_failed"}` (архив не тронут). Если записи восстановлены, но перезапись архива не удалась, — `complete: false`, `reason: "archive_rewrite_failed"`, `restored_ids` заполнены; повторный вызов в том же запуске backend дочищает архив без дубля записи в истории. Если privacy-purge прошёл во время индексации восстановленных записей, а эмбеддинг уже стёртой записи убрать не удалось, — `complete: false`, id в `semantic_cleanup_failed_ids` (поле есть всегда), `reason: "semantic_cleanup_failed"`, если нет более приоритетной причины.

### `list_archived`
*(archive_manager.py)*  
Список архивированных записей.  
Params: `{limit?}` (1–500, по умолчанию 50; от новых к старым)  
Returns: `{items: [...], total}` (в приватном режиме `items: []`, `reason: "privacy_mode_active"`)

### `get_archive_stats`
*(archive_manager.py)*  
Статистика архива: количество, размер, oldest/newest.  
Нет params.  
Returns: `{count, size_bytes, oldest_ts?, newest_ts?}`

---

## Text Processing

| Метод | Описание |
|---|---|
| `compare_texts` | Сравнение двух текстов/транскрипций |
| `score_readability` | Оценка читабельности текста |
| `score_transcription` | Оценка качества транскрипции 0–100 |
| `detect_emotion` | Определение эмоции в тексте |
| `expand_abbreviations` | Раскрытие аббревиатур |
| `remove_abbreviation` | Удалить аббревиатуру |
| `list_abbreviations` | Список аббревиатур для языка |
| `post_process_text` | Прогнать текст через пост-обработку |
| `list_post_process_steps` | Список шагов пост-обработки |
| `compare_recordings` | Сравнение нескольких записей side-by-side |
| `extract_terms` | Извлечение ключевых терминов |
| `replace_word_in_last_transcript` | Замена слова в транскрипте |
| `add_abbreviation` | Добавить пользовательскую аббревиатуру |
| `add_text_snippet` | Добавить/обновить сниппет trigger→expansion |
| `list_text_snippets` | Список сниппетов trigger→expansion |
| `remove_text_snippet` | Удалить сниппет по триггеру |

### `compare_texts`
*(text_processing_service.py)*  
Сравнивает два текста или две записи истории по ID (word-level diff + similarity score).  
Params: `{text_a?, text_b?, id_a?, id_b?}` — пары text или id  
Returns: `{similarity, diff: [{op, text}], word_count_a, word_count_b}`

### `score_readability`
*(text_processing_service.py)*  
Оценивает читабельность текста (Flesch score, sentence complexity, vocabulary).  
Params: `{text?, id?}`  
Returns: `{score, grade, avg_sentence_length, vocabulary_richness}`

### `score_transcription`
*(text_processing_service.py)*  
Оценивает качество транскрибации, балл 0–100 (A–F): confidence, длительность, диаризация, LLM флаги.  
Params: `{id}`  
Returns: `{score, grade, breakdown: {confidence, duration, diarization, llm}}`

### `detect_emotion`
*(text_processing_service.py)*  
Эвристическое определение эмоции в тексте транскрипции.  
Params: `{text?, id?}`  
Returns: `{emotion: "neutral"|"positive"|"negative"|..., confidence}`

### `expand_abbreviations`
*(text_processing_service.py)*  
Раскрывает аббревиатуры в тексте транскрипции.  
Params: `{text, lang?}`  
Returns: `{text}` — текст с раскрытыми аббревиатурами

### `remove_abbreviation`
*(text_processing_service.py)*  
Удалить аббревиатуру из словаря.  
Params: `{abbreviation, lang?}`  
Returns: `{ok, removed}`

### `list_abbreviations`
*(text_processing_service.py)*  
Список аббревиатур для языка.  
Params: `{lang?}` (default all)  
Returns: `{abbreviations: [{abbr, expansion, lang}]}`

### `post_process_text`
*(text_processing_service.py)*  
Прогнать текст через конвейер пост-обработки (whitespace, punctuation, entities, abbreviations, anonymization).  
Params: `{text, steps?: [...]}` — steps: список step names (все если не указано)  
Returns: `{text, applied_steps: [...]}`

### `list_post_process_steps`
*(text_processing_service.py)*  
Список доступных шагов пост-обработки текста.  
Нет params.  
Returns: `{steps: [{name, description}, ...]}`

### `compare_recordings`
*(service.py)*  
Сравнение нескольких записей side-by-side: матрица сходства, статистика, общие/уникальные слова.  
Params: `{ids: [...]}` (2–10 элементов)  
Returns: `{similarity_matrix, shared_words, unique_words, stats: [...]}`

### `extract_terms`
*(service.py)*  
Извлекает ключевые термины из текста.  
Params: `{text?, id?}`  
Returns: `{terms: [{term, frequency, weight}]}`

### `replace_word_in_last_transcript`
*(llm_ops_service.py)*  
Заменяет слово в последней (или указанной) записи истории без перезаписи всего текста.
Если `auto_learn_corrections_enabled=True`, новое слово также добавляется в
`stt_hotwords` (closed-loop STT vocabulary) — см. `auto_learned` в ответе.  
Params: `{old_word, new_word, history_id?}`  
Returns: `{ok, replaced_count, history_id, new_text, auto_learned}`


### `add_abbreviation`
*(service.py → text_processing_service.py)*  
Добавляет пользовательскую аббревиатуру для раскрытия в тексте.  
Params: `{abbreviation, expansion, language?, flags?}` — `language` по умолчанию `"ru"`  
Returns: `{added, abbreviation, expansion, language}`

### `add_text_snippet`
*(service.py → text_snippet_service.py)*  
Добавляет или обновляет пару trigger→expansion в `text_snippets.json`.  
Params: `{trigger, expansion}` (обе строки обязательны)  
Returns: `{ok, trigger, expansion}`

### `list_text_snippets`
*(service.py → text_snippet_service.py)*  
Возвращает все сохранённые сниппеты.  
Нет params.  
Returns: `{ok, snippets: [{trigger, expansion}, ...]}`

### `remove_text_snippet`
*(service.py → text_snippet_service.py)*  
Удаляет сниппет по фразе-триггеру.  
Params: `{trigger}` (обязателен)  
Returns: `{ok, trigger, removed}`

---

## Event Replay

| Метод | Описание |
|---|---|
| `get_event_log` | Лог событий с фильтрацией |
| `get_event_stats` | Статистика событий |
| `replay_events` | Воспроизведение событий |

### `get_event_log`
*(event_replay.py)*  
Лог событий для отладки (фильтрация по типу/времени).  
Params: `{event_type?, from_ts?, to_ts?, limit?}`  
Returns: `{events: [{type, ts, data}]}`

### `get_event_stats`
*(event_replay.py)*  
Статистика событий: счётчики, скорость/мин.  
Нет params.  
Returns: `{by_type: {...}, total, events_per_min}`

### `replay_events`
*(event_replay.py)*  
Воспроизведение событий в диапазоне времени.  
Params: `{from_ts?, to_ts?, event_type?}`  
Returns: `{ok, replayed}`

---

## Config Presets Library

| Метод | Описание |
|---|---|
| `list_config_presets` | Список конфигурационных пресетов |
| `apply_config_preset` | Применить пресет |
| `create_config_preset` | Создать кастомный пресет |

### `list_config_presets`
*(config_presets_library.py)*  
Список всех конфигурационных пресетов (встроенных и кастомных).  
Нет params.  
Returns: `{presets: [{name, description, builtin, keys: [...]}]}`

### `apply_config_preset`
*(config_presets_library.py)*  
Применить конфигурационный пресет — вернуть `settings_patch` для применения через `set_settings`.  
Params: `{name}` (str)  
Returns: `{name, settings_patch: {...}}`

### `create_config_preset`
*(config_presets_library.py)*  
Создать кастомный конфигурационный пресет из текущих настроек или явных значений.  
Params: `{name, description?, settings_patch?}`  
Returns: `{ok, name}`

---

## Data Migrator

| Метод | Описание |
|---|---|
| `check_migration` | Проверить необходимость миграции |
| `run_migration` | Выполнить миграцию |
| `rollback_migration` | Откат миграции из бэкапа |

### `check_migration`
*(data_migrator.py)*  
Проверяет необходимость миграции данных между версиями схемы.  
Нет params.  
Returns: `{needs_migration, current_version, target_version}`

### `run_migration`
*(data_migrator.py)*  
Выполняет миграцию данных между версиями.  
Params: `{dry_run?}` (bool)  
Returns: `{ok, migrated_records, from_version, to_version}`


### `rollback_migration`
*(service.py → data_migrator.py)*  
Восстанавливает данные из резервной копии миграции; `backup_path` обязан лежать внутри `<data_dir>/backups/`.  
Params: `{backup_path, confirm}` — без `confirm=True` откат не выполняется  
При успехе `restored_files` содержит только `history.ndjson`. Сохраняются текущие настройки, правки и журналы удалений. При конфликте с новой диктовкой или правкой возвращает `ok=false`, `reason=migration_rollback_history_changed` и пустой `restored_files`.

---

## Model Cache Manager

| Метод | Описание |
|---|---|
| `list_cached_models` | Список кэшированных ML-моделей |
| `get_model_cache_info` | Информация о кэше модели |
| `clear_unavailable_models` | Сбросить TTL-blacklist STT-моделей |

### `list_cached_models`
*(model_cache_manager.py)*  
Список кэшированных ML-моделей (HuggingFace cache).  
Нет params.  
Returns: `{models: [{name, size_gb, path, last_used}]}`

### `get_model_cache_info`
*(model_cache_manager.py)*  
Информация о кэше конкретной модели.  
Params: `{model_name}` (str)  
Returns: `{name, size_gb, path, cached, last_used?}`


### `clear_unavailable_models`
*(service.py)*  
Сбрасывает TTL-blacklist недоступных STT-моделей без перезапуска backend.  
Нет params.  
Returns: `{count, cleared: [{model_id, age_sec}, ...]}`

---

## Wake Word

| Метод | Описание |
|---|---|
| `wake_word_list_models` | Список builtin+custom моделей |
| `wake_word_start` | Запустить прослушивание |
| `wake_word_stop` | Остановить прослушивание |
| `wake_word_status` | Статус адаптера |
| `wake_word_take_preroll` | Одноразово забрать звук «после слова» последнего срабатывания |

### `wake_word_list_models`
*(openwakeword_adapter.py)*  
Список доступных wake word моделей (openWakeWord builtin + custom "Краб").  
Нет params.  
Returns: `{models: [{name, path, type, active}]}`

### `wake_word_start`
*(openwakeword_adapter.py)*  
Запустить прослушивание wake word.  
Params: `{model_name?, sensitivity?}` (float 0–1)  
Returns: `{ok, model, status}`

### `wake_word_stop`
*(openwakeword_adapter.py)*  
Остановить прослушивание wake word.  
Нет params.  
Returns: `{ok}`

### `wake_word_status`
*(openwakeword_adapter.py)*  
Статус адаптера + последняя детекция. Агент поллит этот метод (~0.75s) и
триггерит «Разговор с AI» по росту `last_detection.ts` (spec 2026-07-05
wake-word-openwakeword; SSE не подходит — раздельные EventBus двух процессов).  
Нет params.  
Returns: `{ok, running, active_model, engine_available, last_detection}`  
— `last_detection` (object|null): `{id: int, model: str, score: float, ts: float}` (`id` растёт с каждым срабатыванием; им агент просит звук у `wake_word_take_preroll`);
`ts` — МОНОТОННЫЙ (`time.monotonic`) таймстамп процесса backend, агент
дебаунсит по росту (nil re-arm'ит baseline). Сбрасывается в null при
`wake_word_start`/`wake_word_stop`. Поле добавлено 2026-07-05; до этого
описание в доке дрейфовало (несуществующие `active`/`detections_today`).

### `wake_word_take_preroll`
*(openwakeword_adapter.py, wake_word_preroll.py)*  
Звук «после слова» последнего ЖИВОГО срабатывания — чтобы первые слова команды не терялись за 1,3–1,7 с между словом
«Краб» и стартом записи агента (хвост VAD, распознавание, опрос, старт сессии). Агент вызывает метод сразу при детекции,
ДО `wake_word_stop`: пока слушатель жив, кольцо не сброшено.  
Params (необязательно): `{detection_id?: int}` — `id` срабатывания из `wake_word_status.last_detection.id`. Если передан и
текущий слот принадлежит другому срабатыванию → `available:false, reason:"superseded"`, слот НЕ расходуется (его заберёт
тот, кто увидел его id). Без `detection_id` — прежнее поведение (берётся текущий слот).  
Returns: `{ok: true, available: bool, reason?: "no_detection"|"session_ended"|"expired"|"privacy"|"superseded", sample_rate: 16000,
format: "pcm_s16le_mono_b64", samples: int, pcm_b64: str, age_ms: int}` (при `available:false` аудио нет).  
Одноразово (повтор → `no_detection`), не больше 6 с, TTL 15 с от срабатывания, при смене ревизии политики захвата —
`privacy`. Для STT-движка якорь: одно слово «Краб» → звук с конца слова; реплика длиннее → с её начала; для openWakeWord —
0,5 с назад. Кольцо (8 с) живёт только в памяти сессии прослушивания и исчезает с ней; на диск и в лог звук не попадает.

---

## TTS

| Метод | Описание |
|---|---|
| `synthesize_speech` | Синтез речи (text→audio) |

### `synthesize_speech`
*(tts_service.py)*  
Синтез речи. Dual-engine: Silero RU primary, Kokoro EN fallback, macOS `say` last resort. Автоопределение языка.  
Params: `{text, language?, voice?}` — language: `"ru"`, `"en"`, `"es"`, `"auto"`; text: 1–5000 символов.
Returns: `{wav_bytes_b64, language, engine, byte_count}`.

Один активный синтез на Python-процесс; конкурентный запрос немедленно получает
inner `{ok:false, error_code:"tts_busy", error, wav_bytes_b64:"", language,
engine:"none", byte_count:0}`. Отказ включённого TTS, включая timeout/nonzero
`say`/`afconvert`, возвращает ту же схему с `error_code:"tts_unavailable"`.
Внешний IPC envelope при доставленном результате остаётся `ok:true`;
проверяйте результат операции. REST `/v1/tts/synthesize` отображает оба кода
в HTTP503, неверные параметры — в HTTP400. Оба отключённых TTS-флага сохраняют
успешную пустую схему `engine:"none"`. Отдельные Backend и REST процессы имеют
раздельный допуск: это не host-wide лимит.

---

## Launch Readiness (2026-06-27)

Фичи запуска: in-app загрузка STT-модели, автокалибровка под железо, privacy-дашборд, миграция шифрования истории.

| Метод | Описание |
|---|---|
| `download_stt_model` | Запустить фоновую загрузку STT-модели из HuggingFace |
| `get_stt_model_status` | Статус кэша/загрузки STT-модели |
| `cancel_stt_model_download` | Отменить текущую фоновую загрузку STT-модели |
| `get_hardware_profile` | Аппаратный профиль Mac (chip/RAM/cores/tier) |
| `get_calibration_recommendation` | Рекомендация STT-модели/движка по tier + микрофону |
| `get_privacy_dashboard` | Агрегированный privacy/security дашборд (только счётчики/флаги) |
| `migrate_history_encryption` | Зашифровать существующие plaintext-записи истории (at-rest) |
| `get_history_encryption_status` | Статистика шифрования истории (total/encrypted/plaintext/pct) |
| `get_encryption_status` | Статус шифрования истории |
| `set_history_encryption` | Вкл/выкл шифрование истории |
| `purge_all_data` | Privacy-purge всех данных |

### `download_stt_model`
*(service.py → model_downloader.py)*  
Запускает фоновую загрузку STT-модели из HuggingFace (фреш-инстолл анблок). Эмитит событие `model_download.progress` через EventBus.  
Params: `{model_id?}` — HuggingFace repo_id; дефолт `settings.MODEL_BALANCED` (`mlx-community/whisper-large-v3-turbo`). Пустой/не-строка `model_id` → `ValueError`.  
Returns: `{ok, status, model_id}` — status: `"started"` | `"already_cached"` | `"in_progress"`

### `get_stt_model_status`
*(service.py → model_downloader.py)*  
Статус кэша и текущей загрузки STT-модели.  
Params: `{model_id?}` — дефолт `settings.MODEL_BALANCED`. Пустой/не-строка `model_id` → `ValueError`.  
Returns: `{ok, model_id, cached, downloading, status, pct, downloaded, total, error_msg, path}` — status: `"idle"` | `"downloading"` | `"done"` | `"error"`; `pct` 0..100; `downloaded`/`total` в байтах. Абсолютный путь кэша НЕ раскрывается (#1814).

### `cancel_stt_model_download`
*(service.py → model_downloader.py)*  
Отменяет текущую фоновую загрузку STT-модели (F1-hardening #1814). Идемпотентно.  
Params: `{model_id?}` — HuggingFace repo_id; дефолт `settings.MODEL_BALANCED`. Пустой/не-строка/слишком длинный `model_id` → `ValueError`.  
Returns: `{ok, cancelled, model_id}` — `cancelled=True` — загрузка активно шла и сигнал отмены отправлен; `cancelled=False` — загрузка не шла (отменять было нечего).

> **Cloud-rewriter (опциональная облачная полировка транскрипта)** — НЕ имеет отдельного IPC-метода: управляется настройками (`cloud_rewriter_enabled` default `False`, `cloud_rewriter_provider` = `openai`|`anthropic`|`custom`, `cloud_rewriter_base_url`/`cloud_rewriter_custom_model`/`cloud_rewriter_api_key` для `custom`). Fallback в `engine.py`, когда локальный rewriter вернул `ok=False`. Privacy: `privacy_mode_enabled=True` ВСЕГДА блокирует (см. `backend/cloud_rewriter.py`, sibling `cloud_stt.py`).

> **AudioSelfHealer (пассивное само-восстановление залипшего аудио-стека, 2026-07-12)** — НЕ имеет отдельного IPC-метода: управляется настройками (`audio_selfheal_enabled` default `True`, `audio_selfheal_empty_threshold` default `3`, диапазон 2..10). Root-cause: прод-инцидент — PortAudio-стримы открывались без ошибок, но отдавали тишину 9 дней подряд. Триггер пассивный: `RecordingCoreService.handle_stop_recording` кормит `AudioSelfHealer.record_empty_result()`/`record_success()` из уже существующих сигналов — RMS-силенс-гард (`silence_detected`) или пустой транскрипт при ненулевой длительности (`status=empty_text`); background-гард (другая эвристика — далёкая/однородная речь) НЕ считается. N подряд пустых → мягкий reinit (`sd._terminate()`/`sd._initialize()`, wake word стопается/рестартуется с прежними model/threshold, отложен пока `is_recording()`); если следующая запись снова пустая — громкая эскалация `audio.stack_wedged` через ErrorBus (НЕ рестартует процесс сам). См. `backend/audio_selfheal.py`.

### `get_hardware_profile`
*(service.py → core/hardware_profile.py)*  
Аппаратный профиль Mac для автокалибровки STT. Читает только железо, не данные пользователя — нет privacy gate.  
Нет params.  
Returns: `{ok, chip, ram_gb, cores, is_apple_silicon, tier}` — tier: `"low"` | `"mid"` | `"high"`

### `get_calibration_recommendation`
*(service.py → core/hardware_profile.py)*  
Рекомендует STT-модель и движок на основе hardware tier + кэшированного профиля микрофона (не делает новую запись). Нет privacy gate.  
Нет params.  
Returns: `{ok, recommended_model, recommended_engine, tier, mic, rationale}` — recommended_model: `"balanced"` | `"max"`; `mic`: `{snr_db, suitable_for_stt}` | `null`; `rationale` — текстовое обоснование

### `get_privacy_dashboard`
*(service.py)*  
Агрегированный privacy/security дашборд одним вызовом. Возвращает только счётчики/флаги/размеры — ни одного транскрипта/словаря/псевдонима спикера (читает privacy-метаданные, не пользовательский контент → gate не нужен).  
Нет params.  
При неизвестной политике `privacy_mode` и `encryption_enabled` содержат `null`.
Returns: `{ok, privacy_mode, encryption_enabled, storage, retention, audit, purge_available}`  
- `storage`: `{item_count, history_bytes, history_file_size_mb, transcripts_count, transcripts_size_mb, total_bytes, total_data_mb}`  
- `retention`: `{auto_purge_enabled, auto_purge_retention_days}` (ключи `auto_cleanup_*` удалены 03.09.2026 — цепь была мёртвой)  
- `audit`: `{total_events, last_event_ts, by_type}`  
- `purge_available`: всегда `True`

### `migrate_history_encryption`
*(service.py → state_store.py)*  
Шифрует существующие plaintext-записи `history.ndjson` (at-rest миграция) в фоновом потоке: пишет `.bak`, атомарная замена. Прогресс через событие `history_encryption.migrate.progress`. Идемпотентно.  
Нет params.  
Returns: `{ok, status}` — status: `"started"` | `"already_running"` | (`ok:false`) `"encryption_unavailable"`
Пока история ждёт ремонта приватности — ошибка `error.code = "privacy_repair_required"` (см. `repair_privacy_policy`).

### `get_history_encryption_status`
*(service.py → state_store.py)*  
Статистика шифрования `history.ndjson` (считает `ENC1:`-сигнатуры vs plaintext, не контент — gate не нужен).  
Нет params.  
Returns: `{ok, enabled, total, encrypted, plaintext, pct, migrating, last_migration_status}`  
`last_migration_status` (2026-10-11, additive) — терминальный итог последней миграции ЭТОГО процесса: `"done"` или причина отказа (`backup_cleanup_failed`, `verification_failed`, `error`, …); `null` — миграция не запускалась или ещё идёт. Дублирует итоговое событие `history_encryption.migrate.progress`, но переживает пропущенный SSE. Только строка статуса, без текста.


### `get_encryption_status`
При неизвестной политике возвращает `ok=false`, `enabled=null`.
*(service.py)*  
Статус шифрования истории: включено и доступен ли macOS Keychain.  
Нет params.  
Returns: `{ok, enabled, available}`

### `set_history_encryption`
*(service.py)*  
Включает/выключает AES-256-GCM шифрование NDJSON-истории; без Keychain — отказ без смены настройки.  
Params: `{enabled}` (bool)  
Успешный ответ `{ok: true, enabled, available: true}` подтверждает запрошенное состояние свежим чтением после записи. При ошибке `keychain_unavailable` или `encryption_state_unconfirmed` ответ содержит `ok: false` и `enabled: bool | null`.

### `purge_all_data`
*(service.py → history_service.py)*  
Privacy-purge с guard'ом авто-бэкапа: удаляет все персистентные хранилища с пользовательскими данными.  
Params: `{confirm}` — обязателен (`true`/`"PURGE_ALL"`), иначе `confirmation_required`  
Returns: `{ok, history_deleted, transcripts_deleted, chains_deleted, archive_deleted, bookmarks_deleted, call_sessions_deleted, rescue_deleted, obsidian_deleted, semantic_purged, encryption_evidence, warnings, complete, errors}`

**Поколение purge (B4).** Сразу после подтверждения поднимается epoch записи и
очищается ErrorBus (кольцо, dedupe, неотправленные warn-пачки). Работа,
принятая до этого (rescue-скан, импорт, уведомления), не пишет историю,
Markdown, WAV, маркеры и не публикует уведомления/статусы в event replay
после purge. Если публикация старого поколения ещё идёт или исход отправки
warn-пачки неизвестен, `complete=false` и `errors` содержит `error_bus`.
EventBus сверяет поколение повторно под своим локом при постановке в очереди
SSE и перед каждым push-листенером; принятая до подъёма epoch публикация, ещё не
доставленная к концу purge, даёт `complete=false` и `event_bus` в `errors`
(публикации нового поколения, идущие в это время, не учитываются).
Поздний хвост остановки записи старого поколения не создаёт
`failed_recordings/*.wav` и не публикует `stt.transcribe_failed`.
Ограничение: событие, уже стоящее в очереди SSE-подписчика или EventBridge
до подъёма epoch, этим шагом не отзывается.

**Прочитанное до очистки.** Писатели настроек (`set_settings`, методы
глоссария и `apply_glossary_suggestions`, шаблоны звонков, STT hotwords и
автообучение, пресеты профиля и конфигурации, настройки уведомлений,
import/restore и рекомендованная настройка) берут поколение очистки до чтения.
Если между чтением и записью прошла очистка, запись отклоняется
(`timeline_purge_in_progress`); автообучение слова в этом случае просто не
происходит (`auto_learned: false`).

**Прерывание очистки.** После подтверждения backend сохраняет `.purge-pending`
до первого удаления. При аварии следующая инициализация синхронно повторяет
очистку до запуска runtime-служб. При ошибке восстановление оставляет marker
и запрещает обычный startup; недоступный настроенный Obsidian vault нужно
вернуть, затем повторить запуск. Permanent deletion ledger и политика
шифрования сохраняются. Во время незавершённой операции обычные IPC-запросы
возвращают `purge_recovery_required`; доступны `ping` и повторный
`purge_all_data` с подтверждением. Автобэкапы не возобновляются после partial
result. Успешное завершение снимает marker, поэтому последующий startup не
стирает новые данные. Прерывания старой версии, которая ещё не писала marker,
автоматически не распознаются: для них нужен явный повтор purge. Проверенный scope — завершение процесса и повторный
запуск, а не потеря питания или очистка произвольных внешних экспортов.

Резервные копии настроек по умолчанию принадлежат каталогу профиля
`<data_dir>/settings_backups`; для штатного профиля это прежний путь. Явный
`KRAB_EAR_SETTINGS_BACKUP_DIR` переопределяет его, поэтому владельцу конфигурации
нужно задавать разные каталоги для разных профилей. При очистке проверяются
текущий каталог и стандартный каталог самого профиля: в последнем могли
остаться копии, созданные до включения override. Прежние версии могли хранить
копии нестандартных профилей в общем штатном каталоге без отметки владельца.
Если такой каталог существует и не выбран текущим профилем, очистка
возвращает `settings_backups_legacy_ambiguous` и оставляет marker: определить
принадлежность или безопасно удалить общий каталог автоматически невозможно.
Маркер связывает прерванную операцию с выбранным путём копий: после смены
override, при пустом или повреждённом marker автоматическое восстановление
останавливается до выяснения конфигурации. Marker создаётся атомарно (временный
файл, `fsync`, переименование), поэтому сбой записи не оставляет пустой
`.purge-pending`. Пути override, использованные и забытые до начала очистки,
автоматически определить невозможно.

Авто-бэкапы на время очистки замораживаются до первого удаления, а каталог
`backups/` удаляется уже после неё — и тогда, когда очистка завершилась ошибкой:
до этого каталоги снимков служат свидетельством, что шифрование было включено.

**Политика приватности и очистка.** Очистка политику не меняет. Если политика
неизвестна, до первого удаления фиксируется свидетельство шифрования —
`.purge-encryption-evidence` без пользовательских данных (содержимое `ENC1`;
после подтверждённого уничтожения ключа — `ENC1 KEY_DESTROYED`),
когда на шифрование указывают snapshot, флаг в копиях или битом `settings.json`,
а при их отсутствии — ключ в keystore. **Непрошедшая проверка очистку не
отменяет** (решение владельца 04.12): если копии не читаются, их больше 50,
вместо `settings.json` стоит симлинк, на macOS неизвестно наличие ключа или
проверка сорвалась иначе, признак ставится консервативно, а данные удаляются.
Сама по себе неудачная проверка не попадает в `errors` и не оставляет
`.purge-pending`: он остаётся только при действительно неполном удалении.
Исключение — сбой самого store-lock (подменённый lock-файл, таймаут): вызов
завершается ошибкой, как и раньше, потому что lock защищает от параллельных
писателей. Пока подмена lock-файла не устранена, очистка не проходит.

| Поле | Значения |
|---|---|
| `encryption_evidence` | `not_needed` — признак не нужен; `preserved` — записан и синхронизирован; `not_preserved` — записать не удалось ни до, ни после удаления |
| `warnings` | `encryption_evidence_unverified`, `encryption_evidence_not_preserved`, `profile_marker_not_written`, `settings_symlink_removed_target_untouched`, `settings_backups_symlink_removed_target_untouched`, `settings_backups_link_target_may_remain`, `settings_backups_symlink_entries_target_untouched`, `settings_unreadable_emptied`, `settings_non_regular_removed` |

Симлинки очистка не обходит: снимается сама ссылка, цель вне профиля не
трогается и может содержать прежние данные. Если ссылкой был сам каталог копий
профиля `settings_backups`, копии за ней не удалены, поэтому этот прогон честно
неполный (`errors: ["settings_backups_profile"]`, `.purge-pending` остаётся);
остальные данные удаляются, а повторная очистка (или восстановление при старте)
завершается. До снятия такой ссылки долговечно записывается пометка без путей и
пользовательских данных `.purge-settings-backups-link`, а `.purge-pending`
перепривязывается на будущий путь копий; если это не удалось, ссылка не
снимается. Пометка не удаляется: каждая следующая очистка этого профиля отвечает
`warnings: ["settings_backups_link_target_may_remain"]` (не ошибка), потому что
копии за прежней ссылкой приложение не удаляло. FIFO и прочий нерегулярный узел на
месте `settings.json` снимается; файл без прав на чтение или сверх предела
чтения очищается целиком. Каталог на месте `settings.json` и временные сбои
чтения оставляют очистку незавершённой.

`not_preserved` делает очистку **незавершённой**: `complete: false`,
`errors: ["encryption_evidence"]`, `.purge-pending` остаётся и сам служит
свидетельством. Повтор (или восстановление при старте) при неизвестной политике
записывает признак даже если других свидетельств уже не осталось. Пока признак
записать не удаётся, обычные запросы возвращают `purge_recovery_required`, а
startup backend не проходит. Повтор любой незавершённой очистки при неизвестной
политике оставляет консервативный признак.

После очистки с сохранённым свидетельством прежний ключ уничтожен.
`repair_privacy_policy` не подтверждает «шифрование выключено»: он включает
шифрование и, если уничтожение подтверждено, создаёт новый ключ (условия — в
описании метода); иначе отвечает `encryption_unavailable`. `settings.json`, который не
разобрать (битый JSON, не объект, дубли ключей), очищается целиком; из
разбираемого файла без годной политики (нет флага, не bool, битая ревизия)
снимается только глоссарий. Оба остаются неизвестной политикой: иначе глоссарий
пережил бы очистку, а обычная запись такой файл не принимает.

Запись, собранная из настроек, прочитанных до очистки (`set_settings`, глоссарий,
`import_glossary_csv`, `apply_recommended_setup`, ручная и «до изменения» копии
настроек, восстановление копии, ремонт), после очистки отклоняется.

**A5.2c1 — поля результата зачистки.** Добавлены, чтобы результат был читаем
машиной, а не «отсутствующим файлом = зачистили»:

| Поле | Тип | Смысл |
|---|---|---|
| `backups_deleted` | int | сколько каталогов `backups/migration_backup_*` уничтожено (0 если их не было) |
| `deletion_ledger_purged` | bool | permanent ledger `history_purged_ids.ndjson` больше не содержит шифротекста |
| `deletion_ledger_ids_preserved` | int | сколько удалённых ID сохранено в открытом ledger (0 допустим для изначально пустого профиля) |
| `stale_copies_removed` | int | сколько производных копий (`.bak*`, `*.tmp`, `*_tmp`) убрано — **по факту исчезновения** |
| `encryption_key_shredded` | bool | ключ истории уничтожен и отсутствие **подтверждено** (или его не было — Linux/CI) |
| `history_encryption_enabled_after` | bool | состояние флага **после** purge |

### `deletion_ledger_purged` / `deletion_ledger_ids_preserved` (A5.2c1 B1)

При успешном purge permanent deletion ledger **не удаляется** и **не остаётся
зашифрованным**: под общим exclusive lock сохраняется объединение ID из самого
ledger, tombstones и текущей истории, включая поздние записи. Открытый
`{"id": …}` записывается atomic replace с fsync файла и родительского каталога
до удаления журналов и ключа. В ledger'е только идентификаторы, без текста.

Два свойства, которые поле объясняет, потому что каждое когда-то было дефектом:

- **шифротекст обязан исчезнуть.** Иначе после shred'а ключа первое же чтение
  истории падает с `InvalidTag` → `HistoryEncryptionUnavailable`, то есть после
  purge профиль нечитаем (`deletion_ledger_purged: false` + шаговая ошибка);
- **содержимое обязано выжить.** Для ID, удалённого в профиле **после** снимка,
  ledger текущего профиля — единственная защита от resurrection. Если его
  убрать, возвращённый снаружи снимок возвращает полный текст записи, а restore
  рапортует об этом молча (`ledger_blocked: 0`).

Если финальное чтение/перезапись ledger не удались, ключ сохраняется, ledger
не удаляется как компенсация: `complete: false`, `errors` содержит
`deletion_ledger`, `encryption_key_shredded: false`. Сохранённый ключ позволяет
расшифровать уцелевший корректный шифротекст, но не исправляет повреждённые
строки; после устранения причины отказа purge можно повторить. Ошибки
начального чтения могут прервать запрос ещё до вторичных шагов. Нерегулярные
пути проходят отдельный preflight без чтения FIFO и без разыменования symlink.

**Операционный риск этого решения (F2, ревью раунда 6).** Гарантия «после purge
ничего не вернётся» держится на **СОДЕРЖИМОМ** `history_purged_ids.ndjson`, а
не на отсутствии файла. Практические следствия для владельца и поддержки:
ручное удаление или правка этого файла **открывает resurrection обратно**; файл
растёт монотонно (реестр удалённых ID не уплотняется — в нём только ID, без
PII). Если потребуется «забыть» историю полностью, порядок обратный: сначала
убедиться, что внешних носителей больше нет (шифротекст без живого ключа
нечитаем), и только потом удалять ledger.

### `encryption_key_shredded` — fail-closed и **подтверждённый** (A5.2c1 L2)

Значение берётся из результата `security delete-generic-password`, а не из
факта вызова, и «удалил» ≠ «уничтожен»:

- «ключа не было» определяется по **exit code** (`0` / `44`), а не по подстроке
  stderr: локализация или смена формулировки не должны превращать успешный purge
  в «частичный» — иначе владелец привыкает игнорировать признак;
- после успешного кода делается **read-only подтверждение отсутствия**
  (`find-generic-password` **без** `-w`): если элемент на месте, поле равно
  `false`, и неопределённость (Keychain не ответил) — тоже `false`;
- отказ/неопределённость попытки удаления → `"encryption_key"` в `errors`
  и `complete: false`; если попытка не началась из-за отказа очистки,
  `false` сопровождается ошибкой соответствующего шага данных
  (W1749 loud-error). Молча рапортовать «ключ уничтожен» при живом ключе
  нельзя: живой ключ + pre-purge бэкап `history.ndjson` = вся история.

Асимметрия, которую нельзя «закрыть на всякий случай»: **отсутствие** Keychain
(Linux/CI → `KeystoreUnavailable`) — НЕ ошибка purge, там `encryption_key_shredded`
равен `true` (на этой платформе ключа не существует). Иначе purge на ubuntu-CI
был бы «частичным» всегда.

На macOS `KeystoreUnavailable` также означает timeout или пропавший CLI,
поэтому не считается успешным shred. После **любой попытки** удаления
криптокэш сбрасывается: удаление могло завершиться до таймаута подтверждения.
Следующая запись заново получает актуальный ключ. Если до попытки shred не
дошли, старый кэш и ключ сохраняются.

### `stale_copies_removed` — по факту, а не по попытке (A5.2c1 M1/L3/L4)

В зону зачистки входят `history.ndjson.bak*`, `settings.json.bak*`, `*.tmp` и
`*_tmp` (обе последние ветки — отдельными литералами: `*.tmp` **не** матчит
`history.ndjson.migration_tmp`, подчёркивание вместо точки). Счётчик растёт
только если записи действительно не осталось на диске (`os.path.lexists` после
попытки), поэтому он не может завысить результат. Уцелевшая копия — каталог,
симлинк или fifo — не молчит: она даёт `stale_copies` в `errors` и
`complete: false`. Симлинк снимается сам (цель не разыменовывается).

Побочный эффект решения задокументирован: файл, который владелец сам положил в
`data_dir` с окончанием `.tmp`, тоже будет снесён — для privacy-wipe это
приемлемо, и поведение не молчаливое.

### `compact` / `history_ciphertext` / `tombstones` (A5.2c1, уточнение 29.09)

Инвариант: **ключ не уничтожается, пока не подтверждены durable ledger и
удаление остальных управляемых журналов.** Уцелевший корректный ENC1 при
частичной ошибке остаётся читаемым сохранённым ключом.

| Шаг в `errors` | Что означает |
|---|---|
| `compact` | компактирование не прошло (например, `ENOSPC`) |
| `history_ciphertext` | история не удалена либо финальные fsync/проверка удаления/сброс кэшей не завершены; shred не выполняется |
| `tombstones` | журнал `history_tombstones.ndjson` не удалось снести |

Ранний отдельный wipe удалён: он мог потерять ещё не сохранённые ID. Финальная
очистка удаляет историю и delta-журналы только после сохранения union;
ошибка compact больше не разрешает потерять tombstones. Старый код ошибки
потери реестра исключён, поскольку компенсирующее удаление ledger запрещено.
Собственные tombstones purge по-прежнему пишутся открытыми ID-only строками.

`history_encryption_enabled_after` при этом не меняется: флаг политики остаётся
за владельцем.

Два инварианта, которые поле `history_encryption_enabled_after` фиксирует явно:
purge **не переключает** `history_encryption_enabled` (это решение владельца) и
сообщает состояние **пост-фактум**, а не обещает результат. Профиль может
остаться на `ON` — просто данных в нём больше нет.

**Порядок «данные → ключ».** Под одним lock: durable plaintext union → wipe
девяти остальных журналов → fsync каталога и проверка исчезновения → сброс
кэшей → shred. Сбой этой границы блокирует shred; независимая ошибка удаления
побочных копий остаётся отдельным partial failure. Частично удалённые данные
не откатываются. Флаг политики не меняется.

`history_purged_ids.ndjson` **больше не является исключением** из зоны purge.
Раньше он был allowlisted («только ID, без PII»), и это ломало профиль: шаг
компактирования дописывает в него ENC1-строки старым ключом, а purge затем
shred'ит ключ, после чего первое чтение истории падало с `InvalidTag` →
`HistoryEncryptionUnavailable`.

Resurrection-защита возвращённой извне копии держится на ledger'е **текущего**
профиля, а не только ledger'а самой копии (restore берёт union «текущий ledger
∪ ledger снимка»): для ID, удалённого **после** снимка, собственный ledger
копии о нём ничего не знает. Поэтому purge сохраняет содержимое ledger'а
открытым и уничтожает только шифротекст.

### `get_diagnostics` — раздел `history_encryption` (A5.2c1)

*(service.py → health_check_service.py)*

```json
"history_encryption": {"key_present": true}
```

`key_present` — **read-only** проба наличия ключа шифрования истории. Проба не
создаёт ключ и не читает ключевой материал (`find-generic-password` вызывается
без `-w`), поэтому диагностика не может восстановить ключ побочным эффектом.

Три состояния, и они различаются намеренно:

| Значение | Смысл |
|---|---|
| `true` | ключ есть |
| `false` | ключа нет (например, purge его shred'нул) |
| `null` | определить не удалось — Keychain недоступен или заблокирован |

`null` — **не** то же самое, что `false`: «ключа нет» и «мы не смогли посмотреть»
требуют от владельца разных действий. Исключение никогда не пробрасывается —
`get_diagnostics` не имеет права падать из-за одной пробы.

---

## A1 — Рекомендованная настройка в один тап (2026-07-07)

Один IPC-метод: превью (dry_run) и применение безопасного набора настроек, подобранного
под железо и доступность LM Studio/HF-кэша. План:
`docs/superpowers/plans/2026-07-07-recommended-setup.md`. Спека:
`docs/superpowers/specs/2026-07-07-recommended-setup-design.md`.

| Метод | Описание |
|---|---|
| `apply_recommended_setup` | Превью (dry_run) или применение рекомендованного пресета настроек |

### `apply_recommended_setup`
*(service.py → settings_service.py, probe-колбэки инжектируются из service.py)*  
Применяет (или показывает превью) рекомендованный безопасный набор настроек:
**10 безусловных** (`smart_silence_skip_enabled`, `realtime_silence_filter_enabled`,
`auto_dedup_enabled`, `auto_save_transcripts`, `phonetic_vocab_enabled`,
`text_snippets_enabled`, `auto_learn_corrections_enabled`, `quick_edit_enabled`,
`paste_undo_enabled`, `calendar_link_enabled`) + **3 условных** через probe-гейт
(`llm_rewrite_enabled`/`action_items_auto_extract` — требуют `probe_llm_http.reachable`;
`stt_sensevoice_enabled` — требует `ModelDownloader.get_status("FunAudioLLM/SenseVoiceSmall")["cached"]`).
`auto_dedup_enabled`/`auto_learn_corrections_enabled`/`action_items_auto_extract`
уходят в `skipped` при `privacy_mode_enabled=True` (транскрипт-читающие ключи).  
**GigaAM-пара (`stt_gigaam_enabled`, `stt_language_routing_enabled`) ВСЕГДА `skipped`**
с фиксированной причиной `"настройте GigaAM вручную в Настройках"` — без какой-либо
probe-логики, независимо от состояния venv на диске (решение 9.7 финальной спеки).  
**Wake word НЕ входит в этот метод** — отдельный consent-экран онбординга вызывает
`set_settings {wake_word_engine: "openwakeword"}` напрямую (решение 9.4).  
Params: `{dry_run?: bool = true, keys?: list[str] | null}` — `keys` фильтрует, какие из
13 кандидатов рассматривать (v1 UI его не использует, но API поддерживает).  
Returns: `{ok, dry_run, tier, applied: [{key, old_value, new_value, restart_required}], skipped: [{key, reason}], rationale, snapshot_id, restart_required}` —
`tier`: `"low"` | `"mid"` | `"high"` (см. `get_hardware_profile`). `dry_run=true` НЕ пишет
диск и `snapshot_id=null`. `dry_run=false` создаёт бэкап через существующий
`SettingsBackup.create_backup(reason="before_recommended_setup")` ПЕРЕД записью —
`snapshot_id` == `backup_id`, который принимает уже существующий
`restore_settings_backup {backup_id}` (**параметр называется `backup_id`, не
`snapshot_id`** — значение то же самое; никакого нового кода отката не написано).

---

## Recording Management & Integrations (2026-07-02/03)

Запланированные записи, пресеты конфигурации, экспорт таймлайна, webhook-интеграции, цепочки записей, профили резюмирования.

| Метод | Описание |
|---|---|
| `schedule_recording` | Планирует новую запись на будущее время |
| `cancel_scheduled_recording` | Отменяет запланированное задание |
| `list_scheduled_recordings` | Список всех запланированных заданий |
| `list_config_presets` | Список конфигурационных пресетов |
| `apply_config_preset` | Применяет пресет: merge settings_patch и сохранение |
| `create_config_preset` | Создаёт кастомный пресет |
| `delete_config_preset` | Удаляет кастомный пресет |
| `export_config_preset` | Экспортирует пресет в JSON |
| `import_config_preset` | Импортирует пресет из JSON |
| `export_timeline_svg` | Экспортирует таймлайн в SVG |
| `export_timeline_json` | Экспортирует таймлайн в JSON |
| `export_timeline_ical` | Экспортирует таймлайн в iCalendar (.ics) |
| `register_webhook` | Регистрирует webhook-получателя событий |
| `unregister_webhook` | Удаляет webhook по ID |
| `list_webhooks` | Список зарегистрированных webhook-ов |
| `start_chain` | Создаёт новую цепочку записей |
| `add_to_chain` | Добавляет запись в цепочку (идемпотентно) |
| `end_chain` | Завершает цепочку |
| `get_chain` | Полные детали цепочки |
| `list_chains` | Краткий список цепочек |
| `merge_chain_text` | Конкатенирует тексты цепочки |
| `unlink_recording_from_chain` | Убирает запись из цепочки |
| `list_summary_profiles` | Список профилей стиля резюмирования |
| `add_summary_profile` | Создаёт/заменяет кастомный профиль |

> **RecordingScheduler** — запланировать запись на определённое время (фоновый триггер-поток каждые 30с).

### `schedule_recording`
*(service.py → recording_scheduler.py)*  
Планирует новую запись на будущее время.  
Params: `{start_time, duration_sec, label?}` — `start_time` (ОБЯЗАТЕЛЕН) ISO 8601 строка с таймзоной; не в прошлом; не дальше 30 дней вперёд. `duration_sec` (ОБЯЗАТЕЛЕН) диапазон 1..7200 (макс 2ч). `label` (опционально) — текстовая метка.  
Returns: `{schedule: {id, start_time, duration_sec, label, status, created_at}}` — status: `"pending"`. Невалидные данные (диапазон/лимит 50 pending/лимит 500 всего) → `ValueError` (top-level `ok:false`/`error`).

### `cancel_scheduled_recording`
*(service.py → recording_scheduler.py)*  
Отменяет запланированное задание.  
Params: `{schedule_id}` (или алиас `id`) — обязателен.  
Returns: `{cancelled: bool}` — `false` если id не найден или уже не pending.

### `list_scheduled_recordings`
*(service.py → recording_scheduler.py)*  
Список всех запланированных заданий (все статусы).  
Нет params.  
Returns: `{schedules: [{id, start_time, duration_sec, label, status, created_at}], count}` — status: `"pending"|"completed"|"cancelled"`.

> **ConfigPresetsLibrary** — именованные пресеты настроек (5 встроенных: interview/meeting/... + кастомные пользовательские).

### `list_config_presets`
*(service.py → config_presets_library.py)*  
Список всех пресетов (встроенные + кастомные).  
Нет params.  
Returns: `{presets: [{name, description, builtin, settings_patch}]}`

### `apply_config_preset`
*(service.py → config_presets_library.py)*  
Атомарно применяет пресет: merge settings_patch в текущие настройки + сохранение.  
Params: `{name}` — обязателен.  
Returns: `{name, settings_patch, applied: bool, saved}` — пресет не найден → `KeyError` (internal_error).

### `create_config_preset`
*(service.py → config_presets_library.py)*  
Создаёт кастомный пресет.  
Params: `{name, description, settings_patch}` — все три обязательны; `settings_patch` должен быть непустым dict.  
Returns: `{preset: {name, description, builtin: false, settings_patch}}`

### `delete_config_preset`
*(service.py → config_presets_library.py)*  
Удаляет кастомный пресет по имени.  
Params: `{name}` — обязателен.  
Returns: `{name, deleted: bool}` — `false` для встроенных пресетов (нельзя удалить) или если не найден.

### `export_config_preset`
*(service.py → config_presets_library.py)*  
Экспортирует пресет в JSON-строку.  
Params: `{name}` — обязателен.  
Returns: `{name, json: string}`

### `import_config_preset`
*(service.py → config_presets_library.py)*  
Импортирует пресет из JSON-строки (от export_config_preset).  
Params: `{json: string}` — обязателен.  
Returns: `{preset: {name, description, builtin: false, settings_patch}}`

> **TimelineExporter** — экспорт таймлайна записей истории (группировка по часу/дню/неделе) в файл.

При одинаковых `group_by` и `limit` экспорт использует те же границы UTC,
что и `get_timeline_view`. Каждый запуск сохраняет отдельный файл. SVG
показывает пустые интервалы как промежутки по оси времени. В JSON
`exported_at` отражает время формирования файла. В iCalendar этому служит
`DTSTAMP`, а `UID` стабилен при одинаковых границах и составе блока.

### `export_timeline_svg`
*(service.py)*  
Экспортирует таймлайн в SVG-файл.  
Params: `{output_dir?, group_by="day", limit=500, width=1200, height=400}` — group_by: `"hour"|"day"|"week"`; limit макс 5000.  
Returns: `{path, blocks}` (успех); policy/path отказ внутри `result`:
`{ok:false, reason, path:null, error:{code,message}}` либо `{error:{code,message}}`.
Ошибки чтения/расшифровки истории доходят до общей IPC boundary:
`{ok:false, error:{code:"internal_error",message}}`, без `result`, каталога или
нового файла. Нечитаемая история не экспортируется как успешный пустой таймлайн.
Настоящая пустая история допускает обычный экспорт с `blocks=0`.

### `export_timeline_json`
*(service.py)*  
То же для JSON (без width/height).  
Params: `{output_dir?, group_by="day", limit=500}`  
Returns: `{path, blocks}` или `{error: {code, message}}`
Ошибки чтения/crypto имеют тот же верхнеуровневый `internal_error`, что SVG.

### `export_timeline_ical`
*(service.py)*  
То же для iCalendar (.ics), blocks = число VEVENT.  
Params: `{output_dir?, group_by="day", limit=500}`  
Returns: `{path, blocks}` или `{error: {code, message}}`
Ошибки чтения/crypto имеют тот же верхнеуровневый `internal_error`, что SVG.

> **WebhookManager** — внешние webhook-интеграции (HMAC-подпись, SSRF-защита, retry с backoff).

### `register_webhook`
*(service.py → webhook_manager.py)*  
Регистрирует webhook-получателя событий.  
Params: `{url, events: [string] (пусто=все), secret? (мин 16 симв. если непустой)}` — url должен начинаться с http(s)://, проходит SSRF-проверку.  
Returns: `{webhook_id}` (успех) или `{ok: false, reason: "webhook_limit_reached"}` (лимит 500, НЕ исключение) или top-level ValueError (пустой url/SSRF-отклонение/короткий secret).

### `unregister_webhook`
*(service.py → webhook_manager.py)*  
Удаляет webhook по ID.  
Params: `{webhook_id}` — обязателен.  
Returns: `{removed: bool}`

### `list_webhooks`
*(service.py → webhook_manager.py)*  
Список зарегистрированных webhook-ов (без секретов).  
Нет params.  
Returns: `{webhooks: [{webhook_id, url, events, has_secret: bool, enabled, created_at, deliveries, failures, last_status}]}`

> **RecordingChainManager** — связывание нескольких записей истории в упорядоченную «цепочку» (напр. совещание, записанное по частям).

### `start_chain`
*(service.py → recording_chain.py)*  
Создаёт новую цепочку.  
Params: `{name}` — обязателен, не пустой, макс 200 символов.  
Returns: `{chain_id}` (успех) или `{ok: false, error: string, reason: "limit_exceeded"}` (лимит 500 цепочек) или `{ok: false, error: string}` (ошибка записи на диск).

### `add_to_chain`
*(service.py → recording_chain.py)*  
Добавляет запись истории в цепочку. Идемпотентно (повторное добавление того же item_id — no-op).  
Params: `{chain_id, item_id}` — оба обязательны.  
Returns: `{ok: true}` или `{ok: false, error: string, reason: "chain_ended"|"limit_exceeded"}` (лимит 1000 записей в цепочке) или `{ok: false, error: string}`.

### `end_chain`
*(service.py → recording_chain.py)*  
Завершает цепочку (помечает ended_at).  
Params: `{chain_id}` — обязателен.  
Returns: `{ok: true}` или `{ok: false, error: string}`

### `get_chain`
*(service.py → recording_chain.py)*  
Полные детали цепочки: элементы по порядку, суммарные duration/word_count.  
Params: `{chain_id}` — обязателен.  
Returns: `{chain_id, name, created_at, ended_at, item_ids: [string], items: [dict], total_duration_sec, total_word_count}`. В privacy mode — `items: []` + доп. поле `privacy_mode: true`. Цепочка не найдена → `KeyError` (internal_error).

### `list_chains`
*(service.py → recording_chain.py)*  
Краткий список цепочек (без items/total_duration — для деталей нужен get_chain).  
Params: `{limit=20}` — макс 1000.  
Returns: `{chains: [{chain_id, name, created_at, ended_at, item_count}]}`

### `merge_chain_text`
*(service.py → recording_chain.py)*  
Конкатенирует тексты всех записей цепочки по порядку добавления.  
Params: `{chain_id}` — обязателен.  
Returns: `{text: string}`

### `unlink_recording_from_chain`
*(service.py → recording_chain.py)*  
Убирает запись из цепочки (не удаляет саму запись истории).  
Params: `{chain_id, item_id}` — оба обязательны.  
Returns: `{ok: true, removed: bool}` (removed=false если записи не было в цепочке — идемпотентно) или `{ok: false, error: string}`

> **SummaryProfileManager** — профили стиля резюмирования (5 встроенных: brief/detailed/bullet_points/meeting_notes/telegram + кастомные).

### `list_summary_profiles`
*(service.py → history_service.py → summary_profiles.py)*  
Список всех профилей.  
Нет params.  
Returns: `{profiles: [{name, system_prompt, max_tokens, format_instructions, builtin}]}`

### `add_summary_profile`
*(service.py → history_service.py → summary_profiles.py)*  
Создаёт ИЛИ заменяет кастомный профиль (upsert среди кастомных; нет отдельного delete-метода). Имя не может совпадать со встроенным.  
Params: `{name, prompt, max_tokens=300, format_instructions?}` — `name`/`prompt` обязательны, prompt попадает в поле ответа `system_prompt`. Макс 100/2000/500 символов соответственно.  
Returns: `{profile: {name, system_prompt, max_tokens, format_instructions, builtin: false}}` — совпадение с встроенным именем → `ValueError`.

---

## Event-мост IPC→REST (2026-07-07)

**НЕ IPC-метод** (не в dispatch table `service.py`) — REST-only внутренний
эндпоинт. Закрывает класс багов «событие эмитится в IPC-процессе (`service.py`),
подписчик слушает REST-процесс (`rest_server.py` :5005)» — жертвы: wake word /
`krab_error` (чинились IPC-поллингом), `rewriter_recovered` flash-green,
`live_subs.result` агентским путём.

`backend/event_bridge.py::EventBridge` подписывается на локальную шину
IPC-процесса (`event_bus.add_listener`), батчами (≤20 конвертов) POST-ит на
`POST /internal/event` (REST-процесс, loopback-only + bridge-токен
`<data_dir>/event_bridge_token`, права 0600, ВСЕГДА требуется независимо от
`REST_API_AUTH_ENABLED`/`REST_API_KEY`) → `EventBus.emit_envelope()` на
REST-стороне доставляет конверт КАК ЕСТЬ существующим SSE/WS подписчикам без
повторного вызова push-листенеров (структурный no-echo guard — вебхуки не
фаерятся дважды на одно событие).

Настройка `event_bridge_enabled` (default `True`, `KRAB_EAR_EVENT_BRIDGE_ENABLED`)
— killswitch, читается один раз при старте (как `disk_monitor_enabled`, НЕ
live-toggle через `set_settings`).

Наблюдаемость: `get_diagnostics.event_bridge` →
`{enabled, state, queue_depth, sent, dropped, dropped_stale, failed}`
(`state`: `"unknown"`|`"up"`|`"down"`|`"disabled"`).

REST недоступен → экспоненциальный backoff 1→30с, WARN только по смене состояния
(не на каждое событие), эмиттеры никогда не блокируются, deque(256) drop-oldest
при переполнении. Stale-TTL: конверты старше `MAX_EVENT_AGE_SEC=30.0` при отправке
отбрасываются (не доставляются задним числом после долгого даунтайма REST) —
счётчик `dropped_stale`. Однонаправлено (IPC→REST) — REST-originated события
вебхуками не форвардятся (известный пре-существующий гэп, вне скоупа этой волны).

Живой двухпроцессный e2e (`scripts/run_e2e_bridge_smoke.command`) доказывает:
нормальную доставку (мс-класс latency), хаос-кейс (REST убит → IPC не
блокируется), восстановление (событие доходит после рестарта REST), и отдельно
`realtime.partial_transcript` (5-я жертва гэпа — `StreamingPasteController.
swift:121`, streaming paste) проходит через мост так же, как `krab_error`.
`streaming_paste_enabled` теперь разблокирован мостом (кандидат обратно в
A1-пресет, см. `2026-07-07-recommended-setup-DRAFT.md`).

---

## Live Meeting (C2a, 2026-07-11)

Backend-ядро живой панели встречи: старт/повышение активной записи в
meeting-сессию, фоновый воркер-«GPU-слот» (последовательные CHUNK_STT/
ITEMS_LLM тики, не более одной тяжёлой операции одновременно на Metal),
поллинг снимка состояния для UI-панели. Спека:
`docs/superpowers/specs/2026-07-10-c2-live-meeting-overlay-design.md`.
Модуль: `backend/meeting_session_service.py::MeetingSessionService`
(18-я сервис-экстракция).

Пока встреча активна, воркер каждые `meeting_chunk_stt_interval_sec` секунд
снимает новый диапазон аудио (`AudioRecorder.snapshot_range`) и STT-транскрибирует
его превью-профилем, накапливая транскрипт; каждые `meeting_items_interval_sec`
(адаптивно растягивается на длинных встречах) — если текст вырос минимум на
200 символов с прошлого вызова — прогоняет `ActionItemsExtractor` за items/
decisions/questions, на время LLM-вызова ставя realtime-партиалы записи на паузу
(`RecordingCoreService.pause_realtime_partials()`/`resume_realtime_partials()`).
На время сессии удерживается brain-lease (`llm_brain_lease_enabled`, см. F5
Launch Readiness) — продлевается каждые 15 с, освобождается при остановке.
Приоритет задач слота при одновременной готовности: CHUNK_STT > ITEMS_LLM >
DIAR_WINDOW (диаризационный тип объявлен, исполнитель придёт в C2b).

Privacy: все три метода гейтятся `privacy_mode_enabled`. Включение privacy
**посреди** активной встречи глушит live-обработку изнутри воркера (сессия
помечается `privacy_stopped`, воркер завершается) — остановка самой записи
идёт обычным privacy-путём `handle_stop_recording`.

| Метод | Описание |
|---|---|
| `meeting_start` | Старт живой meeting-сессии (или повышение уже идущей записи) |
| `meeting_stop` | Финализация сессии + обычная остановка записи |
| `get_meeting_live_state` | Снимок состояния для поллинга UI-панели |
| `get_meeting_report` | Полный отчёт по записи встречи |

### `meeting_start`
*(service.py → meeting_session_service.py)*  
Стартует запись (`RecordingCoreService.handle_start_recording`) и meeting-сессию
поверх неё. Если запись уже идёт (например, начата обычной кнопкой записи) —
**повышает** её в meeting-режим вместо повторного старта (`promoted=true`),
курсор транскрипции стартует с текущей длительности записи вместо нуля.
Повторный вызов при уже активной (не privacy-остановленной) сессии — идемпотентен,
возвращает `already_active=true` без побочных эффектов; если сессия лишь удерживает
незавершённую компенсацию неудачного старта (`recovery_pending`), повторный старт
отвечает `{ok: false, error: "meeting_recovery_pending"}`, а не `already_active`.  
Params: `{language?}` — язык для `ActionItemsExtractor`; по умолчанию настройка
`meeting_items_language` (дефолт `"ru"`).  
Returns (успех): `{ok: true, promoted, started_at}`  
Returns (уже активна): `{ok: true, already_active: true, started_at, promoted}`  
Returns (privacy): `{ok: false, skipped: "privacy_mode"}`  
Returns (recovery): `{ok: false, error: "meeting_recovery_pending"}`

**Пример:**
```json
Request:  {"id":"m1","method":"meeting_start","params":{"language":"ru"}}
Response: {"id":"m1","ok":true,"result":{"ok":true,"promoted":false,"started_at":1752230400.12}}
```

### `meeting_stop`
*(service.py → meeting_session_service.py)*  
Гасит live-обработку воркера (CHUNK_STT/ITEMS_LLM, brain-lease) и останавливает
запись обычным путём (`RecordingCoreService.handle_stop_recording`), если она ещё
идёт — стандартная финализация истории (сохранение записи и т.д.) идёт этим
существующим путём, meeting-сервис никакой дополнительной персистентности не
создаёт. Эмитит `meeting.finalizing` перед остановкой и `meeting.finished` после
(EventBus, payload `{item_id}`). Если сессии не было — no-op.  
Нет params.  
Returns (была сессия): `{ok: true, item_id}` — `item_id` = `history_id` от
`handle_stop_recording` (может быть `null`, если запись уже была остановлена
в обход `meeting_stop`, например ручной кнопкой).  
Returns (сессии не было): `{ok: true, active: false}`  
Returns (privacy): `{ok: true, status: "privacy_mode", skipped: "privacy_mode",
active: false, generation_token}` — сессия закрывается, отчёт НЕ создаётся;
`meeting.finished` не отправляется, кроме встречи, повышенной из диктовки (ниже).

**Privacy посреди встречи (F04, решение владельца 02.12.2026, «оставить звук»).**
Core-запись встречи останавливается по `generation_token` + `expected_owner_revision`
сессии: это делает воркер на первом тике после включения privacy, а если не успел —
`meeting_stop` (только после подтверждённой смерти воркера). Core отвечает
`stop_recording` со статусом `privacy_held`: транскрипция не запускается, history и
текст не создаются, а **уже записанное аудио остаётся на диске** в spill
`rescue/<token>.f32.part` (+ `.meta.json`), `discard()` не вызывается — как решение
27.11 для сбоя STT. Rescue-скан следующего старта под privacy его не транскрибирует
(WAV остаётся). Удаляет остаток только `purge_all_data`. Тексты и UI не должны
обещать, что звук встречи под privacy не остаётся на диске. Если spill выключен
(`recording_spill_enabled=false`), сломался или короче записи, аудио из памяти
пишется копией `failed_recordings/<hex>.wav` (0600, решение владельца 04.12.2026);
обрывок spill тоже остаётся. `audio_kept=true` только при подтверждённом полном
spill или целиком записанной копии; `false` — копию записать не удалось (например,
диск полон) или прошёл purge. Незавершённый Core stop (`stop_in_progress`,
`recorder_timeout`, `owner_mismatch`, исключение) оставляет сессию повторяемой:
`{ok: true, status, active: true, privacy_mode_active: true, generation_token}`.
Legacy-сессия без token Core не останавливает (адресного stop нет).

**Встреча, повышенная из диктовки (`promoted=true`).** После терминального Core
stop под privacy (его делает воркер или `meeting_stop`) один раз отправляется
`meeting.finished` с payload ровно `{item_id: null, generation_token}`: по нему
нативный агент отпускает унаследованный audio lease диктовки. Отчёта, history и
текста это событие не создаёт; пока Core stop не терминален, оно не уходит.
Доставка не гарантирована (SSE без повтора): панель, не подписанная в этот момент
или уже получившая снимок `privacy_mode_active` (token ею забыт), lease так не
отпустит. Поздний `meeting_stop` того же поколения после выключения privacy может
отправить `meeting.finished` ещё раз (обычный путь).

**Пример:**
```json
Request:  {"id":"m2","method":"meeting_stop","params":{}}
Response: {"id":"m2","ok":true,"result":{"ok":true,"item_id":"a1b2c3d4"}}
```

### `get_meeting_live_state`
*(service.py → meeting_session_service.py)*  
Снимок текущей meeting-сессии для поллинга UI-панели. Транскрипт-читающий —
privacy-гейтится.  
Нет params.  
Returns (активна): `{ok: true, active: true, started_at, promoted, transcript_len,
transcript_tail, items, decisions, questions, speakers: [], degraded: {llm, diarization},
last_updated_ts}`
- `transcript_tail` — последние 600 символов накопленного транскрипта
- `items` — `[{text, assignee, due, priority}, ...]` от `ActionItemsExtractor`
- `speakers` — список чипов спикеров (C2b): `[{label: "Спикер N", talk_sec: float,
  last_active_ts: float}]`. Пустой, пока диар-тик не отработал или
  `meeting_live_speakers_enabled=false`. Метки сессионные (без кросс-сессионной
  идентичности); live-данные — черновик, финальный отчёт пересчитывает начисто.
- `degraded.llm` — `true`, если extractor недоступен/последний вызов вернул `ok=false`
- `degraded.diarization` — `true`, если последний DIAR_WINDOW-тик упал (pyannote
  недоступен/исключение); не блокирует сессию, следующий тик пробует снова
- `recovery_pending` — `true`, если сессия удерживается только как retry-handle
  незавершённой компенсации неудачного старта (транскрипт не идёт); `active`
  остаётся `true`, лечится `meeting_stop`. Поле аддитивное.

Returns (нет сессии): `{ok: true, active: false}`  
Returns (privacy): `{ok: true, active: false, privacy_mode_active: true}`

**Пример:**
```json
Request:  {"id":"m3","method":"get_meeting_live_state","params":{}}
Response: {"id":"m3","ok":true,"result":{"ok":true,"active":true,"started_at":1752230400.12,
  "promoted":false,"transcript_len":842,"transcript_tail":"...обсудили сроки релиза...",
  "items":[{"text":"подготовить отчёт","assignee":"Паша","due":"","priority":"medium"}],
  "decisions":["перенести релиз на пятницу"],"questions":[],"speakers":[],
  "degraded":{"llm":false,"diarization":false},"last_updated_ts":1752230458.9}}
```

События: `meeting.finalizing`/`meeting.finished` — см. `meeting_stop` выше.
- `meeting.speakers_updated` — `{speakers: [{label, talk_sec, last_active_ts}]}` —
  после каждого успешного DIAR_WINDOW-тика (интервал `meeting_diar_interval_sec`,
  деф. 90с).

Настройки (`DEFAULT_SETTINGS` + `settings_validator._RANGE_FIELDS`):
`meeting_chunk_stt_interval_sec` (default `25.0`, диапазон `10.0`–`120.0`),
`meeting_items_interval_sec` (default `60.0`, диапазон `30.0`–`600.0`,
адаптивно растягивается на длинных встречах), `meeting_items_language`
(default `"ru"`), `meeting_diar_interval_sec` (default `90.0`, диапазон `60.0`–`600.0`,
C2b DIAR_WINDOW-тик), `meeting_diar_window_sec` (default `90.0`, диапазон `30.0`–`180.0`,
длина диаризуемого окна), `meeting_speaker_match_threshold` (default `0.72`, диапазон
`0.5`–`0.95`, cosine-порог сшивки спикеров), `meeting_live_speakers_enabled`
(default `true`, рубильник C2b).


### `get_meeting_report`
*(service.py)*  
Полный отчёт о встрече для одной записи истории (summary/action items/decisions/questions/speakers).  
Params: `{id}` (обязателен)  
Returns: `{id, ok, summary, summary_is_llm, action_items, decisions, questions, speakers, speaker_count, word_count, ts, markdown, fallback_reason}`

---

## Maintenance fence (KEG2-09, 2026-11-24)

Барьер «проверка покоя → остановка backend». Снимок `get_recording_state` /
`get_meeting_live_state` не барьер: между ним и `launchctl kickstart -k` новая
запись стартовала свободно. `scripts/safe_backend_restart.command` закрывает
fence атомарно с проверкой покоя и только потом делает kickstart. Новый процесс
backend стартует с открытым fence (состояние только в памяти).

Пока fence закрыт: `start_recording` → `{status: "maintenance_active",
is_recording: false}`; `meeting_start` → `{ok: false, error: "maintenance_active"}`;
`start_call_assist` → `{ok: false, error: "maintenance_active", status: "idle"}`.
Stop/finalize не затрагиваются.

### `maintenance_fence_close`
*(service.py → maintenance_fence.py)*  
Params: `lease_sec` (float, default `60`, зажимается в `5`–`600`).  
Под одним локом: нет стартов «в полёте» → состояние `closing` (новые старты ждут
≤5 с) → неблокирующая проба `activity_snapshot` записи, встречи и CallAssist →
idle = закрыть на lease; busy/unknown = открыть обратно.  
Returns (закрыт): `{ok: true, token: "<32 hex>", lease_sec}`  
Returns (отказ): `{ok: false, reason: "busy"|"already_closed"|"closing_in_progress"|"fence_unavailable",
busy_reasons: ["starting_recording", "recording_busy", "meeting_unknown", "call_assist_busy", ...]}`
— неизвестное состояние считается занятым (fail-closed). Тексты не возвращаются.

```json
Request:  {"id":"f1","method":"maintenance_fence_close","params":{"lease_sec":60}}
Response: {"id":"f1","ok":true,"result":{"ok":true,"token":"0123456789abcdef0123456789abcdef","lease_sec":60.0}}
```

### `maintenance_fence_open`
*(service.py → maintenance_fence.py)*  
Params: `token` (str, из `maintenance_fence_close`). Открывает допуск, если
рестарт не состоялся (скрипт зовёт при сбое kickstart). Lease истекает и сам.  
Returns: `{ok: true}` | `{ok: false, reason: "token_mismatch"}`

## Misc

| Метод | Описание |
|---|---|
| `batch` | Пакетное выполнение нескольких методов |
| `get_context_memory` | Контекстная память STT |

### `batch`
*(service.py)*  
Пакетное выполнение нескольких IPC-методов за один вызов (макс. 50).  
Params: `{requests: [{id, method, params}, ...]}`  
Returns: `{results: [{id, ok, result}]}`

**Пример:**
```json
Request:  {"id":"b1","method":"batch","params":{"requests":[{"id":"r1","method":"ping","params":{}},{"id":"r2","method":"get_recording_state","params":{}}]}}
Response: {"id":"b1","ok":true,"result":{"results":[{"id":"r1","ok":true,"result":{...}},{"id":"r2","ok":true,"result":{...}}]}}
```

### `get_context_memory`
*(service.py)*  
Возвращает текущее состояние контекстной памяти STT (слова и темы из последних транскрибаций).  
Params: `{max_words?, last_n?}`  
Returns: `{context_words: [...], recent_topics: [...], size}`

---

*Документ сгенерирован из `service.py` (строки 905–1233) + делегированных сервисных модулей. Живое количество хэндлеров: `grep -cE '"[a-z_]+":\s*self\._' KrabEar/backend/service.py`.*


### get_memory_ledger

Memory Conductor (2026-08-19). Params: `{}` → `{ok, ledger: {v, entries: {"<owner>/<resident>": {owner, resident, size_mb, state, idle_since_ts?, reload_cost, pid, updated_ts}}}, conductor: {enabled, thread_alive, last_tick_ts, shadow_since, pressure_streak, would_skip_brain_reload, residents, decisions}}`.
Леджер читается nowait (health-probe урок): под контеншеном возвращается пустой документ, не ожидание.
Additive activity/lease_observation: см. основной раздел `get_memory_ledger` выше.
