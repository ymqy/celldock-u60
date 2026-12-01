import Foundation

// MARK: - Errors

enum U60APIError: Error, Equatable, LocalizedError {
    case invalidBaseURL
    case noCandidates
    case transport(String)
    case http(status: Int, body: String)
    case envelope(error: String?)
    case decoding(String)
    case unauthorized

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL: return "Invalid U60 base URL"
        case .noCandidates: return "No U60 endpoint candidates"
        case let .transport(message): return message
        case let .http(status, body): return "U60 HTTP \(status): \(body)"
        case let .envelope(error): return error ?? "U60 request failed"
        case let .decoding(message): return message
        case .unauthorized: return "U60 authentication failed"
        }
    }
}

// MARK: - JSON value

/// Permissive JSON value for `U60CellHubPayload.radio` dynamic fields.
enum U60JSONValue: Codable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case null
    case array([U60JSONValue])
    case object([String: U60JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let bool = try? container.decode(Bool.self) { self = .bool(bool); return }
        if let number = try? container.decode(Double.self) { self = .number(number); return }
        if let string = try? container.decode(String.self) { self = .string(string); return }
        if let array = try? container.decode([U60JSONValue].self) { self = .array(array); return }
        if let object = try? container.decode([String: U60JSONValue].self) { self = .object(object); return }
        throw U60APIError.decoding("Unsupported JSON value")
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }

    /// Number-or-numeric-string view.
    var numberValue: Double? {
        switch self {
        case let .number(value): return value
        case let .string(value):
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return Double(trimmed)
        case let .bool(value): return value ? 1 : 0
        default: return nil
        }
    }

    var intValue: Int? {
        numberValue.flatMap { $0.isFinite ? Int($0.rounded()) : nil }
    }

    var stringValue: String? {
        switch self {
        case let .string(value): return value
        case let .number(value):
            if value == value.rounded(), abs(value) < 9_000_000_000_000_000 {
                return String(Int64(value))
            }
            return String(value)
        case let .bool(value): return value ? "true" : "false"
        default: return nil
        }
    }

    var boolValue: Bool? {
        switch self {
        case let .bool(value): return value
        case let .number(value): return value != 0
        case let .string(value):
            switch value.lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        default: return nil
        }
    }
}

// MARK: - Wire models

struct U60Envelope<T: Decodable>: Decodable, Equatable where T: Equatable {
    let ok: Bool
    let data: T?
    let error: String?

    private enum CodingKeys: String, CodingKey {
        case ok
        case data
        case error
    }

    init(ok: Bool, data: T?, error: String?) {
        self.ok = ok
        self.data = data
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = try container.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        data = try container.decodeIfPresent(T.self, forKey: .data)
        error = try container.decodeIfPresent(String.self, forKey: .error)
    }

    static func == (lhs: U60Envelope<T>, rhs: U60Envelope<T>) -> Bool {
        lhs.ok == rhs.ok && lhs.data == rhs.data && lhs.error == rhs.error
    }
}

struct U60SIMInfo: Decodable, Equatable {
    var ready: Bool?
    var states: String?
    var slot: String?
    var iccid: String?
    var imsi: String?
    var msisdn: String?
    var `operator`: String?
    var spn: String?
    var spn_decoded: String?
    var mcc: String?
    var mnc: String?
    var imei: String?
    var smsc: String?

    private enum CodingKeys: String, CodingKey {
        case ready, states, slot, iccid, imsi, msisdn, `operator`, spn, spn_decoded, mcc, mnc, imei, smsc
    }

    // Explicit init with a defaulted `smsc` so existing memberwise callers
    // (and the self tests) keep compiling without touching every call site.
    init(
        ready: Bool? = nil,
        states: String? = nil,
        slot: String? = nil,
        iccid: String? = nil,
        imsi: String? = nil,
        msisdn: String? = nil,
        operator: String? = nil,
        spn: String? = nil,
        spn_decoded: String? = nil,
        mcc: String? = nil,
        mnc: String? = nil,
        imei: String? = nil,
        smsc: String? = nil
    ) {
        self.ready = ready
        self.states = states
        self.slot = slot
        self.iccid = iccid
        self.imsi = imsi
        self.msisdn = msisdn
        self.`operator` = `operator`
        self.spn = spn
        self.spn_decoded = spn_decoded
        self.mcc = mcc
        self.mnc = mnc
        self.imei = imei
        self.smsc = smsc
    }
}

struct U60DeviceInfo: Decodable, Equatable {
    var manufacturer: String?
    var model_name: String?
    var device_name: String?
    var hardware_version: String?
    var firmware_version: String?
    var integrate_version: String?
    var build_date: String?
}

struct U60IMSInfo: Decodable, Equatable {
    var registered: Bool?
    var service_enabled: Bool?
    var checked_at: UInt64?

    private enum CodingKeys: String, CodingKey {
        case registered, service_enabled, checked_at
    }
}

struct U60VoiceCallItem: Decodable, Equatable {
    var index: UInt32
    var direction: String
    var state: String
    var number: String?

