import Foundation
import SystemConfiguration
#if canImport(CellDockNetworkIPC)
import CellDockNetworkIPC
#endif

/// Snapshot of the local macOS interface the U60 router endpoint is reached
/// through, plus the read-only view of the system network-service order that
/// decides whether that interface is prioritized or demoted.
struct U60LocalInterfaceSnapshot: Equatable {
    var bsdName: String?
    var localIPv4: String?
    var localIPv6: String?
    var serviceID: String?
    var serviceName: String?
    var higherPriorityServiceName: String?
    var isPrioritized: Bool
    var isDemoted: Bool
    var isSystemPrimary: Bool
}

/// Physical link medium between this Mac and the ZTE U60 Pro router.
enum U60LinkTransport: Equatable {
    case wifi
    case usb
    case ethernet
}

/// Bridges the router's cellular WAN state and the Mac's own routing view into
/// a `CellularNetworkStatus`, and applies the user's data-network mode by
/// toggling the router WAN plus (best-effort) reordering macOS network
/// services. Pure helpers (`makeStatus`, `parseNetworkServiceOrder`) are
/// covered by `U60SelfTests`.
enum U60NetworkBridge {
    static let u60IPv6Endpoint = "fd00:60::1"
    static let u60IPv4Endpoint = "192.168.0.1"
    static let u60IPv4Router = "192.168.0.1"

    // MARK: - Pure status builder

    static func makeStatus(
        mode: CellularNetworkMode,
        wan: U60WANInfo?,
        localInterface: U60LocalInterfaceSnapshot?
    ) -> CellularNetworkStatus {
        let wanUp = (wan?.up == true) || (wan?.ipv6_up == true) || (wan == nil && localInterface?.bsdName != nil)
        let hasHardware = (localInterface?.bsdName != nil || wan != nil)
        let linkActive = (localInterface?.bsdName != nil || wanUp)
        let dataActive = (mode != .off) && wanUp && (localInterface?.bsdName != nil || wan?.up == true)

        var status = CellularNetworkStatus()
        status.serviceID = localInterface?.serviceID
        status.serviceName = localInterface?.serviceName
        status.higherPriorityServiceName = localInterface?.higherPriorityServiceName
        status.bsdName = localInterface?.bsdName
        status.isEnabled = (mode != .off && wanUp)
        status.isActive = dataActive
        status.isLinkActive = linkActive
        status.isHardwarePresent = hasHardware
        status.isPrioritized = localInterface?.isPrioritized ?? false
        status.isDemoted = localInterface?.isDemoted ?? false
        status.isSystemPrimary = localInterface?.isSystemPrimary ?? false
        status.ipv4Address = U60SnapshotMapper.nonEmpty(wan?.ipv4_address) ?? localInterface?.localIPv4
        status.ipv4Router = u60IPv4Router
        status.ipv6Address = U60SnapshotMapper.nonEmpty(wan?.ipv6_address) ?? localInterface?.localIPv6
        // A router-side wired/Wi-Fi relay outranks the cellular path: the Mac
        // keeps its normal service order, so present U60 as demoted behind the
        // relay instead of the system-primary cellular link it physically is.
        if let relayName = relayDisplayName(wan: wan) {
            status.higherPriorityServiceName = localInterface?.higherPriorityServiceName ?? relayName
            status.isPrioritized = false
            status.isDemoted = true
            status.isSystemPrimary = false
        }
        return status
    }

    // MARK: - Relay recognition

