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
    check(!summary.isDataEligible, "isDataEligible == false")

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

// MARK: - summary

print("U60SelfTests: \(checks) checks, \(failures) failures")
if failures > 0 {
    FileHandle.standardError.write(Data("U60SelfTests FAILED\n".utf8))
    exit(1)
}