    private enum CodingKeys: String, CodingKey {
        case index, direction, state, number
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try? container.decode(UInt32.self, forKey: .index) {
            index = value
        } else if let value = try? container.decode(Int.self, forKey: .index) {
            index = UInt32(clamping: max(0, value))
        } else if let value = try? container.decode(String.self, forKey: .index), let parsed = UInt32(value) {
            index = parsed
        } else {
            index = 0
        }
        direction = try container.decodeIfPresent(String.self, forKey: .direction) ?? "mt"
        state = try container.decodeIfPresent(String.self, forKey: .state) ?? "active"
        number = try container.decodeIfPresent(String.self, forKey: .number)
    }

    init(index: UInt32, direction: String, state: String, number: String?) {
        self.index = index
        self.direction = direction
        self.state = state
        self.number = number
    }
}

struct U60AudioDescriptor: Decodable, Equatable {
    var port: UInt16
    var key: String
    var codec: String
    var sample_rate: UInt32
    var frame_ms: UInt32

    private enum CodingKeys: String, CodingKey {
        case port, key, codec, sample_rate, frame_ms
    }

    init(port: UInt16, key: String, codec: String, sample_rate: UInt32, frame_ms: UInt32) {
        self.port = port
        self.key = key
        self.codec = codec
        self.sample_rate = sample_rate
        self.frame_ms = frame_ms
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try? container.decode(UInt16.self, forKey: .port) {
            port = value
        } else if let value = try? container.decode(Int.self, forKey: .port) {
            port = UInt16(clamping: max(0, value))
        } else if let value = try? container.decode(String.self, forKey: .port), let parsed = UInt16(value) {
            port = parsed
        } else {
            port = 9091
        }
        key = try container.decodeIfPresent(String.self, forKey: .key) ?? ""
        codec = try container.decodeIfPresent(String.self, forKey: .codec) ?? "U60A"
        sample_rate = (try? container.decode(UInt32.self, forKey: .sample_rate)) ?? 8000
        frame_ms = (try? container.decode(UInt32.self, forKey: .frame_ms)) ?? 20
    }

    /// Parse a 32-character hex key into 16 bytes. nil if not 16 bytes of hex.
    var keyBytes: [UInt8]? {
        U60AudioDescriptor.parseHex16(key)
    }

    static func parseHex16(_ raw: String) -> [UInt8]? {
        let hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hex.count == 32 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes.count == 16 ? bytes : nil
    }
}

struct U60AudioStatus: Decodable, Equatable {
    var running: Bool
    var port: UInt16?
    var key: String?
    var client_connected: Bool?
    var odu_pid: Int32?

    // `zte-agent` exposes the bridge state either as `running` /
    // `client_connected` or as `active` / `has_client` depending on firmware
    // generation; accept both spellings, preferring the former when present.
    private enum CodingKeys: String, CodingKey {
        case running, active, port, key, client_connected, has_client, odu_pid
    }

    init(
        running: Bool,
        port: UInt16? = nil,
        key: String? = nil,
        client_connected: Bool? = nil,
        odu_pid: Int32? = nil
    ) {
        self.running = running
        self.port = port
        self.key = key
        self.client_connected = client_connected
        self.odu_pid = odu_pid
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try? container.decode(Bool.self, forKey: .running) {
            running = value
        } else if let value = try? container.decode(Bool.self, forKey: .active) {
            running = value
        } else {
            running = false
        }
        if let value = try? container.decode(UInt16.self, forKey: .port) { port = value }
        else if let value = try? container.decode(Int.self, forKey: .port) { port = UInt16(clamping: max(0, value)) }
        else { port = nil }
        key = try? container.decodeIfPresent(String.self, forKey: .key) ?? nil
        if let value = try? container.decode(Bool.self, forKey: .client_connected) {
            client_connected = value
        } else if let value = try? container.decode(Bool.self, forKey: .has_client) {
            client_connected = value
        } else {
            client_connected = nil
        }
        odu_pid = try? container.decodeIfPresent(Int32.self, forKey: .odu_pid) ?? nil
    }
}

/// Router WAN (cellular data) state from the `cell-hub` payload.
struct U60WANInfo: Decodable, Equatable {
    var up: Bool?
    var ipv6_up: Bool?
    var pending: Bool?
    var device: String?
    var ipv4_address: String?
    var ipv6_address: String?
    var rx_bytes: UInt64?
    var tx_bytes: UInt64?
    var rx_speed: Double?
    var tx_speed: Double?
    // Wired / Wi-Fi relay recognition (newer zte-agent firmware): the router
    // reports an upstream relay interface that takes over internet access
    // while the cellular WAN stays on standby.
    var relay_active: Bool? = nil
    var relay_mode: String? = nil
    var relay_iface: String? = nil
    var eth_carrier: Bool? = nil
}

