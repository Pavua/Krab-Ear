/*
 Высота листов онбординга под содержимое.

 Листы шагов («Модель», «Рекомендованная настройка», «Голосовой триггер») раньше имели
 жёсткую высоту, подобранную под 13 pt. Крупный текст (токены Typography ≥ 15/13 pt) в неё
 не помещается: кнопки уезжают за край листа. Здесь высота считается по содержимому при
 фиксированной ширине листа и не меньше исходной.
*/

import AppKit

@MainActor
enum OnboardingSheetLayout {
    /// Подгоняет высоту содержимого окна под вертикальный стек. Ширина не меняется.
    /// Стек обязан иметь фиксированную ширину (widthAnchor == constant): иначе перенос строк
    /// у подписей, а с ним и высота, не определены до показа окна.
    static func fitHeight(of window: NSWindow, stack: NSStackView, minimum: CGFloat) {
        guard let content = window.contentView else { return }
        let needed = ceil(stack.fittingSize.height)
        let target = max(minimum, needed)
        var size = content.frame.size
        guard abs(size.height - target) > 0.5 else { return }
        size.height = target
        window.setContentSize(size)
    }
}