    /// Human-readable name of the router's upstream relay (wired Ethernet or
    /// Wi-Fi re-broadcast) when the `cell-hub` WAN payload reports one active;
    /// `nil` when the router is serving plain cellular.
    static func relayDisplayName(wan: U60WANInfo?) -> String? {
        guard let wan else { return nil }
        let mode = (wan.relay_mode ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let active = wan.relay_active == true
        let modeDriven = wan.relay_active == nil
            && (mode == "eth" || mode == "wifi" || mode == "relay")
        guard active || modeDriven else { return nil }
        switch mode {
        case "eth":
            return L10n.tr("U60 有线中继")
        case "wifi":
            return L10n.tr("U60 Wi‑Fi 中继")
        default:
            break
        }
        let iface = (wan.relay_iface ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if active, !iface.isEmpty {
            return L10n.tr("U60 网络中继")
        }
        return nil
    }

    // MARK: - Transport classification

    /// Classifies the physical link medium reaching the U60 router so the UI
    /// renders Wi‑Fi, USB network adapter, or wired Ethernet accurately.
    static func classifyTransport(
        bsdName: String?,
        serviceName: String?,
        hardwareType: String? = nil
    ) -> U60LinkTransport {
        let normalizedService = (serviceName ?? "")
            .replacingOccurrences(of: "\u{2011}", with: "-")
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedHardware = (hardwareType ?? "")
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if normalizedHardware == "ieee80211"
            || normalizedService.contains("wi-fi")
            || normalizedService.contains("wifi")
            || normalizedService.contains("wlan")
            || normalizedService.contains("airport") {
            return .wifi
        }
        if normalizedService.contains("usb")
            || normalizedService.contains("zte")
            || normalizedService.contains("rndis")
            || normalizedService.contains("cdc")
            || normalizedService.contains("ecm")
            || normalizedService.contains("ncm")
            || normalizedService.contains("mobile broadband") {
            return .usb
        }
        if !normalizedService.isEmpty {
            return .ethernet
        }
        if let bsd = bsdName?.trimmingCharacters(in: .whitespacesAndNewlines), !bsd.isEmpty {
            return bsd == "en0" ? .wifi : .ethernet
        }
        return .wifi
    }

    /// Resolves the live U60 physical link medium from `status` plus macOS
    /// `SCNetworkInterfaceCopyAll()` metadata when available.
    static func detectedTransport(for status: CellularNetworkStatus) -> U60LinkTransport {
        var interfaceType: String?
        var localizedName: String?
        if let bsd = status.bsdName, !bsd.isEmpty,
           let allInterfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] {
            for iface in allInterfaces where (SCNetworkInterfaceGetBSDName(iface) as String?) == bsd {
                interfaceType = SCNetworkInterfaceGetInterfaceType(iface) as String?
                localizedName = SCNetworkInterfaceGetLocalizedDisplayName(iface) as String?
                break
            }
        }
        return classifyTransport(
            bsdName: status.bsdName,
            serviceName: status.serviceName ?? localizedName,
            hardwareType: interfaceType
        )
    }

    // MARK: - networksetup -listnetworkserviceorder parser

    /// Parses `networksetup -listnetworkserviceorder` output. `(*)` entries are
    /// disabled/unconfigured services; numbered entries are enabled and keep
    /// their order position.
    static func parseNetworkServiceOrder(_ output: String) -> [(name: String, bsdName: String?, enabled: Bool)] {
        var entries: [(name: String, bsdName: String?, enabled: Bool)] = []
        var pending: (name: String, enabled: Bool)?
        for rawLine in output.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("(") else { continue }
            if line.hasPrefix("(Hardware Port:") || line.hasPrefix("(Device:") {
                guard let pendingEntry = pending else { continue }
                var bsdName: String?
                if let range = line.range(of: "Device:") {
                    let value = line[range.upperBound...]
                        .trimmingCharacters(in: CharacterSet(charactersIn: " )\t"))
                    bsdName = value.isEmpty ? nil : value
                }
                entries.append((pendingEntry.name, bsdName, pendingEntry.enabled))
                pending = nil
                continue
            }
            guard let close = line.firstIndex(of: ")") else { continue }
            let marker = String(line[line.index(after: line.startIndex)..<close])
            let name = String(line[line.index(after: close)...])
                .trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            pending = (name, marker != "*")
        }
        return entries
    }

    // MARK: - Local interface resolution

