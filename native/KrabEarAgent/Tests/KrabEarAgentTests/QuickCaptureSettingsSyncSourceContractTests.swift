/*
 QuickCaptureSettingsSyncSourceContractTests — поведенческие тесты записи/чтения настроек «Быстрых заметок»
 (KC-S02). Окон и живого IPC нет: бэкенд подменён потокобезопасной заглушкой.

 Имя класса содержит SourceContract намеренно: ручной --filter в PR-CI (ci.yml, krabear-ci.yml) подбирает
 такие классы без правки списка, а PR #2387 переводит CI на полный suite.

 Что проверяется (каждый сценарий старый код нарушал):
 * параллельные set_settings не сериализовались и не нумеровались;
 * устаревший get_settings безусловно перезаписывал все контролы;
 * отсутствующий булев ключ превращался в «выключено»;
 * откат инвертировал чекбокс, а не возвращал подтверждённое значение.
*/

import XCTest
@testable import KrabEarAgent

// MARK: - Чистая модель

final class QuickCaptureSettingsSyncSourceContractTests: XCTestCase {
    private typealias Model = QuickCaptureSettingsModel

    // MARK: Разбор ответа get_settings

    func test_parse_missingOrWrongTypeKey_isNil_notFalse() {
        XCTAssertNil(QuickCaptureSettingValue.parse(.notes, from: nil), "отсутствующий ключ — не «выключено»")
        XCTAssertNil(QuickCaptureSettingValue.parse(.obsidian, from: "true"))
        XCTAssertNil(QuickCaptureSettingValue.parse(.showPanel, from: NSNull()))
        XCTAssertNil(QuickCaptureSettingValue.parse(.hotkey, from: true))
        XCTAssertNil(QuickCaptureSettingValue.parse(.hotkey, from: ""))
    }

    func test_parse_validValues() {
        XCTAssertEqual(QuickCaptureSettingValue.parse(.notes, from: true), .flag(true))
        XCTAssertEqual(QuickCaptureSettingValue.parse(.showPanel, from: false), .flag(false))
        XCTAssertEqual(QuickCaptureSettingValue.parse(.hotkey, from: "cmd_opt_n"), .hotkey("cmd_opt_n"))
    }

    // MARK: Откат — подтверждённое значение, а не инверсия

    func test_latestFailure_restoresConfirmedValue() {
        var model = Model()
        let read = model.beginRead()
        XCTAssertTrue(model.acceptRead(.notes, value: .flag(false), ticket: read))
        let write = model.beginWrite(.notes, value: .flag(true))
        XCTAssertEqual(model.finishWrite(write, saved: false), .latestFailure(restoreTo: .flag(false)))
    }

    func test_mixedOutcomes_clickOn_clickOff_firstFails_secondSucceeds_noRollback() {
        // Старый код: инверсия отката первого клика ставила чекбокс «вкл», а backend хранил «выкл».
        var model = Model()
        let hydrate = model.beginRead()
        XCTAssertTrue(model.acceptRead(.notes, value: .flag(false), ticket: hydrate))
        let on = model.beginWrite(.notes, value: .flag(true))
        let off = model.beginWrite(.notes, value: .flag(false))
        XCTAssertEqual(model.finishWrite(on, saved: false), .supersededFailure,
                       "отказ устаревшей записи UI не трогает")
        XCTAssertEqual(model.finishWrite(off, saved: true), .committed)
        XCTAssertEqual(model.confirmed[.notes], .flag(false))
    }

    func test_secondFailsAfterFirstSucceeded_restoresFirstValue() {
        var model = Model()
        let on = model.beginWrite(.obsidian, value: .flag(true))
        let off = model.beginWrite(.obsidian, value: .flag(false))
        XCTAssertEqual(model.finishWrite(on, saved: true), .committed)
        XCTAssertEqual(model.finishWrite(off, saved: false), .latestFailure(restoreTo: .flag(true)),
                       "возвращаем подтверждённое «вкл», а не инверсию клика")
    }

