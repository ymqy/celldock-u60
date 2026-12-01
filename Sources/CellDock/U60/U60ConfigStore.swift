import Combine
import Foundation
import Security

// MARK: - Endpoint configuration

enum U60EndpointMode: String, CaseIterable, Codable, Equatable {
    /// Prefer `http://[fd00:60::1]:9090` (avoids macOS `utun` proxy hijacking
    /// `192.168.0.1`); fall back to `http://192.168.0.1:9090`.
    case autoDualStack
    /// Fixed `http://[fd00:60::1]:9090`.
    case ipv6Default
    /// Fixed `http://192.168.0.1:9090`.
    case ipv4Default
    /// Read `customBaseURL`.
    case custom
}

struct U60ConnectionConfig: Codable, Equatable {
    var isEnabled: Bool
    var endpointMode: U60EndpointMode
    var customBaseURL: String
    var displayName: String

    init(
        isEnabled: Bool = true,
        endpointMode: U60EndpointMode = .autoDualStack,
        customBaseURL: String = U60ConnectionConfig.defaultIPv6BaseURL,
        displayName: String = "ZTE U60 Pro"
    ) {
        self.isEnabled = isEnabled
        self.endpointMode = endpointMode
        self.customBaseURL = customBaseURL
        self.displayName = displayName
    }

    static let defaultIPv6BaseURL = "http://[fd00:60::1]:9090"
    static let defaultIPv4BaseURL = "http://192.168.0.1:9090"
    static let defaultDisplayName = "ZTE U60 Pro"

    private enum CodingKeys: String, CodingKey {
        case isEnabled
        case endpointMode
        case customBaseURL
        case displayName
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        endpointMode = try container.decodeIfPresent(U60EndpointMode.self, forKey: .endpointMode) ?? .autoDualStack
        customBaseURL = try container.decodeIfPresent(String.self, forKey: .customBaseURL) ?? U60ConnectionConfig.defaultIPv6BaseURL
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? U60ConnectionConfig.defaultDisplayName
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(endpointMode, forKey: .endpointMode)
        try container.encode(customBaseURL, forKey: .customBaseURL)
        try container.encode(displayName, forKey: .displayName)
    }

    /// Normalized ordered candidate base URLs. Trailing `/` removed. A non-empty
    /// `CELLDOCK_U60_URL` in `env` is placed first. `autoDualStack` lists IPv6
    /// then IPv4.
    func candidateBaseURLs(env: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        var candidates: [URL] = []

        if let override = env["CELLDOCK_U60_URL"],
           let normalized = U60ConnectionConfig.normalizeBaseURLString(override) {
            candidates.append(normalized)
        }

        switch endpointMode {
        case .autoDualStack:
            if let url = URL(string: U60ConnectionConfig.defaultIPv6BaseURL) { candidates.append(url) }
            if let url = URL(string: U60ConnectionConfig.defaultIPv4BaseURL) { candidates.append(url) }
        case .ipv6Default:
            if let url = URL(string: U60ConnectionConfig.defaultIPv6BaseURL) { candidates.append(url) }
        case .ipv4Default:
            if let url = URL(string: U60ConnectionConfig.defaultIPv4BaseURL) { candidates.append(url) }
        case .custom:
            if let normalized = U60ConnectionConfig.normalizeBaseURLString(customBaseURL) {
                candidates.append(normalized)
            }
        }

        // De-duplicate while preserving order.
        var seen = Set<URL>()
        var unique: [URL] = []
        for url in candidates where seen.insert(url).inserted {
            unique.append(url)
        }
        return unique
    }

    /// Trim whitespace, drop trailing `/`, require a parseable http(s) URL.
    static func normalizeBaseURLString(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil, url.host?.isEmpty == false else {
            return nil
        }
        return url
    }
}

// MARK: - Keychain

enum U60Keychain {
    static let service = "app.celldock.mac.u60"
    static let account = "zte-agent-password"
    static let passwordEnvironmentKey = "CELLDOCK_U60_PASSWORD"

    /// In-memory cache for the Keychain read: `ensureClient()` calls
    /// `loadPassword()` on every poll and `SecItemCopyMatching` is far too
    /// expensive per cycle. `savePassword`/`deletePassword` update the cache
    /// under `cacheLock` so edits stay visible immediately without a re-query.
    private static let cacheLock = NSLock()
    private static var didLoadKeychainPassword = false
    private static var cachedKeychainPassword: String?

    /// Cached Keychain value if present, else read-only `CELLDOCK_U60_PASSWORD`
    /// fallback. Never written back to logs, `UserDefaults`, or disk.
    static func loadPassword() -> String {
        loadPassword(environment: ProcessInfo.processInfo.environment)
    }

