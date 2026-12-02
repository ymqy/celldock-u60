import AVFAudio
import AVFoundation
import Darwin
import Foundation

// MARK: - G.711 µ-law

enum U60MuLawCodec {
    static let bias = 132
    static let clip = 32635
    static let silence: UInt8 = 0xFF

    private static let segEnd: [Int] = [0xFF, 0x1FF, 0x3FF, 0x7FF, 0xFFF, 0x1FFF, 0x3FFF, 0x7FFF]

    /// Standard ITU-T G.711 µ-law. `0xFF` is silence 0.
    static func encode(_ sample: Int16) -> UInt8 {
        var pcm = Int(sample)
        let mask: UInt8
        if pcm < 0 {
            pcm = bias - pcm
            mask = 0x7F
        } else {
            pcm = bias + pcm
            mask = 0xFF
        }
        if pcm > clip { pcm = clip }
        let seg = segment(pcm)
        if seg >= 8 { return 0x7F ^ mask }
        let uval = UInt8((seg << 4) | ((pcm >> (seg + 3)) & 0xF))
        return uval ^ mask
    }

    static func decode(_ byte: UInt8) -> Int16 {
        let u = ~byte
        let t = ((Int(u) & 0x0F) << 3) + bias
        let shifted = t << ((Int(u) & 0x70) >> 4)
        return Int16(clamping: (u & 0x80) != 0 ? (bias - shifted) : (shifted - bias))
    }

    /// PCM16 little-endian `Data` -> µ-law.
    static func encodePCM16LittleEndian(_ pcm: Data) -> Data {
        let count = pcm.count / 2
        var out = Data(count: count)
        pcm.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                let lo = UInt16(bytes[i * 2])
                let hi = UInt16(bytes[i * 2 + 1]) << 8
                let sample = Int16(bitPattern: hi | lo)
                out[i] = encode(sample)
            }
        }
        return out
    }

    /// µ-law -> PCM16 little-endian `Data`.
    static func decodeToPCM16LittleEndian(_ ulaw: Data) -> Data {
        var out = Data(count: ulaw.count * 2)
        ulaw.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<ulaw.count {
                let sample = decode(bytes[i])
                let le = sample.littleEndian
                out[i * 2] = UInt8(truncatingIfNeeded: le)
                out[i * 2 + 1] = UInt8(truncatingIfNeeded: le >> 8)
            }
        }
        return out
    }

    private static func segment(_ value: Int) -> Int {
        var i = 0
        while i < 8 {
            if value <= segEnd[i] { return i }
            i += 1
        }
        return 8
    }
}

// MARK: - U60A packet

struct U60AudioPacket: Equatable {
    static let magic = Data("U60A".utf8)
    static let headerSize = 28

    enum PacketType: UInt8 {
        case audio = 0
        case hello = 1
        case bye = 2
    }

    var type: PacketType
    var flags: UInt8
    var seq: UInt16
    var timestamp: UInt32
    var key: [UInt8]
    var payload: Data

    init(type: PacketType, flags: UInt8, seq: UInt16, timestamp: UInt32, key: [UInt8], payload: Data) {
        self.type = type
        self.flags = flags
        self.seq = seq
        self.timestamp = timestamp
        self.key = key
        self.payload = payload
    }

    func encoded() -> Data {
        var data = Data()
        data.reserveCapacity(U60AudioPacket.headerSize + payload.count)
        data.append(U60AudioPacket.magic)
        data.append(type.rawValue)
        data.append(flags)
        // Big-endian seq + timestamp.
        let seqBE = seq.bigEndian
        let tsBE = timestamp.bigEndian
        withUnsafeBytes(of: seqBE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: tsBE) { data.append(contentsOf: $0) }
        var keyBytes = key
        if keyBytes.count < 16 { keyBytes.append(contentsOf: repeatElement(0, count: 16 - keyBytes.count)) }
        data.append(contentsOf: keyBytes.prefix(16))
        data.append(payload)
        return data
    }

