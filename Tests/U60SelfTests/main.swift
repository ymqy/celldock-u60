import CryptoKit
import Foundation

// MARK: - tiny test harness

var failures = 0
var checks = 0

func check(_ condition: Bool, _ message: String, file: String = #file, line: Int = #line) {
    checks += 1
    if !condition {
        failures += 1
        FileHandle.standardError.write(Data("FAIL [\(file):\(line)] \(message)\n".utf8))
    }
}

func checkEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ message: String, file: String = #file, line: Int = #line) {
    checks += 1
    if lhs != rhs {
        failures += 1
        FileHandle.standardError.write(Data("FAIL [\(file):\(line)] \(message): \(lhs) != \(rhs)\n".utf8))
    }
}

/// Result holder for async HTTP tests: written on a detached task, read on
/// the main thread after the completion semaphore fires.
final class U60AsyncBox: @unchecked Sendable {
    var payload: U60CellHubPayload?
    var baseURL: URL?
    var error: Error?
}

/// Bridges one async test into the top-level script: runs `work` on a
/// detached task (never the main actor, so the semaphore below cannot
/// deadlock it) and blocks the process until it finishes, guaranteeing all
/// assertions complete before the process exits.
func runAsyncTest(_ work: @escaping @Sendable () async -> Void) {
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached(priority: .userInitiated) {
        await work()
        semaphore.signal()
    }
    let outcome = semaphore.wait(timeout: .now() + 15)
    check(outcome == .success, "async test finished before timeout")
}

// MARK: - G.711 µ-law

do {
    // silence
    checkEqual(U60MuLawCodec.decode(0xFF), 0, "0xFF -> 0")
    checkEqual(U60MuLawCodec.encode(0), 0xFF, "encode(0) == 0xFF")
    checkEqual(U60MuLawCodec.decode(0xFF), 0, "decode(0xFF) == 0")

    // round-trip approximate for a range of samples
    for sample in stride(from: -30000, through: 30000, by: 1234) {
        let value = Int16(clamping: sample)
        let decoded = U60MuLawCodec.decode(U60MuLawCodec.encode(value))
        let tolerance = max(16, abs(Int(value)) / 16)
        check(abs(Int(decoded) - Int(value)) <= tolerance,
              "ulaw round trip \(value) -> \(decoded)")
    }

    // known reference points. This codec uses the convention
    // `encode(+full) == 0x80` / `encode(-full) == 0x00` (see encode checks
    // below), so decode must mirror it: decode(0x80) is the positive extreme.
    checkEqual(U60MuLawCodec.decode(0x80), Int16(32124), "decode(0x80)")
    checkEqual(U60MuLawCodec.decode(0x00), Int16(-32124), "decode(0x00)")
    checkEqual(U60MuLawCodec.encode(Int16.max), 0x80, "encode(max)")
    checkEqual(U60MuLawCodec.encode(Int16.min), 0x00, "encode(min)")

    // PCM16 LE <-> µ-law bulk
    var pcm = Data()
    for s in [Int16(0), 100, -100, 1000, -1000, 5000, -5000, Int16.max, Int16.min] {
        var le = s.littleEndian
        withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
    }
    let ulaw = U60MuLawCodec.encodePCM16LittleEndian(pcm)
    checkEqual(ulaw.count, 9, "ulaw count")
    let back = U60MuLawCodec.decodeToPCM16LittleEndian(ulaw)
    checkEqual(back.count, pcm.count, "pcm back count")
    // silence byte stream maps to zeros
    let zeros = U60MuLawCodec.decodeToPCM16LittleEndian(Data(repeating: 0xFF, count: 160))
    checkEqual(zeros.count, 320, "silence -> 320B")
    check(zeros.allSatisfy { $0 == 0 }, "silence -> zeros")
}

// MARK: - U60A packet

do {
    let key = (0..<16).map { UInt8($0) }
    let payload = Data([1, 2, 3, 4, 5])
    let packet = U60AudioPacket(type: .audio, flags: 0, seq: 0x1234, timestamp: 0xDEADBEEF, key: key, payload: payload)
    let encoded = packet.encoded()

    checkEqual(U60AudioPacket.magic, Data("U60A".utf8), "magic")
    checkEqual(U60AudioPacket.headerSize, 28, "headerSize == 28")
    checkEqual(encoded.count, 28 + payload.count, "encoded size")
    checkEqual(Array(encoded.prefix(4)), Array("U60A".utf8), "magic bytes")
    checkEqual(encoded[4], 0, "type audio")
    checkEqual(encoded[6], 0x12, "seq big-endian hi")
    checkEqual(encoded[7], 0x34, "seq big-endian lo")
    checkEqual(encoded[8], 0xDE, "ts big-endian 0")
    checkEqual(encoded[9], 0xAD, "ts big-endian 1")
    checkEqual(encoded[10], 0xBE, "ts big-endian 2")
    checkEqual(encoded[11], 0xEF, "ts big-endian 3")
    checkEqual(Array(encoded[12..<28]), key, "key 16 bytes")

    // decode round trip
    let decoded = U60AudioPacket.decode(encoded)
    check(decoded != nil, "decode round trip")
    checkEqual(decoded?.type, .audio, "decoded type")
    checkEqual(decoded?.seq, 0x1234, "decoded seq")
    checkEqual(decoded?.timestamp, 0xDEADBEEF, "decoded timestamp")
    checkEqual(decoded?.key, key, "decoded key")
    checkEqual(decoded?.payload, payload, "decoded payload")

    // key filtering
    check(U60AudioPacket.decode(encoded, expectedKey: key) != nil, "matching key passes")
    var wrong = key; wrong[0] = 0xFF
    check(U60AudioPacket.decode(encoded, expectedKey: wrong) == nil, "wrong key filtered")
    check(U60AudioPacket.decode(encoded, expectedKey: nil) != nil, "nil key passes")

    // short / bad magic rejected
    check(U60AudioPacket.decode(Data([0, 1, 2])) == nil, "too short rejected")
    var badMagic = encoded; badMagic[0] = 0x58
    check(U60AudioPacket.decode(badMagic) == nil, "bad magic rejected")

    // hello / bye types
    let hello = U60AudioPacket(type: .hello, flags: 0, seq: 0, timestamp: 0, key: key, payload: Data()).encoded()
    checkEqual(U60AudioPacket.decode(hello)?.type, .hello, "hello type")
    let bye = U60AudioPacket(type: .bye, flags: 0, seq: 0, timestamp: 0, key: key, payload: Data()).encoded()
    checkEqual(U60AudioPacket.decode(bye)?.type, .bye, "bye type")
}

// MARK: - U60TextCodec

do {
    // UTF-16BE hex
    checkEqual(U60TextCodec.decodeHexUCS2IfNeeded("4E2D56FD75354FE1"), "中国电信", "4E2D56FD75354FE1 -> 中国电信")
    checkEqual(U60TextCodec.decodeHexUCS2IfNeeded("003100320033"), "123", "003100320033 -> 123")
    checkEqual(U60TextCodec.decodeHexUCS2IfNeeded("00480065006C006C006F"), "Hello", "UCS2 Hello")
    // plain values untouched
    checkEqual(U60TextCodec.decodeHexUCS2IfNeeded("1234"), "1234", "plain numeric 1234 untouched")
    checkEqual(U60TextCodec.decodeHexUCS2IfNeeded("12345678"), "12345678", "plain 8-digit code untouched")
    checkEqual(U60TextCodec.decodeHexUCS2IfNeeded("hello world"), "hello world", "plain english untouched")
    checkEqual(U60TextCodec.decodeHexUCS2IfNeeded("HELLO"), "HELLO", "plain english untouched 2")
    checkEqual(U60TextCodec.decodeHexUCS2IfNeeded(""), "", "empty untouched")
    checkEqual(U60TextCodec.decodeHexUCS2IfNeeded("not hex!"), "not hex!", "non-hex untouched")

    // Multi-line UCS-2 (carrier 10001 balance replies): LF / CRLF / trailing
    // NUL / tab must decode into clean multi-line text, not raw hex.
    checkEqual(
        U60TextCodec.decodeHexUCS2IfNeeded("5C0A656C000A4F59989D"), "尊敬\n余额",
        "multi-line UCS-2 LF preserved"
    )
    checkEqual(
        U60TextCodec.decodeHexUCS2IfNeeded("5C0A656C000D000A4F59989D"), "尊敬\n余额",
        "multi-line UCS-2 CRLF normalized to LF"
    )
    checkEqual(
        U60TextCodec.decodeHexUCS2IfNeeded("5C0A656C000D4F59989D"), "尊敬\n余额",
        "multi-line UCS-2 lone CR normalized to LF"
    )
    checkEqual(
        U60TextCodec.decodeHexUCS2IfNeeded("5C0A656C000A4F59989D0000"), "尊敬\n余额",
        "trailing NUL code units trimmed"
    )
    checkEqual(
        U60TextCodec.decodeHexUCS2IfNeeded("5C0A656C00000000"), "尊敬",
        "all trailing NULs trimmed"
    )
    checkEqual(U60TextCodec.decodeHexUCS2IfNeeded("0048006900090021"), "Hi\t!", "tab kept in UCS-2 text")
    // Control-only payloads still fall back to raw hex.
    checkEqual(U60TextCodec.decodeHexUCS2IfNeeded("000A000A000A"), "000A000A000A", "newline-only -> raw hex")

    // extractHost
    let v6 = URL(string: "http://[fd00:60::1]:9090")!
    checkEqual(U60TextCodec.extractHost(from: v6), "fd00:60::1", "IPv6 bracket strip")
    let v4 = URL(string: "http://192.168.0.1:9090")!
    checkEqual(U60TextCodec.extractHost(from: v4), "192.168.0.1", "IPv4 host")
}

// MARK: - ZTE date parsing

