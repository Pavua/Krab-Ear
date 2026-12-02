/*
 HistoryPanelController+VoiceGatewayCard.swift — подключение к Voice Gateway.

 Починка (24.11.2026): ключ и адрес шлюза попадали в разговор с AI ОДИН раз — при
 создании панели (get_voice_gateway_credential в setupConversationTab). Сохранение ключа
 в настройках не обновляло ConversationViewController.config, и разговор продолжал
 стучаться без ключа (401) до перезапуска агента. Теперь каждое сохранение адреса/ключа
 сразу применяется к конфигу разговора.

 Секрет: значение ключа не логируется, не показывается и не попадает в тексты ошибок.
 IPC — только off-main (callAsync), AGENT-3.
*/

import AppKit

extension HistoryPanelController {

    /// Карточка вверху вкладки «Разговор с AI». Строка на «Live перевод» прячется:
    /// одно место для ключа, там, где человек получает ошибку подключения.
    func setupVoiceGatewayCard() {
        let card = voiceGatewayConnectionView
        card.setURL(settingsProvider().voiceGatewayURL)
        card.onCommitURL = { [weak self] url in self?.commitVoiceGatewayURL(url) }
        card.onCommitKey = { [weak self] key in self?.commitVoiceGatewayKey(key) }
        card.onDeleteKey = { [weak self] in self?.commitVoiceGatewayKey("") }
        card.onCheck = { [weak self] in self?.runVoiceGatewayCheck() }
        card.onShowDetails = { [weak self] in self?.showVoiceGatewayCheckDetails() }
        // Старая строка «Gateway URL / API key» на «Live перевод»: сохраняла ключ только по
        // Enter и сжималась на узком окне до нечитаемых подписей. TODO: удалить строку после
        // мержа #2247 (он правит её placeholder и текст 401) — здесь только скрываем.
        voiceGatewayRow.isHidden = true
        refreshVoiceGatewayKeyStatus()
    }

    /// Сохраняет адрес; в разговор он попадает только по подтверждённой записи (W04-01).
    /// Раньше адрес применялся сразу, до ответа бэкенда: отклонённый адрес получал сохранённый
    /// ключ в следующем разговоре. Образец — `onVoiceGatewayURLChanged` (KC-S04): при отказе поле
    /// возвращается к адресу, который знает бэкенд, если владелец не успел ввести новый.
    func commitVoiceGatewayURL(_ raw: String) {
        applySettingsPatchOrRevert(
            ["voice_gateway_url": raw],
            stillShowsAttempt: { [weak self] in
                guard let self else { return false }
                return self.voiceGatewayConnectionView.urlField.stringValue
                    .trimmingCharacters(in: .whitespacesAndNewlines) == raw
            },
            revert: { [weak self] confirmed in self?.voiceGatewayConnectionView.setURL(confirmed.voiceGatewayURL) },
            onConfirmed: { [weak self] in self?.refreshConversationGatewayConfig(gatewayURL: raw) }
        )
    }

    /// Сохраняет ключ и применяет к разговору (общий путь #2251, защита от «REDACTED» — там же).
    /// Пустая строка — только из явной кнопки «Удалить ключ».
    /// «Ключ сохранён» и ключ разговора — только по подтверждённой записи: `applySettingsPatch`
    /// пишет «выстрелил и забыл», и карточка обещала сохранение, даже если бэкенд запись отверг,
    /// а разговор расходился с сохранённым ключом. Запись идёт через последовательный
    /// settingsOperations, поэтому ключ разговора доходит одним IPC-ответом позже, без перезапуска.
    /// Поколение коммита: устаревший ответ не затирает карточку более нового ввода.
    func commitVoiceGatewayKey(_ raw: String) {
        let card = voiceGatewayConnectionView
        voiceGatewayKeyGeneration += 1
        let generation = voiceGatewayKeyGeneration
        // Последний известный статус до первого коммита — то, что видел владелец на карточке.
        if voiceGatewayKeySettledStatus == .unknown, card.keyStatus != .unknown {
            voiceGatewayKeySettledStatus = card.keyStatus
        }
        card.apply(keyStatus: .unknown)
        applySettingsPatchConfirmed(["voice_gateway_api_key": raw]) { [weak self] saved in
            guard let self else { return }
            if saved {
                self.voiceGatewayKeySettledStatus = raw.isEmpty ? .missing : .saved
                self.refreshConversationGatewayConfig(apiKey: raw)
            }
            // Более новый коммит уже идёт: итог покажет он, а здесь учтён лишь факт записи.
            guard generation == self.voiceGatewayKeyGeneration else { return }
            let card = self.voiceGatewayConnectionView
            card.apply(keyStatus: self.voiceGatewayKeySettledStatus)
            if !saved { card.showKeySaveFailure(deleting: raw.isEmpty) }
        }
    }