    func test_failureWithoutConfirmedValue_fallsBackToPreviousDisplayed() {
        var model = Model()
        let write = model.beginWrite(.showPanel, value: .flag(true))
        XCTAssertEqual(model.finishWrite(write, saved: false), .latestFailure(restoreTo: .flag(false)))
    }

    func test_hotkeyFailure_restoresConfirmedHotkey() {
        var model = Model()
        let hydrate = model.beginRead()
        XCTAssertTrue(model.acceptRead(.hotkey, value: .hotkey("cmd_shift_n"), ticket: hydrate))
        let write = model.beginWrite(.hotkey, value: .hotkey("ctrl_shift_n"))
        XCTAssertEqual(model.finishWrite(write, saved: false), .latestFailure(restoreTo: .hotkey("cmd_shift_n")))
    }

    func test_hotkeyFailureWithoutAnyKnownValue_hasNothingToRestore() {
        var model = Model()
        let write = model.beginWrite(.hotkey, value: .hotkey("cmd_opt_n"))
        XCTAssertEqual(model.finishWrite(write, saved: false), .latestFailure(restoreTo: nil))
    }

    func test_confirmedValue_isLatestSuccessfulWrite_evenIfCompletionsArriveOutOfOrder() {
        var model = Model()
        let first = model.beginWrite(.notes, value: .flag(true))
        let second = model.beginWrite(.notes, value: .flag(false))
        XCTAssertEqual(model.finishWrite(second, saved: true), .committed)
        XCTAssertEqual(model.finishWrite(first, saved: true), .committed)
        XCTAssertEqual(model.confirmed[.notes], .flag(false), "поздняя запись не затирается ранней")
    }

    // MARK: Устаревшее чтение

    func test_readStartedBeforeWrite_isDroppedForThatKey_only() {
        var model = Model()
        let read = model.beginRead()
        _ = model.beginWrite(.obsidian, value: .flag(true))
        XCTAssertFalse(model.acceptRead(.obsidian, value: .flag(false), ticket: read),
                       "устаревший ответ не имеет права гасить только что включённый чекбокс")
        XCTAssertTrue(model.acceptRead(.notes, value: .flag(true), ticket: read),
                      "остальные ключи без записей применяются")
    }

    func test_readTakenWhileWriteInFlight_skipsThatKey() {
        // Сценарий карточки: запись A (Notes) упала, B (Obsidian) в полёте, get_settings вернул старое obsidian=false.
        var model = Model()
        let notes = model.beginWrite(.notes, value: .flag(true))
        _ = model.beginWrite(.obsidian, value: .flag(true))
        XCTAssertEqual(model.finishWrite(notes, saved: false), .latestFailure(restoreTo: .flag(false)))
        let reconcile = model.beginRead()
        XCTAssertFalse(model.acceptRead(.obsidian, value: .flag(false), ticket: reconcile),
                       "ключ с записью в полёте не перезаписывается чтением")
        XCTAssertTrue(model.acceptRead(.notes, value: .flag(false), ticket: reconcile))
    }

    func test_acceptedRead_becomesConfirmed() {
        var model = Model()
        let read = model.beginRead()
        XCTAssertTrue(model.acceptRead(.hotkey, value: .hotkey("cmd_opt_n"), ticket: read))
        XCTAssertEqual(model.confirmed[.hotkey], .hotkey("cmd_opt_n"))
    }
}

// MARK: - Координатор с заглушкой backend'а

/// Потокобезопасная заглушка backend'а: общее состояние, отказы, задержки, учёт одновременных вызовов.
private final class FakeQuickCaptureBackend: @unchecked Sendable {
    private let lock = NSLock()
    private var state: [String: Any]
    private var failNextSets = 0
    private var failingKeys: Set<String> = []
    private var setDelay: TimeInterval = 0
    private var getDelay: TimeInterval = 0
    private var active = 0
    private var maxActiveValue = 0
    private var logValue: [String] = []

    init(state: [String: Any]) { self.state = state }

