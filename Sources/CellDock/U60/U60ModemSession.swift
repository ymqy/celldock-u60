import Foundation

// MARK: - Cross-layer communication protocol

/// Communication-session protocol shared by the USB `ModemService` and the
/// wireless `U60ModemSession`. `ModemService` conforms with zero changes.
/// The protocol is intentionally **not** `@MainActor` isolated; every
/// `U60ModemSession` requirement is therefore `nonisolated` and hops back to
/// the main actor inside a `Task` to touch session state (fixes the
/// `#ConformanceIsolation` diagnostics).
protocol CellularModemSessionProtocol: AnyObject {
    func refresh()
    func shutdown(completion: @escaping (Bool) -> Void)
    func retryCallInitialization(completion: @escaping (ModemActionResult) -> Void)
    func executeAT(_ rawCommand: String, completion: @escaping (ATConsoleExecutionResult) -> Void)
    func dial(_ rawNumber: String, completion: @escaping (ModemActionResult) -> Void)
    func answerCall(completion: @escaping (ModemActionResult) -> Void)
    func hangUp(completion: @escaping (ModemActionResult) -> Void)
    func setCallMuted(_ muted: Bool)
    func sendDTMF(_ rawTone: String, completion: @escaping (ModemActionResult) -> Void)
    func sendMessage(to destination: String, body: String, completion: @escaping (SMSMessageSendResult) -> Void)
    func deleteMessage(references: [ModemPDUReference], completion: @escaping (ModemActionResult) -> Void)
}

extension ModemService: CellularModemSessionProtocol {}

// MARK: - Pure snapshot mapper

enum U60SnapshotMapper {
    static let usbIdentity = "ZTE:U60PRO"
    static let usbVendorName = "ZTE"

    static func makeModemSnapshot(
        from payload: U60CellHubPayload,
        baseURL: URL?,
        config: U60ConnectionConfig
    ) -> ModemSnapshot {
        var snapshot = ModemSnapshot()
        snapshot.state = .connected
        snapshot.lifecyclePhase = .normal
        snapshot.usbIdentity = usbIdentity
        snapshot.usbVendorName = usbVendorName
        snapshot.usbProductName = config.displayName
        snapshot.hardwareFamily = .unknown
        snapshot.voiceCapability = .unknown
        // Intentionally nil: communication-only, never data-eligible, never
        // triggers USB ECM / ADB / NetworkHelper paths.
        snapshot.usbNetMode = nil

        let sim = payload.sim
        snapshot.simState = (sim?.ready == true) ? .ready : .absent
        snapshot.operatorName = resolveOperatorName(sim)
        snapshot.accessTechnology = radioString(payload.radio, key: "network_type")
        snapshot.registrationState = hasService(accessTechnology: snapshot.accessTechnology) ? .registered : .notRegistered
        let imsRegistered = payload.ims?.registered == true
        snapshot.voiceRegistrationState = imsRegistered ? .registered : snapshot.registrationState
        snapshot.volteSessionAvailable = imsRegistered ? true : nil
        snapshot.imsBearerActive = payload.ims?.registered
        snapshot.imsMode = (payload.ims?.service_enabled == false) ? 0 : 1
        snapshot.signalDBm = resolveSignalDBm(payload.radio)
        snapshot.simPhoneNumber = sim?.msisdn
        snapshot.simICCID = sim?.iccid
        snapshot.simIMSI = sim?.imsi
        snapshot.moduleIMEI = sim?.imei
        snapshot.simSlot = Int(sim?.slot ?? "")
        snapshot.simSlotSwitchingSupported = false
        snapshot.endpointDescription = baseURL?.absoluteString
        return snapshot
    }

    static func makeCallPhase(from state: String) -> CallPhase {
        switch state.lowercased() {
        case "dialing": return .dialing
        case "alerting": return .alerting
        case "incoming", "waiting": return .incoming
        case "active", "held": return .active
        case "releasing": return .ending
        default: return .idle
        }
    }