struct U60CellHubPayload: Decodable, Equatable {
    var sim: U60SIMInfo?
    var radio: [String: U60JSONValue]?
    var ims: U60IMSInfo?
    var calls: [U60VoiceCallItem]?
    var call_seq: UInt64?
    var audio: U60AudioStatus?
    var device: U60DeviceInfo? = nil
    var wan: U60WANInfo? = nil

    private enum CodingKeys: String, CodingKey {
        case sim, radio, ims, calls, call_seq, audio, device, wan
    }

    init(
        sim: U60SIMInfo? = nil,
        radio: [String: U60JSONValue]? = nil,
        ims: U60IMSInfo? = nil,
        calls: [U60VoiceCallItem]? = nil,
        call_seq: UInt64? = nil,
        audio: U60AudioStatus? = nil,
        device: U60DeviceInfo? = nil,
        wan: U60WANInfo? = nil
    ) {
        self.sim = sim
        self.radio = radio
        self.ims = ims
        self.calls = calls
        self.call_seq = call_seq
        self.audio = audio
        self.device = device
        self.wan = wan
    }
}

struct U60SMSItem: Decodable, Equatable {
    var id: String
    var number: String
    var content: String
    var date: String
    var tag: String
    var mem_store: String?

    private enum CodingKeys: String, CodingKey {
        case id, number, content, date, tag, mem_store
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try? container.decode(String.self, forKey: .id) {
            id = value
        } else if let value = try? container.decode(Int.self, forKey: .id) {
            id = String(value)
        } else if let value = try? container.decode(UInt64.self, forKey: .id) {
            id = String(value)
        } else if let value = try? container.decode(Double.self, forKey: .id) {
            id = value == value.rounded() ? String(Int64(value)) : String(value)
        } else {
            id = UUID().uuidString
        }
        number = try container.decodeIfPresent(String.self, forKey: .number) ?? ""
        content = try container.decodeIfPresent(String.self, forKey: .content) ?? ""
        date = try container.decodeIfPresent(String.self, forKey: .date) ?? ""
        if let value = try? container.decode(String.self, forKey: .tag) {
            tag = value
        } else if let value = try? container.decode(Int.self, forKey: .tag) {
            tag = String(value)
        } else {
            tag = "0"
        }
        mem_store = try? container.decodeIfPresent(String.self, forKey: .mem_store) ?? nil
    }

    init(id: String, number: String, content: String, date: String, tag: String, mem_store: String? = nil) {
        self.id = id
        self.number = number
        self.content = content
        self.date = date
        self.tag = tag
        self.mem_store = mem_store
    }
}

// MARK: - Pure text codec

enum U60TextCodec {
    /// Decode ZTE UTF-16BE hex content when it is clearly UCS-2. Otherwise
    /// return `raw` unchanged. Plain numeric verification codes are not harmed.
    static func decodeHexUCS2IfNeeded(_ raw: String) -> String {
        let stripped = raw.filter { !$0.isWhitespace }
        guard !stripped.isEmpty,
              stripped.count % 4 == 0,
              stripped.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return raw
        }

        let scalars = Array(stripped.unicodeScalars)
        func hexValue(_ scalar: Unicode.Scalar) -> UInt8 {
            let v = scalar.value
            if v >= 48 && v <= 57 { return UInt8(v - 48) }
            if v >= 97 && v <= 102 { return UInt8(v - 87) }
            if v >= 65 && v <= 70 { return UInt8(v - 55) }
            return 0
        }

        // Feature gate: original contains A-Fa-f OR first byte is 0x00 / 0x4E...0x9F.
        let hasLetter = scalars.contains { scalar in
            let v = scalar.value
            return (v >= 97 && v <= 102) || (v >= 65 && v <= 70)
        }
        let firstByte = (hexValue(scalars[0]) << 4) | hexValue(scalars[1])
        let firstByteFeature = firstByte == 0x00 || (firstByte >= 0x4E && firstByte <= 0x9F)
        guard hasLetter || firstByteFeature else { return raw }

        // Parse big-endian UInt16 units.
        var units: [UInt16] = []
        units.reserveCapacity(scalars.count / 4)
        var index = 0
        while index + 3 < scalars.count {
            let hi = (hexValue(scalars[index]) << 4) | hexValue(scalars[index + 1])
            let lo = (hexValue(scalars[index + 2]) << 4) | hexValue(scalars[index + 3])
            units.append((UInt16(hi) << 8) | UInt16(lo))
            index += 4
        }

        // Some ZTE firmware pads UCS-2 payloads with NUL code units; trim
        // them so the text decodes cleanly instead of tripping the control
        // check below.
        while units.last == 0 {
            units.removeLast()
        }