    /// Test seam: prefers cached Keychain lookup, falling back to
    /// `environment[passwordEnvironmentKey]` when Keychain is empty/absent.
    static func loadPassword(environment: [String: String]) -> String {
        if let keychain = readKeychainPassword(), !keychain.isEmpty {
            return keychain
        }
        return environment[passwordEnvironmentKey] ?? ""
    }

    /// Empty string deletes the Keychain item; non-empty add/update.
    /// Never persisted to `UserDefaults`.
    static func savePassword(_ password: String) {
        if password.isEmpty {
            deletePassword()
            return
        }
        let trimmedQuery = baseQuery()
        let data = Data(password.utf8)
        let attributes: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(trimmedQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = trimmedQuery
            addQuery[kSecValueData as String] = data
            SecItemAdd(addQuery as CFDictionary, nil)
        }
        cacheLock.lock()
        cachedKeychainPassword = password
        didLoadKeychainPassword = true
        cacheLock.unlock()
    }

    /// Deletes the Keychain item and clears the cached password so the next
    /// read observes the deletion without hitting `SecItemCopyMatching`.
    static func deletePassword() {
        SecItemDelete(baseQuery() as CFDictionary)
        cacheLock.lock()
        cachedKeychainPassword = nil
        didLoadKeychainPassword = true
        cacheLock.unlock()
    }

    static func hasPassword() -> Bool {
        !loadPassword().isEmpty
    }

    private static func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    private static func readKeychainPassword() -> String? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if didLoadKeychainPassword {
            return cachedKeychainPassword
        }
        var query = baseQuery()
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        let password: String?
        if status == errSecSuccess,
           let data = item as? Data,
           let value = String(data: data, encoding: .utf8) {
            password = value
        } else {
            password = nil
        }
        cachedKeychainPassword = password
        didLoadKeychainPassword = true
        return password
    }
}

// MARK: - Store

@MainActor
final class U60ConfigStore: ObservableObject {
    static let shared = U60ConfigStore()

    static let userDefaultsKey = "CellDock.U60.Config.v1"
    static let enabledEnvironmentKey = "CELLDOCK_U60_ENABLED"

    @Published private(set) var config: U60ConnectionConfig
    @Published private(set) var hasPassword: Bool

    private let defaults: UserDefaults
    private let environment: [String: String]

    /// The persisted on-disk value, kept separate so a transient
    /// `CELLDOCK_U60_ENABLED` never overwrites a disabled disk config.
    private var persistedConfig: U60ConnectionConfig

    init(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.defaults = defaults
        self.environment = environment
        let loaded = U60ConfigStore.loadPersisted(from: defaults)
        self.persistedConfig = loaded
        self.config = U60ConfigStore.effectiveConfig(persisted: loaded, environment: environment)
        self.hasPassword = !U60Keychain.loadPassword().isEmpty
    }

    // MARK: persistence

    private static func loadPersisted(from defaults: UserDefaults) -> U60ConnectionConfig {
        guard let data = defaults.data(forKey: userDefaultsKey) else { return U60ConnectionConfig() }
        return (try? JSONDecoder().decode(U60ConnectionConfig.self, from: data)) ?? U60ConnectionConfig()
    }

    private func persist(_ persisted: U60ConnectionConfig) {
        persistedConfig = persisted
        if let data = try? JSONEncoder().encode(persisted) {
            defaults.set(data, forKey: U60ConfigStore.userDefaultsKey)
        }
        recompute()
    }

    private func recompute() {
        config = U60ConfigStore.effectiveConfig(persisted: persistedConfig, environment: environment)
        hasPassword = !U60Keychain.loadPassword().isEmpty
    }

    /// `CELLDOCK_U60_ENABLED == "1" || "true"` reads as enabled but never
    /// writes back over the persisted disabled configuration.
    static func effectiveConfig(persisted: U60ConnectionConfig, environment: [String: String]) -> U60ConnectionConfig {
        var config = persisted
        if environmentFlagEnabled(environment[enabledEnvironmentKey]) {
            config.isEnabled = true
        }
        return config
    }

    static func environmentFlagEnabled(_ raw: String?) -> Bool {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return raw == "1" || raw == "true"
    }

    // MARK: mutation

    func updateConfig(_ newConfig: U60ConnectionConfig) {
        persist(newConfig)
    }

    func setEnabled(_ enabled: Bool) {
        var updated = persistedConfig
        updated.isEnabled = enabled
        persist(updated)
    }

    /// `loadPassword()` prefers cached Keychain lookup, with read-only
    /// `CELLDOCK_U60_PASSWORD` fallback. Never logged.
    func loadPassword() -> String {
        U60Keychain.loadPassword()
    }

    /// `savePassword(_:)` empty deletes Keychain; non-empty add/update.
    /// Never persisted to `UserDefaults`.
    func savePassword(_ password: String) {
        U60Keychain.savePassword(password)
        recompute()
    }

    func setPassword(_ password: String) {
        savePassword(password)
    }
}