    static func mapSMSList(_ items: [U60SMSItem]) -> [SMSMessage] {
        items.map { item in
            let id = item.id
            let numericIndex = Int(id) ?? 0
            let timestamp = U60TextCodec.parseZTEDate(item.date) ?? Date()
            let body = U60TextCodec.decodeHexUCS2IfNeeded(item.content)
            let reference = ModemPDUReference(
                storedPDU: ModemStoredPDU(
                    index: numericIndex,
                    status: 0,
                    declaredLength: nil,
                    rawPDU: "U60:\(id)",
                    storage: "ME"
                )
            )
            return SMSMessage(
                id: "u60-\(id)",
                moduleID: .u60Wireless,
                modemIndices: [numericIndex],
                modemStorage: "ME",
                modemReferences: reference.map { [$0] } ?? [],
                sender: item.number,
                body: body,
                timestamp: timestamp,
                rawPDUs: ["U60:\(id)"],
                isRead: item.tag != "0",
                readAt: item.tag != "0" ? timestamp : nil,
                firstSeenAt: timestamp,
                direction: (item.tag == "2" || item.tag == "3") ? .outgoing : .incoming,
                deliveryState: nil,
                deliveryDetail: nil,
                simSlot: nil
            )
        }
    }

    // MARK: helpers

    static func hasService(accessTechnology: String?) -> Bool {
        guard let tech = accessTechnology?.trimmingCharacters(in: .whitespacesAndNewlines), !tech.isEmpty else {
            return false
        }
        let upper = tech.uppercased()
        if upper.contains("NO_SERVICE") { return false }
        if upper.contains("LIMITED") { return false }
        if upper.contains("NONE") { return false }
        return true
    }

    static func radioString(_ radio: [String: U60JSONValue]?, key: String) -> String? {
        guard let value = radio?[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }

    static func resolveSignalDBm(_ radio: [String: U60JSONValue]?) -> Int? {
        let keys = ["nr5g_rsrp", "lte_rsrp", "rsrp", "rssi"]
        for key in keys {
            if let value = radio?[key]?.intValue { return value }
        }
        return nil
    }

    static func resolveOperatorName(_ sim: U60SIMInfo?) -> String? {
        guard let sim else { return nil }
        if let decoded = sim.spn_decoded?.trimmingCharacters(in: .whitespacesAndNewlines), !decoded.isEmpty {
            return CarrierNameFormatter.localized(decoded)
        }
        if let spn = sim.spn?.trimmingCharacters(in: .whitespacesAndNewlines), !spn.isEmpty {
            let decoded = U60TextCodec.decodeHexUCS2IfNeeded(spn)
            return CarrierNameFormatter.localized(decoded)
        }
        if let op = sim.operator?.trimmingCharacters(in: .whitespacesAndNewlines), !op.isEmpty {
            return CarrierNameFormatter.localized(op)
        }
        if let mcc = sim.mcc?.trimmingCharacters(in: .whitespacesAndNewlines), !mcc.isEmpty,
           let mnc = sim.mnc?.trimmingCharacters(in: .whitespacesAndNewlines), !mnc.isEmpty {
            return CarrierNameFormatter.localized(mcc + mnc)
        }
        return nil
    }
}

// MARK: - U60 communication session

@MainActor
final class U60ModemSession: CellularModemSessionProtocol {
    // Callbacks always dispatched on `.main`.
    var onSnapshot: ((ModemSnapshot) -> Void)?
    var onMessages: (([SMSMessage], Bool) -> Void)?
    var onCallSnapshot: ((CallSnapshot) -> Void)?
    var onRadioNetSelect: ((String?) -> Void)?
    var onLastError: ((String?) -> Void)?

    private let configStore: U60ConfigStore
    private var client: U60APIClient?
    /// Lock-guarded internally (`NSLock`) and `@unchecked Sendable`; safe to
    /// touch from nonisolated protocol witnesses (e.g. `setCallMuted`).
    private let audioTransport = U60UDPAudioTransport()

    private var pollTask: Task<Void, Never>?
    private var started = false
    private var lastBaseURL: URL?

    private var lastCallActivityAt: Date = .distantPast
    private var lastSMSSyncAt: Date = .distantPast
    private var hasCompletedInitialSMSSync = false
    private var lastPublishedSMSIDs: [String] = []

    private var currentCallPhase: CallPhase = .idle
    private var currentCallNumber: String?
    private var currentCallDirection: CallDirection?
    private var currentCallStartedAt: Date?
    private var audioDescriptor: U60AudioDescriptor?
    private var currentAudioBaseURL: URL?
    private var isMuted = false
    private var lastCallSeq: UInt64?

    init(configStore: U60ConfigStore) {
        self.configStore = configStore
    }

    // MARK: lifecycle

    func start() {
        guard !started else { return }
        started = true
        rebuildClient()
        pollTask = Task { @MainActor [weak self] in
            await self?.pollLoop()
        }
    }

