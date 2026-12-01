import Foundation

struct CellularModuleID: RawRepresentable, Hashable, Codable, Identifiable {
    let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    var id: String { rawValue }

    static let compatibilityPrimary = CellularModuleID(rawValue: "primary")

    /// Wireless (Wi-Fi / LAN) ZTE U60 Pro module reached through `zte-agent`.
    /// Distinct from any USB module; its data flows through the router itself.
    static let u60Wireless = CellularModuleID(rawValue: "u60-wireless")
}