    /// Fast (`getifaddrs`-only, zero subprocess) fingerprint of every usable
    /// physical LAN interface: Wi‑Fi / Ethernet / bridge interfaces that are
    /// UP & RUNNING with a non-link-local address. Loopback, VPN tunnels
    /// (`utun*`), AWDL, `llw*`, `gif*`, `stf*` and `anpi*` are intentionally
    /// excluded so a VPN or AWDL change never masks a physical Wi‑Fi/Ethernet
    /// switch. Callers diff `signature` across network-change notifications to
    /// detect SSID / IP / link switches in milliseconds.
    static func activePhysicalNetworkSignature() -> (hasUsableLANInterface: Bool, signature: String) {
        let excludedPrefixes = ["lo", "utun", "awdl", "llw", "gif", "stf", "anpi"]
        var entries: [(bsdName: String, entry: String)] = []
        for interface in interfaceSnapshots() {
            let bsdName = interface.bsdName
            guard interface.isUpAndRunning,
                  bsdName.hasPrefix("en") || bsdName.hasPrefix("bridge"),
                  !excludedPrefixes.contains(where: { bsdName.hasPrefix($0) }),
                  hasUsableAddress(interface) else {
                continue
            }
            let ipv4 = interface.ipv4Addresses.filter { isUsableIPv4($0) }.sorted()
            let ipv6 = interface.ipv6Addresses.filter { isGlobalOrULAAPrv6($0) }.sorted()
            entries.append((
                bsdName,
                "\(bsdName):\(ipv4.joined(separator: ","))|\(ipv6.joined(separator: ","))"
            ))
        }
        entries.sort { $0.bsdName < $1.bsdName }
        return (
            hasUsableLANInterface: !entries.isEmpty,
            signature: entries.map(\.entry).joined(separator: ";")
        )
    }

    static func resolveLocalInterface(endpointURL: URL?) -> U60LocalInterfaceSnapshot {
        let host = endpointURL
            .flatMap { U60TextCodec.extractHost(from: $0) }
            .flatMap { U60SnapshotMapper.nonEmpty($0) }
            ?? u60IPv6Endpoint

        var snapshot = U60LocalInterfaceSnapshot(
            isPrioritized: false,
            isDemoted: false,
            isSystemPrimary: false
        )
        let interfaces = interfaceSnapshots()
        if let probe = probeLocalAddress(host: host) {
            if let match = interfaces.first(where: {
                $0.ipv4Addresses.contains(probe.address) || $0.ipv6Addresses.contains(probe.address)
            }) {
                snapshot.bsdName = match.bsdName
                if probe.family == AF_INET {
                    snapshot.localIPv4 = probe.address
                } else {
                    snapshot.localIPv4 = match.ipv4Addresses.first(where: { isUsableIPv4($0) })
                }
                if probe.family == AF_INET6, isGlobalOrULAAPrv6(probe.address) {
                    snapshot.localIPv6 = probe.address
                } else {
                    snapshot.localIPv6 = match.ipv6Addresses.first(where: { isGlobalOrULAAPrv6($0) })
                }
            }
        }
        applyServiceOrder(into: &snapshot, interfaces: interfaces)
        return snapshot
    }

    // MARK: - Mode application

    static func applyMode(
        _ mode: CellularNetworkMode,
        endpointURL: URL?,
        client: U60APIClient
    ) async throws {
        let local = resolveLocalInterface(endpointURL: endpointURL)
        let orderOutput = (try? await runNetworkSetup(["-listnetworkserviceorder"])) ?? ""
        let entries = parseNetworkServiceOrder(orderOutput)
        let activeBSDs = Set(
            interfaceSnapshots()
                .filter { $0.isUpAndRunning && hasUsableAddress($0) }
                .map(\.bsdName)
        )
        let allNames = entries.map(\.name)
        let u60ServiceName = local.serviceName
        let activeNonU60Names = Set(
            entries.compactMap { entry -> String? in
                guard entry.enabled, let bsd = entry.bsdName, !bsd.isEmpty else { return nil }
                if let u60BSD = local.bsdName, bsd == u60BSD { return nil }
                return activeBSDs.contains(bsd) ? entry.name : nil
            }
        )

        var desiredOrder: [String]?
        if let u60ServiceName, !activeNonU60Names.isEmpty, allNames.contains(u60ServiceName) {
            switch mode {
            case .off, .standby:
                // Only when active non-U60 services sit *below* the U60
                // service: move U60 after the last active non-U60 service.
                if let u60Index = allNames.firstIndex(of: u60ServiceName),
                   let lastActiveIndex = allNames.lastIndex(where: { activeNonU60Names.contains($0) }),
                   u60Index < lastActiveIndex {
                    var remaining = allNames.filter { $0 != u60ServiceName }
                    if let insertAfter = remaining.lastIndex(where: { activeNonU60Names.contains($0) }) {
                        remaining.insert(u60ServiceName, at: insertAfter + 1)
                        desiredOrder = remaining
                    }
                }
            case .preferred:
                // Only when an active non-U60 service sits *ahead* of U60:
                // move U60 first, preserving the rest's relative order.
                if let u60Index = allNames.firstIndex(of: u60ServiceName),
                   let firstActiveIndex = allNames.firstIndex(where: { activeNonU60Names.contains($0) }),
                   u60Index > firstActiveIndex {
                    desiredOrder = [u60ServiceName] + allNames.filter { $0 != u60ServiceName }
                }
            }
        }

        switch mode {
        case .off:
            if let desiredOrder {
                // Best-effort: ignore a non-zero exit (restricted / single-active).
                _ = try? await runNetworkSetup(["-ordernetworkservices"] + desiredOrder)
            }
            try await client.setWANEnabled(false, preferCellular: false)
        case .standby:
            try await client.setWANEnabled(true, preferCellular: false)
            if let desiredOrder {
                _ = try? await runNetworkSetup(["-ordernetworkservices"] + desiredOrder)
            }
        case .preferred:
            try await client.setWANEnabled(true, preferCellular: true)
            if let desiredOrder {
                _ = try? await runNetworkSetup(["-ordernetworkservices"] + desiredOrder)
            }
        }
    }