        // Decode UTF-16BE with strict validation; reject unpaired surrogates.
        var result = String.UnicodeScalarView()
        var i = 0
        while i < units.count {
            let unit = units[i]
            if unit >= 0xD800 && unit <= 0xDBFF {
                // high surrogate: require a following low surrogate.
                guard i + 1 < units.count else { return raw }
                let low = units[i + 1]
                guard low >= 0xDC00 && low <= 0xDFFF else { return raw }
                let value = 0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(low) - 0xDC00)
                guard let scalar = Unicode.Scalar(value) else { return raw }
                result.append(scalar)
                i += 2
            } else if unit >= 0xDC00 && unit <= 0xDFFF {
                return raw // unpaired low surrogate
            } else {
                guard let scalar = Unicode.Scalar(unit) else { return raw }
                result.append(scalar)
                i += 1
            }
        }

        var decoded = String(result)
        // Carrier replies (e.g. 10001 balance SMS) embed CRLF/LF inside the
        // UCS-2 payload; normalize to plain "\n" so multi-line messages
        // decode instead of being rejected as control-containing.
        decoded = decoded
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !decoded.isEmpty else { return raw }
        // Reject control-only / control-containing output; require at least one
        // non-control, non-whitespace scalar. Valid Unicode scalars only.
        var hasNonControl = false
        for scalar in decoded.unicodeScalars {
            if isControlScalar(scalar) { return raw }
            if !scalar.properties.isWhitespace { hasNonControl = true }
        }
        guard hasNonControl else { return raw }
        return decoded
    }

    private static func isControlScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        // Tab / LF / CR are legitimate message separators in SMS text.
        if v == 0x09 || v == 0x0A || v == 0x0D { return false }
        if v < 0x20 { return true }
        if v == 0x7F { return true }
        if v >= 0x80 && v <= 0x9F { return true }
        return false
    }

    /// Parse ZTE `"YY,MM,DD,HH,mm,ss,+TZ"`, `"YY/MM/DD,HH:mm:ss+TZ"`
    /// (TZ in 15-minute units, year = 2000 + YY), ISO8601, `"yyyy-MM-dd HH:mm:ss"`,
    /// or Unix seconds.
    static func parseZTEDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Unix seconds (pure numeric, allow leading '-' and a fractional part).
        if isUnixSeconds(trimmed) {
            return Double(trimmed).map { Date(timeIntervalSince1970: $0) }
        }

        // ZTE comma form: YY,MM,DD,HH,mm,ss,+TZ
        if let date = parseZTEComma(trimmed) { return date }
        // ZTE slash form: YY/MM/DD,HH:mm:ss+TZ
        if let date = parseZTESlash(trimmed) { return date }

        // ISO8601 (with or without timezone).
        if let date = parseISO8601(trimmed) { return date }

        // "yyyy-MM-dd HH:mm:ss"
        if let date = parsePlainDateTime(trimmed) { return date }

        return nil
    }

    private static func isUnixSeconds(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        var t = s
        if t.first == "-" { t.removeFirst() }
        if t.isEmpty { return false }
        var seenDot = false
        for ch in t {
            if ch == "." {
                if seenDot { return false }
                seenDot = true
            } else if !ch.isNumber {
                return false
            }
        }
        // Require at least 4 digits so small ZTE pieces don't match.
        let digits = t.filter { $0.isNumber }
        return digits.count >= 4 && Double(s) != nil
    }

    private static func parseZTEComma(_ s: String) -> Date? {
        // Strip a trailing timezone field handled within.
        let parts = s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 6 else { return nil }
        guard let yy = Int(parts[0]), let mo = Int(parts[1]), let d = Int(parts[2]),
              let h = Int(parts[3]), let mi = Int(parts[4]), let sec = Int(parts[5]) else {
            return nil
        }
        // parts[1] must be 1...12 etc.; reject ISO-like "2026,11,30,..." by year length.
        if parts[0].count > 2 { return nil }
        var tzMinutes = 0
        var timeZone = TimeZone(identifier: "UTC")!
        if parts.count >= 7 {
            // `zte_libwms_send_sms` stores outgoing messages with a bare "0"
            // timezone token while the clock components are local wall-clock
            // time (the router's RIL reports local time even under TZ=UTC).
            // Signed forms like "+0", "+32" or "-32" stay UTC-relative.
            let rawTZ = parts[6].trimmingCharacters(in: .whitespaces)
            if rawTZ == "0" {
                timeZone = TimeZone.current
            } else {
                tzMinutes = parseTZMinutes(rawTZ)
            }
        } else {
            // timezone could be glued to seconds e.g. "12+32"
            if let glued = extractGluedTZ(parts[5]) { tzMinutes = glued.tz; }
        }
        // Re-extract seconds cleanly if glued.
        var secValue = sec
        if let glued = extractGluedTZ(parts[5]) { secValue = glued.seconds }
        return makeZTEDate(
            year: 2000 + yy, month: mo, day: d, hour: h, minute: mi, second: secValue,
            timeZone: timeZone, tzMinutes: tzMinutes
        )
    }

    private static func parseZTESlash(_ s: String) -> Date? {
        // YY/MM/DD,HH:mm:ss+TZ
        let dateTime = s.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard dateTime.count == 2 else { return nil }
        let dateParts = dateTime[0].split(separator: "/").map { String($0) }
        guard dateParts.count == 3,
              let yy = Int(dateParts[0]), let mo = Int(dateParts[1]), let d = Int(dateParts[2]),
              dateParts[0].count <= 2 else { return nil }

        var timeString = dateTime[1]
        var tzMinutes = 0
        // timezone glued with +/- after seconds
        if let range = timeString.range(of: #"[+-]\d+$"#, options: .regularExpression) {
            tzMinutes = parseTZMinutes(String(timeString[range]))
            timeString.removeSubrange(range)
        }
        let timeParts = timeString.split(separator: ":").map { String($0) }
        guard timeParts.count == 3,
              let h = Int(timeParts[0]), let mi = Int(timeParts[1]), let sec = Int(timeParts[2]) else {
            return nil
        }
        return makeZTEDate(year: 2000 + yy, month: mo, day: d, hour: h, minute: mi, second: sec, tzMinutes: tzMinutes)
    }

    private static func extractGluedTZ(_ s: String) -> (seconds: Int, tz: Int)? {
        // "12+32" or "12-32"
        guard let range = s.range(of: #"[+-]\d+$"#, options: .regularExpression) else { return nil }
        let tzPart = String(s[range])
        let secPart = String(s[s.startIndex..<range.lowerBound])
        guard let sec = Int(secPart) else { return nil }
        return (sec, parseTZMinutes(tzPart))
    }

    private static func parseTZMinutes(_ s: String) -> Int {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return 0 }
        // "+32" / "-32" / "32". Some forms use "+08:00"; support both.
        if trimmed.contains(":") {
            var sign = 1
            var body = trimmed
            if body.hasPrefix("+") { body.removeFirst() }
            else if body.hasPrefix("-") { sign = -1; body.removeFirst() }
            let hm = body.split(separator: ":").map { Int($0) ?? 0 }
            let hours = hm.count > 0 ? hm[0] : 0
            let mins = hm.count > 1 ? hm[1] : 0
            return sign * (hours * 60 + mins)
        }
        var sign = 1
        var body = trimmed
        if body.hasPrefix("+") { body.removeFirst() }
        else if body.hasPrefix("-") { sign = -1; body.removeFirst() }
        guard let quarters = Int(body) else { return 0 }
        return sign * quarters * 15
    }

    private static func makeZTEDate(
        year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int,
        timeZone: TimeZone = TimeZone(identifier: "UTC")!, tzMinutes: Int
    ) -> Date? {
        guard (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...61).contains(second) else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = min(59, second)
        guard let zoneBase = calendar.date(from: components) else { return nil }
        // Local time = zone time + tz; absolute time = zone time - tz. With
        // `timeZone` set to the wall-clock zone itself `tzMinutes` is 0 and
        // the components are read directly in that zone.
        return zoneBase.addingTimeInterval(TimeInterval(-tzMinutes * 60))
    }

    private static func parseISO8601(_ s: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: s) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: s) { return date }
        // ISO without timezone -> treat as UTC.
        formatter.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate]
        if let date = formatter.date(from: s) { return date }
        return nil
    }

    private static func parsePlainDateTime(_ s: String) -> Date? {
        let formats = ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone.current
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: s) { return date }
        }
        return nil
    }

    /// `http://[fd00:60::1]:9090` -> `fd00:60::1`; `http://192.168.0.1:9090`
    /// -> `192.168.0.1`. Square brackets stripped.
    static func extractHost(from baseURL: URL) -> String? {
        if let host = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)?.host, !host.isEmpty {
            return stripBrackets(host)
        }
        if let host = baseURL.host, !host.isEmpty { return stripBrackets(host) }
        // Manual fallback.
        var string = baseURL.absoluteString
        if let schemeRange = string.range(of: "://") { string = String(string[schemeRange.upperBound...]) }
        if let slash = string.firstIndex(of: "/") { string = String(string[string.startIndex..<slash]) }
        if let at = string.lastIndex(of: "@") { string = String(string[string.index(after: at)...]) }
        // bracketed IPv6
        if string.hasPrefix("[") {
            if let close = string.firstIndex(of: "]") { return stripBrackets(String(string[string.index(after: string.startIndex)..<close])) }
        }
        // strip port
        if let colon = string.lastIndex(of: ":") {
            let hostPart = String(string[string.startIndex..<colon])
            // not an unbracketed IPv6 literal
            if !hostPart.contains(":") { return stripBrackets(hostPart) }
        }
        return stripBrackets(string)
    }

    private static func stripBrackets(_ host: String) -> String {
        var h = host
        if h.hasPrefix("[") { h.removeFirst() }
        if h.hasSuffix("]") { h.removeLast() }
        return h
    }
}