do {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!

    func utcComponents(_ date: Date) -> (Int, Int, Int, Int, Int, Int) {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return (c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    // ZTE comma form "26,11,30,18,05,12,+32", TZ 15-min units, year=2000+YY.
    if let d = U60TextCodec.parseZTEDate("26,11,30,18,05,12,+32") {
        let c = utcComponents(d)
        // +32 quarters = +8h; UTC = local - 8h = 10:05:12
        check(c == (2026, 11, 30, 10, 5, 12), "ZTE comma +TZ -> UTC \(c)")
    } else {
        check(false, "ZTE comma form parsed")
    }

    // ZTE slash form "26/11/30,18:05:12+32"
    if let d = U60TextCodec.parseZTEDate("26/11/30,18:05:12+32") {
        let c = utcComponents(d)
        check(c == (2026, 11, 30, 10, 5, 12), "ZTE slash +TZ -> UTC \(c)")
    } else {
        check(false, "ZTE slash form parsed")
    }

    // negative TZ: local 18:05:12 at UTC-8 -> UTC 26:05:12 rolls over to the
    // next day, so the normalized components are Dec 1 02:05:12.
    if let d = U60TextCodec.parseZTEDate("26,11,30,18,05,12,-32") {
        let c = utcComponents(d)
        check(c == (2026, 12, 1, 2, 5, 12), "ZTE negative TZ \(c)")
    } else {
        check(false, "ZTE negative TZ parsed")
    }

    // Bare "0" timezone (zte_libwms_send_sms outgoing form): the clock
    // components are local wall-clock time, not UTC.
    if let d = U60TextCodec.parseZTEDate("26,12,01,06,36,31,0") {
        var localCalendar = Calendar(identifier: .gregorian)
        localCalendar.timeZone = TimeZone.current
        let c = localCalendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
        check(
            (c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
                == (2026, 12, 1, 6, 36, 31),
            "ZTE bare-0 TZ -> TimeZone.current wall clock"
        )
    } else {
        check(false, "ZTE bare-0 TZ parsed")
    }

    // Signed "+0" is still UTC-relative, distinct from the bare "0" form.
    if let d = U60TextCodec.parseZTEDate("26,12,01,06,36,31,+0") {
        let c = utcComponents(d)
        check(c == (2026, 12, 1, 6, 36, 31), "ZTE +0 -> UTC \(c)")
    } else {
        check(false, "ZTE +0 parsed")
    }

    // "+32" keeps parsing against UTC + offset.
    if let d = U60TextCodec.parseZTEDate("26,12,01,06,36,31,+32") {
        let c = utcComponents(d)
        // +32 quarters = +8h; UTC = wall clock - 8h = 22:36:31 the day before.
        check(c == (2026, 11, 30, 22, 36, 31), "ZTE +32 -> UTC+offset \(c)")
    } else {
        check(false, "ZTE +32 parsed")
    }

    // ISO8601
    check(U60TextCodec.parseZTEDate("2026-11-30T18:05:12Z") != nil, "ISO8601 parsed")
    if let d = U60TextCodec.parseZTEDate("2026-11-30T18:05:12Z") {
        check(utcComponents(d) == (2026, 11, 30, 18, 5, 12), "ISO8601 UTC")
    }

    // "yyyy-MM-dd HH:mm:ss"
    check(U60TextCodec.parseZTEDate("2026-11-30 18:05:12") != nil, "yyyy-MM-dd HH:mm:ss parsed")

    // Unix seconds
    if let d = U60TextCodec.parseZTEDate("1764521112") {
        check(abs(d.timeIntervalSince1970 - 1_764_521_112) < 0.5, "unix seconds")
    } else {
        check(false, "unix seconds parsed")
    }

    check(U60TextCodec.parseZTEDate("not a date") == nil, "garbage -> nil")
    check(U60TextCodec.parseZTEDate("") == nil, "empty -> nil")
}

// MARK: - U60ConnectionConfig

do {
    let config = U60ConnectionConfig()
    checkEqual(config.isEnabled, true, "isEnabled default true")
    checkEqual(config.endpointMode, .autoDualStack, "endpointMode default autoDualStack")
    checkEqual(config.customBaseURL, "http://[fd00:60::1]:9090", "customBaseURL default")
    checkEqual(config.displayName, "ZTE U60 Pro", "displayName default")

    // Missing isEnabled in stored JSON must decode as enabled (first launch).
    let decodedEmpty = try? JSONDecoder().decode(U60ConnectionConfig.self, from: Data("{}".utf8))
    checkEqual(decodedEmpty?.isEnabled, true, "decoder missing isEnabled defaults true")

    // An explicit false must still decode as false.
    let decodedFalse = try? JSONDecoder().decode(U60ConnectionConfig.self, from: Data(#"{"isEnabled":false}"#.utf8))
    checkEqual(decodedFalse?.isEnabled, false, "decoder explicit false stays false")

    let dual = U60ConnectionConfig(endpointMode: .autoDualStack).candidateBaseURLs(env: [:])
    checkEqual(dual.count, 2, "dual stack count")
    checkEqual(dual[0].absoluteString, "http://[fd00:60::1]:9090", "IPv6 first")
    checkEqual(dual[1].absoluteString, "http://192.168.0.1:9090", "IPv4 fallback")

    let v6only = U60ConnectionConfig(endpointMode: .ipv6Default).candidateBaseURLs(env: [:])
    checkEqual(v6only.map(\.absoluteString), ["http://[fd00:60::1]:9090"], "ipv6 only")
    let v4only = U60ConnectionConfig(endpointMode: .ipv4Default).candidateBaseURLs(env: [:])
    checkEqual(v4only.map(\.absoluteString), ["http://192.168.0.1:9090"], "ipv4 only")

    // trailing slash normalized
    let custom = U60ConnectionConfig(endpointMode: .custom, customBaseURL: "http://192.168.0.1:9090/").candidateBaseURLs(env: [:])
    checkEqual(custom.map(\.absoluteString), ["http://192.168.0.1:9090"], "trailing slash dropped")

    // CELLDOCK_U60_URL placed first
    let withEnv = U60ConnectionConfig(endpointMode: .autoDualStack)
        .candidateBaseURLs(env: ["CELLDOCK_U60_URL": "http://10.0.0.2:9090/"])
    checkEqual(withEnv.first?.absoluteString, "http://10.0.0.2:9090", "env URL first")
    check(withEnv.contains { $0.absoluteString == "http://192.168.0.1:9090" }, "env keeps fallbacks")

    // module id
    checkEqual(CellularModuleID.u60Wireless.rawValue, "u60-wireless", "u60Wireless rawValue")
}

// MARK: - U60SnapshotMapper

do {
    let config = U60ConnectionConfig(isEnabled: true)
    let payload = U60CellHubPayload(
        sim: U60SIMInfo(
            ready: true, states: nil, slot: "1", iccid: nil, imsi: nil, msisdn: nil,
            operator: "46011", spn: nil, spn_decoded: nil, mcc: "460", mnc: "11", imei: nil
        ),
        radio: [
            "network_type": .string("LTE"),
            "lte_rsrp": .number(-95),
            "net_select": .string("Only_LTE")
        ],
        ims: U60IMSInfo(registered: true, service_enabled: true, checked_at: nil),
        calls: nil, call_seq: nil, audio: nil
    )
    let base = URL(string: "http://[fd00:60::1]:9090")
    let snapshot = U60SnapshotMapper.makeModemSnapshot(from: payload, baseURL: base, config: config)

    checkEqual(snapshot.state, .connected, "state connected")
    checkEqual(snapshot.lifecyclePhase, .normal, "lifecyclePhase normal")
    checkEqual(snapshot.usbIdentity, "ZTE:U60PRO", "usbIdentity ZTE:U60PRO")
    checkEqual(snapshot.usbVendorName, "ZTE", "usbVendorName ZTE")
    checkEqual(snapshot.usbProductName, config.displayName, "usbProductName")
    checkEqual(snapshot.hardwareFamily, .unknown, "hardwareFamily unknown")
    checkEqual(snapshot.voiceCapability, .supported(backend: .u60UDPBridge, verified: true), "voiceCapability u60 UDP bridge")
    checkEqual(snapshot.usbNetMode, nil, "usbNetMode nil")
    checkEqual(snapshot.simState, .ready, "sim ready")
    checkEqual(snapshot.operatorName, "中国电信", "operator 46011 -> 中国电信")
    checkEqual(snapshot.accessTechnology, "LTE", "accessTechnology LTE")
    checkEqual(snapshot.registrationState, .registered, "registration registered")
    checkEqual(snapshot.voiceRegistrationState, .registered, "voice reg registered (IMS)")
    checkEqual(snapshot.volteSessionAvailable, true, "volteSessionAvailable true")
    checkEqual(snapshot.imsBearerActive, true, "imsBearerActive true")
    checkEqual(snapshot.imsMode, 1, "imsMode 1")
    checkEqual(snapshot.signalDBm, -95, "signalDBm from lte_rsrp")
    checkEqual(snapshot.endpointDescription, "http://[fd00:60::1]:9090", "endpointDescription")
    checkEqual(snapshot.simSlot, 1, "simSlot")
    checkEqual(snapshot.simSlotSwitchingSupported, false, "simSlotSwitchingSupported false")

    // ModemSnapshot.initialSetupState == .ready
    checkEqual(snapshot.initialSetupState, .ready, "initialSetupState ready")
    check(snapshot.initialSetupState == .ready, "initialSetupState == .ready")

    // CellularModuleSummary eligibility
    let summary = CellularModuleSummary(
        id: .u60Wireless,
        displayName: config.displayName,
        modem: snapshot,
        network: CellularNetworkStatus(),
        cardKind: .physicalSIM,
        isActiveSession: snapshot.isConnected,
        isPrimaryData: false
    )
    check(summary.isCommunicationEligible, "isCommunicationEligible == true")
    // U60 routes data through the router itself: no USB ECM net-mode gate.
    check(summary.isDataEligible, "U60 isDataEligible == true")

    // CallSnapshot.canDial
    var call = CallSnapshot(moduleID: .u60Wireless)
    call.phase = U60SnapshotMapper.makeCallPhase(from: "idle")
    call.voiceOverUSBSupported = true
    check(call.canDial, "CallSnapshot.canDial == true")

    // makeCallPhase mapping
    checkEqual(U60SnapshotMapper.makeCallPhase(from: "dialing"), .dialing, "dialing")
    checkEqual(U60SnapshotMapper.makeCallPhase(from: "alerting"), .alerting, "alerting")
    checkEqual(U60SnapshotMapper.makeCallPhase(from: "incoming"), .incoming, "incoming")
    checkEqual(U60SnapshotMapper.makeCallPhase(from: "waiting"), .incoming, "waiting -> incoming")
    checkEqual(U60SnapshotMapper.makeCallPhase(from: "active"), .active, "active")
    checkEqual(U60SnapshotMapper.makeCallPhase(from: "held"), .active, "held -> active")
    checkEqual(U60SnapshotMapper.makeCallPhase(from: "releasing"), .ending, "releasing -> ending")
    checkEqual(U60SnapshotMapper.makeCallPhase(from: "bogus"), .idle, "bogus -> idle")

    // mapSMSList
    let sms = U60SnapshotMapper.mapSMSList([
        U60SMSItem(id: "42", number: "10086", content: "4E2D56FD75354FE1", date: "26,11,30,18,05,12,+32", tag: "0", mem_store: "ME"),
        U60SMSItem(id: "43", number: "10086", content: "ok", date: "26,11,30,18,05,12,+32", tag: "3", mem_store: "ME")
    ])
    checkEqual(sms.count, 2, "sms count")
    checkEqual(sms[0].id, "u60-42", "sms id u60-42")
    checkEqual(sms[0].body, "中国电信", "sms UCS2 body decoded")
    checkEqual(sms[0].moduleID, .u60Wireless, "sms moduleID u60Wireless")
    checkEqual(sms[0].modemStorage, "ME", "modemStorage ME")
    checkEqual(sms[0].modemIndices, [42], "modemIndices")
    checkEqual(sms[0].direction, .incoming, "tag 0 incoming")
    check(sms[0].isRead, "tag 0 read (incoming read)")
    checkEqual(sms[1].direction, .outgoing, "tag 3 outgoing")
    check(sms[1].isRead, "tag 3 read")
    let ref = sms[0].modemReferences?.first
    check(ref != nil, "modemReferences present")
    checkEqual(ref?.rawPDU, "U60:42", "rawPDU U60:id")
    checkEqual(ref?.storage, "ME", "reference storage ME")

    // ZTE tag semantics: "0" incoming read, "1" incoming unread,
    // "2"/"3" outgoing (both read).
    let tagged = U60SnapshotMapper.mapSMSList([
        U60SMSItem(id: "51", number: "10001", content: "a", date: "26,11,30,18,05,12,+32", tag: "1", mem_store: "ME"),
        U60SMSItem(id: "52", number: "10001", content: "b", date: "26,11,30,18,05,12,+32", tag: "0", mem_store: "ME"),
        U60SMSItem(id: "53", number: "10001", content: "c", date: "26,11,30,18,05,12,+32", tag: "2", mem_store: "ME"),
        U60SMSItem(id: "54", number: "10001", content: "d", date: "26,11,30,18,05,12,+32", tag: "3", mem_store: "ME")
    ])
    checkEqual(tagged.count, 4, "tagged sms count")
    checkEqual(tagged[0].direction, .incoming, "tag 1 incoming")
    check(!tagged[0].isRead, "tag 1 unread incoming")
    checkEqual(tagged[1].direction, .incoming, "tag 0 incoming")
    check(tagged[1].isRead, "tag 0 read incoming")
    checkEqual(tagged[2].direction, .outgoing, "tag 2 outgoing")
    check(tagged[2].isRead, "tag 2 read outgoing")
    checkEqual(tagged[3].direction, .outgoing, "tag 3 outgoing")
    check(tagged[3].isRead, "tag 3 read outgoing")

    // Device-info enrichment: firmware, SMSC, voice capability, product name.
    let enrichedPayload = U60CellHubPayload(
        sim: U60SIMInfo(
            ready: true, states: nil, slot: nil, iccid: nil, imsi: nil, msisdn: nil,
            operator: nil, spn: nil, spn_decoded: nil, mcc: nil, mnc: nil, imei: nil,
            smsc: "+8613800100500"
        ),
        radio: ["network_type": .string("NR")],
        ims: U60IMSInfo(registered: true, service_enabled: true, checked_at: 1_764_521_112),
        calls: nil, call_seq: nil, audio: nil,
        device: U60DeviceInfo(
            manufacturer: "ZTE", model_name: "U60 Pro", device_name: "U60 Pro",
            hardware_version: "HW1", firmware_version: "V1.2.3",
            integrate_version: "IG9.0", build_date: "2026-11-01"
        )
    )
    let enriched = U60SnapshotMapper.makeModemSnapshot(from: enrichedPayload, baseURL: base, config: config)
    checkEqual(enriched.firmwareVersion, "V1.2.3", "device.firmware_version -> firmwareVersion")
    checkEqual(enriched.smsServiceCenter, "+8613800100500", "sim.smsc -> smsServiceCenter")
    checkEqual(
        enriched.voiceCapability, .supported(backend: .u60UDPBridge, verified: true),
        "voiceCapability u60UDPBridge verified"
    )
    checkEqual(enriched.usbProductName, "\(config.displayName) (U60 Pro)", "usbProductName includes model_name")
    checkEqual(enriched.imsMode, 1, "ims registered -> imsMode 1")
    checkEqual(enriched.volteSessionAvailable, true, "ims registered -> volteSessionAvailable true")
    checkEqual(enriched.imsBearerActive, true, "ims registered -> imsBearerActive true")
    checkEqual(enriched.voiceRegistrationState, .registered, "ims registered -> voice reg registered")

    // firmware_version missing -> integrate_version fallback.
    let integrateOnly = U60CellHubPayload(
        sim: nil, radio: nil,
        ims: U60IMSInfo(registered: false, service_enabled: true, checked_at: 1_764_521_112),
        calls: nil, call_seq: nil, audio: nil,
        device: U60DeviceInfo(
            manufacturer: nil, model_name: nil, device_name: nil, hardware_version: nil,
            firmware_version: nil, integrate_version: "IG9.0", build_date: nil
        )
    )
    let integrateSnapshot = U60SnapshotMapper.makeModemSnapshot(from: integrateOnly, baseURL: base, config: config)
    checkEqual(integrateSnapshot.firmwareVersion, "IG9.0", "integrate_version fallback")
    checkEqual(integrateSnapshot.usbProductName, config.displayName, "usbProductName without model")
    // IMS checked but not registered: switches known and off.
    checkEqual(integrateSnapshot.imsMode, 1, "service_enabled -> imsMode 1")
    checkEqual(integrateSnapshot.volteSessionAvailable, false, "not registered -> volte false")
    checkEqual(integrateSnapshot.imsBearerActive, false, "not registered -> bearer false")

    // IMS never checked (checked_at nil / 0): IMS-derived fields stay nil.
    let uncheckedPayload = U60CellHubPayload(
        sim: nil, radio: ["network_type": .string("LTE")],
        ims: U60IMSInfo(registered: false, service_enabled: nil, checked_at: 0),
        calls: nil, call_seq: nil, audio: nil, device: nil
    )
    let unchecked = U60SnapshotMapper.makeModemSnapshot(from: uncheckedPayload, baseURL: base, config: config)
    checkEqual(unchecked.imsMode, nil, "checked_at 0 -> imsMode nil")
    checkEqual(unchecked.volteSessionAvailable, nil, "checked_at 0 -> volteSessionAvailable nil")
    checkEqual(unchecked.imsBearerActive, nil, "checked_at 0 -> imsBearerActive nil")
    checkEqual(unchecked.voiceRegistrationState, unchecked.registrationState, "checked_at 0 -> voice reg mirrors CS")

    // SMS id extraction
    checkEqual(U60ModemSession.u60ID(fromRawPDU: "U60:42"), "42", "extract U60: id")
    checkEqual(U60ModemSession.u60ID(fromMessage: sms[0]), "42", "extract id from message")
    var prefixed = sms[0]; prefixed.assignModule(.u60Wireless)
    checkEqual(U60ModemSession.u60ID(fromMessage: prefixed), "42", "extract id from assignModule-prefixed")
}

// MARK: - U60AudioDescriptor

do {
    let json = """
    {"port":9091,"key":"000102030405060708090a0b0c0d0e0f","codec":"U60A","sample_rate":8000,"frame_ms":20,"extra":1}
    """
    let descriptor = try JSONDecoder().decode(U60AudioDescriptor.self, from: Data(json.utf8))
    checkEqual(descriptor.port, 9091, "port")
    checkEqual(descriptor.codec, "U60A", "codec")
    checkEqual(descriptor.sample_rate, 8000, "sample_rate")
    checkEqual(descriptor.frame_ms, 20, "frame_ms")
    checkEqual(descriptor.keyBytes, (0...15).map { UInt8($0) }, "keyBytes 16 bytes")
    check(U60AudioDescriptor.parseHex16("zz") == nil, "invalid key -> nil")
    check(U60AudioDescriptor.parseHex16("00") == nil, "short key -> nil")
}

// MARK: - JSON + envelope models

do {
    let json = """
    {"ok":true,"data":{"sim":{"ready":true,"slot":"1"},"radio":{"network_type":"5G","rssi":"-88","lte_rsrp":-100,"x":1},"ims":{"registered":true,"service_enabled":true},"calls":[{"index":0,"direction":"mt","state":"incoming","number":"10086"}],"call_seq":3,"audio":{"running":true,"port":9091}},"error":null}
    """
    let envelope = try JSONDecoder().decode(U60Envelope<U60CellHubPayload>.self, from: Data(json.utf8))
    check(envelope.ok, "envelope ok")
    checkEqual(envelope.data?.sim?.ready, true, "sim ready")
    checkEqual(envelope.data?.radio?["network_type"]?.stringValue, "5G", "network_type")
    checkEqual(envelope.data?.radio?["rssi"]?.numberValue, -88, "rssi numeric string")
    checkEqual(envelope.data?.radio?["lte_rsrp"]?.intValue, -100, "lte_rsrp number")
    checkEqual(envelope.data?.calls?.first?.state, "incoming", "call state")
    checkEqual(envelope.data?.call_seq, 3, "call_seq")
    checkEqual(envelope.data?.audio?.running, true, "audio running")

    // SMS id Int-or-String
    let smsInt = try JSONDecoder().decode(U60SMSItem.self, from: Data(#"{"id":42,"number":"1","content":"x","date":"d","tag":"0"}"#.utf8))
    checkEqual(smsInt.id, "42", "int id -> string")
    let smsStr = try JSONDecoder().decode(U60SMSItem.self, from: Data(#"{"id":"abc","number":"1","content":"x","date":"d","tag":"0"}"#.utf8))
    checkEqual(smsStr.id, "abc", "string id")

    // unknown fields ignored
    _ = try JSONDecoder().decode(U60SIMInfo.self, from: Data(#"{"ready":true,"future":"x"}"#.utf8))
    check(true, "unknown fields ignored")
}

// MARK: - U60AudioStatus decoding (running|active, client_connected|has_client)

do {
    let legacy = try JSONDecoder().decode(
        U60AudioStatus.self,
        from: Data(#"{"running":true,"client_connected":true,"port":9091,"odu_pid":4242}"#.utf8)
    )
    checkEqual(legacy.running, true, "legacy running=true decodes")
    checkEqual(legacy.client_connected, true, "legacy client_connected=true decodes")
    checkEqual(legacy.port, 9091, "legacy port decodes")
    checkEqual(legacy.odu_pid, 4242, "legacy odu_pid decodes")

    let modern = try JSONDecoder().decode(
        U60AudioStatus.self,
        from: Data(#"{"active":true,"has_client":true}"#.utf8)
    )
    checkEqual(modern.running, true, "active=true maps to running")
    checkEqual(modern.client_connected, true, "has_client=true maps to client_connected")

    let modernOff = try JSONDecoder().decode(
        U60AudioStatus.self,
        from: Data(#"{"active":false,"has_client":false}"#.utf8)
    )
    checkEqual(modernOff.running, false, "active=false maps to running=false")
    checkEqual(modernOff.client_connected, false, "has_client=false maps to client_connected=false")

    // When both spellings are present the legacy keys win.
    let both = try JSONDecoder().decode(
        U60AudioStatus.self,
        from: Data(#"{"running":false,"active":true,"client_connected":false,"has_client":true}"#.utf8)
    )
    checkEqual(both.running, false, "running preferred over active")
    checkEqual(both.client_connected, false, "client_connected preferred over has_client")

    let empty = try JSONDecoder().decode(U60AudioStatus.self, from: Data("{}".utf8))
    checkEqual(empty.running, false, "missing flags default running=false")
    check(empty.client_connected == nil, "missing client flags -> nil")
}

// MARK: - URLProtocol mock: fetchCellHub login -> GET /api/voice/cell-hub

do {
    let baseURL = URL(string: "http://u60.mock.localhost:9090")!
    let password = "unit-test-password"

    U60MockURLProtocol.setHandler { request in
        switch (request.httpMethod, request.url?.path) {
        case ("POST", "/api/auth/login"):
            var provided: String?
            if let body = U60MockURLProtocol.body(of: request),
               let object = try? JSONSerialization.jsonObject(with: body),
               let json = object as? [String: Any] {
                provided = json["password"] as? String
            }
            guard provided == password else {
                return (401, Data(#"{"ok":false,"error":"bad password"}"#.utf8))
            }
            return (200, Data(#"{"ok":true,"data":{"token":"mock-token-1"},"error":null}"#.utf8))
        case ("GET", "/api/voice/cell-hub"):
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer mock-token-1" else {
                return (401, Data(#"{"ok":false,"error":"unauthorized"}"#.utf8))
            }
            return (200, Data(#"{"ok":true,"data":{"sim":{"ready":true,"slot":"1"},"call_seq":7},"error":null}"#.utf8))
        default:
            return (404, Data(#"{"ok":false,"error":"unexpected path"}"#.utf8))
        }
    }

    let box = U60AsyncBox()
    runAsyncTest {
        let client = U60APIClient(
            candidates: [baseURL],
            passwordProvider: { password },
            sessionConfiguration: .u60Mock()
        )
        do {
            let result = try await client.fetchCellHub()
            box.payload = result.payload
            box.baseURL = result.baseURL
        } catch {
            box.error = error
        }
    }

    check(box.error == nil, "fetchCellHub mock flow succeeds (\(String(describing: box.error)))")
    checkEqual(box.payload?.sim?.ready, true, "cell-hub payload decoded")
    checkEqual(box.payload?.call_seq, 7, "cell-hub call_seq decoded")
    checkEqual(box.baseURL, baseURL, "returned base URL matches candidate")

    let requests = U60MockURLProtocol.recordedRequests()
    checkEqual(requests.count, 2, "login then cell-hub: exactly two requests")
    if requests.count >= 2 {
        checkEqual(requests[0].httpMethod, "POST", "first request is POST")
        checkEqual(requests[0].url?.path, "/api/auth/login", "first request hits /api/auth/login")
        checkEqual(requests[1].httpMethod, "GET", "second request is GET")
        checkEqual(requests[1].url?.path, "/api/voice/cell-hub", "second request hits /api/voice/cell-hub")
        checkEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer mock-token-1",
                   "cell-hub request carries Authorization: Bearer <token>")
    }
    U60MockURLProtocol.clearHandler()
}

// MARK: - URLProtocol mock: HTTP 401 triggers re-login and retry

do {
    let baseURL = URL(string: "http://u60.mock.localhost:9090")!
    let state = U60MockCounterState()

    U60MockURLProtocol.setHandler { request in
        switch (request.httpMethod, request.url?.path) {
        case ("POST", "/api/auth/login"):
            let n = state.bumpLogin()
            return (200, Data(#"{"ok":true,"data":{"token":"mock-token-\#(n)"},"error":null}"#.utf8))
        case ("GET", "/api/voice/cell-hub"):
            let n = state.bumpHub()
            if n == 1 {
                // Simulate the server-side token expiring between requests.
                return (401, Data(#"{"ok":false,"error":"token expired"}"#.utf8))
            }
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer mock-token-2" else {
                return (401, Data(#"{"ok":false,"error":"unauthorized"}"#.utf8))
            }
            return (200, Data(#"{"ok":true,"data":{"sim":{"ready":true}},"error":null}"#.utf8))
        default:
            return (404, Data(#"{"ok":false,"error":"unexpected path"}"#.utf8))
        }
    }

    let box = U60AsyncBox()
    runAsyncTest {
        let client = U60APIClient(
            candidates: [baseURL],
            passwordProvider: { "unit-test-password" },
            sessionConfiguration: .u60Mock()
        )
        do {
            box.payload = try await client.fetchCellHub().payload
        } catch {
            box.error = error
        }
    }

    check(box.error == nil, "401 auto re-login retry succeeds (\(String(describing: box.error)))")
    checkEqual(box.payload?.sim?.ready, true, "payload decoded after 401 retry")
    checkEqual(state.loginCount, 2, "client re-logged in after 401")
    checkEqual(state.hubCount, 2, "cell-hub request retried exactly once")

    let requests = U60MockURLProtocol.recordedRequests()
    checkEqual(
        requests.map { "\($0.httpMethod ?? "?") \($0.url?.path ?? "?")" },
        ["POST /api/auth/login", "GET /api/voice/cell-hub", "POST /api/auth/login", "GET /api/voice/cell-hub"],
        "request sequence: login, cell-hub(401), login, cell-hub(200)"
    )
    if requests.count >= 4 {
        checkEqual(requests[3].value(forHTTPHeaderField: "Authorization"), "Bearer mock-token-2",
                   "retry uses the freshly issued token")
    }
    U60MockURLProtocol.clearHandler()
}

// MARK: - U60AudioStatus compatibility decoding

do {
    // `running` / `client_connected` spelling.
    let running = try JSONDecoder().decode(
        U60AudioStatus.self,
        from: Data(#"{"running":true,"port":9091,"client_connected":true,"odu_pid":4242}"#.utf8)
    )
    checkEqual(running.running, true, "running decodes")
    checkEqual(running.client_connected, true, "client_connected decodes")
    checkEqual(running.port, 9091, "audio port decodes")
    checkEqual(running.odu_pid, 4242, "odu_pid decodes")

    // `active` / `has_client` spelling (newer zte-agent firmware).
    let active = try JSONDecoder().decode(
        U60AudioStatus.self,
        from: Data(#"{"active":true,"port":9091,"has_client":false}"#.utf8)
    )
    checkEqual(active.running, true, "active -> running")
    checkEqual(active.client_connected, false, "has_client -> client_connected")

    // Explicit keys win when both spellings are present.
    let preferred = try JSONDecoder().decode(
        U60AudioStatus.self,
        from: Data(#"{"running":false,"active":true,"client_connected":true,"has_client":false}"#.utf8)
    )
    checkEqual(preferred.running, false, "running preferred over active")
    checkEqual(preferred.client_connected, true, "client_connected preferred over has_client")

    // Missing flags fall back safely.
    let empty = try JSONDecoder().decode(U60AudioStatus.self, from: Data("{}".utf8))
    checkEqual(empty.running, false, "missing flags -> running false")
    checkEqual(empty.client_connected, nil, "missing flags -> client_connected nil")
}

// MARK: - U60APIClient HTTP flow (URLProtocol mock)

do {
    // (a) fetchCellHub must POST /api/auth/login first, then GET
    // /api/voice/cell-hub with `Authorization: Bearer <token>`.
    let baseURL = URL(string: "http://u60.mock.localhost:9090")!
    U60MockURLProtocol.setHandler { request in
        switch request.url?.path {
        case "/api/auth/login":
            return (200, Data(#"{"ok":true,"data":{"token":"tok-alpha"},"error":null}"#.utf8))
        case "/api/voice/cell-hub":
            return (200, Data(#"{"ok":true,"data":{"sim":{"ready":true},"audio":{"running":true,"client_connected":false}},"error":null}"#.utf8))
        default:
            return (404, Data(#"{"ok":false,"error":"not found"}"#.utf8))
        }
    }

    let client = U60APIClient(
        candidatesProvider: { [baseURL] },
        passwordProvider: { "unit-test-secret" },
        sessionConfiguration: .u60Mock()
    )

    let box = U60AsyncBox()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        do {
            let result = try await client.fetchCellHub()
            box.payload = result.payload
            box.baseURL = result.baseURL
        } catch {
            box.error = error
        }
        done.signal()
    }
    check(done.wait(timeout: .now() + 10) == .success, "fetchCellHub completes within timeout")

    check(box.error == nil, "fetchCellHub succeeds: \(String(describing: box.error))")
    checkEqual(box.payload?.sim?.ready, true, "cell-hub payload decoded")
    checkEqual(box.baseURL, baseURL, "active baseURL reported")

    let requests = U60MockURLProtocol.recordedRequests()
    checkEqual(requests.count, 2, "login then cell-hub")
    if requests.count >= 2 {
        let login = requests[0]
        checkEqual(login.url?.path, "/api/auth/login", "first request is /api/auth/login")
        checkEqual(login.httpMethod, "POST", "login uses POST")
        let loginJSON = U60MockURLProtocol.body(of: login)
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        checkEqual(loginJSON?["password"] as? String, "unit-test-secret", "login body carries password")

        let hub = requests[1]
        checkEqual(hub.url?.path, "/api/voice/cell-hub", "cell-hub path is /api/voice/cell-hub")
        checkEqual(hub.httpMethod, "GET", "cell-hub uses GET")
        checkEqual(hub.value(forHTTPHeaderField: "Authorization"), "Bearer tok-alpha", "Bearer token attached")
    }
    U60MockURLProtocol.clearHandler()
}

do {
    // (b) HTTP 401 on cell-hub triggers exactly one re-login + retry.
    let baseURL = URL(string: "http://u60.mock.localhost:9091")!
    let counter = U60MockCounterState()
    U60MockURLProtocol.setHandler { request in
        switch request.url?.path {
        case "/api/auth/login":
            let token = counter.bumpLogin() == 1 ? "tok-stale" : "tok-fresh"
            return (200, Data(#"{"ok":true,"data":{"token":"\#(token)"},"error":null}"#.utf8))
        case "/api/voice/cell-hub":
            if counter.bumpHub() == 1 {
                return (401, Data(#"{"ok":false,"error":"unauthorized"}"#.utf8))
            }
            return (200, Data(#"{"ok":true,"data":{"sim":{"ready":true}},"error":null}"#.utf8))
        default:
            return (404, Data(#"{"ok":false,"error":"not found"}"#.utf8))
        }
    }

    let client = U60APIClient(
        candidatesProvider: { [baseURL] },
        passwordProvider: { "unit-test-secret" },
        sessionConfiguration: .u60Mock()
    )

    let box = U60AsyncBox()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        do {
            let result = try await client.fetchCellHub()
            box.payload = result.payload
            box.baseURL = result.baseURL
        } catch {
            box.error = error
        }
        done.signal()
    }
    check(done.wait(timeout: .now() + 10) == .success, "401 retry flow completes within timeout")

    check(box.error == nil, "401 auto-relogin succeeds: \(String(describing: box.error))")
    checkEqual(box.payload?.sim?.ready, true, "payload decoded after retry")
    checkEqual(counter.loginCount, 2, "re-logged in exactly once more")
    checkEqual(counter.hubCount, 2, "cell-hub retried exactly once")

    let requests = U60MockURLProtocol.recordedRequests()
    checkEqual(requests.count, 4, "login, hub(401), login, hub(200)")
    if requests.count >= 4 {
        checkEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer tok-stale", "first attempt uses stale token")
        checkEqual(requests[2].url?.path, "/api/auth/login", "second login issued after 401")
        checkEqual(requests[3].url?.path, "/api/voice/cell-hub", "retry targets /api/voice/cell-hub")
        checkEqual(requests[3].value(forHTTPHeaderField: "Authorization"), "Bearer tok-fresh", "retry uses fresh token")
    }
    U60MockURLProtocol.clearHandler()
}

// MARK: - Router WAN JSON decoding

do {
    let full = try JSONDecoder().decode(
        U60CellHubPayload.self,
        from: Data(#"{"sim":{"ready":true},"wan":{"up":true,"ipv6_up":false,"pending":false,"device":"rmnet0","ipv4_address":"10.0.0.5","ipv6_address":"2400:1234::5","rx_bytes":1000,"tx_bytes":2000,"rx_speed":12500000.0,"tx_speed":2500000.0}}"#.utf8)
    )
    checkEqual(full.wan?.up, true, "wan.up decodes")
    checkEqual(full.wan?.ipv6_up, false, "wan.ipv6_up decodes")
    checkEqual(full.wan?.pending, false, "wan.pending decodes")
    checkEqual(full.wan?.device, "rmnet0", "wan.device decodes")
    checkEqual(full.wan?.ipv4_address, "10.0.0.5", "wan.ipv4_address decodes")
    checkEqual(full.wan?.rx_speed, 12_500_000.0, "wan.rx_speed decodes")
    checkEqual(full.wan?.tx_speed, 2_500_000.0, "wan.tx_speed decodes")

    // Payloads without the wan key keep decoding unchanged.
    let legacy = try JSONDecoder().decode(
        U60CellHubPayload.self,
        from: Data(#"{"sim":{"ready":true}}"#.utf8)
    )
    checkEqual(legacy.wan, nil, "missing wan -> nil")
}

// MARK: - setWANEnabled request (URLProtocol mock)

do {
    let baseURL = URL(string: "http://u60.mock.localhost:53110")!
    U60MockURLProtocol.setHandler { request in
        switch request.url?.path {
        case "/api/auth/login":
            return (200, Data(#"{"ok":true,"data":{"token":"tok-wan"},"error":null}"#.utf8))
        case "/api/voice/wan":
            return (200, Data(#"{"ok":true,"data":null,"error":null}"#.utf8))
        default:
            return (404, Data(#"{"ok":false,"error":"not found"}"#.utf8))
        }
    }
    let client = U60APIClient(
        candidatesProvider: { [baseURL] },
        passwordProvider: { "unit-test-secret" },
        sessionConfiguration: .u60Mock()
    )
    let done = DispatchSemaphore(value: 0)
    var callError: Error?
    Task.detached {
        do {
            try await client.setWANEnabled(true)
            try await client.setWANEnabled(false)
        } catch {
            callError = error
        }
        done.signal()
    }
    check(done.wait(timeout: .now() + 10) == .success, "setWANEnabled completes within timeout")
    check(callError == nil, "setWANEnabled succeeds: \(String(describing: callError))")

    let wanRequests = U60MockURLProtocol.recordedRequests().filter { $0.url?.path == "/api/voice/wan" }
    checkEqual(wanRequests.count, 2, "two /api/voice/wan requests")
    if wanRequests.count == 2 {
        checkEqual(wanRequests[0].httpMethod, "POST", "wan toggle uses POST")
        checkEqual(
            wanRequests[0].value(forHTTPHeaderField: "Authorization"), "Bearer tok-wan",
            "wan toggle is authenticated"
        )
        let on = U60MockURLProtocol.body(of: wanRequests[0])
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        checkEqual(on?["enabled"] as? Bool, true, "enable body {\"enabled\":true}")
        let off = U60MockURLProtocol.body(of: wanRequests[1])
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        checkEqual(off?["enabled"] as? Bool, false, "disable body {\"enabled\":false}")
    }
    U60MockURLProtocol.clearHandler()
}

// MARK: - U60APIClient concurrent invalidation race regression test

do {
    let baseURL = URL(string: "http://u60.mock.localhost:53111")!
    let box = U60AsyncBox()
    runAsyncTest {
        for iteration in 0..<20 {
            let counter = U60MockCounterState()
            U60MockURLProtocol.setHandler { request in
                switch request.url?.path {
                case "/api/auth/login":
                    let token = counter.bumpLogin() == 1 ? "tok-stale" : "tok-fresh"
                    return (200, Data("{\"ok\":true,\"data\":{\"token\":\"\(token)\"},\"error\":null}".utf8))
                case "/api/voice/audio/stop":
                    if request.value(forHTTPHeaderField: "Authorization") == "Bearer tok-fresh" {
                        return (200, Data(#"{"ok":true,"data":null,"error":null}"#.utf8))
                    }
                    return (401, Data(#"{"ok":false,"error":"unauthorized"}"#.utf8))
                default:
                    return (404, Data(#"{"ok":false,"error":"not found"}"#.utf8))
                }
            }
            let client = U60APIClient(
                candidatesProvider: { [baseURL] },
                passwordProvider: { "unit-test-secret" },
                sessionConfiguration: .u60Mock()
            )
            let tasks = (0..<16).map { _ in
                Task.detached(priority: .userInitiated) { () -> String? in
                    do {
                        try await client.stopAudioBridge()
                        return nil
                    } catch is U60APIError {
                        return nil
                    } catch {
                        return "non-U60APIError in iteration \(iteration): \(error)"
                    }
                }
            }
            let invalidator = Task.detached(priority: .userInitiated) {
                if iteration % 2 == 1 {
                    await Task.yield()
                }
                await client.invalidate()
            }
            await invalidator.value
            for task in tasks {
                if let unexpected = await task.value, box.error == nil {
                    box.error = U60APIError.transport(unexpected)
                }
            }
            do {
                try await client.stopAudioBridge()
                if box.error == nil {
                    box.error = U60APIError.transport("post-invalidation call unexpectedly succeeded in iteration \(iteration)")
                }
            } catch is U60APIError {
                // Expected after invalidate()
            } catch {
                if box.error == nil {
                    box.error = error
                }
            }
            U60MockURLProtocol.clearHandler()
        }
    }
    check(box.error == nil, "concurrent 401->login + invalidate never throws unexpected error or NSGenericException: \(String(describing: box.error))")
    U60MockURLProtocol.clearHandler()
}

// MARK: - U60NetworkBridge.makeStatus

do {
    let iface = U60LocalInterfaceSnapshot(
        bsdName: "en5",
        localIPv4: "192.168.0.2",
        localIPv6: "fd00:60::2",
        serviceID: "service-u60",
        serviceName: "USB 10/100/1000 LAN",
        higherPriorityServiceName: nil,
        isPrioritized: true,
        isDemoted: false,
        isSystemPrimary: true
    )
    let wanUp = U60WANInfo(
        up: true, ipv6_up: nil, pending: nil, device: "rmnet0",
        ipv4_address: "10.0.0.5", ipv6_address: nil,
        rx_bytes: nil, tx_bytes: nil, rx_speed: nil, tx_speed: nil
    )
    let wanDown = U60WANInfo(
        up: false, ipv6_up: nil, pending: nil, device: nil,
        ipv4_address: nil, ipv6_address: nil, rx_bytes: nil, tx_bytes: nil, rx_speed: nil, tx_speed: nil
    )

    // preferred: WAN up + prioritized service -> fully active data status.
    let preferred = U60NetworkBridge.makeStatus(mode: .preferred, wan: wanUp, localInterface: iface)
    checkEqual(preferred.bsdName, "en5", "preferred bsdName")
    checkEqual(preferred.serviceName, "USB 10/100/1000 LAN", "preferred serviceName")
    checkEqual(preferred.isEnabled, true, "preferred isEnabled")
    checkEqual(preferred.isActive, true, "preferred isActive")
    checkEqual(preferred.isLinkActive, true, "preferred isLinkActive")
    checkEqual(preferred.isHardwarePresent, true, "preferred isHardwarePresent")
    checkEqual(preferred.isPrioritized, true, "preferred isPrioritized")
    checkEqual(preferred.isDemoted, false, "preferred isDemoted")
    checkEqual(preferred.isSystemPrimary, true, "preferred isSystemPrimary")
    checkEqual(preferred.ipv4Address, "10.0.0.5", "preferred ipv4Address from wan")
    checkEqual(preferred.ipv4Router, "192.168.0.1", "preferred ipv4Router")

    // standby: WAN toggled off -> link present but data inactive.
    var demotedIface = iface
    demotedIface.isPrioritized = false
    demotedIface.isDemoted = true
    demotedIface.isSystemPrimary = false
    let standby = U60NetworkBridge.makeStatus(mode: .standby, wan: wanDown, localInterface: demotedIface)
    checkEqual(standby.isEnabled, false, "standby isEnabled false while WAN off")
    checkEqual(standby.isActive, false, "standby isActive false")
    checkEqual(standby.isLinkActive, true, "standby keeps link active while interface exists")
    checkEqual(standby.isHardwarePresent, true, "standby isHardwarePresent")
    checkEqual(standby.isDemoted, true, "standby reflects demotion")
    checkEqual(standby.isPrioritized, false, "standby not prioritized")

    // off: no WAN info, no local interface -> everything inactive.
    let off = U60NetworkBridge.makeStatus(mode: .off, wan: nil, localInterface: nil)
    checkEqual(off.isEnabled, false, "off isEnabled false")
    checkEqual(off.isActive, false, "off isActive false")
    checkEqual(off.isLinkActive, false, "off isLinkActive false")
    checkEqual(off.isHardwarePresent, false, "off isHardwarePresent false")
    checkEqual(off.isDemoted, false, "off isDemoted false")
    checkEqual(off.ipv4Address, nil, "off has no ipv4Address")
}

// MARK: - networksetup -listnetworkserviceorder parser

do {
    let output = """
    An asterisk (*) denotes a service that is disabled or unconfigured.

    (1) Thunderbolt Bridge
    (Hardware Port: Thunderbolt Bridge, Device: bridge0)

    (2) USB 10/100/1000 LAN
    (Hardware Port: USB 10/100/1000 LAN, Device: en5)

    (3) Wi-Fi
    (Hardware Port: Wi-Fi, Device: en0)

    (*) iPhone USB
    (Hardware Port: iPhone USB, Device: en8)
    """
    let entries = U60NetworkBridge.parseNetworkServiceOrder(output)
    checkEqual(entries.count, 4, "four service entries parsed")
    if entries.count == 4 {
        checkEqual(entries[0].name, "Thunderbolt Bridge", "first service name")
        checkEqual(entries[0].bsdName, "bridge0", "first service device")
        checkEqual(entries[0].enabled, true, "first service enabled")
        checkEqual(entries[1].name, "USB 10/100/1000 LAN", "second service name")
        checkEqual(entries[1].bsdName, "en5", "second service device")
        checkEqual(entries[2].name, "Wi-Fi", "third service name")
        checkEqual(entries[3].name, "iPhone USB", "disabled entry keeps its name")
        checkEqual(entries[3].enabled, false, "(*) marks a disabled service")
        checkEqual(entries[3].bsdName, "en8", "disabled entry keeps its device")
    }
}

// MARK: - isDataEligible for USB modules

do {
    var usbSnapshot = ModemSnapshot()
    usbSnapshot.state = .connected
    usbSnapshot.simState = .ready
    let usbSummary = CellularModuleSummary(
        id: .compatibilityPrimary,
        displayName: "RM520N",
        modem: usbSnapshot,
        network: CellularNetworkStatus(),
        cardKind: .physicalSIM,
        isActiveSession: true,
        isPrimaryData: false
    )
    check(!usbSummary.isDataEligible, "USB module without ECM net-mode is not data eligible")
    usbSnapshot.usbNetMode = 1
    let ecmSummary = CellularModuleSummary(
        id: .compatibilityPrimary,
        displayName: "RM520N",
        modem: usbSnapshot,
        network: CellularNetworkStatus(),
        cardKind: .physicalSIM,
        isActiveSession: true,
        isPrimaryData: false
    )
    check(ecmSummary.isDataEligible, "USB module with ECM net-mode 1 is data eligible")
}

// MARK: - 0ms dial optimistic UI (U60ModemSession)

final class U60DialTestState: @unchecked Sendable {
    private let lock = NSLock()
    private var _callsActive = false
    private var _dialFails = false
    var callsActive: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _callsActive }
        set { lock.lock(); _callsActive = newValue; lock.unlock() }
    }
    var dialFails: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _dialFails }
        set { lock.lock(); _dialFails = newValue; lock.unlock() }
    }
}

do {
    let suiteName = "com.celldock.u60.dialtest.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    // The top-level script body runs on the main thread but is not
    // main-actor-isolated; the whole session test touches @MainActor state.
    MainActor.assumeIsolated {
    let store = U60ConfigStore(defaults: defaults, environment: ["CELLDOCK_U60_ENABLED": "1"])
    var config = store.config
    config.isEnabled = true
    config.endpointMode = .custom
    config.customBaseURL = "http://u60.mock.localhost:53111"
    store.updateConfig(config)

    let state = U60DialTestState()
    let dialReached = DispatchSemaphore(value: 0)
    let dialRelease = DispatchSemaphore(value: 0)
    U60MockURLProtocol.setHandler { request in
        switch request.url?.path {
        case "/api/auth/login":
            return (200, Data(#"{"ok":true,"data":{"token":"tok-dial"},"error":null}"#.utf8))
        case "/api/voice/dial":
            if state.dialFails {
                return (500, Data(#"{"ok":false,"error":"dial rejected"}"#.utf8))
            }
            dialReached.signal()
            _ = dialRelease.wait(timeout: .now() + 8)
            return (200, Data(#"{"ok":true,"data":{"port":9091,"key":"00112233445566778899aabbccddeeff","codec":"U60A","sample_rate":8000,"frame_ms":20},"error":null}"#.utf8))
        case "/api/voice/cell-hub":
            if state.callsActive {
                return (200, Data(#"{"ok":true,"data":{"sim":{"ready":true},"calls":[{"index":0,"direction":"mo","state":"active","number":"10001"}],"call_seq":5},"error":null}"#.utf8))
            }
            return (200, Data(#"{"ok":true,"data":{"sim":{"ready":true},"call_seq":1},"error":null}"#.utf8))
        default:
            return (200, Data(#"{"ok":true,"data":null,"error":null}"#.utf8))
        }
    }

    let session = U60ModemSession(configStore: store)
    session.clientSessionConfigurationOverride = .u60Mock()
    var snapshots: [CallSnapshot] = []
    session.onCallSnapshot = { snapshots.append($0) }
    session.start()

    func pumpUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    // (a) Optimistic dial: `.dialing` appears while the request is still held.
    var dialResult: ModemActionResult?
    session.dial("10001") { dialResult = $0 }
    pumpUntil { snapshots.contains { $0.phase == .dialing } }
    let optimistic = snapshots.first { $0.phase == .dialing }
    check(optimistic != nil, "optimistic .dialing snapshot published before network round-trip")
    checkEqual(optimistic?.startedAt, nil, "dialing snapshot has no startedAt")
    checkEqual(optimistic?.number, "10001", "dialing snapshot carries the dialed number")
    checkEqual(optimistic?.direction, .outgoing, "dialing snapshot is outgoing")
    check(dialReached.wait(timeout: .now() + 3) == .success, "dial request reached the router mock")
    check(dialResult == nil, "dial completion still pending while the request is held")

    // (b) Router confirms the call active: startedAt starts ticking.
    state.callsActive = true
    dialRelease.signal()
    pumpUntil { snapshots.contains { $0.phase == .active } }
    let active = snapshots.filter { $0.phase == .active }.last
    check(active != nil, "active snapshot once the router reports the call")
    check(active?.startedAt != nil, "startedAt set only when the call is active")
    pumpUntil { dialResult != nil }
    check(dialResult != nil, "dial completion delivered after the held request finished")
    if case .failure(let message)? = dialResult {
        check(false, "dial succeeded: \(message)")
    }
    let dialRequest = U60MockURLProtocol.recordedRequests().first { $0.url?.path == "/api/voice/dial" }
    let dialBody = dialRequest.flatMap { U60MockURLProtocol.body(of: $0) }
        .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    checkEqual(dialBody?["number"] as? String, "10001", "dial body carries the number")

    // (c) Empty number: immediate failure, no optimistic `.dialing` state.
    let snapshotsBeforeEmpty = snapshots.count
    var emptyResult: ModemActionResult?
    session.dial("   ") { emptyResult = $0 }
    pumpUntil(2) { emptyResult != nil }
    if case .failure(let message)? = emptyResult {
        checkEqual(message, "号码为空", "empty number fails with 号码为空")
    } else {
        check(false, "empty number dial fails: \(String(describing: emptyResult))")
    }
    check(
        !snapshots.dropFirst(snapshotsBeforeEmpty).contains { $0.phase == .dialing },
        "empty number never publishes optimistic dialing"
    )

    // (d) API failure: the optimistic `.dialing` state rolls back to idle.
    state.callsActive = false
    state.dialFails = true
    var failedResult: ModemActionResult?
    session.dial("10002") { failedResult = $0 }
    pumpUntil(5) { failedResult != nil }
    if case .failure? = failedResult {
        // expected: the HTTP 500 surfaces as a failure
    } else {
        check(false, "failed dial surfaces an error: \(String(describing: failedResult))")
    }
    pumpUntil(3) { snapshots.last?.phase == .idle }
    checkEqual(snapshots.last?.phase, .idle, "optimistic dialing rolls back to idle on API failure")
    checkEqual(snapshots.last?.number, nil, "rollback clears the number")
    checkEqual(snapshots.last?.startedAt, nil, "rollback clears startedAt")

    var shutdownDone = false
    session.shutdown { _ in shutdownDone = true }
    pumpUntil(5) { shutdownDone }
    check(shutdownDone, "session shuts down")
    U60MockURLProtocol.clearHandler()
    defaults.removePersistentDomain(forName: suiteName)
    }
}

// MARK: - U60NetworkBridge transport classification

do {
    checkEqual(
        U60NetworkBridge.classifyTransport(bsdName: "en0", serviceName: "Wi-Fi"),
        .wifi,
        "Wi-Fi hyphen service resolves to .wifi"
    )
    checkEqual(
        U60NetworkBridge.classifyTransport(bsdName: "en0", serviceName: "Wi\u{2011}Fi"),
        .wifi,
        "Wi-Fi non-breaking hyphen resolves to .wifi"
    )
    checkEqual(
        U60NetworkBridge.classifyTransport(bsdName: "en8", serviceName: "ZTE Mobile Broadband"),
        .usb,
        "ZTE Mobile Broadband resolves to .usb"
    )
    checkEqual(
        U60NetworkBridge.classifyTransport(bsdName: "en9", serviceName: "USB 10/100/1000 LAN"),
        .usb,
        "USB LAN adapter resolves to .usb"
    )
    checkEqual(
        U60NetworkBridge.classifyTransport(bsdName: "en7", serviceName: "AX88179B"),
        .ethernet,
        "Ethernet adapter AX88179B resolves to .ethernet"
    )
    checkEqual(
        U60NetworkBridge.classifyTransport(bsdName: "en5", serviceName: nil, hardwareType: "IEEE80211"),
        .wifi,
        "IEEE80211 hardwareType resolves to .wifi"
    )
    checkEqual(
        U60NetworkBridge.classifyTransport(bsdName: nil, serviceName: nil),
        .wifi,
        "nil transport defaults to .wifi"
    )
}

// MARK: - Hangup bounce suppression & audio bridge key recovery (U60ModemSession)

final class U60BounceTestState: @unchecked Sendable {
    private let lock = NSLock()
    private var _phase = 0 // 0=active, 1=post-hangup script
    private var _postHangupHubCount = 0

    func enterPostHangup() {
        lock.lock()
        _phase = 1
        _postHangupHubCount = 0
        lock.unlock()
    }

    func nextHubBody() -> Data {
        lock.lock()
        defer { lock.unlock() }
        if _phase == 0 {
            return Data(#"{"ok":true,"data":{"sim":{"ready":true},"calls":[{"index":1,"direction":"mo","state":"active","number":"10000"}],"audio":{"running":false,"port":9091,"key":null},"call_seq":1},"error":null}"#.utf8)
        }
        _postHangupHubCount += 1
        switch _postHangupHubCount {
        case 1:
            return Data(#"{"ok":true,"data":{"sim":{"ready":true},"calls":[],"call_seq":2},"error":null}"#.utf8)
        case 2:
            return Data(#"{"ok":true,"data":{"sim":{"ready":true},"calls":[{"index":1,"direction":"mo","state":"releasing","number":"10000"}],"call_seq":3},"error":null}"#.utf8)
        case 3:
            return Data(#"{"ok":true,"data":{"sim":{"ready":true},"calls":[{"index":1,"direction":"mo","state":"active","number":"10000"}],"call_seq":4},"error":null}"#.utf8)
        default:
            return Data(#"{"ok":true,"data":{"sim":{"ready":true},"calls":[],"call_seq":5},"error":null}"#.utf8)
        }
    }

    var postHangupHubCount: Int {
        lock.lock(); defer { lock.unlock() }; return _postHangupHubCount
    }
}

do {
    let withKey = try JSONDecoder().decode(
        U60AudioStatus.self,
        from: Data(#"{"running":true,"port":9091,"key":"00112233445566778899aabbccddeeff","client_connected":true,"odu_pid":1234}"#.utf8)
    )
    checkEqual(withKey.running, true, "U60AudioStatus.running decoded")
    checkEqual(withKey.key, "00112233445566778899aabbccddeeff", "U60AudioStatus.key decoded")

    let suiteName = "com.celldock.u60.bouncetest.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    MainActor.assumeIsolated {
        let store = U60ConfigStore(defaults: defaults, environment: ["CELLDOCK_U60_ENABLED": "1"])
        var config = store.config
        config.isEnabled = true
        config.endpointMode = .custom
        config.customBaseURL = "http://u60.mock.localhost:53112"
        store.updateConfig(config)

        let state = U60BounceTestState()
        U60MockURLProtocol.setHandler { request in
            switch request.url?.path {
            case "/api/auth/login":
                return (200, Data(#"{"ok":true,"data":{"token":"tok-bounce"},"error":null}"#.utf8))
            case "/api/voice/cell-hub":
                return (200, state.nextHubBody())
            case "/api/voice/audio/start":
                return (200, Data(#"{"ok":true,"data":{"port":9091,"key":"00112233445566778899aabbccddeeff","codec":"pcmu","sample_rate":8000,"frame_ms":20},"error":null}"#.utf8))
            case "/api/voice/hangup":
                state.enterPostHangup()
                return (200, Data(#"{"ok":true,"data":{"status":"ok"},"error":null}"#.utf8))
            default:
                return (200, Data(#"{"ok":true,"data":null,"error":null}"#.utf8))
            }
        }

        let session = U60ModemSession(configStore: store)
        session.clientSessionConfigurationOverride = .u60Mock()
        var snapshots: [CallSnapshot] = []
        session.onCallSnapshot = { snapshots.append($0) }
        session.start()

        func pumpUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        pumpUntil { snapshots.contains { $0.phase == .active } }
        check(snapshots.contains { $0.phase == .active }, "active call observed before hangup test")

        pumpUntil {
            U60MockURLProtocol.recordedRequests().contains { $0.url?.path == "/api/voice/audio/start" }
        }
        check(
            U60MockURLProtocol.recordedRequests().contains { $0.url?.path == "/api/voice/audio/start" },
            "audio.running=false during active call triggers audio/start recovery"
        )

        var hangupResult: ModemActionResult?
        let preHangupCount = snapshots.count
        session.hangUp { hangupResult = $0 }
        pumpUntil(5) { hangupResult != nil && state.postHangupHubCount >= 4 }
        check(hangupResult != nil, "hangUp completed")
        check(state.postHangupHubCount >= 4, "all 4 post-hangup adversarial polls processed")

        let postHangupPhases = snapshots.dropFirst(preHangupCount).map(\.phase)
        check(!postHangupPhases.isEmpty, "post-hangup snapshot emitted")
        check(
            postHangupPhases.allSatisfy { $0 == .idle },
            "no bounce back to ending/active after hangup (phases=\(postHangupPhases))"
        )
        let extraAudioStop = U60MockURLProtocol.recordedRequests().filter {
            $0.url?.path == "/api/voice/audio/stop"
        }
        checkEqual(extraAudioStop.count, 0, "hangUp avoids redundant post-hangup audio/stop call")

        var shutdownDone = false
        session.shutdown { _ in shutdownDone = true }
        pumpUntil(5) { shutdownDone }
        check(shutdownDone, "bounce test session shuts down")
        U60MockURLProtocol.clearHandler()
        defaults.removePersistentDomain(forName: suiteName)
    }
}

// MARK: - WAN relay fields decoding

do {
    let payload = try JSONDecoder().decode(
        U60CellHubPayload.self,
        from: Data(#"{"sim":{"ready":true},"wan":{"up":true,"relay_active":true,"relay_mode":"eth","relay_iface":"eth0","eth_carrier":true}}"#.utf8)
    )
    checkEqual(payload.wan?.relay_active, true, "wan.relay_active decodes")
    checkEqual(payload.wan?.relay_mode, "eth", "wan.relay_mode decodes")
    checkEqual(payload.wan?.relay_iface, "eth0", "wan.relay_iface decodes")
    checkEqual(payload.wan?.eth_carrier, true, "wan.eth_carrier decodes")

    // Legacy firmware payloads without relay keys keep decoding unchanged.
    let legacy = try JSONDecoder().decode(
        U60CellHubPayload.self,
        from: Data(#"{"wan":{"up":true}}"#.utf8)
    )
    checkEqual(legacy.wan?.relay_active, nil, "missing relay_active -> nil")
    checkEqual(legacy.wan?.relay_mode, nil, "missing relay_mode -> nil")
    checkEqual(legacy.wan?.relay_iface, nil, "missing relay_iface -> nil")
    checkEqual(legacy.wan?.eth_carrier, nil, "missing eth_carrier -> nil")
}

// MARK: - U60NetworkBridge.makeStatus with wired/Wi-Fi relay

do {
    // The Mac reaches the router over Wi-Fi and that service is system
    // primary; a router-side wired relay must demote U60 and surface the
    // relay name as the higher-priority service.
    let wifiEn0 = U60LocalInterfaceSnapshot(
        bsdName: "en0",
        localIPv4: "192.168.1.10",
        localIPv6: nil,
        serviceID: "service-wifi",
        serviceName: "Wi-Fi",
        higherPriorityServiceName: nil,
        isPrioritized: true,
        isDemoted: false,
        isSystemPrimary: true
    )
    let relayWAN = U60WANInfo(
        up: true, ipv6_up: nil, pending: nil, device: "rmnet0",
        ipv4_address: "10.0.0.5", ipv6_address: nil,
        rx_bytes: nil, tx_bytes: nil, rx_speed: nil, tx_speed: nil,
        relay_active: true, relay_mode: "eth", relay_iface: "eth0", eth_carrier: true
    )
    let ethStatus = U60NetworkBridge.makeStatus(mode: .standby, wan: relayWAN, localInterface: wifiEn0)
    checkEqual(ethStatus.higherPriorityServiceName, L10n.tr("U60 有线中继"), "eth relay surfaces wired relay name")
    checkEqual(ethStatus.isPrioritized, false, "eth relay demotes prioritization")
    checkEqual(ethStatus.isDemoted, true, "eth relay marks demoted")
    checkEqual(ethStatus.isSystemPrimary, false, "eth relay clears system primary")

    var wifiRelayWAN = relayWAN
    wifiRelayWAN.relay_mode = "wifi"
    let wifiStatus = U60NetworkBridge.makeStatus(mode: .standby, wan: wifiRelayWAN, localInterface: wifiEn0)
    checkEqual(wifiStatus.higherPriorityServiceName, L10n.tr("U60 Wi‑Fi 中继"), "wifi relay surfaces Wi-Fi relay name")
    checkEqual(wifiStatus.isDemoted, true, "wifi relay marks demoted")

    // No relay -> local interface priority fields pass through untouched.
    let plainWAN = U60WANInfo(
        up: true, ipv6_up: nil, pending: nil, device: "rmnet0",
        ipv4_address: nil, ipv6_address: nil,
        rx_bytes: nil, tx_bytes: nil, rx_speed: nil, tx_speed: nil
    )
    let plainStatus = U60NetworkBridge.makeStatus(mode: .standby, wan: plainWAN, localInterface: wifiEn0)
    checkEqual(plainStatus.higherPriorityServiceName, nil, "no relay keeps nil higher-priority name")
    checkEqual(plainStatus.isPrioritized, true, "no relay keeps prioritized")
    checkEqual(plainStatus.isSystemPrimary, true, "no relay keeps system primary")
}

// MARK: - setWANEnabled prefer_cellular request (URLProtocol mock)

do {
    let baseURL = URL(string: "http://u60.mock.localhost:53113")!
    U60MockURLProtocol.setHandler { request in
        switch request.url?.path {
        case "/api/auth/login":
            return (200, Data(#"{"ok":true,"data":{"token":"tok-relay"},"error":null}"#.utf8))
        case "/api/voice/wan":
            return (200, Data(#"{"ok":true,"data":null,"error":null}"#.utf8))
        default:
            return (404, Data(#"{"ok":false,"error":"not found"}"#.utf8))
        }
    }
    let client = U60APIClient(
        candidatesProvider: { [baseURL] },
        passwordProvider: { "unit-test-secret" },
        sessionConfiguration: .u60Mock()
    )
    let box = U60AsyncBox()
    runAsyncTest {
        do {
            try await client.setWANEnabled(true, preferCellular: true)
            try await client.setWANEnabled(true, preferCellular: false)
        } catch {
            box.error = error
        }
    }
    check(box.error == nil, "setWANEnabled(preferCellular:) succeeds: \(String(describing: box.error))")

    let wanRequests = U60MockURLProtocol.recordedRequests().filter { $0.url?.path == "/api/voice/wan" }
    checkEqual(wanRequests.count, 2, "two /api/voice/wan requests with prefer_cellular")
    if wanRequests.count == 2 {
        let preferred = U60MockURLProtocol.body(of: wanRequests[0])
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        checkEqual(preferred?["enabled"] as? Bool, true, "prefer_cellular body keeps enabled=true")
        checkEqual(preferred?["prefer_cellular"] as? Bool, true, "preferred mode sends prefer_cellular=true")
        let standby = U60MockURLProtocol.body(of: wanRequests[1])
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        checkEqual(standby?["enabled"] as? Bool, true, "standby body keeps enabled=true")
        checkEqual(standby?["prefer_cellular"] as? Bool, false, "standby mode sends prefer_cellular=false")
    }
    U60MockURLProtocol.clearHandler()
}

// MARK: - Post-dial fast reject disarms dialingGraceUntil (U60ModemSession)

final class U60FastRejectTestState: @unchecked Sendable {
    private let lock = NSLock()
    private var _ended = false
    /// Flipped once `/api/voice/dial` reached the mock: the carrier rejects
    /// `10000` immediately, so every later poll reports a newer `call_seq`
    /// with an empty `calls` list (no intermediate active entry is ever seen).
    var ended: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _ended }
        set { lock.lock(); _ended = newValue; lock.unlock() }
    }
}

do {
    let suiteName = "com.celldock.u60.fastreject.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    MainActor.assumeIsolated {
        let store = U60ConfigStore(defaults: defaults, environment: ["CELLDOCK_U60_ENABLED": "1"])
        var config = store.config
        config.isEnabled = true
        config.endpointMode = .custom
        config.customBaseURL = "http://u60.mock.localhost:53114"
        store.updateConfig(config)

        let state = U60FastRejectTestState()
        U60MockURLProtocol.setHandler { request in
            switch request.url?.path {
            case "/api/auth/login":
                return (200, Data(#"{"ok":true,"data":{"token":"tok-fastreject"},"error":null}"#.utf8))
            case "/api/voice/dial":
                state.ended = true
                return (200, Data(#"{"ok":true,"data":{"port":9091,"key":"00112233445566778899aabbccddeeff","codec":"U60A","sample_rate":8000,"frame_ms":20},"error":null}"#.utf8))
            case "/api/voice/cell-hub":
                if state.ended {
                    return (200, Data(#"{"ok":true,"data":{"sim":{"ready":true},"calls":[],"call_seq":11},"error":null}"#.utf8))
                }
                return (200, Data(#"{"ok":true,"data":{"sim":{"ready":true},"calls":[],"call_seq":10},"error":null}"#.utf8))
            default:
                return (200, Data(#"{"ok":true,"data":null,"error":null}"#.utf8))
            }
        }

        let session = U60ModemSession(configStore: store)
        session.clientSessionConfigurationOverride = .u60Mock()
        var snapshots: [CallSnapshot] = []
        session.onCallSnapshot = { snapshots.append($0) }
        session.start()

        func pumpUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        // Baseline poll: `call_seq: 10` must be observed before the dial so
        // the post-dial `call_seq: 11` counts as a router-side change.
        pumpUntil { !snapshots.isEmpty }
        check(!snapshots.isEmpty, "baseline idle poll processed before fast-reject dial")

        var dialResult: ModemActionResult?
        session.dial("10000") { dialResult = $0 }
        pumpUntil { snapshots.contains { $0.phase == .dialing && $0.number == "10000" } }
        check(
            snapshots.contains { $0.phase == .dialing && $0.number == "10000" },
            "optimistic .dialing published for 10000"
        )
        pumpUntil { dialResult != nil }
        if case .failure(let message)? = dialResult {
            check(false, "POST /api/voice/dial succeeds before the fast reject: \(message)")
        } else {
            check(dialResult != nil, "dial completion delivered before fast reject settles")
        }

        // The router now reports `call_seq: 11` with `calls: []`: the session
        // must return to idle well inside the old 6s grace window.
        pumpUntil(1.5) { snapshots.last?.phase == .idle }
        checkEqual(
            snapshots.last?.phase, .idle,
            "fast carrier reject disarms dialingGraceUntil (<1.5s, not the full 6s)"
        )
        check(snapshots.last?.canDial == true, "canDial true again after fast reject")
        check(snapshots.last?.hasCall == false, "hasCall false again after fast reject")

        var shutdownDone = false
        session.shutdown { _ in shutdownDone = true }
        pumpUntil(5) { shutdownDone }
        check(shutdownDone, "fast reject session shuts down")
        U60MockURLProtocol.clearHandler()
        defaults.removePersistentDomain(forName: suiteName)
    }
}

// MARK: - Rapid hangUp -> immediate redial serialization (U60ModemSession)

final class U60RedialTestState: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    private var _postHangup = false

    func record(_ event: String) {
        lock.lock(); _events.append(event); lock.unlock()
    }
    var events: [String] {
        lock.lock(); defer { lock.unlock() }; return _events
    }
    func enterPostHangup() {
        lock.lock(); _postHangup = true; lock.unlock()
    }
    var postHangup: Bool {
        lock.lock(); defer { lock.unlock() }; return _postHangup
    }
}

do {
    let suiteName = "com.celldock.u60.redial.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    MainActor.assumeIsolated {
        let store = U60ConfigStore(defaults: defaults, environment: ["CELLDOCK_U60_ENABLED": "1"])
        var config = store.config
        config.isEnabled = true
        config.endpointMode = .custom
        config.customBaseURL = "http://u60.mock.localhost:53115"
        store.updateConfig(config)

        let state = U60RedialTestState()
        U60MockURLProtocol.setHandler { request in
            switch request.url?.path {
            case "/api/auth/login":
                return (200, Data(#"{"ok":true,"data":{"token":"tok-redial"},"error":null}"#.utf8))
            case "/api/voice/hangup":
                state.record("hangup_started")
                state.enterPostHangup()
                Thread.sleep(forTimeInterval: 0.2)
                state.record("hangup_finished")
                return (200, Data(#"{"ok":true,"data":{"status":"ok"},"error":null}"#.utf8))
            case "/api/voice/dial":
                state.record("dial_started")
                return (200, Data(#"{"ok":true,"data":{"port":9091,"key":"00112233445566778899aabbccddeeff","codec":"U60A","sample_rate":8000,"frame_ms":20},"error":null}"#.utf8))
            case "/api/voice/cell-hub":
                if state.postHangup {
                    return (200, Data(#"{"ok":true,"data":{"sim":{"ready":true},"calls":[],"call_seq":2},"error":null}"#.utf8))
                }
                return (200, Data(#"{"ok":true,"data":{"sim":{"ready":true},"calls":[{"index":1,"direction":"mo","state":"active","number":"10000"}],"call_seq":1},"error":null}"#.utf8))
            default:
                return (200, Data(#"{"ok":true,"data":null,"error":null}"#.utf8))
            }
        }

        let session = U60ModemSession(configStore: store)
        session.clientSessionConfigurationOverride = .u60Mock()
        var snapshots: [CallSnapshot] = []
        session.onCallSnapshot = { snapshots.append($0) }
        session.start()

        func pumpUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        pumpUntil { snapshots.contains { $0.phase == .active } }
        check(snapshots.contains { $0.phase == .active }, "active call observed before rapid redial test")

        var hangupResult: ModemActionResult?
        var dialResult: ModemActionResult?
        // Hang Up, then redial `10000` without waiting for the hang-up to
        // complete: the dial request must serialize behind the held hang-up.
        session.hangUp { hangupResult = $0 }
        session.dial("10000") { dialResult = $0 }
        pumpUntil(5) { hangupResult != nil && dialResult != nil }
        check(hangupResult != nil, "hangUp completion delivered")
        check(dialResult != nil, "immediate redial completion delivered")
        if case .failure(let message)? = hangupResult {
            check(false, "hangUp succeeded: \(message)")
        }
        if case .failure(let message)? = dialResult {
            check(false, "rapid redial succeeded: \(message)")
        }

        let events = state.events
        let finishedIndex = events.firstIndex(of: "hangup_finished")
        let dialIndex = events.firstIndex(of: "dial_started")
        check(events.first == "hangup_started", "hang-up request started first (events=\(events))")
        check(
            finishedIndex != nil && dialIndex != nil && finishedIndex! < dialIndex!,
            "hangup_finished strictly before dial_started (events=\(events))"
        )

        pumpUntil(2) { snapshots.last?.phase == .dialing }
        checkEqual(snapshots.last?.phase, .dialing, "rapid redial ends in optimistic .dialing")
        checkEqual(snapshots.last?.number, "10000", "redial snapshot carries 10000")

        var shutdownDone = false
        session.shutdown { _ in shutdownDone = true }
        pumpUntil(5) { shutdownDone }
        check(shutdownDone, "rapid redial session shuts down")
        U60MockURLProtocol.clearHandler()
        defaults.removePersistentDomain(forName: suiteName)
    }
}

// MARK: - markSMSRead / deleteSMS send numeric u64 id arrays (URLProtocol mock)

do {
    // The router backend (`zte-agent`) expects `struct SmsIds { ids: Vec<u64> }`
    // — JSON unsigned integer arrays. String arrays are rejected with HTTP 400.
    let baseURL = URL(string: "http://u60.mock.localhost:53120")!
    U60MockURLProtocol.setHandler { request in
        switch request.url?.path {
        case "/api/auth/login":
            return (200, Data(#"{"ok":true,"data":{"token":"tok-smsids"},"error":null}"#.utf8))
        case "/api/sms/read", "/api/sms/delete":
            return (200, Data(#"{"ok":true,"data":null,"error":null}"#.utf8))
        default:
            return (404, Data(#"{"ok":false,"error":"not found"}"#.utf8))
        }
    }
    let client = U60APIClient(
        candidatesProvider: { [baseURL] },
        passwordProvider: { "unit-test-secret" },
        sessionConfiguration: .u60Mock()
    )
    let box = U60AsyncBox()
    runAsyncTest {
        do {
            try await client.markSMSRead(ids: ["167", " 42 "])
            try await client.deleteSMS(ids: ["167"])
        } catch {
            box.error = error
        }
    }
    check(box.error == nil, "markSMSRead/deleteSMS succeed: \(String(describing: box.error))")

    let readRequests = U60MockURLProtocol.recordedRequests().filter { $0.url?.path == "/api/sms/read" }
    checkEqual(readRequests.count, 1, "one /api/sms/read request")
    if let read = readRequests.first {
        let body = U60MockURLProtocol.body(of: read)
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        check(body?["ids"] as? [String] == nil, "read body must not serialize string ids")
        checkEqual(body?["ids"] as? [Int], [167, 42], "read ids are JSON integers [167, 42] (whitespace trimmed)")
    }

    let deleteRequests = U60MockURLProtocol.recordedRequests().filter { $0.url?.path == "/api/sms/delete" }
    checkEqual(deleteRequests.count, 1, "one /api/sms/delete request")
    if let delete = deleteRequests.first {
        let body = U60MockURLProtocol.body(of: delete)
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        check(body?["ids"] as? [String] == nil, "delete body must not serialize string ids")
        checkEqual(body?["ids"] as? [Int], [167], "delete ids are JSON integers [167]")
    }
    U60MockURLProtocol.clearHandler()
}

// MARK: - Wi-Fi switch instant disconnect & fast reconnect (U60ModemSession)

final class U60ReconnectTestState: @unchecked Sendable {
    private let lock = NSLock()
    private var _failForever = false
    private var _transientFailures = 0
    private var _hubCount = 0

    var failForever: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _failForever }
        set { lock.lock(); _failForever = newValue; lock.unlock() }
    }
    func setTransientFailures(_ count: Int) {
        lock.lock(); _transientFailures = count; lock.unlock()
    }
    var hubCount: Int {
        lock.lock(); defer { lock.unlock() }; return _hubCount
    }
    func nextHubIsHealthy() -> Bool {
        lock.lock(); defer { lock.unlock() }
        _hubCount += 1
        if _failForever { return false }
        if _transientFailures > 0 {
            _transientFailures -= 1
            return false
        }
        return true
    }
}

do {
    let suiteName = "com.celldock.u60.reconnect.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    MainActor.assumeIsolated {
        let store = U60ConfigStore(defaults: defaults, environment: ["CELLDOCK_U60_ENABLED": "1"])
        var config = store.config
        config.isEnabled = true
        // Non-custom endpoint mode: a vanished LAN must trigger the instant
        // (0ms) disconnected transition instead of waiting for poll failures.
        config.endpointMode = .ipv4Default
        store.updateConfig(config)

        let state = U60ReconnectTestState()
        U60MockURLProtocol.setHandler { request in
            switch request.url?.path {
            case "/api/auth/login":
                return (200, Data(#"{"ok":true,"data":{"token":"tok-reconnect"},"error":null}"#.utf8))
            case "/api/voice/cell-hub":
                if state.nextHubIsHealthy() {
                    return (200, Data(#"{"ok":true,"data":{"sim":{"ready":true},"wan":{"up":true},"call_seq":1},"error":null}"#.utf8))
                }
                return (503, Data(#"{"ok":false,"error":"service unavailable"}"#.utf8))
            default:
                return (200, Data(#"{"ok":true,"data":null,"error":null}"#.utf8))
            }
        }

        let session = U60ModemSession(configStore: store)
        session.clientSessionConfigurationOverride = .u60Mock()
        var snapshots: [ModemSnapshot] = []
        var networkStatuses: [CellularNetworkStatus] = []
        var wanUpStates: [Bool?] = []
        session.onSnapshot = { snapshots.append($0) }
        session.onNetworkStatus = { networkStatuses.append($0) }
        session.onRouterWANUp = { wanUpStates.append($0) }
        session.start()

        func pumpUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }

        pumpUntil { snapshots.contains { $0.state == .connected } }
        check(snapshots.contains { $0.state == .connected }, "reconnect test: baseline connected")
        pumpUntil { wanUpStates.contains { $0 == true } }
        check(wanUpStates.contains { $0 == true }, "reconnect test: router WAN up published while connected")

        // (a) LAN interface gone: instant transition to disconnected with all
        // router/network callbacks cleared.
        state.failForever = true
        session.handleSystemNetworkChange(lanOverride: (hasUsableLANInterface: false, signature: ""))
        pumpUntil(1) { snapshots.last?.state == .disconnected }
        checkEqual(
            snapshots.last?.state, .disconnected,
            "LAN loss flips the snapshot to .disconnected immediately (0ms)"
        )
        pumpUntil(1) { networkStatuses.last == CellularNetworkStatus() && wanUpStates.last == .some(nil) }
        checkEqual(
            networkStatuses.last, CellularNetworkStatus(),
            "LAN loss publishes an empty CellularNetworkStatus"
        )
        check(
            wanUpStates.last == .some(nil),
            "LAN loss publishes router WAN up = nil"
        )

        // (b) Network returns and the router answers again: fast reconnect.
        state.failForever = false
        pumpUntil(3) { snapshots.last?.state == .connected }
        checkEqual(snapshots.last?.state, .connected, "session reconnects once the router answers 200 again")

        // (b2) Wi‑Fi switched to a new network (signature change) and the new
        // path is dead: the very first fast-probe failure disconnects.
        state.failForever = true
        session.handleSystemNetworkChange(
            lanOverride: (hasUsableLANInterface: true, signature: "en0:192.168.31.50|")
        )
        pumpUntil(1.5) { snapshots.last?.state == .disconnected }
        checkEqual(
            snapshots.last?.state, .disconnected,
            "first fast-probe failure after a network-signature change disconnects within 1.5s"
        )
        state.failForever = false
        pumpUntil(3) { snapshots.last?.state == .connected }
        checkEqual(
            snapshots.last?.state, .connected,
            "session recovers to .connected when the mock answers 200 again"
        )

        // (c) Steady-state resilience without handleSystemNetworkChange:
        // one transient 503 keeps .connected; a 2nd consecutive failure
        // transitions to .disconnected.
        let hubCountBeforeTransient = state.hubCount
        state.setTransientFailures(1)
        pumpUntil(3) { state.hubCount >= hubCountBeforeTransient + 1 }
        check(
            state.hubCount >= hubCountBeforeTransient + 1,
            "transient-failure poll processed"
        )
        checkEqual(
            snapshots.last?.state, .connected,
            "a single transient 503 keeps the session .connected"
        )
        state.failForever = true
        pumpUntil(3) { snapshots.last?.state == .disconnected }
        checkEqual(
            snapshots.last?.state, .disconnected,
            "the 2nd consecutive poll failure transitions to .disconnected"
        )

        var shutdownDone = false
        session.shutdown { _ in shutdownDone = true }
        pumpUntil(5) { shutdownDone }
        check(shutdownDone, "reconnect test session shuts down")
        U60MockURLProtocol.clearHandler()
        defaults.removePersistentDomain(forName: suiteName)
    }
}

// MARK: - GitHub Releases update core

func expectVerificationError(
    _ action: () throws -> Void,
    _ expected: CellDockUpdateVerificationError,
    _ message: String,
    file: String = #file,
    line: Int = #line
) {
    do {
        try action()
        check(false, "\(message): expected throw \(expected)", file: file, line: line)
    } catch let error as CellDockUpdateVerificationError {
        checkEqual(error, expected, message, file: file, line: line)
    } catch {
        check(false, "\(message): unexpected error \(error)", file: file, line: line)
    }
}

do {
    // Semantic version parsing.
    check(CellDockSemanticVersion(raw: "1.2.3") != nil, "parses 1.2.3")
    checkEqual(
        CellDockSemanticVersion(raw: "v1.2.3") ?? CellDockSemanticVersion(raw: "0")!,
        CellDockSemanticVersion(raw: "1.2.3") ?? CellDockSemanticVersion(raw: "0")!,
        "leading v is stripped"
    )
    checkEqual(
        CellDockSemanticVersion(raw: "V1.2.3") ?? CellDockSemanticVersion(raw: "0")!,
        CellDockSemanticVersion(raw: "1.2.3") ?? CellDockSemanticVersion(raw: "0")!,
        "leading V is stripped"
    )
    checkEqual(
        CellDockSemanticVersion(raw: "1.2.3+build.9") ?? CellDockSemanticVersion(raw: "0")!,
        CellDockSemanticVersion(raw: "1.2.3") ?? CellDockSemanticVersion(raw: "0")!,
        "+build suffix is stripped"
    )
    checkEqual(
        CellDockSemanticVersion(raw: "1.2") ?? CellDockSemanticVersion(raw: "0")!,
        CellDockSemanticVersion(raw: "1.2.0") ?? CellDockSemanticVersion(raw: "0")!,
        "missing patch defaults to 0"
    )
    check(CellDockSemanticVersion(raw: "0") != nil, "single component parses")
    check(CellDockSemanticVersion(raw: "abc") == nil, "rejects non-numeric core")
    check(CellDockSemanticVersion(raw: "") == nil, "rejects empty string")
    check(CellDockSemanticVersion(raw: "1.2.3-") == nil, "rejects empty prerelease")
    check(CellDockSemanticVersion(raw: "1.2.3-alpha..1") == nil, "rejects empty prerelease identifier")
    check(CellDockSemanticVersion(raw: "1.2.3.4") == nil, "rejects four core components")
    check(CellDockSemanticVersion(raw: "-1.0.0") == nil, "rejects leading dash")
    checkEqual(
        CellDockSemanticVersion(raw: "v1.2.3-beta.2+exp.sha.5114f85")?.description ?? "?",
        "1.2.3-beta.2",
        "description round-trips the normalized version"
    )

    // Semantic version ordering.
    check(
        CellDockSemanticVersion(raw: "1.2.3")! < CellDockSemanticVersion(raw: "1.10.0")!,
        "numeric core comparison (1.2.3 < 1.10.0)"
    )
    check(
        CellDockSemanticVersion(raw: "1.99.99")! < CellDockSemanticVersion(raw: "2.0.0")!,
        "major outranks minor (1.99.99 < 2.0.0)"
    )
    check(
        CellDockSemanticVersion(raw: "1.0.0-alpha")! < CellDockSemanticVersion(raw: "1.0.0")!,
        "prerelease ranks below stable"
    )
    check(
        CellDockSemanticVersion(raw: "1.0.0")! > CellDockSemanticVersion(raw: "1.0.0-rc.1")!,
        "stable ranks above prerelease"
    )
    check(
        CellDockSemanticVersion(raw: "1.0.0-alpha")! < CellDockSemanticVersion(raw: "1.0.0-beta")!,
        "prerelease lexicographic ordering"
    )
    check(
        CellDockSemanticVersion(raw: "1.0.0-alpha.1")! < CellDockSemanticVersion(raw: "1.0.0-alpha.2")!,
        "prerelease numeric identifier ordering"
    )
    check(
        CellDockSemanticVersion(raw: "1.0.0-alpha.9")! < CellDockSemanticVersion(raw: "1.0.0-alpha.10")!,
        "prerelease identifiers compare numerically (9 < 10)"
    )
    check(
        CellDockSemanticVersion(raw: "1.0.0-1")! < CellDockSemanticVersion(raw: "1.0.0-alpha")!,
        "numeric identifiers rank below alphanumeric identifiers"
    )
    check(
        CellDockSemanticVersion(raw: "1.0.0-alpha")! < CellDockSemanticVersion(raw: "1.0.0-alpha.1")!,
        "larger prerelease field set outranks its prefix"
    )
}

do {
    // isReleaseNewer.
    check(
        CellDockReleaseComparison.isReleaseNewer(
            remoteVersion: "v0.4.0", remoteBuild: nil, localVersion: "0.3.5", localBuild: 134
        ),
        "higher remote semver wins"
    )
    check(
        !CellDockReleaseComparison.isReleaseNewer(
            remoteVersion: "v0.3.4", remoteBuild: 999, localVersion: "0.3.5", localBuild: 134
        ),
        "lower remote semver loses even with a higher build"
    )
    check(
        CellDockReleaseComparison.isReleaseNewer(
            remoteVersion: "v0.3.5", remoteBuild: 201, localVersion: "0.3.5", localBuild: 134
        ),
        "same semver + higher build wins"
    )
    check(
        !CellDockReleaseComparison.isReleaseNewer(
            remoteVersion: "v0.3.5", remoteBuild: 134, localVersion: "0.3.5", localBuild: 134
        ),
        "same semver + equal build returns false"
    )
    check(
        !CellDockReleaseComparison.isReleaseNewer(
            remoteVersion: "v0.3.5", remoteBuild: 100, localVersion: "0.3.5", localBuild: 134
        ),
        "same semver + lower build returns false"
    )
    check(
        !CellDockReleaseComparison.isReleaseNewer(
            remoteVersion: "v0.3.5", remoteBuild: nil, localVersion: "0.3.5", localBuild: 134
        ),
        "same semver + missing remote build returns false"
    )
    check(
        !CellDockReleaseComparison.isReleaseNewer(
            remoteVersion: "weird-tag", remoteBuild: 999, localVersion: "0.3.5", localBuild: 134
        ),
        "unparseable different string never counts as newer"
    )
    check(
        !CellDockReleaseComparison.isReleaseNewer(
            remoteVersion: "", remoteBuild: 999, localVersion: "0.3.5", localBuild: 134
        ),
        "empty remote version never counts as newer"
    )
    check(
        CellDockReleaseComparison.isReleaseNewer(
            remoteVersion: "weird-tag", remoteBuild: 2, localVersion: "weird-tag", localBuild: 1
        ),
        "unparseable matching strings compare build number"
    )
    check(
        !CellDockReleaseComparison.isReleaseNewer(
            remoteVersion: "weird-tag", remoteBuild: nil, localVersion: "weird-tag", localBuild: nil
        ),
        "unparseable identical versions return false"
    )
}

do {
    // parseSHA256 & verifySHA256.
    let zipDigest = String(repeating: "a", count: 64)
    let dmgDigest = String(repeating: "b", count: 64)
    let sumsText = """
    \(zipDigest)  CellDock-macOS-universal.zip
    \(dmgDigest) *CellDock-macOS-universal.dmg
    deadbeef  broken-line.txt
    """
    checkEqual(
        CellDockReleaseComparison.parseSHA256(
            forAsset: "CellDock-macOS-universal.zip", in: sumsText
        ) ?? "?",
        zipDigest,
        "parses digest by exact filename"
    )
    checkEqual(
        CellDockReleaseComparison.parseSHA256(
            forAsset: "nested/dir/CellDock-macOS-universal.dmg", in: sumsText
        ) ?? "?",
        dmgDigest,
        "matches by last path component and star-prefixed name"
    )
    check(
        CellDockReleaseComparison.parseSHA256(forAsset: "missing.zip", in: sumsText) == nil,
        "missing asset returns nil"
    )

    let payload = Data("abc".utf8)
    checkEqual(
        CellDockReleaseComparison.sha256Hex(for: payload),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        "sha256Hex matches the known digest of \"abc\""
    )
    do {
        try CellDockReleaseComparison.verifySHA256(
            data: payload,
            expectedHex: "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD"
        )
        check(true, "verifySHA256 accepts the uppercase digest")
    } catch {
        check(false, "verifySHA256 uppercase digest threw: \(error)")
    }
    expectVerificationError(
        { try CellDockReleaseComparison.verifySHA256(data: payload, expectedHex: zipDigest) },
        .sha256Mismatch(expected: zipDigest, actual: CellDockReleaseComparison.sha256Hex(for: payload)),
        "verifySHA256 reports a mismatch"
    )
    expectVerificationError(
        { try CellDockReleaseComparison.verifySHA256(data: payload, expectedHex: "nothex") },
        .invalidSHA256Format,
        "verifySHA256 rejects non-hex digests"
    )
}

do {
    // verifyEd25519 round trip with a fresh in-memory key.
    let privateKey = Curve25519.Signing.PrivateKey()
    let otherPrivateKey = Curve25519.Signing.PrivateKey()
    let message = Data("celldock update payload".utf8)
    let signature = try privateKey.signature(for: message)
    let signatureBase64 = signature.base64EncodedString()
    let publicKeyBase64 = privateKey.publicKey.rawRepresentation.base64EncodedString()
    let otherPublicKeyBase64 = otherPrivateKey.publicKey.rawRepresentation.base64EncodedString()
    checkEqual(privateKey.publicKey.rawRepresentation.count, 32, "raw public key is 32 bytes")

    do {
        try CellDockReleaseComparison.verifyEd25519(
            data: message,
            signatureBase64: signatureBase64,
            publicKeyBase64: publicKeyBase64
        )
        check(true, "valid Ed25519 signature verifies")
    } catch {
        check(false, "valid Ed25519 signature threw: \(error)")
    }

    var tampered = message
    tampered[0] ^= 0x01
    expectVerificationError(
        {
            try CellDockReleaseComparison.verifyEd25519(
                data: tampered,
                signatureBase64: signatureBase64,
                publicKeyBase64: publicKeyBase64
            )
        },
        .ed25519VerificationFailed,
        "one tampered byte fails verification"
    )
    expectVerificationError(
        {
            try CellDockReleaseComparison.verifyEd25519(
                data: message,
                signatureBase64: signatureBase64,
                publicKeyBase64: otherPublicKeyBase64
            )
        },
        .ed25519VerificationFailed,
        "wrong public key fails verification"
    )
    expectVerificationError(
        {
            try CellDockReleaseComparison.verifyEd25519(
                data: message,
                signatureBase64: signatureBase64,
                publicKeyBase64: "AAAA"
            )
        },
        .invalidPublicKey,
        "public key with wrong length is rejected"
    )
    expectVerificationError(
        {
            try CellDockReleaseComparison.verifyEd25519(
                data: message,
                signatureBase64: "not-base64!!",
                publicKeyBase64: publicKeyBase64
            )
        },
        .invalidSignatureEncoding,
        "malformed signature encoding is rejected"
    )
}

do {
    // GitHub release & manifest JSON decoding.
    let releaseJSON = """
    {
      "tag_name": "v0.3.6",
      "name": "v0.3.6",
      "body": "## Changes\\n- fix",
      "html_url": "https://github.com/ymqy/celldock-u60/releases/tag/v0.3.6",
      "prerelease": false,
      "draft": false,
      "published_at": "2026-12-01T00:00:00Z",
      "assets": [
        {
          "id": 1234,
          "name": "CellDock-macOS-universal.zip",
          "size": 456789,
          "url": "https://api.github.com/repos/ymqy/celldock-u60/releases/assets/1234",
          "browser_download_url": "https://github.com/ymqy/celldock-u60/releases/download/v0.3.6/CellDock-macOS-universal.zip"
        }
      ]
    }
    """
    let release = try JSONDecoder().decode(CellDockGitHubRelease.self, from: Data(releaseJSON.utf8))
    checkEqual(release.tagName, "v0.3.6", "tag_name decodes")
    checkEqual(release.id, "v0.3.6", "computed id equals the tag name")
    checkEqual(release.htmlUrl, "https://github.com/ymqy/celldock-u60/releases/tag/v0.3.6", "html_url decodes")
    checkEqual(release.publishedAt ?? "", "2026-12-01T00:00:00Z", "published_at decodes")
    checkEqual(release.prerelease, false, "prerelease decodes")
    checkEqual(release.draft, false, "draft decodes")
    checkEqual(release.assets.count, 1, "assets decode")
    checkEqual(release.assets[0].id, 1234, "asset id decodes")
    checkEqual(
        release.assets[0].browserDownloadUrl,
        "https://github.com/ymqy/celldock-u60/releases/download/v0.3.6/CellDock-macOS-universal.zip",
        "browser_download_url decodes"
    )

    let listJSON = "[\(releaseJSON),\(releaseJSON)]"
    let releases = try JSONDecoder().decode([CellDockGitHubRelease].self, from: Data(listJSON.utf8))
    checkEqual(releases.count, 2, "release list decodes")

    let manifestJSON = """
    {
      "version": "0.3.6",
      "build": 201,
      "tag": "v0.3.6",
      "zipAsset": "CellDock-macOS-universal.zip",
      "dmgAsset": "CellDock-macOS-universal.dmg",
      "zipSHA256": "0000000000000000000000000000000000000000000000000000000000000000",
      "zipEd25519Signature": "AAAA"
    }
    """
    let manifest = try JSONDecoder().decode(CellDockReleaseManifest.self, from: Data(manifestJSON.utf8))
    checkEqual(manifest.version, "0.3.6", "manifest version decodes")
    checkEqual(manifest.build, 201, "manifest build decodes")
    checkEqual(manifest.tag, "v0.3.6", "manifest tag decodes")
    checkEqual(manifest.zipAsset, "CellDock-macOS-universal.zip", "manifest zip asset decodes")
    checkEqual(manifest.dmgAsset ?? "", "CellDock-macOS-universal.dmg", "manifest dmg asset decodes")
    checkEqual(manifest.zipEd25519Signature, "AAAA", "manifest signature decodes")
    let reencoded = try JSONEncoder().encode(manifest)
    checkEqual(
        try JSONDecoder().decode(CellDockReleaseManifest.self, from: reencoded),
        manifest,
        "manifest survives a JSON round trip"
    )
}

// MARK: - summary

print("U60SelfTests: \(checks) checks, \(failures) failures")
if failures > 0 {
    FileHandle.standardError.write(Data("U60SelfTests FAILED\n".utf8))
    exit(1)
}
