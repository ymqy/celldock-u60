import Foundation
import Network
import SystemConfiguration
#if canImport(CellDockNetworkIPC)
import CellDockNetworkIPC
#endif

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
        // Intentionally nil: communication-only, never data-eligible, never
        // triggers USB ECM / ADB / NetworkHelper paths.
        snapshot.usbNetMode = nil

        let sim = payload.sim
        snapshot.simState = (sim?.ready == true) ? .ready : .absent
        snapshot.operatorName = resolveOperatorName(sim)
        snapshot.accessTechnology = radioString(payload.radio, key: "network_type")
        snapshot.registrationState = hasService(accessTechnology: snapshot.accessTechnology) ? .registered : .notRegistered
        // Module identity from the router's device-info block, when present.
        if let model = nonEmpty(payload.device?.model_name) {
            snapshot.usbProductName = "\(config.displayName) (\(model))"
        }
        snapshot.firmwareVersion = nonEmpty(payload.device?.firmware_version)
            ?? nonEmpty(payload.device?.integrate_version)
        snapshot.smsServiceCenter = nonEmpty(sim?.smsc)
        snapshot.voiceCapability = .supported(backend: .u60UDPBridge, verified: true)
        let imsRegistered = payload.ims?.registered == true
        let imsChecked = (payload.ims?.checked_at ?? 0) > 0
        if imsRegistered {
            snapshot.voiceRegistrationState = .registered
            snapshot.volteSessionAvailable = true
            snapshot.imsBearerActive = true
            snapshot.imsMode = 1
        } else if !imsChecked {
            // The router has not probed IMS yet: mirror the CS registration
            // and leave the IMS-derived switches unknown rather than wrong.
            snapshot.voiceRegistrationState = snapshot.registrationState
            snapshot.volteSessionAvailable = nil
            snapshot.imsBearerActive = nil
            snapshot.imsMode = nil
        } else {
            snapshot.voiceRegistrationState = snapshot.registrationState
            snapshot.volteSessionAvailable = false
            snapshot.imsBearerActive = false
            snapshot.imsMode = (payload.ims?.service_enabled == true) ? 1 : 0
        }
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
            // ZTE `zte_libwms`: "0" = incoming read, "1" = incoming unread,
            // "2" = outgoing sent, "3" = outgoing draft / unread outbox.
            let direction: SMSDirection = (item.tag == "2" || item.tag == "3") ? .outgoing : .incoming
            let isRead = (direction == .outgoing) || (item.tag != "1")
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
                isRead: isRead,
                readAt: isRead ? timestamp : nil,
                firstSeenAt: timestamp,
                direction: direction,
                deliveryState: nil,
                deliveryDetail: nil,
                simSlot: nil
            )
        }
    }

    // MARK: helpers

    static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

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

/// Weak trampoline retained as the `SCDynamicStore` refCon through the
/// `SCDynamicStoreContext` retain/release hooks: the store owns exactly one
/// `Unmanaged` reference, the callout only ever dereferences through the weak
/// `session`, so there is zero use-after-free risk once the session is gone.
private final class U60NetworkObserverBox: CustomStringConvertible {
    weak var session: U60ModemSession?

    init(session: U60ModemSession) {
        self.session = session
    }

    var description: String { "U60NetworkObserverBox(live: \(session != nil))" }
}

@MainActor
final class U60ModemSession: CellularModemSessionProtocol {
    // Callbacks always dispatched on `.main`.
    var onSnapshot: ((ModemSnapshot) -> Void)?
    var onMessages: (([SMSMessage], Bool) -> Void)?
    var onCallSnapshot: ((CallSnapshot) -> Void)?
    var onRadioNetSelect: ((String?) -> Void)?
    var onLastError: ((String?) -> Void)?
    /// Router cellular-data status, published on `.main` with every poll.
    var onNetworkStatus: ((CellularNetworkStatus) -> Void)?
    /// Router WAN throughput (rx/tx speeds reported by zte-agent).
    var onRouterThroughput: ((NetworkThroughput?) -> Void)?
    /// Whether the router's cellular WAN link is up (`up` or `ipv6_up`).
    var onRouterWANUp: ((Bool?) -> Void)?
    /// Supplies the user's current data-network mode for `.u60Wireless` so
    /// `makeStatus` can reflect it without an `AppState` back-reference.
    var currentModeProvider: (() -> CellularNetworkMode)?
    /// Whether the UI consuming these callbacks is currently visible/active.
    /// Wired by `AppState`; `nil` (tests, no wiring) is treated as active so
    /// publish cadence and poll intervals keep the foreground behavior.
    var isUIActiveProvider: (() -> Bool)?

    /// Test seam: URLSession configuration injected into the internally built
    /// `U60APIClient` (production leaves this nil → ephemeral configuration).
    var clientSessionConfigurationOverride: URLSessionConfiguration?

    private let configStore: U60ConfigStore
    private var client: U60APIClient?
    /// Fingerprint of the `(candidates, password, isEnabled)` triple the
    /// current `client` was built from. Reusing the client keeps the Bearer
    /// token, connection pool and `activeBaseURL` alive across polls.
    private var clientConfigSignature: String?
    /// Lock-guarded internally (`NSLock`) and `@unchecked Sendable`; safe to
    /// touch from nonisolated protocol witnesses (e.g. `setCallMuted`).
    private let audioTransport = U60UDPAudioTransport()

    private var pollTask: Task<Void, Never>?
    private var pollSleepTask: Task<Void, Never>?
    private var started = false
    private var lastBaseURL: URL?

    // MARK: real-time system network monitoring
    //
    // `NWPathMonitor` + `SCDynamicStore` wake the poll loop the instant the
    // Mac switches Wi‑Fi SSIDs / IPs / links, instead of waiting for the next
    // scheduled poll to notice the router is gone. Only active in production
    // (`clientSessionConfigurationOverride == nil`); tests drive
    // `handleSystemNetworkChange(lanOverride:)` directly.
    private let networkWatchQueue = DispatchQueue(label: "app.celldock.u60.netwatch")
    private var pathMonitor: NWPathMonitor?
    private var dynamicStore: SCDynamicStore?
    private var networkChangeDebounceTask: Task<Void, Never>?