    // MARK: - System helpers

    private struct InterfaceSnapshot {
        var bsdName: String
        var isUpAndRunning: Bool
        var ipv4Addresses: [String]
        var ipv6Addresses: [String]
    }

    private static func interfaceSnapshots() -> [InterfaceSnapshot] {
        var result: [InterfaceSnapshot] = []
        var table: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&table) == 0, let first = table else { return result }
        defer { freeifaddrs(table) }
        var grouped: [String: (isUpAndRunning: Bool, ipv4: [String], ipv6: [String])] = [:]
        var order: [String] = []
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = pointer {
            defer { pointer = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            if grouped[name] == nil {
                grouped[name] = (false, [], [])
                order.append(name)
            }
            let flags = entry.pointee.ifa_flags
            let family = Int32(address.pointee.sa_family)
            if family == AF_LINK, (flags & UInt32(IFF_UP)) != 0, (flags & UInt32(IFF_RUNNING)) != 0 {
                grouped[name]?.isUpAndRunning = true
            }
            guard let addressString = addressString(from: address) else { continue }
            switch family {
            case AF_INET: grouped[name]?.ipv4.append(addressString)
            case AF_INET6: grouped[name]?.ipv6.append(addressString)
            default: break
            }
        }
        for name in order {
            guard let info = grouped[name] else { continue }
            result.append(InterfaceSnapshot(
                bsdName: name,
                isUpAndRunning: info.isUpAndRunning,
                ipv4Addresses: info.ipv4,
                ipv6Addresses: info.ipv6
            ))
        }
        return result
    }

    private static func hasUsableAddress(_ interface: InterfaceSnapshot) -> Bool {
        interface.ipv4Addresses.contains(where: { isUsableIPv4($0) })
            || interface.ipv6Addresses.contains(where: { isGlobalOrULAAPrv6($0) })
    }

    /// Non-link-local IPv4 (drops the 169.254/16 auto-assignment range).
    private static func isUsableIPv4(_ address: String) -> Bool {
        !address.hasPrefix("169.254.") && !address.hasPrefix("127.")
    }

    /// Global or ULA IPv6 (drops link-local fe80::/10, loopback and `::`).
    private static func isGlobalOrULAAPrv6(_ address: String) -> Bool {
        let lowered = address.lowercased()
        if lowered == "::1" || lowered == "::" { return false }
        if lowered.hasPrefix("fe8") || lowered.hasPrefix("fe9")
            || lowered.hasPrefix("fea") || lowered.hasPrefix("feb") { return false }
        return true
    }