    static func decode(_ data: Data, expectedKey: [UInt8]? = nil) -> U60AudioPacket? {
        guard data.count >= headerSize else { return nil }
        guard data.prefix(4) == U60AudioPacket.magic else { return nil }
        guard let type = PacketType(rawValue: data[data.startIndex + 4]) else { return nil }
        let flags = data[data.startIndex + 5]
        let seqHi = UInt16(data[data.startIndex + 6])
        let seqLo = UInt16(data[data.startIndex + 7])
        let seq = (seqHi << 8) | seqLo
        let ts = (UInt32(data[data.startIndex + 8]) << 24)
            | (UInt32(data[data.startIndex + 9]) << 16)
            | (UInt32(data[data.startIndex + 10]) << 8)
            | UInt32(data[data.startIndex + 11])
        var key = [UInt8](repeating: 0, count: 16)
        let base = data.startIndex + 12
        for i in 0..<16 { key[i] = data[base + i] }
        if let expectedKey {
            // Compare 16-byte keys (pad/truncate expectation).
            var expected = expectedKey
            if expected.count < 16 { expected.append(contentsOf: repeatElement(0, count: 16 - expected.count)) }
            if Array(expected.prefix(16)) != key { return nil }
        }
        let payload = data.subdata(in: (data.startIndex + headerSize)..<data.endIndex)
        return U60AudioPacket(type: type, flags: flags, seq: seq, timestamp: ts, key: key, payload: payload)
    }
}

// MARK: - UDP transport + AVAudioEngine

enum U60AudioError: Error, LocalizedError {
    case microphoneDenied
    case socketFailed(String)
    case connectFailed(String)
    case engineFailed(String)
    case invalidKey

    var errorDescription: String? {
        switch self {
        case .microphoneDenied: return "Microphone permission denied"
        case let .socketFailed(m): return "UDP socket error: \(m)"
        case let .connectFailed(m): return "UDP connect error: \(m)"
        case let .engineFailed(m): return "Audio engine error: \(m)"
        case .invalidKey: return "Invalid U60 audio key"
        }
    }
}

/// Lock-guarded UDP + AVAudioEngine bridge. All mutable state that can be
/// touched from outside the audio threads (`runningFlag`, `mutedFlag`,
/// `micAvailable`, `activeEndpoint`, sequence/timestamp counters, uplink
/// buffers) is read and written under `stateLock` / `uplinkLock`, which makes
/// it safe to call `setMuted(_:)` / `isRunning` from `nonisolated` contexts.
final class U60UDPAudioTransport: @unchecked Sendable {
    private let stateLock = NSLock()
    private let uplinkLock = NSLock()

    private var socketFD: Int32 = -1
    private var runningFlag = false
    private var mutedFlag = false
    private var reportedRemoteAudio = false
    private var activeEndpoint: (host: String, port: UInt16, key: [UInt8])?

    var onRemoteAudioDetected: (@Sendable () -> Void)?

    private var receiveThread: Thread?
    private var sendThread: Thread?

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private let playbackFormat = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
    private var scheduledPlaybackFrames = 0
    private let maximumScheduledPlaybackFrames = 8000
    private let playbackQueue = DispatchQueue(label: "app.celldock.mac.u60.playback")

    // Uplink accumulator: PCM16 LE @ 8 kHz.
    private var uplinkPCM = Data()
    private let samplesPerFrame = 160
    private let bytesPerFrame = 320
    private var uplinkResamplePosition: Double = 0
    private var uplinkResampleSourceRate: Double = 8000
    private var uplinkScratch: [Float] = []

    private var sequenceNumber: UInt16 = 0
    private var timestampCounter: UInt32 = 0
    private var micAvailable = false

    private let sampleRate8k: Double = 8000

    // MARK: state

    var isRunning: Bool { stateLock.withLock { runningFlag } }

    func setMuted(_ muted: Bool) { stateLock.withLock { mutedFlag = muted } }

    func matchesActiveSession(host: String, port: UInt16, key: [UInt8]) -> Bool {
        stateLock.withLock {
            guard runningFlag, let activeEndpoint else { return false }
            return activeEndpoint.host == host
                && activeEndpoint.port == port
                && activeEndpoint.key == key
        }
    }

    // MARK: start / stop