    // MARK: reachability / reconnect state
    private var consecutivePollFailures = 0
    private var pendingNetworkChangeProbe = false
    private var lastConnectedNetworkSignature: String?
    /// Bumped whenever an in-flight `fetchCellHub` result must be discarded
    /// (network change, lifecycle reset) so stale polls never resurrect the
    /// just-cleared disconnected state.
    private var pollGeneration: UInt64 = 0

    /// 60s-TTL cache for `U60NetworkBridge.resolveLocalInterface(endpointURL:)`
    /// (walks system configuration off the main actor; refreshed immediately on network changes).
    private var cachedLocalInterface: (baseURL: URL, snapshot: U60LocalInterfaceSnapshot, timestamp: Date)?

    // Last-published values for publish deduplication (see the `publish*`
    // helpers). The `hasPublished*` flags distinguish "never published" from
    // a legitimately published `nil`.
    private var lastPublishedSnapshot: ModemSnapshot?
    private var lastPublishedCallSnapshot: CallSnapshot?
    private var hasPublishedRadioNetSelect = false
    private var lastPublishedRadioNetSelect: String?
    private var hasPublishedLastError = false
    private var lastPublishedLastError: String?
    private var lastPublishedNetworkStatus: CellularNetworkStatus?
    private var hasPublishedRouterThroughput = false
    private var lastPublishedRouterThroughput: NetworkThroughput?
    private var hasPublishedRouterWANUp = false
    private var lastPublishedRouterWANUp: Bool?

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
    private var hasReceivedRemoteAudio = false
    private var isMuted = false
    private var lastCallSeq: UInt64?

    /// After a local dial, the router's `calls` list lags behind; keep showing
    /// the optimistic `.dialing` state until the line appears or the grace
    /// window expires.
    private var dialingGraceUntil: Date = .distantPast
    private var isSyncingSMS = false

    /// After a local hang-up, stale `cell-hub` snapshots in flight (or a line
    /// still `releasing`) must not bounce the call UI back open.
    private var hangupSuppressUntil: Date = .distantPast
    /// Whether the locally hung-up call was still ringing `.incoming` (if so,
    /// keep suppressing incoming lines during `hangupSuppressUntil` so the
    /// rejected call does not flash back open while AT+CHUP settles).
    private var hungUpIncomingCall = false
    /// Monotonic counter incremented on every dial / answer / hangUp so stale
    /// in-flight async bridge starts or stops never affect a newer call.
    private var callActionGeneration: UInt64 = 0
    /// Prevents overlapping `startAudioBridge()` requests across rapid polls.
    private var isStartingAudioBridge = false
    /// After a local answer, keep showing `.active` while the router's line
    /// state catches up from `incoming`/`waiting`.
    private var answeredGraceUntil: Date = .distantPast
    /// In-flight `POST /api/voice/hangup`: a rapid redial awaits this task so
    /// `ATD…;` never races the still-running `AT+CHUP` on the modem.
    private var inFlightHangupTask: Task<Void, Never>?
    /// Monotonic id for `inFlightHangupTask` so a newer hang-up is never
    /// cleared by an older task's completion.
    private var hangupSequence: UInt64 = 0
    /// `POST /api/voice/dial` returned 200: the router accepted the call even
    /// though its `calls` list has not surfaced it yet.
    private var dialConfirmedOnRouter = false
    /// `call_seq` observed right when the dial HTTP succeeded; a newer seq
    /// with an empty `calls` list means the carrier already rejected/ended
    /// the call, so the dialing grace window must disarm immediately.
    private var postDialBaselineSeq: UInt64?