// MARK: - HTTP client

private struct U60LoginData: Decodable, Equatable {
    let token: String?
    let access_token: String?

    var resolvedToken: String? { token ?? access_token }
}

private struct U60ATResponse: Decodable, Equatable {
    let output: String?
    let result: String?
    let response: String?
    let text: String?
}


private final class LockedDataTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelledBeforeStart = false

    func bindAndResume(_ created: URLSessionDataTask) {
        let shouldCancel: Bool = lock.withLock {
            if self.cancelledBeforeStart {
                return true
            }
            self.task = created
            return false
        }
        if shouldCancel {
            created.cancel()
        } else {
            created.resume()
        }
    }

    func cancel() {
        let existing: URLSessionDataTask? = lock.withLock {
            self.cancelledBeforeStart = true
            return self.task
        }
        existing?.cancel()
    }
}

/// Wraps `URLSession` so `dataTask(with:completionHandler:)` creation and
/// `invalidateAndCancel()` are serialized under one lock. Foundation's async
/// `URLSession.data(for:)` hops off the caller's actor before creating the
/// underlying `URLSessionDataTask`, which otherwise lets `invalidate()` race
/// in between and raise an uncatchable `NSGenericException`.
private final class InvalidatableURLSession: @unchecked Sendable {
    private let lock = NSLock()
    private let session: URLSession
    private var invalidated = false

