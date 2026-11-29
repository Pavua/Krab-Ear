/*
 Управление launchd автозапуском Krab Ear Agent.

 Связи модуля:
 1) PermissionWizard/main.swift: включение/выключение автозапуска.
 2) Krab Ear.app bundle: canonical autostart target (Phase C.6.2).

 Исправление первопричины Phase C.6.2:
 - label plist: com.antigravity.krab-ear (канонический bundle ID);
 - ProgramArguments: /usr/bin/open -W <bundle path> — launchd открывает .app bundle,
   а не start_agent.command → runtime/KrabEarAgent;
 - install() идемпотентно удаляет старый com.krabear.agent.plist.

 Безопасность тестов:
 - production-initializer использует пользовательский `~/Library/LaunchAgents` и
   настоящий `/bin/launchctl`;
 - designated initializer принимает отдельный каталог и runner процессов, поэтому
   unit-тесты не могут менять живое launchd-состояние.
*/

import Foundation

/// Узкая граница для компонентов, которым нужно только включать автозапуск.
/// PermissionWizard зависит от этого протокола и в тестах получает spy без I/O.
protocol AutostartManaging: AnyObject {
    /// Возвращает true только если желаемое состояние автозапуска РЕАЛЬНО достигнуто:
    /// при включении — plist записан и launchd его принял; при выключении — plist удалён.
    /// Вызывающий, показывающий владельцу «включено/выключено», обязан смотреть на результат.
    @discardableResult
    func setAutostart(enabled: Bool) -> Bool
    /// Фактическое состояние (есть ли plist автозапуска) — при провале решаем по факту, не по намерению.
    func isAutostartEnabled() -> Bool
}

/// Подменяемый запуск процесса: тесты записывают запрос, не создавая `Process`.
typealias LaunchAgentProcessRunner = @Sendable (
    _ executable: String,
    _ arguments: [String]
) -> Int32

/// Управляет launchd автозапуском нативного агента.
final class LaunchAgentManager: AutostartManaging, @unchecked Sendable {
    /// Канонический label совпадает с bundle ID приложения.
    private let label = "com.antigravity.krab-ear"
    /// Старый label удаляется при install() во время одноразовой миграции.
    private let legacyLabel = "com.krabear.agent"
    private let projectRoot: String
    private let launchAgentsDirectory: URL
    private let processRunner: LaunchAgentProcessRunner

    /// Production-вход сохраняет прежнюю сигнатуру для всех runtime call-sites.
    convenience init(projectRoot: String) {
        self.init(
            projectRoot: projectRoot,
            launchAgentsDirectory: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/LaunchAgents", isDirectory: true),
            processRunner: { executable, arguments in
                Self.runSystemProcess(executable: executable, arguments: arguments)
            }
        )
    }

    /// Designated initializer изолирует файловый каталог и запуск процессов.
    /// Тесты обязаны передавать UUID-temp directory и runner-spy.
    init(
        projectRoot: String,
        launchAgentsDirectory: URL,
        processRunner: @escaping LaunchAgentProcessRunner
    ) {
        self.projectRoot = projectRoot
        self.launchAgentsDirectory = launchAgentsDirectory
        self.processRunner = processRunner
    }

    private var plistPath: String {
        launchAgentsDirectory.appendingPathComponent("\(label).plist").path
    }

    /// Путь старого plist, удаляемого при миграции.
    private var legacyPlistPath: String {
        launchAgentsDirectory.appendingPathComponent("\(legacyLabel).plist").path
    }

    /// Вычисленный путь к .app bundle.
    /// Сначала ищет bundle рядом с корнем проекта, затем использует Bundle.main.
    private var bundlePath: String {
        let candidate = (projectRoot as NSString).appendingPathComponent("Krab Ear.app")
        if FileManager.default.fileExists(atPath: candidate) {
            return candidate
        }
        // Поднимаемся из внутренних каталогов до контейнера .app.
        var url = Bundle.main.bundleURL
        while url.pathExtension != "app" && url.path != "/" {
            url.deleteLastPathComponent()
        }
        if url.pathExtension == "app" {
            return url.path
        }
        return candidate
    }

    @discardableResult
    func setAutostart(enabled: Bool) -> Bool {
        enabled ? install() : uninstall()
    }

    func isAutostartEnabled() -> Bool {
        return FileManager.default.fileExists(atPath: plistPath)
    }