    init(configStore: U60ConfigStore) {
        self.configStore = configStore
        audioTransport.onRemoteAudioDetected = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleRemoteAudioDetected()
            }
        }
    }

    // MARK: lifecycle

    func start() {
        guard !started else { return }
        started = true
        rebuildClient()
        if clientSessionConfigurationOverride == nil {
            startNetworkObserver()
        }
        pollTask = Task { @MainActor [weak self] in
            await self?.pollLoop()
        }
    }

    func stop() {
        started = false
        pollTask?.cancel()
        pollTask = nil
        stopNetworkObserver()
        consecutivePollFailures = 0
        pendingNetworkChangeProbe = false
        lastConnectedNetworkSignature = nil
        pollGeneration &+= 1
        dialConfirmedOnRouter = false
        postDialBaselineSeq = nil
        resetPublishedCaches()
        audioTransport.stop { }
        Task { [weak self] in await self?.stopAudioBridgeQuietly() }
        publishCall(idle: true)
        onNetworkStatus?(CellularNetworkStatus())
        onRouterThroughput?(nil)
        onRouterWANUp?(nil)
        tearDownClient()
    }

    /// Configuration or password changed: drop the interface cache and the
    /// publish dedup caches, rebuild the client, and wake the poll loop so
    /// the next cycle republishes every callback with fresh values.
    func reconfigure() {
        resetPublishedCaches()
        consecutivePollFailures = 0
        pendingNetworkChangeProbe = false
        lastConnectedNetworkSignature = nil
        pollGeneration &+= 1
        rebuildClient()
        if started {
            wakePollLoop()
        }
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
            self.stopNetworkObserver()
            self.consecutivePollFailures = 0
            self.pendingNetworkChangeProbe = false
            self.lastConnectedNetworkSignature = nil
            self.pollGeneration &+= 1
            self.dialConfirmedOnRouter = false
            self.postDialBaselineSeq = nil
            self.onNetworkStatus?(CellularNetworkStatus())
            self.onRouterThroughput?(nil)
            self.onRouterWANUp?(nil)
            self.tearDownClient()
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

    /// Safety net: the `SCDynamicStore` callout fires on `networkWatchQueue`
    /// and the `NWPathMonitor` keeps a runloop source alive, so both must be
    /// torn down even if `stop()` / `shutdown()` were never called. Stored
    /// properties are safe to touch from `deinit`; only the C teardown calls
    /// are made here (no main-actor-isolated method invocations).
    deinit {
        pathMonitor?.cancel()
        if let store = dynamicStore {
            SCDynamicStoreSetDispatchQueue(store, nil)
        }
    }

    // Protocol requirement: nonisolated, hops to the main actor for state.
    nonisolated func refresh() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.cachedLocalInterface = nil
            self.rebuildClient()
            await self.pollOnce(forceSMS: true)
        }
    }

    // MARK: configuration

    private func tearDownClient() {
        let oldClient = client
        client = nil
        clientConfigSignature = nil
        if let oldClient {
            Task { await oldClient.invalidate() }
        }
    }

    private func rebuildClient() {
        tearDownClient()
        let config = configStore.config
        let candidates = config.candidateBaseURLs()
        let password = U60Keychain.loadPassword()
        client = U60APIClient(
            candidatesProvider: { candidates },
            passwordProvider: { password },
            sessionConfiguration: clientSessionConfigurationOverride
        )
        clientConfigSignature = Self.clientSignature(
            candidates: candidates, password: password, isEnabled: config.isEnabled
        )
    }

    /// Returns the existing client when the configuration is unchanged, so
    /// the Bearer token and the active endpoint survive every poll. Only a
    /// real `(candidates, password, isEnabled)` change rebuilds it.
    private func ensureClient() -> U60APIClient? {
        let config = configStore.config
        let candidates = config.candidateBaseURLs()
        let password = U60Keychain.loadPassword()
        let signature = Self.clientSignature(
            candidates: candidates, password: password, isEnabled: config.isEnabled
        )
        if let client, signature == clientConfigSignature {
            return client
        }
        tearDownClient()
        let rebuilt = U60APIClient(
            candidatesProvider: { candidates },
            passwordProvider: { password },
            sessionConfiguration: clientSessionConfigurationOverride
        )
        client = rebuilt
        clientConfigSignature = signature
        return rebuilt
    }

    /// The password is folded in as length + hash so its plaintext is not
    /// duplicated into another long-lived string.
    private static func clientSignature(candidates: [URL], password: String, isEnabled: Bool) -> String {
        let urls = candidates.map(\.absoluteString).joined(separator: ",")
        return "\(isEnabled)|\(urls)|\(password.count):\(password.hashValue)"
    }

    // MARK: polling

    private var isInCall: Bool { currentCallPhase != .idle }

    private var inFastPollWindow: Bool {
        if isInCall { return true }
        return Date().timeIntervalSince(lastCallActivityAt) < 15
    }

    private func pollLoop() async {
        while !Task.isCancelled {
            // Fast window during/just after calls; foreground cadence while
            // any consuming UI is visible (or unwired, e.g. tests); a slow
            // 1.5s idle poll only when explicitly backgrounded with no call.
            // A network-change probe polls at 50ms; a settled disconnected
            // session polls at a lightweight 0.9s (an `NWPathMonitor` /
            // `SCDynamicStore` notification or `refresh()` wakes it in 0ms
            // when the user switches back to the U60 network).
            let interval: TimeInterval
            if pendingNetworkChangeProbe {
                interval = 0.05
            } else if inFastPollWindow {
                interval = 0.25
            } else if lastPublishedSnapshot?.state == .disconnected && consecutivePollFailures >= 2 {
                interval = 0.9
            } else if isUIActiveProvider?() ?? true {
                interval = 0.45
            } else {
                interval = 1.5
            }
            let smsInterval = 6.0
            let forceSMS = Date().timeIntervalSince(lastSMSSyncAt) >= smsInterval
            await pollOnce(forceSMS: forceSMS)
            if !started { break }
            // Sleep as a cancellable child task so `wakePollLoop()` (dial,
            // answer, hang-up, send) can shorten the wait to near zero.
            let sleepTask: Task<Void, Never> = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
            pollSleepTask = sleepTask
            await sleepTask.value
            // `wakePollLoop()` may already have cleared (and cancelled) it;
            // only this loop assigns, and it is suspended until here.
            pollSleepTask = nil
        }
    }

    private func wakePollLoop() {
        pollSleepTask?.cancel()
        pollSleepTask = nil
    }

    /// Wakes an idle/background sleep when a window or panel becomes visible
    /// on screen so foreground cadence resumes immediately without dropping caches.
    func wakeForVisibleUI() {
        guard started else { return }
        wakePollLoop()
    }

    // MARK: system network observation

    private func startNetworkObserver() {
        guard pathMonitor == nil else { return }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleNetworkObserverNotification()
            }
        }
        monitor.start(queue: networkWatchQueue)
        pathMonitor = monitor

        let box = U60NetworkObserverBox(session: self)
        let callout: SCDynamicStoreCallBack = { _, _, info in
            guard let info else { return }
            let observed = Unmanaged<U60NetworkObserverBox>.fromOpaque(info).takeUnretainedValue()
            guard let session = observed.session else { return }
            Task { @MainActor [weak session] in
                session?.handleNetworkObserverNotification()
            }
        }
        let notificationKeys = [
            "State:/Network/Global/IPv4",
            "State:/Network/Global/IPv6"
        ]
        let notificationPatterns = [
            "State:/Network/Interface/.*/IPv4",
            "State:/Network/Interface/.*/IPv6",
            "State:/Network/Interface/.*/Link",
            "State:/Network/Interface/.*/AirPort"
        ]
        // `SCDynamicStoreCreate` retains `context.info` via `retain` and
        // balances every internal retain through `release`, so `box` stays
        // safely memory-managed with zero leak or double-release risk.
        let store: SCDynamicStore? = withExtendedLifetime(box) {
            var context = SCDynamicStoreContext(
                version: 0,
                info: Unmanaged.passUnretained(box).toOpaque(),
                retain: { pointer in
                    UnsafeRawPointer(
                        Unmanaged<U60NetworkObserverBox>.fromOpaque(pointer).retain().toOpaque()
                    )
                },
                release: { pointer in
                    Unmanaged<U60NetworkObserverBox>.fromOpaque(pointer).release()
                },
                copyDescription: { pointer in
                    let observed = Unmanaged<U60NetworkObserverBox>.fromOpaque(pointer).takeUnretainedValue()
                    return Unmanaged.passRetained("\(observed)" as CFString)
                }
            )
            return SCDynamicStoreCreate(
                nil,
                "app.celldock.u60.netwatch" as CFString,
                callout,
                &context
            )
        }
        if let store {
            SCDynamicStoreSetNotificationKeys(
                store,
                notificationKeys as CFArray,
                notificationPatterns as CFArray
            )
            SCDynamicStoreSetDispatchQueue(store, networkWatchQueue)
            dynamicStore = store
        }
    }

    private func stopNetworkObserver() {
        pathMonitor?.cancel()
        pathMonitor = nil
        if let store = dynamicStore {
            SCDynamicStoreSetDispatchQueue(store, nil)
            // Dropping the last Swift reference deallocates the store, which
            // runs the context `release` on the retained box exactly once.
            dynamicStore = nil
        }
        networkChangeDebounceTask?.cancel()
        networkChangeDebounceTask = nil
    }

    /// Fires on `.main` from `NWPathMonitor` / `SCDynamicStore` notifications.
    /// A vanished physical LAN transitions the UI instantly (0ms); any other
    /// change is coalesced through a cancellable 60ms debounce so a burst of
    /// interface notifications triggers a single fast probe.
    private func handleNetworkObserverNotification() {
        guard started, clientSessionConfigurationOverride == nil else { return }
        let net = U60NetworkBridge.activePhysicalNetworkSignature()
        if !net.hasUsableLANInterface {
            networkChangeDebounceTask?.cancel()
            networkChangeDebounceTask = nil
            handleSystemNetworkChange(lanOverride: net)
            return
        }
        guard networkChangeDebounceTask == nil else { return }
        networkChangeDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.networkChangeDebounceTask = nil
            self.handleSystemNetworkChange()
        }
    }

    /// Immediate disconnect / fast-reconnect entry point for real system
    /// network changes (Wi‑Fi SSID/IP/link switches, VPN, sleep/wake).
    /// `lanOverride` lets tests inject a deterministic interface state.
    @MainActor func handleSystemNetworkChange(
        lanOverride: (hasUsableLANInterface: Bool, signature: String)? = nil
    ) {
        guard started, configStore.config.isEnabled else { return }
        cachedLocalInterface = nil
        let net = lanOverride ?? U60NetworkBridge.activePhysicalNetworkSignature()
        if !net.hasUsableLANInterface && configStore.config.endpointMode != .custom {
            // No usable LAN at all and the endpoint is not a user-pinned
            // custom URL: the router is definitively unreachable. Flip the UI
            // to disconnected synchronously (0ms) and arm fast reconnect.
            pendingNetworkChangeProbe = true
            pollGeneration &+= 1
            markDisconnected()
            rebuildClient()
            wakePollLoop()
            return
        }
        if net.signature != lastConnectedNetworkSignature {
            // Same-looking connectivity on a different network (SSID / IP
            // change): rebuild the client so hung requests on the old Wi‑Fi
            // IP cancel immediately, then probe at fast-probe cadence.
            pendingNetworkChangeProbe = true
            pollGeneration &+= 1
            rebuildClient()
            wakePollLoop()
        }
    }

    /// Synchronous "the router is gone" transition: clears every connected-
    /// state field and republishes empty snapshots so the UI stops claiming
    /// `已就绪 · 数据可用` while the poll loop retries in the background.
    private func markDisconnected() {
        consecutivePollFailures = max(consecutivePollFailures, 1)
        lastBaseURL = nil
        cachedLocalInterface = nil
        lastConnectedNetworkSignature = nil
        // Keep `hasCompletedInitialSMSSync` intact: reconnecting re-syncs SMS
        // without re-alerting messages that were already surfaced.
        lastSMSSyncAt = .distantPast
        dialingGraceUntil = .distantPast
        answeredGraceUntil = .distantPast
        dialConfirmedOnRouter = false
        postDialBaselineSeq = nil
        currentCallPhase = .idle
        currentCallNumber = nil
        currentCallDirection = nil
        currentCallStartedAt = nil
        audioDescriptor = nil
        currentAudioBaseURL = nil
        hasReceivedRemoteAudio = false
        audioTransport.stop { }
        publishSnapshot(ModemSnapshot())
        publishCall(idle: true)
        publishRadioNetSelect(nil)
        publishRouterWANUp(nil)
        publishRouterThroughput(nil)
        publishNetworkStatus(CellularNetworkStatus())
    }

    private func pollOnce(forceSMS: Bool) async {
        guard started else { return }
        guard configStore.config.isEnabled else { return }
        guard let client = ensureClient() else { return }
        let generation = pollGeneration
        let isFastProbe = pendingNetworkChangeProbe
        let hubTimeout: TimeInterval = isFastProbe ? 0.75 : 1.8
        var wasDisconnected = false
        do {
            let result = try await client.fetchCellHub(timeout: hubTimeout)
            guard pollGeneration == generation else { return }
            let localInterface = await resolvedLocalInterface(for: result.baseURL)
            guard pollGeneration == generation else { return }
            wasDisconnected = lastPublishedSnapshot?.isConnected != true
            consecutivePollFailures = 0
            pendingNetworkChangeProbe = false
            lastConnectedNetworkSignature = U60NetworkBridge.activePhysicalNetworkSignature().signature
            lastBaseURL = result.baseURL
            handleCellHub(result.payload, baseURL: result.baseURL, localInterface: localInterface)
            publishLastError(nil)
        } catch {
            // A network change happened while this request was in flight:
            // its failure says nothing about the new network, so discard it
            // without touching the failure counters or SMS state.
            if pollGeneration != generation { return }
            consecutivePollFailures += 1
            // A probe right after a detected network change fails fast: one
            // error is enough to declare the old endpoint gone. Steady-state
            // polling tolerates a single transient error before disconnecting.
            let failureThreshold = isFastProbe ? 1 : 2
            if consecutivePollFailures >= failureThreshold {
                pendingNetworkChangeProbe = false
                markDisconnected()
            }
            publishLastError(error.localizedDescription)
            return
        }
        if (forceSMS || wasDisconnected) && !isSyncingSMS {
            // Never delay the next call poll behind the (slower) SMS list:
            // sync concurrently with an in-flight guard.
            isSyncingSMS = true
            Task { @MainActor [weak self] in
                guard let self, self.started else {
                    self?.isSyncingSMS = false
                    return
                }
                await self.syncSMS(client: client)
                self.isSyncingSMS = false
            }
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

    /// `U60NetworkBridge.resolveLocalInterface(endpointURL:)` with a 60s
    /// steady-state TTL (`NWPathMonitor` + `SCDynamicStore` clear
    /// `cachedLocalInterface` in 0ms on any real network change), executed
    /// off `@MainActor` so `SystemConfiguration` / `IOKit` queries never
    /// block main-thread UI frames.
    private func resolvedLocalInterface(for baseURL: URL) async -> U60LocalInterfaceSnapshot {
        if let cached = cachedLocalInterface,
           cached.baseURL == baseURL,
           Date().timeIntervalSince(cached.timestamp) < 60.0 {
            return cached.snapshot
        }
        let cacheGeneration = pollGeneration
        let snapshot = await Task.detached(priority: .utility) {
            U60NetworkBridge.resolveLocalInterface(endpointURL: baseURL)
        }.value
        if pollGeneration == cacheGeneration {
            cachedLocalInterface = (baseURL: baseURL, snapshot: snapshot, timestamp: Date())
        }
        return snapshot
    }

    private func handleCellHub(
        _ payload: U60CellHubPayload,
        baseURL: URL,
        localInterface: U60LocalInterfaceSnapshot
    ) {
        let config = configStore.config
        let snapshot = U60SnapshotMapper.makeModemSnapshot(from: payload, baseURL: baseURL, config: config)
        publishSnapshot(snapshot)

        let netSelect = U60SnapshotMapper.radioString(payload.radio, key: "net_select")
        publishRadioNetSelect(netSelect)

        // Cellular data status derived from the router WAN + the local route.
        let mode = currentModeProvider?() ?? .standby
        publishRouterWANUp(payload.wan.map { ($0.up == true) || ($0.ipv6_up == true) })
        publishNetworkStatus(
            U60NetworkBridge.makeStatus(
                mode: mode,
                wan: payload.wan,
                localInterface: localInterface
            )
        )
        // The menu bar network speed uses `NetworkInterfaceCounterReader`
        // (BSD counters), not `u60RouterThroughput`, so the fluctuating
        // zte-agent throughput only matters while a consuming UI is visible.
        let isUIActive = isUIActiveProvider?() ?? true
        if isUIActive {
            if let rx = payload.wan?.rx_speed, let tx = payload.wan?.tx_speed {
                publishRouterThroughput(NetworkThroughput(
                    downloadBytesPerSecond: max(0, rx),
                    uploadBytesPerSecond: max(0, tx)
                ))
            } else {
                publishRouterThroughput(nil)
            }
        }

        // Calls.
        let calls = payload.calls ?? []
        if let seq = payload.call_seq {
            if lastCallSeq != nil, seq != lastCallSeq { lastCallActivityAt = Date() }
            lastCallSeq = seq
        }
        updateCallState(calls: calls, baseURL: baseURL, payload: payload)
    }

    private func updateCallState(calls: [U60VoiceCallItem], baseURL: URL, payload: U60CellHubPayload) {
        var calls = calls
        if Date() < hangupSuppressUntil {
            // Keep suppressing stale in-flight polls and post-CHUP `releasing`/lingering
            // call entries for the full suppression window; only let a brand-new
            // incoming call ring through if no call was incoming when we hung up.
            calls = calls.filter { item in
                let phase = U60SnapshotMapper.makeCallPhase(from: item.state)
                return phase == .incoming && !hungUpIncomingCall
            }
        }
        if currentCallPhase == .idle {
            // A stray `releasing` line from baseband teardown never opens the call UI from idle.
            calls = calls.filter { U60SnapshotMapper.makeCallPhase(from: $0.state) != .ending }
        }
        // Pick the most relevant call.
        let sorted = calls.sorted { $0.index < $1.index }
        let activeCall = sorted.first { U60SnapshotMapper.makeCallPhase(from: $0.state) != .idle } ?? sorted.first

        if activeCall == nil {
            if dialConfirmedOnRouter,
               let baseline = postDialBaselineSeq,
               let seq = payload.call_seq,
               seq != baseline {
                // The router bumped `call_seq` but shows no call: the carrier
                // rejected/ended our just-accepted dial; drop the optimistic
                // state now instead of stalling `.dialing` for the full window.
                dialingGraceUntil = .distantPast
            }
            if Date() < dialingGraceUntil,
               currentCallPhase == .dialing || currentCallPhase == .alerting {
                // The router has not registered our outgoing call yet; keep the
                // optimistic dialing state instead of flickering back to idle.
                return
            }
            dialConfirmedOnRouter = false
            postDialBaselineSeq = nil
        } else {
            dialingGraceUntil = .distantPast
            dialConfirmedOnRouter = false
            postDialBaselineSeq = nil
        }

        let previousPhase = currentCallPhase
        if let activeCall {
            var phase = U60SnapshotMapper.makeCallPhase(from: activeCall.state)
            if phase == .active {
                answeredGraceUntil = .distantPast
            } else if phase == .incoming, Date() < answeredGraceUntil {
                // We answered locally; keep `.active` until the router's
                // line state catches up from `incoming`/`waiting`.
                phase = .active
            }
            currentCallPhase = phase
            currentCallNumber = activeCall.number ?? currentCallNumber
            switch activeCall.direction.lowercased() {
            case "mo": currentCallDirection = .outgoing
            case "mt": currentCallDirection = .incoming
            default: break
            }
            // The call timer only starts once the call is truly active; a
            // dialing / alerting / ringing call must not tick yet.
            if currentCallStartedAt == nil, phase == .active { currentCallStartedAt = Date() }
        } else {
            currentCallPhase = .idle
            currentCallNumber = nil
            currentCallDirection = nil
            currentCallStartedAt = nil
            hasReceivedRemoteAudio = false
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
        snapshot.hasRemoteAudio = hasReceivedRemoteAudio
        snapshot.muted = isMuted
        snapshot.startedAt = currentCallStartedAt
        return snapshot
    }

    private func handleRemoteAudioDetected() {
        guard currentCallPhase == .dialing || currentCallPhase == .alerting || currentCallPhase == .active else {
            return
        }
        guard !hasReceivedRemoteAudio else { return }
        hasReceivedRemoteAudio = true
        publishCallSnapshot(makeCallSnapshot(audioActive: audioTransport.isRunning, moduleID: .u60Wireless))
    }

    // MARK: audio

    private func maybeStartAudio(baseURL: URL, payload: U60CellHubPayload) {
        let targetURL = currentAudioBaseURL ?? baseURL
        guard let host = U60TextCodec.extractHost(from: targetURL) else { return }

        if payload.audio?.running == true,
           let keyHex = payload.audio?.key,
           let keyBytes = U60AudioDescriptor.parseHex16(keyHex) {
            let port = payload.audio?.port ?? audioDescriptor?.port ?? 9091
            if audioTransport.matchesActiveSession(host: host, port: port, key: keyBytes) {
                return
            }
            let descriptor = U60AudioDescriptor(
                port: port,
                key: keyHex,
                codec: "pcmu",
                sample_rate: 8000,
                frame_ms: 20
            )
            audioDescriptor = descriptor
            currentAudioBaseURL = targetURL
            startAudioTransport(descriptor: descriptor, baseURL: targetURL)
            return
        }

        if payload.audio?.running == false {
            if audioTransport.isRunning {
                audioTransport.stop { }
                audioDescriptor = nil
            }
        } else if audioTransport.isRunning {
            return
        }

        if payload.audio == nil,
           let descriptor = audioDescriptor,
           descriptor.keyBytes != nil {
            startAudioTransport(descriptor: descriptor, baseURL: targetURL)
            return
        }

        guard !isStartingAudioBridge else { return }
        isStartingAudioBridge = true
        let generation = callActionGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isStartingAudioBridge = false }
            guard let started = try? await self.client?.startAudioBridge(),
                  self.callActionGeneration == generation,
                  self.currentCallPhase == .active else {
                return
            }
            self.audioDescriptor = started.descriptor
            self.currentAudioBaseURL = started.baseURL
            self.startAudioTransport(descriptor: started.descriptor, baseURL: started.baseURL)
        }
    }

    /// Starts the UDP audio transport for `descriptor` against `baseURL` and
    /// republishes the call snapshot once engine startup completes so
    /// `audioActive` updates promptly without waiting for the next poll.
    private func startAudioTransport(descriptor: U60AudioDescriptor, baseURL: URL) {
        guard let key = descriptor.keyBytes,
              let host = U60TextCodec.extractHost(from: baseURL) else { return }
        audioTransport.start(host: host, port: descriptor.port, key: key) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.started else { return }
                self.publishCallSnapshot(
                    self.makeCallSnapshot(audioActive: self.audioTransport.isRunning, moduleID: .u60Wireless)
                )
            }
        }
    }

    private func stopAudio(sendRemoteStop: Bool = true) {
        audioTransport.stop { }
        audioDescriptor = nil
        currentAudioBaseURL = nil
        hasReceivedRemoteAudio = false
        publishCallSnapshot(makeCallSnapshot(audioActive: false, moduleID: .u60Wireless))
        if sendRemoteStop {
            let generation = callActionGeneration
            Task { @MainActor [weak self] in
                guard let self,
                      self.callActionGeneration == generation,
                      self.currentCallPhase == .idle else {
                    return
                }
                await self.stopAudioBridgeQuietly()
            }
        }
    }

    private func stopAudioBridgeQuietly() async {
        try? await client?.stopAudioBridge()
    }

    // MARK: publishing
    //
    // Every `publish*` helper skips the `.main` dispatch when the value is
    // identical to the last published one: the 0.25–1.5s poll loop would
    // otherwise flood the main queue with unchanged payloads.
    // `resetPublishedCaches()` forces the next publish through after
    // lifecycle or configuration changes.

    private func resetPublishedCaches() {
        lastPublishedSnapshot = nil
        lastPublishedCallSnapshot = nil
        hasPublishedRadioNetSelect = false
        lastPublishedRadioNetSelect = nil
        hasPublishedLastError = false
        lastPublishedLastError = nil
        lastPublishedNetworkStatus = nil
        hasPublishedRouterThroughput = false
        lastPublishedRouterThroughput = nil
        hasPublishedRouterWANUp = false
        lastPublishedRouterWANUp = nil
        cachedLocalInterface = nil
    }

    private func publishSnapshot(_ snapshot: ModemSnapshot) {
        if snapshot == lastPublishedSnapshot { return }
        lastPublishedSnapshot = snapshot
        let callback = onSnapshot
        DispatchQueue.main.async { callback?(snapshot) }
    }

    private func publishMessages(_ messages: [SMSMessage], isInitialSync: Bool) {
        let callback = onMessages
        DispatchQueue.main.async { callback?(messages, isInitialSync) }
    }

    private func publishCallSnapshot(_ snapshot: CallSnapshot) {
        if snapshot == lastPublishedCallSnapshot { return }
        lastPublishedCallSnapshot = snapshot
        let callback = onCallSnapshot
        DispatchQueue.main.async { callback?(snapshot) }
    }

    private func publishCall(idle: Bool) {
        if idle { currentCallPhase = .idle }
        publishCallSnapshot(makeCallSnapshot(audioActive: audioTransport.isRunning, moduleID: .u60Wireless))
    }

    private func publishRadioNetSelect(_ value: String?) {
        if hasPublishedRadioNetSelect, value == lastPublishedRadioNetSelect { return }
        hasPublishedRadioNetSelect = true
        lastPublishedRadioNetSelect = value
        let callback = onRadioNetSelect
        DispatchQueue.main.async { callback?(value) }
    }

    private func publishLastError(_ message: String?) {
        if hasPublishedLastError, message == lastPublishedLastError { return }
        hasPublishedLastError = true
        lastPublishedLastError = message
        let callback = onLastError
        DispatchQueue.main.async { callback?(message) }
    }

    private func publishNetworkStatus(_ status: CellularNetworkStatus) {
        if status == lastPublishedNetworkStatus { return }
        lastPublishedNetworkStatus = status
        let callback = onNetworkStatus
        DispatchQueue.main.async { callback?(status) }
    }

    private func publishRouterThroughput(_ throughput: NetworkThroughput?) {
        if hasPublishedRouterThroughput, throughput == lastPublishedRouterThroughput { return }
        hasPublishedRouterThroughput = true
        lastPublishedRouterThroughput = throughput
        let callback = onRouterThroughput
        DispatchQueue.main.async { callback?(throughput) }
    }

    private func publishRouterWANUp(_ isUp: Bool?) {
        if hasPublishedRouterWANUp, isUp == lastPublishedRouterWANUp { return }
        hasPublishedRouterWANUp = true
        lastPublishedRouterWANUp = isUp
        let callback = onRouterWANUp
        DispatchQueue.main.async { callback?(isUp) }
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
            _ = self.ensureClient()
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
            guard let client = self.ensureClient() else {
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
            guard !number.isEmpty else {
                DispatchQueue.main.async { completion(.failure("号码为空")) }
                return
            }
            guard let client = self.ensureClient() else {
                DispatchQueue.main.async { completion(.failure("U60 not connected")) }; return
            }
            // 0ms instant dial UI: flip to `.dialing` synchronously before
            // any network round-trip; roll back below if the request fails.
            self.callActionGeneration &+= 1
            let generation = self.callActionGeneration
            self.hangupSuppressUntil = .distantPast
            self.hungUpIncomingCall = false
            self.answeredGraceUntil = .distantPast
            self.dialConfirmedOnRouter = false
            self.postDialBaselineSeq = nil
            self.dialingGraceUntil = Date().addingTimeInterval(6.0)
            self.lastCallActivityAt = Date()
            self.currentCallPhase = .dialing
            self.currentCallDirection = .outgoing
            self.currentCallNumber = number
            self.currentCallStartedAt = nil
            self.hasReceivedRemoteAudio = false
            self.publishCallSnapshot(self.makeCallSnapshot(audioActive: false, moduleID: .u60Wireless))
            self.wakePollLoop()
            // A still-in-flight hang-up must finish first: never let
            // `ATD…;` race `AT+CHUP` on the modem.
            if let pendingHangup = self.inFlightHangupTask {
                await pendingHangup.value
            }
            guard self.callActionGeneration == generation else {
                DispatchQueue.main.async { completion(.success(nil)) }
                return
            }
            do {
                let result = try await client.dial(number: number)
                guard self.callActionGeneration == generation else {
                    DispatchQueue.main.async { completion(.success(nil)) }
                    return
                }
                // The router accepted the dial: remember the pre-call `call_seq`
                // so `updateCallState` can detect a fast carrier reject (a newer
                // seq with an empty `calls` list) and clamp the optimistic
                // `.dialing` window to well under the 6s fallback.
                self.dialConfirmedOnRouter = true
                self.postDialBaselineSeq = self.lastCallSeq
                self.dialingGraceUntil = min(self.dialingGraceUntil, Date().addingTimeInterval(0.8))
                self.audioDescriptor = result.descriptor
                self.currentAudioBaseURL = result.baseURL
                self.lastBaseURL = result.baseURL
                self.lastCallActivityAt = Date()
                // Keep `currentCallStartedAt` nil while `.dialing`; the timer
                // starts only once `updateCallState` observes `.active`.
                self.startAudioTransport(descriptor: result.descriptor, baseURL: result.baseURL)
                self.wakePollLoop()
                DispatchQueue.main.async { completion(.success(nil)) }
            } catch {
                if self.callActionGeneration == generation {
                    self.dialingGraceUntil = .distantPast
                    self.dialConfirmedOnRouter = false
                    self.postDialBaselineSeq = nil
                    self.currentCallPhase = .idle
                    self.currentCallDirection = nil
                    self.currentCallNumber = nil
                    self.currentCallStartedAt = nil
                    self.publishCallSnapshot(self.makeCallSnapshot(audioActive: false, moduleID: .u60Wireless))
                }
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
            self.callActionGeneration &+= 1
            let generation = self.callActionGeneration
            self.dialConfirmedOnRouter = false
            self.postDialBaselineSeq = nil
            self.lastCallActivityAt = Date()
            // Flip locally to active immediately so the Answer button responds
            // with zero network wait; revert or reconcile on failure.
            let previousPhase = self.currentCallPhase
            let previousDirection = self.currentCallDirection
            let previousStartedAt = self.currentCallStartedAt
            self.hangupSuppressUntil = .distantPast
            self.hungUpIncomingCall = false
            self.currentCallPhase = .active
            self.currentCallDirection = .incoming
            self.currentCallStartedAt = self.currentCallStartedAt ?? Date()
            self.answeredGraceUntil = Date().addingTimeInterval(2.0)
            self.publishCallSnapshot(
                self.makeCallSnapshot(audioActive: self.audioTransport.isRunning, moduleID: .u60Wireless)
            )
            self.wakePollLoop()
            guard let client = self.ensureClient() else {
                self.answeredGraceUntil = .distantPast
                self.currentCallPhase = previousPhase
                self.currentCallDirection = previousDirection
                self.currentCallStartedAt = previousStartedAt
                self.publishCallSnapshot(
                    self.makeCallSnapshot(audioActive: self.audioTransport.isRunning, moduleID: .u60Wireless)
                )
                DispatchQueue.main.async { completion(.failure("U60 not connected")) }; return
            }
            do {
                let result = try await client.answer()
                guard self.callActionGeneration == generation else {
                    DispatchQueue.main.async { completion(.success(nil)) }
                    return
                }
                self.audioDescriptor = result.descriptor
                self.currentAudioBaseURL = result.baseURL
                self.lastBaseURL = result.baseURL
                self.lastCallActivityAt = Date()
                self.startAudioTransport(descriptor: result.descriptor, baseURL: result.baseURL)
                self.wakePollLoop()
                DispatchQueue.main.async { completion(.success(nil)) }
            } catch {
                if self.callActionGeneration == generation {
                    self.answeredGraceUntil = .distantPast
                    self.wakePollLoop()
                }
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
            // Tear the call down locally first so the UI reacts instantly;
            // keep full suppression across the teardown window so lingering
            // `releasing` / active polls cannot reopen the call UI.
            self.callActionGeneration &+= 1
            self.lastCallActivityAt = Date()
            self.hungUpIncomingCall = (self.currentCallPhase == .incoming)
            self.hangupSuppressUntil = Date().addingTimeInterval(2.5)
            self.dialingGraceUntil = .distantPast
            self.answeredGraceUntil = .distantPast
            self.dialConfirmedOnRouter = false
            self.postDialBaselineSeq = nil
            self.currentCallPhase = .idle
            self.currentCallNumber = nil
            self.currentCallDirection = nil
            self.currentCallStartedAt = nil
            self.hasReceivedRemoteAudio = false
            self.stopAudio(sendRemoteStop: false)
            self.wakePollLoop()
            self.hangupSequence &+= 1
            let hangupID = self.hangupSequence
            guard let client = self.ensureClient() else {
                self.inFlightHangupTask = nil
                DispatchQueue.main.async { completion(.failure("U60 not connected")) }
                return
            }
            // Store the remote hang-up as an awaitable task *before* waiting
            // on it, so an immediate redial can serialize behind it instead of
            // firing `ATD…;` concurrently with `AT+CHUP`.
            let task = Task { @MainActor [weak self] in
                do {
                    try await client.hangup()
                    if let self, self.hangupSequence == hangupID {
                        self.inFlightHangupTask = nil
                    }
                    DispatchQueue.main.async { completion(.success(nil)) }
                } catch {
                    // Router hangup stops the bridge itself; if the HTTP call
                    // failed transiently, clean up remotely as best-effort.
                    await self?.stopAudioBridgeQuietly()
                    if let self, self.hangupSequence == hangupID {
                        self.inFlightHangupTask = nil
                    }
                    DispatchQueue.main.async { completion(.failure(error.localizedDescription)) }
                }
            }
            self.inFlightHangupTask = task
            await task.value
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
            guard let client = self.ensureClient() else {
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
            guard let client = self.ensureClient() else {
                DispatchQueue.main.async { completion(.failure("U60 not connected", isDeliveryUncertain: false)) }; return
            }
            do {
                try await client.sendSMS(number: destination, message: body)
                // Wake the poll loop and force an SMS sync shortly after so
                // fast carrier replies (e.g. 10001 balance SMS) appear in
                // about 1.5s instead of the next idle poll.
                self.wakePollLoop()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard let self, self.started else { return }
                    await self.pollOnce(forceSMS: true)
                }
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
            guard let client = self.ensureClient() else {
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
        guard let client = ensureClient() else { return }
        let sorted = ids.sorted()
        Task { @MainActor in
            try? await client.markSMSRead(ids: sorted)
        }
    }

    func setNetworkMode(_ netSelect: String, completion: @escaping (ModemActionResult) -> Void) {
        Task { @MainActor [weak self] in
            guard let client = self?.ensureClient() else {
                DispatchQueue.main.async { completion(.failure("U60 not connected")) }; return
            }
            // The net-select change can flip the router interface; never let
            // a pre-change 5s-TTL snapshot survive the switch.
            self?.cachedLocalInterface = nil
            do {
                try await client.setNetworkMode(netSelect)
                self?.cachedLocalInterface = nil
                DispatchQueue.main.async { completion(.success(nil)) }
            } catch {
                self?.cachedLocalInterface = nil
                DispatchQueue.main.async { completion(.failure(error.localizedDescription)) }
            }
        }
    }

    /// Apply the user's cellular data-network mode for this wireless module:
    /// toggles the router WAN and (best-effort) the macOS service order, then
    /// refreshes the status immediately.
    func setDataNetworkMode(_ mode: CellularNetworkMode, completion: @escaping (Result<Void, Error>) -> Void) {
        Task { @MainActor [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(.failure(U60APIError.noCandidates)) }
                return
            }
            guard let client = self.ensureClient() else {
                DispatchQueue.main.async {
                    completion(.failure(U60APIError.transport("U60 not connected")))
                }
                return
            }
            do {
                try await U60NetworkBridge.applyMode(mode, endpointURL: self.lastBaseURL, client: client)
                await self.pollOnce(forceSMS: false)
                DispatchQueue.main.async { completion(.success(())) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    func testConnection(completion: @escaping (Result<U60CellHubPayload, Error>) -> Void) {
        Task { @MainActor [weak self] in
            guard let client = self?.ensureClient() else {
                DispatchQueue.main.async { completion(.failure(U60APIError.noCandidates)) }; return
            }
            do {
                let result = try await client.fetchCellHub()
                if let self {
                    let localInterface = await self.resolvedLocalInterface(for: result.baseURL)
                    self.handleCellHub(
                        result.payload,
                        baseURL: result.baseURL,
                        localInterface: localInterface
                    )
                }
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