    func configure(failNextSets: Int = 0, failingKeys: Set<String> = [],
                   setDelay: TimeInterval = 0, getDelay: TimeInterval = 0) {
        lock.lock(); defer { lock.unlock() }
        self.failNextSets = failNextSets
        self.failingKeys = failingKeys
        self.setDelay = setDelay
        self.getDelay = getDelay
    }

    var callCount: Int { lock.lock(); defer { lock.unlock() }; return logValue.count }
    var maxActive: Int { lock.lock(); defer { lock.unlock() }; return maxActiveValue }
    var log: [String] { lock.lock(); defer { lock.unlock() }; return logValue }
    func value(_ key: String) -> Any? { lock.lock(); defer { lock.unlock() }; return state[key] }

    func call(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        lock.lock()
        active += 1
        maxActiveValue = max(maxActiveValue, active)
        let snapshot = state
        let delay = method == "get_settings" ? getDelay : setDelay
        lock.unlock()
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        lock.lock()
        defer { active -= 1; lock.unlock() }
        switch method {
        case "set_settings":
            logValue.append("set:" + params.keys.sorted().joined(separator: ","))
            if failNextSets > 0 {
                failNextSets -= 1
                throw IPCError.backendError("synthetic")
            }
            if params.keys.contains(where: { failingKeys.contains($0) }) { throw IPCError.backendError("synthetic") }
            for (key, value) in params { state[key] = value }
            return ["ok": true, "result": [String: Any]()]
        case "get_settings":
            logValue.append("get")
            // Ответ отражает состояние на момент ЗАПРОСА: так выглядит устаревшее чтение.
            return ["ok": true, "result": snapshot]
        default:
            throw IPCError.invalidResponse
        }
    }
}

@MainActor
private final class UIRecorder {
    var applied: [String] = []
    var toasts: [String] = []
}

@MainActor
final class QuickCaptureSettingsSyncCoordinatorSourceContractTests: XCTestCase {
    private func makeSync(_ backend: FakeQuickCaptureBackend, _ recorder: UIRecorder) -> QuickCaptureSettingsSync {
        QuickCaptureSettingsSync(
            call: { method, params in try backend.call(method, params) },
            applyToUI: { key, value in recorder.applied.append("\(key.rawValue)=\(value)") },
            showToast: { message in recorder.toasts.append(message) }
        )
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !condition() { pump(0.02) }
    }

    /// Дожидается нужного числа обращений к backend'у и даёт main-очереди разгрести ответы.
    private func settle(_ backend: FakeQuickCaptureBackend, calls: Int) {
        waitUntil { backend.callCount >= calls }
        pump(0.3)
    }

    func test_writes_areSerialized_andReachBackendInClickOrder() {
        let backend = FakeQuickCaptureBackend(state: [:])
        backend.configure(setDelay: 0.04)
        let sync = makeSync(backend, UIRecorder())
        sync.write(.notes, .flag(true))
        sync.write(.obsidian, .flag(true))
        sync.write(.notes, .flag(false))
        settle(backend, calls: 3)
        XCTAssertEqual(backend.maxActive, 1, "set_settings не должны идти параллельно")
        XCTAssertEqual(backend.log, ["set:quick_capture_send_to_notes", "set:quick_capture_obsidian_sync",
                                     "set:quick_capture_send_to_notes"])
        XCTAssertEqual(backend.value("quick_capture_send_to_notes") as? Bool, false,
                       "на backend осталась последняя запись")
    }

    func test_staleHydrationRead_doesNotClobberCheckboxClickedMeanwhile() {
        let backend = FakeQuickCaptureBackend(state: ["quick_capture_obsidian_sync": false])
        backend.configure(getDelay: 0.1)
        let recorder = UIRecorder()
        let sync = makeSync(backend, recorder)
        sync.refresh()
        sync.write(.obsidian, .flag(true))
        settle(backend, calls: 2)
        XCTAssertFalse(recorder.applied.contains("quick_capture_obsidian_sync=flag(false)"),
                       "устаревший get_settings не должен гасить включённый чекбокс")
        XCTAssertEqual(sync.confirmedValue(.obsidian), .flag(true))
        XCTAssertEqual(backend.value("quick_capture_obsidian_sync") as? Bool, true)
    }