    func start(host: String, port: UInt16, key: [UInt8], completion: @escaping (Result<Void, Error>) -> Void) {
        // Idempotent: same active endpoint already running.
        if let active = stateLock.withLock({ activeEndpoint }),
           active.host == host, active.port == port, active.key == key,
           isRunning {
            DispatchQueue.main.async { completion(.success(())) }
            return
        }

        stop()

        guard key.count == 16 else {
            DispatchQueue.main.async { completion(.failure(U60AudioError.invalidKey)) }
            return
        }

        requestMicrophoneAccess { [weak self] granted in
            guard let self else {
                DispatchQueue.main.async { completion(.failure(U60AudioError.socketFailed("transport released"))) }
                return
            }
            self.stateLock.withLock { self.micAvailable = granted }
            do {
                try self.openSocket(host: host, port: port)
                try self.startAudioEngine(captureEnabled: granted)
                self.stateLock.withLock {
                    self.runningFlag = true
                    self.reportedRemoteAudio = false
                    self.activeEndpoint = (host, port, key)
                }
                self.startReceiveThread(key: key)
                self.startSendThread(key: key)
                DispatchQueue.main.async { completion(.success(())) }
            } catch {
                self.teardown()
                // Microphone denied still allows UDP + silent listening; but we
                // already attempted. Surface explicit error if socket failed.
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    func stop(completion: (() -> Void)? = nil) {
        // Send BYE before tearing down.
        if isRunning, socketFD >= 0, let active = stateLock.withLock({ activeEndpoint }) {
            sendPacket(type: .bye, payload: Data(), key: active.key)
        }
        teardown()
        DispatchQueue.main.async { completion?() }
    }

    // MARK: standalone probe

    static func sendHelloProbe(
        host: String, port: UInt16, key: [UInt8], timeoutSeconds: TimeInterval = 2.0
    ) async throws -> Bool {
        guard key.count == 16 else { throw U60AudioError.invalidKey }
        let fd = try openConnectedSocket(host: host, port: port, timeoutMs: Int(timeoutSeconds * 1000))
        defer { Darwin.close(fd) }
        var padded = key
        if padded.count < 16 { padded.append(contentsOf: repeatElement(0, count: 16 - padded.count)) }
        let packet = U60AudioPacket(type: .hello, flags: 0, seq: 0, timestamp: 0, key: Array(padded.prefix(16)), payload: Data())
        let encoded = packet.encoded()
        let sent = encoded.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.send(fd, base, raw.count, 0)
        }
        return sent == encoded.count
    }

    // MARK: socket

    private func openSocket(host: String, port: UInt16) throws {
        let fd = try U60UDPAudioTransport.openConnectedSocket(host: host, port: port, timeoutMs: 50)
        socketFD = fd
    }

    static func openConnectedSocket(host: String, port: UInt16, timeoutMs: Int) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        var res: UnsafeMutablePointer<addrinfo>?
        let portString = String(port)
        let rc = host.withCString { hostC in
            portString.withCString { portC in
                getaddrinfo(hostC, portC, &hints, &res)
            }
        }
        guard rc == 0, let first = res else {
            throw U60AudioError.connectFailed("getaddrinfo failed for \(host): \(String(cString: gai_strerror(rc)))")
        }
        defer { freeaddrinfo(res) }

        var lastErrno: Int32 = 0
        var ptr: UnsafeMutablePointer<addrinfo>? = first
        while let info = ptr {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                // 50ms receive timeout.
                var tv = timeval(tv_sec: 0, tv_usec: Int32(max(1, timeoutMs)) * 1000)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                let connectRC = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                if connectRC == 0 {
                    return fd
                }
                lastErrno = errno
                Darwin.close(fd)
            } else {
                lastErrno = errno
            }
            ptr = info.pointee.ai_next
        }
        throw U60AudioError.connectFailed("connect failed errno=\(lastErrno)")
    }