    init(session: URLSession) {
        self.session = session
    }

    func invalidate() {
        lock.withLock {
            guard !self.invalidated else { return }
            self.invalidated = true
            self.session.invalidateAndCancel()
        }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let taskBox = LockedDataTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
                let createdTask: URLSessionDataTask? = self.lock.withLock {
                    guard !self.invalidated else { return nil }
                    return self.session.dataTask(with: request) { data, response, error in
                        if let error {
                            continuation.resume(throwing: U60APIError.transport(error.localizedDescription))
                        } else if let data, let response {
                            continuation.resume(returning: (data, response))
                        } else {
                            continuation.resume(throwing: U60APIError.transport("Empty URLSession response"))
                        }
                    }
                }
                guard let createdTask else {
                    continuation.resume(throwing: U60APIError.transport("U60 client invalidated"))
                    return
                }
                taskBox.bindAndResume(createdTask)
            }
        } onCancel: {
            taskBox.cancel()
        }
    }
}

actor U60APIClient {
    private let session: InvalidatableURLSession
    private let candidatesProvider: @Sendable () -> [URL]
    private let passwordProvider: @Sendable () -> String

    private var activeBaseURL: URL?
    private var activeBaseSelectedAt: Date?
    private var token: String?

    init(
        candidates: [URL],
        passwordProvider: @escaping @Sendable () -> String,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) {
        let snapshot = candidates
        self.candidatesProvider = { snapshot }
        self.passwordProvider = passwordProvider
        self.session = InvalidatableURLSession(session: Self.makeSession(configuration: sessionConfiguration))
    }

    init(
        candidatesProvider: @escaping @Sendable () -> [URL],
        passwordProvider: @escaping @Sendable () -> String,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.candidatesProvider = candidatesProvider
        self.passwordProvider = passwordProvider
        self.session = InvalidatableURLSession(session: Self.makeSession(configuration: sessionConfiguration))
    }

    /// Builds the backing session. `nil` keeps the production `.ephemeral`
    /// configuration; tests inject a configuration carrying a `URLProtocol`
    /// mock via `sessionConfiguration`.
    private nonisolated static func makeSession(configuration: URLSessionConfiguration?) -> URLSession {
        let configuration = configuration ?? {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 3.0
            configuration.timeoutIntervalForResource = 15.0
            configuration.waitsForConnectivity = false
            // LAN router endpoints ([fd00:60::1] / 192.168.0.1) must bypass any
            // macOS system HTTP/SOCKS proxy so local requests never fail 403/502.
            configuration.connectionProxyDictionary = [:]
            return configuration
        }()
        return URLSession(configuration: configuration)
    }

    /// Tears down the backing session: pending and keep-alive requests on a
    /// stale Wi‑Fi IP fail immediately instead of hanging until the request
    /// timeout, so a rebuilt client can take over without socket residue.
    func invalidate() {
        session.invalidate()
    }

    // MARK: API

    func fetchCellHub(timeout: TimeInterval = 1.8) async throws -> (payload: U60CellHubPayload, baseURL: URL) {
        let (payload, base): (U60CellHubPayload, URL) = try await requestWithBase(
            method: "GET", path: "/api/voice/cell-hub", body: nil, authenticated: true,
            as: U60CellHubPayload.self, timeout: timeout
        )
        return (payload, base)
    }

    func dial(number: String) async throws -> (descriptor: U60AudioDescriptor, baseURL: URL) {
        let body = try jsonBody(["number": number])
        let (descriptor, base): (U60AudioDescriptor, URL) = try await requestWithBase(
            method: "POST", path: "/api/voice/dial", body: body, authenticated: true,
            as: U60AudioDescriptor.self, timeout: 4.0
        )
        return (descriptor, base)
    }

    func answer() async throws -> (descriptor: U60AudioDescriptor, baseURL: URL) {
        let (descriptor, base): (U60AudioDescriptor, URL) = try await requestWithBase(
            method: "POST", path: "/api/voice/answer", body: nil, authenticated: true, as: U60AudioDescriptor.self
        )
        return (descriptor, base)
    }

    func hangup() async throws {
        try await requestVoid(method: "POST", path: "/api/voice/hangup", body: nil, authenticated: true)
    }

    func sendDTMF(digits: String) async throws {
        let body = try jsonBody(["digits": digits])
        try await requestVoid(method: "POST", path: "/api/voice/dtmf", body: body, authenticated: true)
    }

    func startAudioBridge() async throws -> (descriptor: U60AudioDescriptor, baseURL: URL) {
        let (descriptor, base): (U60AudioDescriptor, URL) = try await requestWithBase(
            method: "POST", path: "/api/voice/audio/start", body: nil, authenticated: true, as: U60AudioDescriptor.self
        )
        return (descriptor, base)
    }

    func stopAudioBridge() async throws {
        try await requestVoid(method: "POST", path: "/api/voice/audio/stop", body: nil, authenticated: true)
    }

    func fetchSMSList(page: Int = 0, perPage: Int = 200) async throws -> [U60SMSItem] {
        let body = try jsonBody(["page": page, "per_page": perPage])
        let (wrapper, _): (SMSListWrapper, URL) = try await requestWithBase(
            method: "POST", path: "/api/sms/list", body: body, authenticated: true, as: SMSListWrapper.self
        )
        return wrapper.items
    }

    func sendSMS(number: String, message: String) async throws {
        let body = try jsonBody(["number": number, "message": message])
        try await requestVoid(
            method: "POST", path: "/api/sms/send", body: body, authenticated: true, timeout: 12.0
        )
    }

    func deleteSMS(ids: [String]) async throws {
        try await postSMSIDBatches(path: "/api/sms/delete", timeout: 12.0, ids: ids)
    }

    func markSMSRead(ids: [String]) async throws {
        try await postSMSIDBatches(path: "/api/sms/read", timeout: 3.0, ids: ids)
    }

    /// Sends positive unsigned integer SMS IDs in batches of up to 100 to match
    /// `zte-agent`'s `SmsIds { ids: Vec<u64> }` contract (`1...100`, non-zero).
    private func postSMSIDBatches(path: String, timeout: TimeInterval, ids: [String]) async throws {
        let numericIDs = ids
            .compactMap { UInt64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { $0 > 0 }
        guard !numericIDs.isEmpty else { return }
        for start in stride(from: 0, to: numericIDs.count, by: 100) {
            let chunk = Array(numericIDs[start..<min(start + 100, numericIDs.count)])
            let body = try jsonBody(["ids": chunk])
            try await requestVoid(
                method: "POST", path: path, body: body, authenticated: true, timeout: timeout
            )
        }
    }

    /// Enable or disable the router's cellular WAN data connection.
    /// `preferCellular` tells the router whether cellular should win over a
    /// wired/Wi-Fi relay upstream; omitted when `nil`.
    func setWANEnabled(_ enabled: Bool, preferCellular: Bool? = nil) async throws {
        var payload: [String: Any] = ["enabled": enabled]
        if let preferCellular {
            payload["prefer_cellular"] = preferCellular
        }
        let body = try jsonBody(payload)
        try await requestVoid(
            method: "POST", path: "/api/voice/wan", body: body, authenticated: true, timeout: 6.0
        )
    }

    func setNetworkMode(_ netSelect: String) async throws {
        let body = try jsonBody(["net_select": netSelect])
        try await requestVoid(method: "PUT", path: "/api/modem/network-mode", body: body, authenticated: true)
    }

    func sendAT(command: String, timeout: Int = 5) async throws -> String {
        let body = try jsonBody(["command": command, "timeout": timeout])
        do {
            let (envelope, _): (U60Envelope<String>, URL) = try await requestEnvelope(
                method: "POST", path: "/api/at/send", body: body, authenticated: true,
                as: String.self, timeout: 12.0
            )
            if let data = envelope.data { return data }
        } catch {
            // fall through to object form
        }
        let (envelope, _): (U60Envelope<U60ATResponse>, URL) = try await requestEnvelope(
            method: "POST", path: "/api/at/send", body: body, authenticated: true,
            as: U60ATResponse.self, timeout: 12.0
        )
        let payload = envelope.data
        return payload?.output ?? payload?.result ?? payload?.response ?? payload?.text ?? ""
    }

    // MARK: core request

    private func orderedCandidates() -> [URL] {
        var list = candidatesProvider()
        var seen = Set<URL>()
        list = list.filter { seen.insert($0).inserted }
        if let active = activeBaseURL, let index = list.firstIndex(of: active), index != 0 {
            // Keep a fallback endpoint (e.g. `192.168.0.1:9090`) promoted only
            // while it was chosen recently; after 20s the primary candidate
            // (e.g. `[fd00:60::1]:9090`) gets probed first again.
            let recentlySelected = activeBaseSelectedAt.map {
                Date().timeIntervalSince($0) < 20.0
            } ?? false
            if recentlySelected {
                list.remove(at: index)
                list.insert(active, at: 0)
            }
        }
        return list
    }

    private func requestWithBase<T: Decodable & Equatable>(
        method: String, path: String, body: Data?, authenticated: Bool, as type: T.Type,
        timeout: TimeInterval = 3.0
    ) async throws -> (T, URL) {
        let (envelope, base): (U60Envelope<T>, URL) = try await requestEnvelope(
            method: method, path: path, body: body, authenticated: authenticated, as: type,
            timeout: timeout
        )
        guard let data = envelope.data else { throw U60APIError.envelope(error: envelope.error ?? "missing data") }
        return (data, base)
    }

    private func requestVoid(
        method: String, path: String, body: Data?, authenticated: Bool,
        timeout: TimeInterval = 3.0
    ) async throws {
        let _: (U60Envelope<EmptyResponse>, URL) = try await requestEnvelope(
            method: method, path: path, body: body, authenticated: authenticated, as: EmptyResponse.self,
            timeout: timeout
        )
    }

    private func requestEnvelope<T: Decodable & Equatable>(
        method: String, path: String, body: Data?, authenticated: Bool, as type: T.Type,
        timeout: TimeInterval = 3.0
    ) async throws -> (U60Envelope<T>, URL) {
        let candidates = orderedCandidates()
        guard !candidates.isEmpty else { throw U60APIError.noCandidates }
        var lastError: Error = U60APIError.noCandidates
        for base in candidates {
            do {
                let envelope = try await requestOnce(
                    base: base, method: method, path: path, body: body, authenticated: authenticated,
                    as: type, retryAuth: true, timeout: timeout
                )
                if activeBaseURL != base || base == candidates.first {
                    activeBaseSelectedAt = Date()
                }
                activeBaseURL = base
                return (envelope, base)
            } catch {
                lastError = error
                if activeBaseURL == base {
                    activeBaseURL = nil
                    activeBaseSelectedAt = nil
                }
                token = nil
            }
        }
        throw lastError
    }

    private func requestOnce<T: Decodable & Equatable>(
        base: URL, method: String, path: String, body: Data?, authenticated: Bool, as type: T.Type,
        retryAuth: Bool, timeout: TimeInterval = 3.0
    ) async throws -> U60Envelope<T> {
        if authenticated, token == nil {
            try await login(base: base, timeout: timeout)
        }
        let url: URL
        if let resolved = URL(string: path, relativeTo: base)?.absoluteURL {
            url = resolved
        } else {
            url = base.appendingPathComponent(String(path.drop(while: { $0 == "/" })))
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.httpBody = body
        if authenticated, let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0

        if status == 401, authenticated, retryAuth {
            token = nil
            try await login(base: base, timeout: timeout)
            return try await requestOnce(
                base: base, method: method, path: path, body: body, authenticated: authenticated,
                as: type, retryAuth: false, timeout: timeout
            )
        }
        guard (200...299).contains(status) else {
            throw U60APIError.http(status: status, body: String(data: data, encoding: .utf8) ?? "")
        }

        let trimmed = data.filter { !($0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09) }
        if trimmed.isEmpty {
            return U60Envelope(ok: true, data: nil, error: nil)
        }

        do {
            return try JSONDecoder().decode(U60Envelope<T>.self, from: data)
        } catch {
            if let bare = try? JSONDecoder().decode(T.self, from: data) {
                return U60Envelope(ok: true, data: bare, error: nil)
            }
            throw U60APIError.decoding(error.localizedDescription)
        }
    }

    private func login(base: URL, timeout: TimeInterval = 3.0) async throws {
        guard let url = URL(string: "/api/auth/login", relativeTo: base)?.absoluteURL else {
            throw U60APIError.invalidBaseURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try jsonBody(["password": passwordProvider()])
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else { throw U60APIError.unauthorized }
        let envelope = try JSONDecoder().decode(U60Envelope<U60LoginData>.self, from: data)
        guard let token = envelope.data?.resolvedToken, !token.isEmpty else { throw U60APIError.unauthorized }
        self.token = token
    }

    private func jsonBody(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [])
    }
}

/// Decodable no-content marker.
struct EmptyResponse: Decodable, Equatable { init() {} }

/// Flexible SMS list payload: a bare array or `{items|list|sms|messages: [...]}`.
struct SMSListWrapper: Decodable, Equatable {
    let items: [U60SMSItem]

    init(from decoder: Decoder) throws {
        if let array = try? [U60SMSItem](from: decoder) {
            items = array
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let array = try container.decodeIfPresent([U60SMSItem].self, forKey: .items) { items = array; return }
        if let array = try container.decodeIfPresent([U60SMSItem].self, forKey: .list) { items = array; return }
        if let array = try container.decodeIfPresent([U60SMSItem].self, forKey: .sms) { items = array; return }
        if let array = try container.decodeIfPresent([U60SMSItem].self, forKey: .messages) { items = array; return }
        items = []
    }

    private enum CodingKeys: String, CodingKey { case items, list, sms, messages }
}