    /// Есть ли сохранённый ключ — без раскрытия значения.
    func refreshVoiceGatewayKeyStatus() {
        let ipc = ipcClient
        let generation = voiceGatewayKeyGeneration
        Task { @MainActor [weak self] in
            let response = try? await ipc.callAsync(method: "get_voice_gateway_credential", params: [:])
            let key = (response?["result"] as? [String: Any])?["voice_gateway_api_key"] as? String
            guard let self else { return }
            // Чтение стартовало до коммита ключа — его ответ устарел и не должен затирать итог записи.
            guard generation == self.voiceGatewayKeyGeneration else { return }
            if let key {
                let status: VoiceGatewayConnectionView.KeyStatus = key.isEmpty ? .missing : .saved
                self.voiceGatewayKeySettledStatus = status
                self.voiceGatewayConnectionView.apply(keyStatus: status)
            }
        }
    }

    // MARK: - Проверка подключения

    /// Честная проверка: /health — только адрес; «ключ принят» — лишь после ответа маршрута,
    /// который в VG требует авторизацию (GET /v1/settings/conversation, _auth_required).
    ///
    /// Куда уходит ключ (W04-02): только на адрес, который бэкенд подтвердил, — `voice_gateway_url`
    /// из того же `get_voice_gateway_credential`. Адрес из поля, отличный от подтверждённого
    /// (ещё не сохранён или отклонён), проверяется без ключа, итог по ключу — «не проверен».
    /// Сбой чтения credential — не «ключа нет»: маршрут с авторизацией не опрашиваем, иначе
    /// итог «ключ нужен» был бы неправдой.
    func runVoiceGatewayCheck() {
        let card = voiceGatewayConnectionView
        guard !card.isChecking else { return }
        card.setChecking(true)
        let ipc = ipcClient
        let fieldURL = card.urlField.stringValue
        Task { @MainActor [weak self] in
            let cred = try? await ipc.callAsync(method: "get_voice_gateway_credential", params: [:])
            let credResult = cred?["result"] as? [String: Any]
            let target = HistoryPanelController.voiceGatewayCheckTarget(fieldURL: fieldURL, credential: credResult)

            var outcome = await HistoryPanelController.probeVoiceGateway(
                base: target.base, apiKey: target.apiKey ?? "", probeAuth: target.apiKey != nil)
            if let note = target.note { outcome.details += note + "\n" }
            guard let self else { return }
            self.lastVoiceGatewayCheckDetails = outcome.details
            card.setChecking(false)
            card.apply(check: outcome.check, hasDetails: !outcome.details.isEmpty)
        }
    }