    private static func addressString(from address: UnsafePointer<sockaddr>) -> String? {
        let family = Int32(address.pointee.sa_family)
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        switch family {
        case AF_INET:
            var storage = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            guard inet_ntop(AF_INET, &storage, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        case AF_INET6:
            var storage = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            guard inet_ntop(AF_INET6, &storage, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        default:
            return nil
        }
        return String(cString: buffer)
    }

    /// Opens a non-sending UDP socket toward `host` and reads back the local
    /// address the kernel picked, without transmitting any packet.
    private static func probeLocalAddress(
        host: String,
        port: UInt16 = 9090
    ) -> (address: String, family: Int32)? {
        var hints = addrinfo(
            ai_flags: 0,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_DGRAM,
            ai_protocol: IPPROTO_UDP,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var results: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &results) == 0, results != nil else {
            return nil
        }
        defer { freeaddrinfo(results) }
        var pointer = results
        while let current = pointer {
            defer { pointer = current.pointee.ai_next }
            guard let address = current.pointee.ai_addr else { continue }
            let descriptor = socket(
                current.pointee.ai_family,
                current.pointee.ai_socktype,
                current.pointee.ai_protocol
            )
            guard descriptor >= 0 else { continue }
            defer { close(descriptor) }
            guard connect(descriptor, address, current.pointee.ai_addrlen) == 0 else { continue }
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let bound = withUnsafeMutablePointer(to: &storage) { storagePointer in
                storagePointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(descriptor, $0, &length)
                }
            }
            guard bound == 0 else { continue }
            guard let local = withUnsafePointer(to: &storage, { storagePointer in
                storagePointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    addressString(from: $0)
                }
            }) else { continue }
            return (local, Int32(address.pointee.sa_family))
        }
        return nil
    }

    // MARK: - Service order (read-only SystemConfiguration reads)

    private static func applyServiceOrder(
        into snapshot: inout U60LocalInterfaceSnapshot,
        interfaces: [InterfaceSnapshot]
    ) {
        guard let bsdName = snapshot.bsdName,
              let preferences = SCPreferencesCreate(nil, "CellDock U60 Bridge" as NSString, nil),
              let currentSet = SCNetworkSetCopyCurrent(preferences) else {
            return
        }
        let orderedIDs = (SCNetworkSetGetServiceOrder(currentSet) as? [String]) ?? []
        let activeBSDs = Set(
            interfaces
                .filter { $0.isUpAndRunning && hasUsableAddress($0) }
                .map(\.bsdName)
        )

        struct ServiceEntry {
            var id: String
            var name: String?
            var bsdName: String?
            var enabled: Bool
        }
        var services: [ServiceEntry] = []
        for id in orderedIDs {
            guard let service = SCNetworkServiceCopy(preferences, id as CFString) else { continue }
            var serviceBSD: String?
            if let interface = SCNetworkServiceGetInterface(service) {
                serviceBSD = SCNetworkInterfaceGetBSDName(interface) as String?
            }
            let name = SCNetworkServiceGetName(service) as String?
            services.append(ServiceEntry(
                id: id,
                name: name,
                bsdName: serviceBSD,
                enabled: SCNetworkServiceGetEnabled(service)
            ))
        }
        guard let u60Index = services.firstIndex(where: { $0.bsdName == bsdName }) else {
            return
        }
        let u60Service = services[u60Index]
        snapshot.serviceID = u60Service.id
        snapshot.serviceName = u60Service.name

        // Active non-U60 services: enabled, backed by a BSD interface that is
        // currently UP & RUNNING with a usable address. Virtual VPN services
        // without a BSD interface and disconnected hardware are ignored.
        func isActive(_ entry: ServiceEntry) -> Bool {
            entry.enabled
                && entry.id != u60Service.id
                && entry.bsdName != nil
                && activeBSDs.contains(entry.bsdName ?? "")
        }
        let higher = services.prefix(u60Index).first(where: { isActive($0) })
        snapshot.higherPriorityServiceName = higher?.name
        snapshot.isPrioritized = higher == nil
        let activeIndices = services.enumerated()
            .filter { isActive($0.element) }
            .map(\.offset)
        snapshot.isDemoted = !activeIndices.isEmpty
            && activeIndices.allSatisfy { $0 < u60Index }

        if let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as NSString) as? [String: Any],
           let primaryID = global["PrimaryServiceID"] as? String {
            snapshot.isSystemPrimary = (primaryID == u60Service.id)
        }
    }

    // MARK: - networksetup execution

    private static func runNetworkSetup(_ arguments: [String]) async throws -> String {
        await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
            process.arguments = arguments
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            do {
                try process.run()
            } catch {
                return ""
            }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return "" }
            return String(data: data, encoding: .utf8) ?? ""
        }.value
    }
}
