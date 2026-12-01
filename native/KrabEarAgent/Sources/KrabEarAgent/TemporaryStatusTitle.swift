// TemporaryStatusTitle.swift — владение временным заголовком menu bar (K7: BM-01/BM-02).
//
// Закладка («📌 M:SS») и результат quick-replace временно подменяют title кнопки
// статуса. Раньше каждый вызов запоминал `btn.title` как «оригинал» и безусловно
// возвращал его по таймеру. Это давало два дефекта:
//  - вторая подряд закладка запоминала временный заголовок первой и по таймеру
//    возвращала устаревший «📌»;
//  - обновление статуса внутри окна (стоп записи, isProcessing, смена пресета)
//    затиралось сохранённым до него заголовком.
// Теперь оригинал не хранится: каждый показ получает токен поколения, а по таймеру
// только владелец последнего показа просит собрать заголовок заново из актуального
// состояния (`refreshStatusItemTitle()`); устаревшие таймеры ничего не делают.

import AppKit
import ObjectiveC

/// Токен поколения временного заголовка. Чистая логика: без AppKit и без IPC.
@MainActor
final class TemporaryStatusTitleGate {
    /// Планировщик отложенного действия. В тестах подменяется ручным.
    typealias Scheduler = @MainActor (_ delay: TimeInterval, _ action: @escaping @MainActor @Sendable () -> Void) -> Void

    /// Текущее поколение; растёт при каждом показе и при `invalidate()`.
    private(set) var generation: UInt = 0
    private let scheduler: Scheduler

    init(scheduler: Scheduler? = nil) {
        let live: Scheduler = { delay, action in
            Task { @MainActor in
                let nanos = UInt64(max(0, delay) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
                action()
            }
        }
        self.scheduler = scheduler ?? live
    }

    /// Показывает временное сообщение: `apply` ставит заголовок сразу, а через
    /// `duration` вызывается `expire` — но только если никто не показал новое
    /// сообщение и не сделал `invalidate()` за это время.
    func present(
        duration: TimeInterval,
        apply: () -> Void,
        expire: @escaping @MainActor @Sendable () -> Void
    ) {
        generation &+= 1
        let mine = generation
        apply()
        scheduler(duration) { [weak self] in
            guard let self, self.generation == mine else { return }
            expire()
        }
    }

    /// Отменяет все ожидающие таймеры (их `expire` больше не вызовется).
    func invalidate() {
        generation &+= 1
    }
}

private nonisolated(unsafe) var temporaryStatusTitleGateKey: UInt8 = 0

@MainActor
extension AgentAppDelegate {
    /// Единый токен на всех, кто временно подменяет заголовок (закладки и quick-replace):
    /// общий счётчик не даёт одному затереть чужое сообщение устаревшим таймером.
    var temporaryStatusTitleGate: TemporaryStatusTitleGate {
        get {
            if let gate = objc_getAssociatedObject(self, &temporaryStatusTitleGateKey) as? TemporaryStatusTitleGate {
                return gate
            }
            let gate = TemporaryStatusTitleGate()
            objc_setAssociatedObject(self, &temporaryStatusTitleGateKey, gate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return gate
        }
        set {
            objc_setAssociatedObject(self, &temporaryStatusTitleGateKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    /// Временно показывает `message` в menu bar; по истечении `duration` заголовок
    /// пересобирается из актуального состояния. Возвращает false, если кнопки нет.
    @discardableResult
    func showTemporaryStatusTitle(_ message: String, duration: TimeInterval) -> Bool {
        guard let button = statusItem?.button else { return false }
        temporaryStatusTitleGate.present(
            duration: duration,
            apply: { button.title = message },
            expire: { [weak self] in self?.refreshStatusItemTitle() }
        )
        return true
    }
}