    /// Адрес проверки и ключ для него. `apiKey == nil` — ключ не отправлять и маршрут с авторизацией
    /// не опрашивать (ключ неизвестен или адрес не подтверждён). Чистая функция — для тестов.
    nonisolated static func voiceGatewayCheckTarget(
        fieldURL: String, credential: [String: Any]?
    ) -> (base: String, apiKey: String?, note: String?) {
        func normalized(_ s: String) -> String {
            s.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        var confirmed = normalized((credential?["voice_gateway_url"] as? String) ?? "")
        if confirmed.isEmpty { confirmed = "http://127.0.0.1:8090" }
        let field = normalized(fieldURL)
        let base = field.isEmpty ? confirmed : field
        guard let credential, let key = credential["voice_gateway_api_key"] as? String else {
            return (base, nil, "Ключ не прочитан из настроек — проверен только адрес.")
        }
        guard base == confirmed else {
            return (base, nil, "Адрес в поле ещё не сохранён — ключ на него не отправлялся. "
                + "Повторите проверку после сохранения адреса.")
        }
        return (base, key, nil)
    }

    /// Тестовая подмена сети для проверки, запущенной из карточки (URLProtocol-заглушка):
    /// `runVoiceGatewayCheck` не принимает конфигурацию. В проде всегда nil.
    nonisolated(unsafe) static var voiceGatewayProbeConfigurationForTesting: URLSessionConfiguration?

    /// Сетевые запросы проверки. Ключ уходит только в заголовок Authorization.
    /// `configuration` подменяется в тестах (URLProtocol-заглушка); в проде — .ephemeral.
    /// `probeAuth == false` — только /health, итог по ключу «не проверен».
    nonisolated static func probeVoiceGateway(
        base: String, apiKey: String, probeAuth: Bool = true,
        configuration: URLSessionConfiguration = .ephemeral
    ) async -> (check: VoiceGatewayCheck, details: String) {
        var details = "Адрес: \(base)\n"
        guard let healthURL = URL(string: base + "/health"),
              let authURL = URL(string: base + "/v1/settings/conversation") else {
            return (VoiceGatewayCheck.evaluate(healthStatus: nil, healthError: "некорректный адрес",
                                               authStatus: nil, keyProvided: !apiKey.isEmpty), details)
        }
        // Без перехода по редиректу: иначе Bearer ушёл бы на другой хост вместе с заголовками.
        let session = URLSession(configuration: voiceGatewayProbeConfigurationForTesting ?? configuration,
                                 delegate: VoiceGatewayNoRedirect(), delegateQueue: nil)
        var healthStatus: Int?
        var healthError: String?
        do {
            var req = URLRequest(url: healthURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
            req.httpMethod = "GET"
            let (data, resp) = try await session.data(for: req)
            healthStatus = (resp as? HTTPURLResponse)?.statusCode
            details += "GET /health → HTTP \(healthStatus ?? 0)\n\(String(data: data.prefix(4000), encoding: .utf8) ?? "")\n"
        } catch {
            healthError = (error as NSError).localizedDescription
            details += "GET /health → ошибка: \(healthError ?? "")\n"
        }
        func authProbe(withKey: Bool) async -> Int? {
            var req = URLRequest(url: authURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
            req.httpMethod = "GET"
            if withKey { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
            guard let (_, resp) = try? await session.data(for: req) else { return nil }
            return (resp as? HTTPURLResponse)?.statusCode
        }
        var authStatus: Int?
        var authWithoutKey: Int?
        if probeAuth, let code = healthStatus, (200..<300).contains(code) {
            authStatus = await authProbe(withKey: !apiKey.isEmpty)
            details += "GET /v1/settings/conversation (\(apiKey.isEmpty ? "без ключа" : "с ключом")) → HTTP \(authStatus.map(String.init) ?? "нет ответа")\n"
            // Шлюз с выключенной авторизацией ответит 200 и с ключом — контрольный запрос без ключа.
            if !apiKey.isEmpty, let a = authStatus, (200..<300).contains(a) {
                authWithoutKey = await authProbe(withKey: false)
                details += "Контроль без ключа → HTTP \(authWithoutKey.map(String.init) ?? "нет ответа")\n"
            }
        }
        session.finishTasksAndInvalidate()
        let check = VoiceGatewayCheck.evaluate(healthStatus: healthStatus, healthError: healthError,
                                               authStatus: authStatus, keyProvided: !apiKey.isEmpty,
                                               authStatusWithoutKey: authWithoutKey)
        return (check, details)
    }

    func showVoiceGatewayCheckDetails() {
        let alert = NSAlert()
        alert.messageText = "Подробности проверки Voice Gateway"
        alert.informativeText = lastVoiceGatewayCheckDetails
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Закрыть")
        presentAlertSheet(alert, for: window) { _ in }
    }
}

/// Запрет перехода по HTTP-редиректу при проверке шлюза: заголовок Authorization не должен
/// уходить на хост, куда перенаправил ответ.
final class VoiceGatewayNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
