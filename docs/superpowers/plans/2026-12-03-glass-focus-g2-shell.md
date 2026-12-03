# «Стекло + Фокус», шаг G2 — каркас окна (карточка)

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans. Шаги — чекбоксы.

**Goal:** каркас нового вида (строка заголовка с меню разделов, статус, капсула управления, сцена) и токены §0 — рядом с прежним видом, без видимых изменений в приложении.

**Architecture:** новый вид живёт рядом с прежним (решение владельца 4). G2 делится на два PR: **G2a** — токены, правила цвета 4 и 5, самостоятельные виды каркаса с тестами раскладки, контраста и доступности; ни один экран их не берёт. **G2b** — настройка включения (`KrabEar_UseGlassFocus`, по умолчанию выключена, переключатель в «Настройки → Система» прежнего вида) и подключение каркаса к окну.

**Почему деление.** Один PR с подключением к окну трогает `HistoryPanelController.swift` (файл, который нельзя держать двоим), живую смену каркаса при переключателе и связь статуса с записью — без локальной сборки это не обозримо за один гейт. Переключатель без действия в G2a не кладём: настройка, которая ничего не меняет, хуже отсутствующей.

**Tech Stack:** AppKit, XCTest (полный Swift suite в CI, фильтры не нужны). Новых зависимостей нет.

**База:** `origin/codex/krab-ear-v2` @ `974285ff1a38e4a7b161189013b0ccac572d4e2c`. Worktree: `.claude/worktrees/ear-opus-pair-1129-2aac3e`, ветка `claude/ear-g2-shell-acfa55`.

**Спеки:** `docs/design/GLASS_FOCUS_SCREENS_SPEC_2026-12.md` §0–§1; `GLASS_FOCUS_DIRECTION_2026-11.md` §3, §4, §9, §10; `GLASS_FOCUS_ACTIONS_G6_2026-12.md` §3, §4, §6.

**Баны:** база только `origin/codex/krab-ear-v2`; `git add` явными путями; Swift локально не собирать (гейт — CI); собранный агент и `.app` не запускать; не трогать `main.swift`, `main+*.swift`, `StatusItem*`, `HotkeyManager*`, `PanelTab.ordered`, `selectPanelTab`, монитор сочетаний; не трогать файлы Codex (`HistoryPanelController+OutputTemplates.swift`, `OutputTemplatesWebhookUITests.swift`, `MeetingLivePanelController.swift`, `main+MeetingPanel.swift`, `MeetingLivePanelTests.swift`); live launchd, TCC, микрофон, звонки, Keychain — нет; без force-push; `.remember/`, `.codex/` не коммитить; без merge и выката.

---

## G2a (этот PR)

### Task 1: токены §0 и правила цвета 4, 5

**Files:**
- Modify: `native/KrabEarAgent/Sources/KrabEarAgent/KrabEarTheme+GlassFocus.swift` (`GlassFocus`: новые токены; `textSecondary`; `panelBorder`)
- Test: `native/KrabEarAgent/Tests/KrabEarAgentTests/GlassFocusTokensTests.swift`

- [ ] RED: `test_newTokens_matchScreensSpecSection0` (8 токенов, обе темы), `test_dangerWarning_contrast_matchesSpec` (худший контраст на панели и на своей мягкой подложке: 6.42 / 5.37 · 7.43 / 5.83 и 6.64 / 5.90 · 9.22 / 6.30), `test_fieldBorder_contrastToPanel` (3.57 / 4.17), прочие пары новых токенов ≥ 4.5 (текст) и ≥ 3 (знаки, граница поля), сплошной вид; правило 4 — `test_increaseContrast_secondaryTextDenser` (0.86 / 0.88; при одной «Уменьшить прозрачность» — прежние 0.70 / 0.74); правило 5 — переписанный `test_solidFallback_*`: при одной «Уменьшить прозрачность» граница `border` (0.10 / 0.15), при «Увеличить контраст» — `border-strong` (0.60). Старый тест ждал `border-strong` в обоих случаях — это и есть RED.
- [ ] GREEN: значения в `GlassFocus`. Числа сверены отдельным расчётом (WCAG, худшая подложка по всем настроениям) до правки.

### Task 2: каркас (самостоятельные виды)

**Files:**
- Create: `native/KrabEarAgent/Sources/KrabEarAgent/GlassFocusShellView.swift`
- Test: `native/KrabEarAgent/Tests/KrabEarAgentTests/GlassFocusShellLayoutTests.swift`