    func test_failedNotesWrite_doesNotRevertObsidianToggledMeanwhile() {
        let backend = FakeQuickCaptureBackend(state: ["quick_capture_send_to_notes": false,
                                                      "quick_capture_obsidian_sync": false])
        backend.configure(failingKeys: ["quick_capture_send_to_notes"], setDelay: 0.05)
        let recorder = UIRecorder()
        let sync = makeSync(backend, recorder)
        sync.write(.notes, .flag(true))
        sync.write(.obsidian, .flag(true))
        settle(backend, calls: 3)
        XCTAssertFalse(recorder.applied.contains { $0.hasPrefix("quick_capture_obsidian_sync=") },
                       "контрол Obsidian не трогаем: его запись прошла")
        XCTAssertTrue(recorder.applied.contains("quick_capture_send_to_notes=flag(false)"),
                      "упавшая запись откатывает именно свой контрол")
        XCTAssertEqual(sync.confirmedValue(.obsidian), .flag(true))
        XCTAssertEqual(recorder.toasts.count, 1)
    }

    func test_missingKeysInResponse_leaveControlsUntouched() {
        let backend = FakeQuickCaptureBackend(state: ["quick_capture_send_to_notes": true])
        let recorder = UIRecorder()
        let sync = makeSync(backend, recorder)
        sync.refresh()
        settle(backend, calls: 1)
        XCTAssertEqual(recorder.applied, ["quick_capture_send_to_notes=flag(true)"],
                       "отсутствующие ключи не превращаются в «выключено»")
    }

    func test_clickOn_clickOff_firstFails_secondSucceeds_uiIsNotRolledBack() {
        let backend = FakeQuickCaptureBackend(state: ["quick_capture_send_to_notes": false])
        let recorder = UIRecorder()
        let sync = makeSync(backend, recorder)
        sync.refresh()
        settle(backend, calls: 1)
        backend.configure(failNextSets: 1, setDelay: 0.03)
        let appliedBefore = recorder.applied.count
        sync.write(.notes, .flag(true))   // упадёт
        sync.write(.notes, .flag(false))  // пройдёт
        settle(backend, calls: 3)
        XCTAssertEqual(recorder.applied.count, appliedBefore, "UI не трогаем: итог определяет последняя запись")
        XCTAssertEqual(sync.confirmedValue(.notes), .flag(false))
        XCTAssertEqual(backend.value("quick_capture_send_to_notes") as? Bool, false)
        XCTAssertEqual(recorder.toasts, [QuickCaptureSettingsSync.failureMessage])
    }

    func test_latestWriteFails_restoresConfirmedValue_andTellsOwner() {
        let backend = FakeQuickCaptureBackend(state: ["quick_capture_send_to_notes": false])
        let recorder = UIRecorder()
        let sync = makeSync(backend, recorder)
        sync.refresh()
        settle(backend, calls: 1)
        backend.configure(failNextSets: 1)
        sync.write(.notes, .flag(true))
        settle(backend, calls: 3)  // get (гидратация) + set + get (сверка)
        XCTAssertEqual(recorder.applied.last, "quick_capture_send_to_notes=flag(false)")
        XCTAssertEqual(recorder.toasts, [QuickCaptureSettingsSync.failureRestoredMessage])
    }

    func test_hotkeyOnSuccess_runsOnlyAfterConfirmedWrite() {
        let backend = FakeQuickCaptureBackend(state: [:])
        backend.configure(failNextSets: 1)
        let sync = makeSync(backend, UIRecorder())
        var successCalls = 0
        sync.write(.hotkey, .hotkey("cmd_opt_n")) { successCalls += 1 }   // отказ
        settle(backend, calls: 2)
        XCTAssertEqual(successCalls, 0, "побочный эффект только после подтверждённой записи")
        sync.write(.hotkey, .hotkey("ctrl_shift_n")) { successCalls += 1 }
        settle(backend, calls: 3)
        XCTAssertEqual(successCalls, 1)
    }
}