    private func sendPacket(type: U60AudioPacket.PacketType, payload: Data, key: [UInt8]) {
        let seq = stateLock.withLock { () -> UInt16 in
            let s = sequenceNumber
            sequenceNumber = sequenceNumber &+ 1
            return s
        }
        let ts = stateLock.withLock { () -> UInt32 in
            let t = timestampCounter
            timestampCounter = timestampCounter &+ UInt32(samplesPerFrame)
            return t
        }
        var padded = key
        if padded.count < 16 { padded.append(contentsOf: repeatElement(0, count: 16 - padded.count)) }
        let packet = U60AudioPacket(
            type: type, flags: 0, seq: seq, timestamp: ts, key: Array(padded.prefix(16)), payload: payload
        )
        let encoded = packet.encoded()
        encoded.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = Darwin.send(socketFD, base, raw.count, 0)
        }
    }

    // MARK: threads

    private func startReceiveThread(key: [UInt8]) {
        let thread = Thread { [weak self] in self?.receiveLoop(key: key) }
        thread.name = "app.celldock.mac.u60.recv"
        thread.qualityOfService = .userInitiated
        receiveThread = thread
        thread.start()
    }

    private func startSendThread(key: [UInt8]) {
        let thread = Thread { [weak self] in self?.sendLoop(key: key) }
        thread.name = "app.celldock.mac.u60.send"
        thread.qualityOfService = .userInitiated
        sendThread = thread
        thread.start()
    }

    private func receiveLoop(key: [UInt8]) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while isRunning {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(socketFD, base, raw.count, 0)
            }
            if n <= 0 {
                // Timeout (EAGAIN) or transient; keep looping while running.
                if !isRunning { break }
                continue
            }
            let data = Data(buffer.prefix(n))
            guard let packet = U60AudioPacket.decode(data, expectedKey: key) else { continue }
            if packet.type != .audio { continue }
            let pcm = U60MuLawCodec.decodeToPCM16LittleEndian(packet.payload)
            if Self.pcmHasAudibleSignal(pcm) {
                let shouldNotify = stateLock.withLock { () -> Bool in
                    guard !reportedRemoteAudio else { return false }
                    reportedRemoteAudio = true
                    return true
                }
                if shouldNotify, let onRemoteAudioDetected {
                    DispatchQueue.main.async { onRemoteAudioDetected() }
                }
            }
            CallAudioLevelMonitor.shared.appendDownlink(pcm)
            CallRecordingCapture.shared.appendDownlink(pcm)
            schedulePlayback(pcm)
        }
    }

    private func sendLoop(key: [UInt8]) {
        // Two HELLO packets to punch/refresh router UDP mapping.
        sendPacket(type: .hello, payload: Data(), key: key)
        sendPacket(type: .hello, payload: Data(), key: key)

        let frameInterval: UInt64 = 20_000_000 // 20 ms
        var nextDeadline = DispatchTime.now().uptimeNanoseconds + frameInterval
        var tickCount: UInt64 = 0

        while isRunning {
            let now = DispatchTime.now().uptimeNanoseconds
            if now < nextDeadline {
                Thread.sleep(forTimeInterval: Double(nextDeadline - now) / 1_000_000_000)
            }
            nextDeadline += frameInterval
            if nextDeadline < DispatchTime.now().uptimeNanoseconds {
                nextDeadline = DispatchTime.now().uptimeNanoseconds + frameInterval
            }

            tickCount &+= 1
            if tickCount % 50 == 0 {
                // Keep router client registration alive across transient packet drops.
                sendPacket(type: .hello, payload: Data(), key: key)
            }

            let muted = stateLock.withLock { self.mutedFlag }
            let micAvailable = stateLock.withLock { self.micAvailable }
            let pcm = takeUplinkFrame()
            let silence = !micAvailable || muted || pcm == nil

            let pcmFrame: Data
            if let pcm, pcm.count == bytesPerFrame, !silence {
                pcmFrame = pcm
            } else {
                pcmFrame = Data(count: bytesPerFrame) // 160 zero samples
            }

            let ulaw = silence ? Data(repeating: U60MuLawCodec.silence, count: samplesPerFrame)
                               : U60MuLawCodec.encodePCM16LittleEndian(pcmFrame)

            // Keep a steady stream; never stop sending (prevents baseband
            // falling back to on-board mic).
            sendPacket(type: .audio, payload: ulaw, key: key)

            CallAudioLevelMonitor.shared.appendUplink(pcmFrame)
            CallRecordingCapture.shared.appendUplink(pcmFrame)
        }
    }

    private func takeUplinkFrame() -> Data? {
        uplinkLock.withLock {
            guard uplinkPCM.count >= bytesPerFrame else { return nil }
            let frame = uplinkPCM.prefix(bytesPerFrame)
            uplinkPCM.removeFirst(bytesPerFrame)
            return Data(frame)
        }
    }

    // MARK: audio engine

    private func requestMicrophoneAccess(completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            DispatchQueue.main.async { completion(true) }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        case .denied, .restricted:
            DispatchQueue.main.async { completion(false) }
        @unknown default:
            DispatchQueue.main.async { completion(false) }
        }
    }

    private func startAudioEngine(captureEnabled: Bool) throws {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)

        if captureEnabled {
            let input = engine.inputNode
            do { try input.setVoiceProcessingEnabled(true) } catch { /* fall back */ }
            let inputFormat = input.outputFormat(forBus: 0)
            if inputFormat.sampleRate > 0, inputFormat.channelCount > 0 {
                let tapFrames = AVAudioFrameCount(max(256, Int(inputFormat.sampleRate / 50)))
                uplinkLock.withLock { uplinkResampleSourceRate = inputFormat.sampleRate }
                input.installTap(onBus: 0, bufferSize: tapFrames, format: inputFormat) { [weak self] buffer, _ in
                    self?.appendUplinkSamples(buffer)
                }
            }
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw U60AudioError.engineFailed(error.localizedDescription)
        }
        player.play()
        self.engine = engine
        self.playerNode = player
    }

    private func appendUplinkSamples(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData else { return }
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0 else { return }

        var mono = [Float](repeating: 0, count: frameCount)
        for channel in 0..<channelCount {
            let source = channels[channel]
            for frame in 0..<frameCount { mono[frame] += source[frame] / Float(channelCount) }
        }

        let sourceRate = buffer.format.sampleRate
        uplinkLock.withLock {
            if uplinkResampleSourceRate != sourceRate {
                uplinkScratch.removeAll(keepingCapacity: true)
                uplinkResamplePosition = 0
                uplinkResampleSourceRate = sourceRate
            }
            uplinkScratch.append(contentsOf: mono)
            let step = sourceRate / sampleRate8k
            // Linear resample to 8 kHz Int16 LE.
            var pcm = Data()
            while uplinkResamplePosition + 1 < Double(uplinkScratch.count) {
                let lower = Int(uplinkResamplePosition)
                let fraction = Float(uplinkResamplePosition - Double(lower))
                let value = uplinkScratch[lower] * (1 - fraction) + uplinkScratch[lower + 1] * fraction
                let clamped = max(-1, min(1, value))
                var sample = Int16(clamped * Float(Int16.max)).littleEndian
                withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
                uplinkResamplePosition += step
            }
            let consumed = max(0, min(Int(uplinkResamplePosition), uplinkScratch.count - 1))
            if consumed > 0 {
                uplinkScratch.removeFirst(consumed)
                uplinkResamplePosition -= Double(consumed)
            }
            uplinkPCM.append(pcm)
            // Bound buffer.
            if uplinkPCM.count > bytesPerFrame * 100 { uplinkPCM.removeFirst(uplinkPCM.count - bytesPerFrame * 100) }
        }
    }

    private func schedulePlayback(_ pcm: Data) {
        let frames = pcm.count / 2
        guard frames > 0 else { return }
        playbackQueue.async { [weak self] in
            guard let self, let player = self.playerNode else { return }
            guard self.scheduledPlaybackFrames + frames <= self.maximumScheduledPlaybackFrames else { return }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: self.playbackFormat, frameCapacity: AVAudioFrameCount(frames)),
                  let output = buffer.floatChannelData?[0] else { return }
            buffer.frameLength = AVAudioFrameCount(frames)
            pcm.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                for frame in 0..<frames {
                    let rawSample = UInt16(bytes[frame * 2]) | (UInt16(bytes[frame * 2 + 1]) << 8)
                    output[frame] = Float(Int16(bitPattern: rawSample)) / 32768.0
                }
            }
            self.scheduledPlaybackFrames += frames
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.playbackQueue.async {
                    guard let self else { return }
                    self.scheduledPlaybackFrames = max(0, self.scheduledPlaybackFrames - frames)
                }
            }
        }
    }

    // MARK: teardown

    private static func pcmHasAudibleSignal(_ pcm: Data) -> Bool {
        let sampleCount = pcm.count / 2
        guard sampleCount > 0 else { return false }
        return pcm.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var sum: Int = 0
            for i in 0..<sampleCount {
                let lo = UInt16(bytes[i * 2])
                let hi = UInt16(bytes[i * 2 + 1]) << 8
                let sample = Int(Int16(bitPattern: hi | lo))
                sum += abs(sample)
            }
            return (sum / sampleCount) >= 100
        }
    }

    private func teardown() {
        stateLock.withLock {
            runningFlag = false
            reportedRemoteAudio = false
            activeEndpoint = nil
        }
        receiveThread?.cancel()
        sendThread?.cancel()
        receiveThread = nil
        sendThread = nil
        if socketFD >= 0 { Darwin.close(socketFD); socketFD = -1 }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            playerNode?.stop()
            engine.stop()
        }
        engine = nil
        playerNode = nil
        playbackQueue.async { [weak self] in self?.scheduledPlaybackFrames = 0 }
        uplinkLock.withLock {
            uplinkPCM.removeAll(keepingCapacity: false)
            uplinkScratch.removeAll(keepingCapacity: false)
            uplinkResamplePosition = 0
        }
    }
}
