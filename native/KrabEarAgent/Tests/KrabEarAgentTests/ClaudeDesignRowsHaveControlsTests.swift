import AppKit
import XCTest
@testable import KrabEarAgent

/// Строка настроек Claude Design не должна оставаться без контрола.
///
/// NSView живёт ровно в одной иерархии: если два CD-строителя кладут в свои
/// строки один и тот же контрол, последний его забирает, а в первой строке
/// остаётся подпись без переключателя. Так было с «Качество» и «Разделение
/// говорящих» в «Запись и STT» — оба контрола забирал «Аудио-пайплайн».
@MainActor
final class ClaudeDesignRowsHaveControlsTests: XCTestCase {

    private var savedVariant: Any?

    override func setUp() {
        super.setUp()
        QuietTestUI.install(in: self)
        savedVariant = UserDefaults.standard.object(forKey: UserDefaults.krabUseClaudeDesignKey)
    }

    override func tearDown() {
        if let savedVariant {
            UserDefaults.standard.set(savedVariant, forKey: UserDefaults.krabUseClaudeDesignKey)
        } else {
            UserDefaults.standard.removeObject(forKey: UserDefaults.krabUseClaudeDesignKey)
        }
        super.tearDown()
    }

    private func makeCDController() -> HistoryPanelController {
        UserDefaults.standard.useClaudeDesignVariant = true
        let ipc = IPCClient(socketPath: "/nonexistent-krab-ear-test.sock")
        return HistoryPanelController(
            ipcClient: ipc,
            plaintextExportCoordinator: PlaintextExportCoordinator(ipc: ipc),
            settingsProvider: { .default },
            settingsUpdater: { _ in .default },
            onToggleRecording: {},
            onRestartAgent: {},
            onStopAgent: {},
            onPasteHistoryItem: { _ in },
            onSwapRuEsDirection: {}
        )
    }

    /// Подпись строки cdMakeRow: первый NSTextField в стеке подписи.
    private func rowLabel(_ row: NSStackView) -> String? {
        guard let labelStack = row.arrangedSubviews.first as? NSStackView else { return nil }
        return labelStack.arrangedSubviews.compactMap { $0 as? NSTextField }.first?.stringValue
    }

    /// Все строки формы cdMakeRow: [стек подписи, распорка, стек контрола].
    private func cdRows(in view: NSView) -> [(label: String, trailing: NSStackView)] {
        var found: [(String, NSStackView)] = []
        func walk(_ v: NSView) {
            if let row = v as? AdaptiveRowStackView,
               row.arrangedSubviews.count == 3,
               let trailing = row.arrangedSubviews.last as? NSStackView,
               let label = rowLabel(row) {
                found.append((label, trailing))
            }
            v.subviews.forEach(walk)
        }
        walk(view)
        return found
    }

    func test_everyClaudeDesignRow_keepsItsControl() {
        let controller = makeCDController()
        let rows = cdRows(in: controller.settingsBarCD)
        XCTAssertFalse(rows.isEmpty, "не найдено ни одной строки CD — проверка ослепла")
        // Слайдер-строка кладёт контрол во вложенный стек: если слайдер забрали,
        // остаётся пустой вложенный стек. Поэтому ищем хоть один не-стек в поддереве.
        func hasControl(_ v: NSView) -> Bool {
            v.subviews.contains { !($0 is NSStackView) || hasControl($0) }
        }
        let orphans = rows.filter { !hasControl($0.trailing) }.map(\.label)
        XCTAssertEqual(orphans, [], "строки CD без контрола (контрол забрала другая секция): \(orphans)")
    }

    func test_qualityAndDiarization_liveOnceInAudioPipeline() throws {
        let controller = makeCDController()
        let pipeline = try XCTUnwrap(
            controller.settingsBarCD.arrangedSubviews
                .compactMap { $0 as? CollapsibleSectionView }
                .first { $0.sectionId == "cd_dictation_audio_pipeline" }
        )
        func contains(_ root: NSView, _ target: NSView) -> Bool {
            root === target || root.subviews.contains { contains($0, target) }
        }
        XCTAssertTrue(contains(pipeline, controller.qualitySelector))
        XCTAssertTrue(contains(pipeline, controller.diarizationButton))
        XCTAssertEqual(controller.diarizationButton.title, "", "переключатель без подписи — подпись даёт строка")
    }

    /// Приглушение, автозапуск, Dock и прозрачность — один экземпляр в «Системе»,
    /// переключатели без собственной подписи (её даёт строка).
    func test_systemToggles_liveOnceInSystemSection() throws {
        let controller = makeCDController()
        let system = try XCTUnwrap(
            controller.settingsBarCD.arrangedSubviews
                .compactMap { $0 as? CollapsibleSectionView }
                .first { $0.sectionId == "cd_settings_system" }
        )
        func contains(_ root: NSView, _ target: NSView) -> Bool {
            root === target || root.subviews.contains { contains($0, target) }
        }
        for view in [controller.audioDuckingSlider, controller.overlayOpacitySlider] as [NSView] {
            XCTAssertTrue(contains(system, view), "\(type(of: view)) должен жить в cd_settings_system")
        }
        for toggle in [controller.audioDuckingButton, controller.autoStartButton, controller.dockIconButton] {
            XCTAssertTrue(contains(system, toggle))
            XCTAssertEqual(toggle.title, "", "переключатель без подписи — подпись даёт строка")
        }
    }
}