    /// Создаёт plist автозапуска без записи на диск или вызова launchctl.
    /// Production install и тесты используют единый XML, чтобы изменение одного
    /// пути не оставило второй зелёным только в изоляции.
    func makePlistContent() -> String {
        // E4 п.5: plist собирается через PropertyListSerialization, а не подстановкой строк в XML:
        // путь с `&`, `<` или `</string>` остаётся данными и не может дописать чужие ключи.
        let dictionary: [String: Any] = [
            "Label": label,
            "ProgramArguments": ["/usr/bin/open", "-W", bundlePath],
            "RunAtLoad": true,
            "KeepAlive": true,
            "StandardOutPath": NSString(string: "~/Library/Logs/KrabEarAgent.log").expandingTildeInPath,
            "StandardErrorPath": NSString(string: "~/Library/Logs/KrabEarAgent.error.log").expandingTildeInPath,
        ]
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: dictionary, format: .xml, options: 0
        ) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// true — plist записан и `launchctl bootstrap` завершился с кодом 0.
    @discardableResult
    func install() -> Bool {
        try? FileManager.default.createDirectory(
            at: launchAgentsDirectory,
            withIntermediateDirectories: true
        )

        let plist = makePlistContent()
        // E4 п.5: при провале записи launchd не трогаем — раньше bootout+bootstrap шли всё равно
        // и снимали рабочий агент ради несуществующего/устаревшего plist.
        guard !plist.isEmpty else { return false }
        // Прежний рабочий plist (повторный онбординг/переключатель) запоминаем до перезаписи:
        // провал замены не должен стоить уже работающего автозапуска.
        let previousPlist = try? Data(contentsOf: URL(fileURLWithPath: plistPath))
        do {
            try plist.write(toFile: plistPath, atomically: true, encoding: .utf8)
        } catch {
            return false
        }
        guard reloadAgent() else {
            restorePreviousPlist(previousPlist)
            return false
        }
        // Phase C.6.2: старый com.krabear.agent.plist убираем только ПОСЛЕ подтверждённого bootstrap
        // замены (провал записи или загрузки стоил бы автозапуска совсем).
        removeLegacyPlistIfPresent()
        return true
    }

    /// launchd не принял новый plist. Был прежний — возвращаем его и пробуем загрузить снова;
    /// не было — файл удаляем: он загрузился бы при следующем входе (RunAtLoad) и чекбокс
    /// показал бы ON при выключенной настройке.
    private func restorePreviousPlist(_ previous: Data?) {
        guard let previous else {
            try? FileManager.default.removeItem(atPath: plistPath)
            return
        }
        do {
            try previous.write(to: URL(fileURLWithPath: plistPath), options: .atomic)
        } catch {
            // Вернуть не удалось — оставлять новый, не принятый launchd файл нельзя.
            try? FileManager.default.removeItem(atPath: plistPath)
            return
        }
        _ = reloadAgent()
    }

    /// Удаляет старый com.krabear.agent.plist при одноразовой миграции.
    private func removeLegacyPlistIfPresent() {
        let path = legacyPlistPath
        guard FileManager.default.fileExists(atPath: path) else { return }
        let uid = getuid()
        _ = runLaunchctl(args: ["bootout", "gui/\(uid)", path])
        try? FileManager.default.removeItem(atPath: path)
    }

#if DEBUG
    /// Тест-хук: возвращает вычисленный путь к plist файлу без побочных эффектов.
    var plistPathForTest: String { plistPath }

    /// Тест-хук: возвращает label агента.
    var labelForTest: String { label }

    /// Тест-хук: возвращает legacy label для проверки миграции.
    var legacyLabelForTest: String { legacyLabel }

    /// Тест-хук: возвращает вычисленный bundle path без побочных эффектов.
    var bundlePathForTest: String { bundlePath }
#endif

    /// true — ни основного, ни старого plist после вызова нет. Провал `bootout` не считаем ошибкой:
    /// для не загруженного агента launchctl возвращает ненулевой код, а цель достигнута.
    @discardableResult
    func uninstall() -> Bool {
        let uid = getuid()
        _ = runLaunchctl(args: ["bootout", "gui/\(uid)", plistPath])
        try? FileManager.default.removeItem(atPath: plistPath)
        // Старый автозапуск (com.krabear.agent) тоже должен исчезнуть, иначе «выключено» — неправда.
        removeLegacyPlistIfPresent()
        return !FileManager.default.fileExists(atPath: plistPath)
            && !FileManager.default.fileExists(atPath: legacyPlistPath)
    }

    /// `bootout` может вернуть ненулевой код для не загруженного агента — это норма;
    /// успехом считается только `bootstrap`.
    private func reloadAgent() -> Bool {
        let uid = getuid()
        _ = runLaunchctl(args: ["bootout", "gui/\(uid)", plistPath])
        return runLaunchctl(args: ["bootstrap", "gui/\(uid)", plistPath]) == 0
    }

    @discardableResult
    private func runLaunchctl(args: [String]) -> Int32 {
        processRunner("/bin/launchctl", args)
    }

    /// Единственная live-реализация process runner; unit-тесты её не получают.
    private static func runSystemProcess(executable: String, arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }
}
