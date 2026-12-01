/*
 Контракт листов онбординга (PR 7): высота листа подгоняется под содержимое,
 а не остаётся жёсткой. Окно не показывается: только раскладка вне экрана.
*/

import AppKit
import XCTest

@testable import KrabEarAgent

@MainActor
final class OnboardingSheetLayoutSourceContractTests: XCTestCase {
    private func makeSheet(body: String, width: CGFloat) -> (NSWindow, NSStackView) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 100),
            styleMask: [.titled], backing: .buffered, defer: true)
        let content = NSView(frame: window.contentView!.bounds)
        window.contentView = content
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = KrabEarTheme.Metrics.comfortable
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.widthAnchor.constraint(equalToConstant: width),
        ])
        let label = NSTextField(wrappingLabelWithString: body)
        label.font = KrabEarTheme.Typography.bodyLarge
        stack.addArrangedSubview(label)
        label.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48).isActive = true
        return (window, stack)
    }

    func test_fitHeight_growsForLongText() {
        let short = makeSheet(body: "Коротко.", width: 460)
        let long = makeSheet(body: String(repeating: "Длинная строка про микрофон и модель. ", count: 12), width: 460)
        OnboardingSheetLayout.fitHeight(of: short.0, stack: short.1, minimum: 100)
        OnboardingSheetLayout.fitHeight(of: long.0, stack: long.1, minimum: 100)
        let shortHeight = short.0.contentView!.frame.height
        let longHeight = long.0.contentView!.frame.height
        XCTAssertGreaterThan(longHeight, shortHeight + 40, "длинный текст обязан увеличить лист")
        XCTAssertGreaterThanOrEqual(longHeight, ceil(long.1.fittingSize.height), "лист не меньше содержимого")
    }

    func test_fitHeight_neverShrinksBelowMinimum_andKeepsWidth() {
        let sheet = makeSheet(body: "Коротко.", width: 460)
        OnboardingSheetLayout.fitHeight(of: sheet.0, stack: sheet.1, minimum: 220)
        XCTAssertEqual(sheet.0.contentView!.frame.height, 220, accuracy: 0.5)
        XCTAssertEqual(sheet.0.contentView!.frame.width, 460, accuracy: 0.5)
    }
}
