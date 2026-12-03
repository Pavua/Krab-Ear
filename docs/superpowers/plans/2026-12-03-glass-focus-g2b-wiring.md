# «Стекло + Фокус», шаг G2b — включение и подключение каркаса (карточка)

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans. Шаги — чекбоксы.

**Статус:** черновик, кода нет. Начинать только после мержа G2a (PR #2457, гейт GO на `ea61a62c`). Отдельная ветка и worktree от свежего `origin/codex/krab-ear-v2`. Пока PR G2b открыт, он владеет `HistoryPanelController.swift` и `HistoryPanelController+LiveTranslation.swift`.

**Основа:** раздел «G2b» карточки `2026-12-03-glass-focus-g2-shell.md` (ключ `KrabEar_UseGlassFocus`, переключатель в «Настройки → Система», подключение в `setupUI`, зеркалирование в `syncTabSelectorFromTabView`, тема через `window.appearance`, статус из записи и `GlobalStatusBar`). Баны те же: без локальной сборки Swift, без запуска агента/`.app`, файлы Codex, `main*.swift`, `StatusItem*`, `HotkeyManager*`, `PanelTab.ordered`, `selectPanelTab`, монитор сочетаний не трогать.

## Task 0 — замечания гейта G2a (первыми, каждое с RED-тестом)

Гейт G2a (координатор, 03.12, source GO без блокеров) оставил четыре замечания. Чинить в G2b до подключения к окну; п. 1 — обязательно до того, как в статус пойдут живые тексты операций.

### 0.1 Заголовок и капсула управления наезжают вместо обрезки
Строки (`leadingHeader`, `trailingHeader`, `controlStack`) теперь уступают обрезке на 490 (`stackClippingPriority`), а слово статуса держится на 740 (`GlassFocusStatusView.label`), заголовок раздела — на 750 (`GlassFocusSectionMenuButton`/`GlassFocusCapsuleButton.titleLabel`, `.defaultHigh`). При нехватке места метки не сжимаются, строки обрезаются/наезжают: на 640 × 1.15 с разделом «Разговор с AI» и статусом ~25 знаков капсула статуса заезжает на кнопку темы. Обе строки на 490 — кто уступит, не определено.
- [ ] RED `test_longStatus_titleRow_elementsDoNotIntersect` — 640 × 1.15, «Разговор с AI», статус ~25+ знаков, с капсулой работы и без: видимые элементы строки заголовка попарно не пересекаются, каждый внутри окна; слово статуса обрезается многоточием, а не уходит под соседа.
- [ ] RED `test_controlCapsule_buttonsInsideCapsule_whenNarrow` — кнопки капсулы управления целиком внутри `controlCapsule` при длинных подписях на 640 × 1.15.
- [ ] Фикс: метки ниже строк (статус ~480, заголовок раздела ~485), строки различить (какая уступает первой — решить и записать, напр. leading 490 > trailing 495 или наоборот по спеке §1); приоритеты остаются < 500 (окно не распирать — урок `ea61a62c`).

### 0.2 Строки меню разделов — нажатие и доступность
Строка — `NSMenuItem.view` (`GlassFocusSectionMenuRow`): нет `accessibilityPerformPress`; роль `.menuItem` может задвоить элемент самого `NSMenuItem`; ⏎ на строке, подсвеченной стрелками, не доказан — тест зовёт `menu.selectItem` напрямую.
- [ ] RED `test_sectionMenuRow_accessibilityPress_routesLikeMouseUp` — `accessibilityPerformPress()` строки → тот же путь, что `mouseUp` (`cancelTracking` + действие пункта) → `onSelect` один раз.
- [ ] RED `test_sectionMenuRow_noDuplicateAccessibilityElement` — у строки нет второго элемента с ролью пункта меню поверх `NSMenuItem` (или подпись/роль согласованы), по дереву доступности.
- [ ] Фикс: общий приватный `performSelection()` для `mouseUp` и `accessibilityPerformPress`.
- [ ] Записать в PR, что требует живой проверки владельцем: ⏎ на подсвеченной стрелками строке и чтение VoiceOver в настоящем меню.

### 0.3 Порядок фокуса клавиатуры
Порядок «заголовок → сцена → капсула» не задан и не проверен.
- [ ] RED `test_keyViewLoop_title_stage_capsule` — Tab идёт: раздел → (капсула работы) → тема → «Все действия» → первый фокусируемый вид сцены → главная кнопка → действия; Shift-Tab — обратно; скрытые элементы пропускаются.
- [ ] Фикс: `nextKeyView`-цепочка в каркасе, пересобирается при смене узкого вида, капсулы работы и набора действий; сцена отдаёт свой первый/последний фокусируемый вид.

### 0.4 Мелочи
- [ ] RED `test_setWorkCapsule_repeated_noConstraintAccumulation` — повторный `setWorkCapsule` с тем же видом не копит ограничения высоты (сейчас новое на каждый вызов).
- [ ] RED `test_focus_leavesHiddenOrDisabledThemeButton` — если кнопка темы скрывается (узкий вид + капсула работы) или отключается, пока в фокусе, фокус уходит на следующий элемент цепочки.

## Task 1+ — подключение
По разделу «G2b» карточки G2 (файлы, тесты ключа выкл/вкл, проход разделов 640/860/1280, ⌘1…⌘8 через прежний монитор, без двойного вызова при программном выборе, решение о живой смене вида).