Состав:
- `GlassFocusStatus` — вид (`neutral`, `working`, `recording`, `warning`, `error`, `success`) и слово. Знак: точка вторичного цвета; точка `accentText`; неподвижные столбики `accentText`; `exclamationmark.triangle` `warning`; `xmark.octagon` `danger`; `checkmark` `success`. Слово `bodyLarge` semibold, цифры табличные; у «в работе» и записи слово `accentText` (правило 7), у остальных — основной текст (правило 8: цвет у знака).
- `GlassFocusStatusView` — капсула 44; живая область: новое слово объявляется один раз, повтор того же слова — нет.
- `GlassFocusCapsuleControl` — основа контролов: капсула (`panel` / `primary` / `plain`), подсветка `hoverHighlight` под курсором без сдвига, кольцо фокуса сплошное `accentText(mood)` 2 pt с отступом 2 pt (правило 2), Пробел и ⏎ нажимают.
- `GlassFocusCapsuleButton` — кнопка темы («Включить светлую тему» / «Включить тёмную тему» по текущей теме), «Все действия ⌘K» (уже 760 — только «⌘K», подпись для VoiceOver остаётся), кнопки капсулы управления (главная — `primaryButtonFill` / `primaryButtonText`, высота 46).
- `GlassFocusSectionMenuButton` и меню разделов: ширина 250, строка 38, `bodyLarge`; текущий — обычный цвет, semibold, галочка справа; справа сочетание `⌘N` (`captionLarge`), цифра закреплена за разделом по `PanelTab.ordered` (G6 §3: в «Простом» наборе ⌘1, ⌘3, ⌘8). Строка под курсором — `hoverHighlight`, текст не акцентный (правило 1). Подпись кнопки: «Раздел: История, открыть меню разделов».
- `GlassFocusShellView` — подложка `backdropBase(mood)`, поля 14, зазор 12; строка заголовка 44 (меню, статус, слот капсулы работы G6 §4, кнопка темы, «Все действия»); сцена `GlassFocusPanelView` радиус 22 со `stageContentHost`; капсула управления 58 по центру: главная + до трёх действий, уже 760 — главная + два; без действий капсулы нет, сцена занимает её место; на 640 с капсулой работы кнопка темы уходит из заголовка.

Проверки §0 в `GlassFocusShellLayoutTests`:
- [ ] 640 / 860 / 1280 × светлая / тёмная × `scale` 1.0 / 1.15: ничего не шире каркаса, видимые контролы не схлопнуты, высоты 44 / 58 / 46, сцена на 1280 во всю ширину; повтор после отрисовки (`cacheDisplay`).
- [ ] PNG при `KRAB_EAR_SNAPSHOT_DIR`: состояния (обычное, без капсулы управления, с капсулой работы) × 640 и 860 × две темы.
- [ ] Нет «Unable to simultaneously satisfy constraints» (перехват stderr) и issue XCTest «Conflicting constraints».
- [ ] Доступность: у каждого контрола непустая подпись, у статуса — слово.
- [ ] Правило 1 в меню: у строки под курсором и у текущей цвет текста — не `accentText`.
- [ ] Кольцо фокуса: при first responder видно, цвет `accentText(mood)`, толщина 2, отступ 2; при уходе фокуса скрыто.
- [ ] Связи: нажатие пункта меню зовёт `onSelectTab` с этим разделом; кнопки зовут свои замыкания.

### Task 3: документы
- Modify: `docs/design/GLASS_FOCUS_DIRECTION_2026-11.md` (§4: правила 4 и 5 в коде), `docs/design/GLASS_FOCUS_SCREENS_SPEC_2026-12.md` (статус G2a), `docs/design/DESIGN_SYSTEM_2026-11.md` (раздел «Стекло + Фокус»: новые токены, граница при «Уменьшить прозрачность»).

### Не входит в G2a
- Настройка включения и переключатель — G2b (см. ниже).
- Подключение к окну, связь статуса с записью и операциями, переход по ⌘1…⌘8 в новом виде — G2b.
- Движение столбиков записи и волны — G3 (вместе с кнопкой записи); в G2a столбики неподвижны (это же их вид при «Уменьшить движение»).
- `Interaction.pressedScale` у кнопок капсулы — G3 (у главной кнопки записи; общий помощник появится там).
- Строка «Все разделы…» и «в гостях» — G6 (зависит от наборов разделов). Esc при открытом списке действий — G6.
- Колонка 760 по центру сцены на 1280 — у каждого экрана (G3–G8); каркас даёт константу `contentColumnMaxWidth`.

### Команды проверки (CI)
- Swift: job `swift` (`ci.yml`) и `swift-build` (`krabear-ci.yml`) — `swift build --build-tests -j 2 && swift test --skip-build`, полный suite.
- Python: изменённые Python-файлы отсутствуют; `make audit-all` не требуется (нет `core/pipeline/`, нет сервисов).

---

## G2b (следующий PR, после гейта G2a)

**Files (ориентир):**
- Create: `GlassFocusPreferences.swift` — ключ `KrabEar_UseGlassFocus` в `UserDefaults`, по умолчанию `false`; повреждённое значение — `false`.
- Modify: `HistoryPanelController.swift` (`setupUI`: при включённом ключе в окно ставится `GlassFocusShellView`, `mainTabView` кладётся в `stageContentHost`; прежний `panelShell` не строится), `HistoryPanelController+LiveTranslation.swift` (`syncTabSelectorFromTabView`: зеркалит выбор и в заголовок нового каркаса; `selectPanelTab` не меняется), группа «Система» прежнего вида — переключатель «Новый вид „Стекло + Фокус“» с честной подписью «пока каркас; разделы переводятся по одному».
- Тема: кнопка меняет `window.appearance` и хранит выбор в `UserDefaults` (только интерфейс).
- Статус: проекция существующих источников (запись, операции `GlobalStatusBar`) в `GlassFocusStatus`, без таймера мигания `StatusIndicatorView`.
- Тесты: ключ выключен — прежний каркас и его тесты без изменений; ключ включён — `PanelLiveResizeTests`-подобный проход всех разделов на 640 / 860 / 1280; ⌘1…⌘8 через прежний монитор (не трогая его) меняют и заголовок нового каркаса; нет двойного вызова при программном выборе.
- Живая смена вида при переключателе — решить в G2b: перестроение окна или применение при следующем открытии панели (с честной подписью).