    func stop() {
        started = false
        pollTask?.cancel()
        pollTask = nil
        audioTransport.stop { }
        Task { [weak self] in await self?.stopAudioBridgeQuietly() }
        publishCall(idle: true)
    }

    // Protocol requirement: nonisolated, hops to the main actor for state.
    nonisolated func shutdown(completion: @escaping (Bool) -> Void) {
        Task { @MainActor [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(true) }
                return
            }
            self.started = false
            self.pollTask?.cancel()
            self.pollTask = nil
            let transport = self.audioTransport
            weak let weakSession = self
            transport.stop {
                // Transport completion arrives on `.main`.
                Task { @MainActor in
                    await weakSession?.stopAudioBridgeQuietly()
                    completion(true)
                }
            }
        }
    }

    // Protocol requirement: nonisolated, hops to the main actor for state.
    nonisolated func refresh() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.rebuildClient()
            await self.pollOnce(forceSMS: true)
        }
    }

    // MARK: configuration

    private func rebuildClient() {
        let config = configStore.config
        let candidates = config.candidateBaseURLs()
        let password = U60Keychain.loadPassword()
        client = U60APIClient(
            candidatesProvider: { candidates },
            passwordProvider: { password }
        )
    }

    // MARK: polling

    private var isInCall: Bool { currentCallPhase != .idle }

    private var inFastPollWindow: Bool {
        if isInCall { return true }
        return Date().timeIntervalSince(lastCallActivityAt) < 15
    }

    private func pollLoop() async {
        while !Task.isCancelled {
            let interval = inFastPollWindow ? 0.5 : 2.5
            let smsInterval = 6.0
            let forceSMS = Date().timeIntervalSince(lastSMSSyncAt) >= smsInterval
            await pollOnce(forceSMS: forceSMS)
            if !started { break }
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
    }

    private func pollOnce(forceSMS: Bool) async {
        guard started else { return }
        guard configStore.config.isEnabled else { return }
        rebuildClient()
        guard let client else { return }
        do {
            let result = try await client.fetchCellHub()
            lastBaseURL = result.baseURL
            handleCellHub(result.payload, baseURL: result.baseURL)
            publishLastError(nil)
        } catch {
            publishLastError(error.localizedDescription)
        }
        if forceSMS {
            await syncSMS(client: client)
        }
    }

    private func syncSMS(client: U60APIClient) async {
        lastSMSSyncAt = Date()
        do {
            let items = try await client.fetchSMSList()
            let messages = U60SnapshotMapper.mapSMSList(items)
            let isInitial = !hasCompletedInitialSMSSync
            hasCompletedInitialSMSSync = true
            lastPublishedSMSIDs = messages.map(\.id)
            publishMessages(messages, isInitialSync: isInitial)
        } catch {
            publishLastError(error.localizedDescription)
        }
    }

    // MARK: cell hub handling

    private func handleCellHub(_ payload: U60CellHubPayload, baseURL: URL) {
        let config = configStore.config
        let snapshot = U60SnapshotMapper.makeModemSnapshot(from: payload, baseURL: baseURL, config: config)
        publishSnapshot(snapshot)

        let netSelect = U60SnapshotMapper.radioString(payload.radio, key: "net_select")
        publishRadioNetSelect(netSelect)

        // Calls.
        let calls = payload.calls ?? []
        if let seq = payload.call_seq {
            if lastCallSeq != nil, seq != lastCallSeq { lastCallActivityAt = Date() }
            lastCallSeq = seq
        }
        updateCallState(calls: calls, baseURL: baseURL, payload: payload)
    }

    private func updateCallState(calls: [U60VoiceCallItem], baseURL: URL, payload: U60CellHubPayload) {
        // Pick the most relevant call.
        let sorted = calls.sorted { $0.index < $1.index }
        let activeCall = sorted.first { U60SnapshotMapper.makeCallPhase(from: $0.state) != .idle } ?? sorted.first

        let previousPhase = currentCallPhase
        if let activeCall {
            let phase = U60SnapshotMapper.makeCallPhase(from: activeCall.state)
            currentCallPhase = phase
            currentCallNumber = activeCall.number ?? currentCallNumber
            switch activeCall.direction.lowercased() {
            case "mo": currentCallDirection = .outgoing
            case "mt": currentCallDirection = .incoming
            default: break
            }
            if currentCallStartedAt == nil, phase != .idle { currentCallStartedAt = Date() }
        } else {
            currentCallPhase = .idle
            currentCallNumber = nil
            currentCallDirection = nil
            currentCallStartedAt = nil
        }

        if currentCallPhase != previousPhase { lastCallActivityAt = Date() }

        let snapshot = makeCallSnapshot(audioActive: audioTransport.isRunning, moduleID: .u60Wireless)
        publishCallSnapshot(snapshot)

        // Audio bridging.
        if currentCallPhase == .idle {
            if audioTransport.isRunning {
                stopAudio()
            }
        } else if currentCallPhase == .active {
            maybeStartAudio(baseURL: baseURL, payload: payload)
        }
    }

    private func makeCallSnapshot(audioActive: Bool, moduleID: CellularModuleID) -> CallSnapshot {
        var snapshot = CallSnapshot(moduleID: moduleID)
        snapshot.phase = currentCallPhase
        snapshot.direction = currentCallDirection
        snapshot.number = currentCallNumber
        snapshot.voiceOverUSBSupported = true
        snapshot.audioActive = audioActive
        snapshot.muted = isMuted
        snapshot.startedAt = currentCallStartedAt
        return snapshot
    }

    // MARK: audio

    private func maybeStartAudio(baseURL: URL, payload: U60CellHubPayload) {
        guard !audioTransport.isRunning else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            var descriptor = self.audioDescriptor
            if descriptor == nil || descriptor?.keyBytes == nil {
                // Router audio-bridge state says running; start if we have no key.
                if let started = try? await self.client?.startAudioBridge() {
                    descriptor = started.descriptor
                    self.audioDescriptor = started.descriptor
                    self.currentAudioBaseURL = started.baseURL
                }
            }
            guard let descriptor,
                  let key = descriptor.keyBytes,
                  let host = U60TextCodec.extractHost(from: self.currentAudioBaseURL ?? baseURL) else { return }
            let port = descriptor.port
            self.audioTransport.start(host: host, port: port, key: key) { _ in }
            self.publishCallSnapshot(self.makeCallSnapshot(audioActive: self.audioTransport.isRunning, moduleID: .u60Wireless))
        }
    }

    private func stopAudio() {
        audioTransport.stop { }
        audioDescriptor = nil
        currentAudioBaseURL = nil
        publishCallSnapshot(makeCallSnapshot(audioActive: false, moduleID: .u60Wireless))
        Task { @MainActor [weak self] in await self?.stopAudioBridgeQuietly() }
    }

    private func stopAudioBridgeQuietly() async {
        try? await client?.stopAudioBridge()
    }

    // MARK: publishing

    private func publishSnapshot(_ snapshot: ModemSnapshot) {
        let callback = onSnapshot
        DispatchQueue.main.async { callback?(snapshot) }
    }

    private func publishMessages(_ messages: [SMSMessage], isInitialSync: Bool) {
        let callback = onMessages
        DispatchQueue.main.async { callback?(messages, isInitialSync) }
    }

    private func publishCallSnapshot(_ snapshot: CallSnapshot) {
        let callback = onCallSnapshot
        DispatchQueue.main.async { callback?(snapshot) }
    }

    private func publishCall(idle: Bool) {
        if idle { currentCallPhase = .idle }
        publishCallSnapshot(makeCallSnapshot(audioActive: audioTransport.isRunning, moduleID: .u60Wireless))
    }

    private func publishRadioNetSelect(_ value: String?) {
        let callback = onRadioNetSelect
        DispatchQueue.main.async { callback?(value) }
    }

    private func publishLastError(_ message: String?) {
        let callback = onLastError
        DispatchQueue.main.async { callback?(message) }
    }

    // MARK: CellularModemSessionProtocol
    //
    // All requirements are `nonisolated` because the protocol is not
    // `@MainActor` isolated (the USB `ModemService` conforms without any
    // isolation). Each method hops back to the main actor via
    // `Task { @MainActor [weak self] in ... }` before touching session state.

    nonisolated func retryCallInitialization(completion: @escaping (ModemActionResult) -> Void) {
        Task { @MainActor [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(.failure("U60 session unavailable")) }
                return
            }
            self.rebuildClient()
            await self.pollOnce(forceSMS: true)
            DispatchQueue.main.async { completion(.success(nil)) }
        }
    }

    nonisolated func executeAT(_ rawCommand: String, completion: @escaping (ATConsoleExecutionResult) -> Void) {
        Task { @MainActor [weak self] in
            let started = Date()
            guard let self else {
                DispatchQueue.main.async {
                    completion(ATConsoleExecutionResult(
                        command: rawCommand, output: "", error: "U60 session unavailable",
                        elapsedMilliseconds: 0, timestamp: Date()
                    ))
                }
                return
            }
            self.rebuildClient()
            guard let client = self.client else {
                DispatchQueue.main.async {
                    completion(ATConsoleExecutionResult(
                        command: rawCommand, output: "", error: "U60 not connected",
                        elapsedMilliseconds: 0, timestamp: Date()
                    ))
                }
                return
            }
            do {
                let output = try await client.sendAT(command: rawCommand)
                let elapsed = Int(Date().timeIntervalSince(started) * 1000)
                DispatchQueue.main.async {
                    completion(ATConsoleExecutionResult(
                        command: rawCommand, output: output, error: nil,
                        elapsedMilliseconds: elapsed, timestamp: Date()
                    ))
                }
            } catch {
                let elapsed = Int(Date().timeIntervalSince(started) * 1000)
                DispatchQueue.main.async {
                    completion(ATConsoleExecutionResult(
                        command: rawCommand, output: "", error: error.localizedDescription,
                        elapsedMilliseconds: elapsed, timestamp: Date()
                    ))
                }
            }
        }
    }

    nonisolated func dial(_ rawNumber: String, completion: @escaping (ModemActionResult) -> Void) {
        Task { @MainActor [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(.failure("U60 session unavailable")) }
                return
            }
            let number = rawNumber.trimmingCharacters(in: .whitespacesAndNewlines)
            self.lastCallActivityAt = Date()
            self.rebuildClient()
            guard let client = self.client else {
                DispatchQueue.main.async { completion(.failure("U60 not connected")) }; return
            }
            do {
                let result = try await client.dial(number: number)
                self.audioDescriptor = result.descriptor
                self.currentAudioBaseURL = result.baseURL
                self.lastBaseURL = result.baseURL
                self.currentCallDirection = .outgoing
                self.currentCallNumber = number
                self.currentCallStartedAt = self.currentCallStartedAt ?? Date()
                self.lastCallActivityAt = Date()
                if let key = result.descriptor.keyBytes,
                   let host = U60TextCodec.extractHost(from: result.baseURL) {
                    self.audioTransport.start(host: host, port: result.descriptor.port, key: key) { _ in }
                }
                DispatchQueue.main.async { completion(.success(nil)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error.localizedDescription)) }
            }
        }
    }

    nonisolated func answerCall(completion: @escaping (ModemActionResult) -> Void) {
        Task { @MainActor [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(.failure("U60 session unavailable")) }
                return
            }
            self.lastCallActivityAt = Date()
            self.rebuildClient()
            guard let client = self.client else {
                DispatchQueue.main.async { completion(.failure("U60 not connected")) }; return
            }
            do {
                let result = try await client.answer()
                self.audioDescriptor = result.descriptor
                self.currentAudioBaseURL = result.baseURL
                self.lastBaseURL = result.baseURL
                self.currentCallDirection = .incoming
                self.currentCallStartedAt = self.currentCallStartedAt ?? Date()
                self.lastCallActivityAt = Date()
                if let key = result.descriptor.keyBytes,
                   let host = U60TextCodec.extractHost(from: result.baseURL) {
                    self.audioTransport.start(host: host, port: result.descriptor.port, key: key) { _ in }
                }
                DispatchQueue.main.async { completion(.success(nil)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error.localizedDescription)) }
            }
        }
    }

    nonisolated func hangUp(completion: @escaping (ModemActionResult) -> Void) {
        Task { @MainActor [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(.failure("U60 session unavailable")) }
                return
            }
            self.lastCallActivityAt = Date()
            self.rebuildClient()
            do {
                try await self.client?.hangup()
                self.stopAudio()
                DispatchQueue.main.async { completion(.success(nil)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error.localizedDescription)) }
            }
        }
    }

    nonisolated func setCallMuted(_ muted: Bool) {
        // `audioTransport` is a `let` of an `@unchecked Sendable` class whose
        // mute flag is NSLock-protected, so this call is safe from any thread.
        audioTransport.setMuted(muted)
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isMuted = muted
            self.publishCallSnapshot(self.makeCallSnapshot(audioActive: self.audioTransport.isRunning, moduleID: .u60Wireless))
        }
    }

    nonisolated func sendDTMF(_ rawTone: String, completion: @escaping (ModemActionResult) -> Void) {
        let digits = rawTone.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(.failure("U60 session unavailable")) }
                return
            }
            self.rebuildClient()
            guard let client = self.client else {
                DispatchQueue.main.async { completion(.failure("U60 not connected")) }; return
            }
            do {
                try await client.sendDTMF(digits: digits)
                DispatchQueue.main.async { completion(.success(nil)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error.localizedDescription)) }
            }
        }
    }

    nonisolated func sendMessage(to destination: String, body: String, completion: @escaping (SMSMessageSendResult) -> Void) {
        Task { @MainActor [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(.failure("U60 session unavailable", isDeliveryUncertain: false)) }
                return
            }
            self.rebuildClient()
            guard let client = self.client else {
                DispatchQueue.main.async { completion(.failure("U60 not connected", isDeliveryUncertain: false)) }; return
            }
            do {
                try await client.sendSMS(number: destination, message: body)
                DispatchQueue.main.async { completion(.success(nil)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error.localizedDescription, isDeliveryUncertain: false)) }
            }
        }
    }

    nonisolated func deleteMessage(references: [ModemPDUReference], completion: @escaping (ModemActionResult) -> Void) {
        // Pure id extraction on the calling thread; only `Sendable` ids cross
        // into the main-actor task below.
        let ids = references.compactMap { U60ModemSession.u60ID(fromRawPDU: $0.rawPDU) }
        Task { @MainActor [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(.failure("U60 session unavailable")) }
                return
            }
            self.rebuildClient()
            guard let client = self.client else {
                DispatchQueue.main.async { completion(.failure("U60 not connected")) }; return
            }
            guard !ids.isEmpty else {
                DispatchQueue.main.async { completion(.success(nil)) }; return
            }
            do {
                try await client.deleteSMS(ids: ids)
                DispatchQueue.main.async { completion(.success(nil)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error.localizedDescription)) }
            }
        }
    }

    // MARK: extra public API

    /// Mark messages read on the router. Extracts `"U60:<id>"` / `"u60-"` ids.
    func markMessagesRead(_ messages: [SMSMessage]) {
        var ids = Set<String>()
        for message in messages {
            if let id = U60ModemSession.u60ID(fromMessage: message) { ids.insert(id) }
        }
        guard !ids.isEmpty else { return }
        rebuildClient()
        let sorted = ids.sorted()
        Task { @MainActor [weak self] in
            try? await self?.client?.markSMSRead(ids: sorted)
        }
    }

    func setNetworkMode(_ netSelect: String, completion: @escaping (ModemActionResult) -> Void) {
        rebuildClient()
        Task { @MainActor [weak self] in
            guard let client = self?.client else {
                DispatchQueue.main.async { completion(.failure("U60 not connected")) }; return
            }
            do {
                try await client.setNetworkMode(netSelect)
                DispatchQueue.main.async { completion(.success(nil)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error.localizedDescription)) }
            }
        }
    }

    func testConnection(completion: @escaping (Result<U60CellHubPayload, Error>) -> Void) {
        rebuildClient()
        Task { @MainActor [weak self] in
            guard let client = self?.client else {
                DispatchQueue.main.async { completion(.failure(U60APIError.noCandidates)) }; return
            }
            do {
                let result = try await client.fetchCellHub()
                self?.handleCellHub(result.payload, baseURL: result.baseURL)
                DispatchQueue.main.async { completion(.success(result.payload)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    // MARK: id extraction

    /// Pure helpers: `nonisolated` so the nonisolated protocol methods (and
    /// the top-level self-test script) can call them synchronously.
    nonisolated static func u60ID(fromRawPDU rawPDU: String) -> String? {
        let prefix = "U60:"
        if rawPDU.lowercased().hasPrefix(prefix.lowercased()) {
            let id = String(rawPDU.dropFirst(prefix.count))
            return id.isEmpty ? nil : id
        }
        return nil
    }

    nonisolated static func u60ID(fromMessage message: SMSMessage) -> String? {
        var id = message.id
        let modulePrefix = "\(CellularModuleID.u60Wireless.rawValue)|"
        if id.hasPrefix(modulePrefix) { id = String(id.dropFirst(modulePrefix.count)) }
        if id.hasPrefix("u60-") {
            let extracted = String(id.dropFirst(4))
            if !extracted.isEmpty { return extracted }
        }
        // Fall back to modem references.
        for reference in message.modemReferences ?? [] {
            if let extracted = u60ID(fromRawPDU: reference.rawPDU) { return extracted }
        }
        for raw in message.rawPDUs {
            if let extracted = u60ID(fromRawPDU: raw) { return extracted }
        }
        return nil
    }
}
