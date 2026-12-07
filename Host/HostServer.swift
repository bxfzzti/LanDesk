import Foundation
import Network
import Security
import CoreGraphics
import ApplicationServices
import IOKit.pwr_mgt
import Carbon.HIToolbox

final class HostServer: @unchecked Sendable {
    enum ApprovalDecision {
        case trustAlways
        case allowOnce
        case deny
    }

    struct StatusSnapshot {
        var listening: Bool = false
        var actualPort: UInt16 = 0
        var clientName: String? = nil
        var activeFps: Int = 0
        var activeMbps: Double = 0
        var lastTransferMessage: String = "暂无文件传输"
        var virtualDisplayActive: Bool = false
    }

    private let config = HostConfig.shared
    private let networkQueue = DispatchQueue(label: "com.landesk.server.net")
    private let udpQueue = DispatchQueue(label: "com.landesk.server.udp", qos: .userInitiated)
    private var listener: NWListener?
    private var udpListener: NWListener?
    private var actualUdpPort: UInt16 = 0
    private var udpSessionId: UInt32 = 0
    private var udpKey: Data = Data()
    private var activeUdpConn: NWConnection?
    private var udpTransportActive: Bool = false
    private var udpFrameSeq: UInt32 = 0
    private var lastVideoConfigData: Data?
    private let udpStateLock = NSLock()
    private var pendingSessions: [ObjectIdentifier: ClientSession] = [:]
    private var activeSession: ClientSession?

    private let capture = ScreenCaptureManager()
    private let encoder = VideoEncoder()
    private let injector = InputInjector()
    private let clipboard = ClipboardManager()
    private let fileReceiver = FileReceiver()
    private let virtualDisplay = LDVirtualDisplayController()

    private let selfTestMode: Bool
    private let overridePin: String?
    private let overridePort: UInt16?
    private let cachedHostName: String = HostServer.fastLocalHostName()
    private var selfTestTrustTokens: [String: String] = [:]

    private static func fastLocalHostName() -> String {
        var buf = [CChar](repeating: 0, count: 256)
        if gethostname(&buf, buf.count - 1) == 0 {
            let s = String(cString: buf)
            if !s.isEmpty { return s }
        }
        return "Mac"
    }
    private var preferredClientPixelWidth: Int = 0
    private var preferredClientPixelHeight: Int = 0
    private var selectedDisplayID: CGDirectDisplayID = 0
    private var pendingIssuedTrustToken: String? = nil
    private var sleepAssertionID: IOPMAssertionID = 0
    private var lastWakeAtNs: UInt64 = 0
    private var lastReportedScreenLocked: Bool? = nil
    private var lastReportedSecureInput: Bool? = nil
    private var cachedSecureInput: Bool = false
    private var heartbeatTicks: Int = 0
    private var lastCaptureRestartAtNs: UInt64 = 0
    private var captureRestartCount: Int = 0
    private var reconfigureGeneration: UInt64 = 0
    private var pipelineTask: Task<Void, Never>?
    private let pipelineStateLock = NSLock()
    private var _pipelineReady = false

    private(set) var status = StatusSnapshot() {
        didSet {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.onStatusChange?(self.status)
            }
        }
    }

    var onStatusChange: ((StatusSnapshot) -> Void)?
    var onApprovalRequest: ((String, String, @escaping (ApprovalDecision) -> Void) -> Void)?
    var onApprovalDismissed: ((String) -> Void)?

    // Telemetry counters
    private var sentFrames = 0
    private var sentBytes = 0
    private var recvInputEvents = 0
    private var statsTimer: DispatchSourceTimer?

    init(selfTestMode: Bool = false, overridePort: UInt16? = nil, overridePin: String? = nil) {
        self.selfTestMode = selfTestMode
        self.overridePort = overridePort
        self.overridePin = overridePin
        setupCallbacks()
    }

    private func setPipelineReady(_ ready: Bool) {
        pipelineStateLock.lock()
        _pipelineReady = ready
        pipelineStateLock.unlock()
    }

    private func isPipelineReady() -> Bool {
        pipelineStateLock.lock()
        let v = _pipelineReady
        pipelineStateLock.unlock()
        return v
    }

    private func shouldContinuePipeline(for sess: ClientSession, generation: UInt64) -> Bool {
        networkQueue.sync {
            self.activeSession === sess && sess.authenticated && self.reconfigureGeneration == generation
        }
    }

    private func isUdpTransportActive() -> Bool {
        udpStateLock.lock()
        let v = udpTransportActive && activeUdpConn != nil && udpSessionId != 0
        udpStateLock.unlock()
        return v
    }

    private func resetUdpSession() {
        udpStateLock.lock()
        let oldConn = activeUdpConn
        activeUdpConn = nil
        udpTransportActive = false
        udpSessionId = 0
        udpKey = Data()
        udpFrameSeq = 0
        lastVideoConfigData = nil
        udpStateLock.unlock()
        oldConn?.cancel()
    }

    private func sendTransportModeControl(sess: ClientSession, mode: String) {
        let msg: [String: Any] = ["event": "transportMode", "mode": mode]
        if let data = try? JSONSerialization.data(withJSONObject: msg) {
            sess.send(type: UInt8(LDMsgControl.rawValue), flags: 0, payload: data, tsMs: 0, isVideoDelta: false)
        }
    }

    private func setupCallbacks() {
        encoder.onConfig = { [weak self] cfgData in
            guard let self = self else { return }
            self.udpStateLock.lock()
            self.lastVideoConfigData = cfgData
            self.udpStateLock.unlock()
            self.activeSession?.send(type: UInt8(LDMsgVideoConfig.rawValue), flags: 0, payload: cfgData, tsMs: 0, isVideoDelta: false)
        }
        encoder.onFrame = { [weak self] frameData, isKey, tsMs in
            guard let self = self, let sess = self.activeSession, sess.authenticated else { return }
            let maxUdpFrame = Int(LD_UDP_MAX_CHUNKS) * Int(LD_UDP_MAX_CHUNK)
            if self.isUdpTransportActive() && frameData.count <= maxUdpFrame {
                self.udpQueue.async { [weak self] in
                    guard let self = self else { return }
                    if self.sendVideoFrameOverUDP(frameData: frameData, isKey: isKey, tsMs: tsMs) {
                        self.networkQueue.async { [weak self] in
                            guard let self = self else { return }
                            self.sentFrames += 1
                            self.sentBytes += frameData.count
                        }
                    } else {
                        sess.send(type: UInt8(LDMsgVideoFrame.rawValue), flags: isKey ? 1 : 0, payload: frameData, tsMs: tsMs, isVideoDelta: !isKey)
                    }
                }
                return
            }
            sess.send(type: UInt8(LDMsgVideoFrame.rawValue), flags: isKey ? 1 : 0, payload: frameData, tsMs: tsMs, isVideoDelta: !isKey)
        }
        capture.onVideoFrame = { [weak self] pb, pts, tsMs in
            guard let self = self, self.isPipelineReady() else { return }
            self.encoder.encode(pixelBuffer: pb, pts: pts, timestampMs: tsMs)
        }
        capture.onAudioPCM = { [weak self] pcm, tsMs in
            guard let self = self, let sess = self.activeSession, sess.authenticated else { return }
            sess.send(type: UInt8(LDMsgAudioPCM.rawValue), flags: 0, payload: pcm, tsMs: tsMs, isVideoDelta: false)
        }
        capture.onError = { [weak self] msg in
            HostLog.error("SCStream stopped with error: \(msg)")
            guard let self = self else { return }
            self.networkQueue.async {
                guard let sess = self.activeSession, sess.authenticated, !self.selfTestMode else { return }
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if nowNs >= self.lastCaptureRestartAtNs && (nowNs - self.lastCaptureRestartAtNs) > 15_000_000_000 {
                    self.captureRestartCount = 0
                }
                if self.captureRestartCount < 3 {
                    self.captureRestartCount += 1
                    self.lastCaptureRestartAtNs = nowNs
                    HostLog.info("Auto-recovering capture pipeline after SCStream error (\(self.captureRestartCount)/3)")
                    self.reconfigureMedia(reason: "streamError")
                } else {
                    HostLog.error("Skipping SCStream auto-recovery (rate limit reached)")
                }
            }
        }
        clipboard.onLocalChange = { [weak self] kind, content in
            guard let self = self, let sess = self.activeSession, sess.authenticated else { return }
            var payload = Data([kind])
            payload.append(content)
            sess.send(type: UInt8(LDMsgClipboard.rawValue), flags: 0, payload: payload, tsMs: 0, isVideoDelta: false)
        }
        fileReceiver.onTransferFinished = { [weak self] name, url in
            guard let self = self else { return }
            self.status.lastTransferMessage = "已接收：\(name) → 下载/LanDesk Transfers"
        }
    }

    func start() throws {
        stop()
        let portVal = overridePort ?? config.port
        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        tcpOpts.enableKeepalive = true

        let tlsOpts = NWProtocolTLS.Options()
        let sec = tlsOpts.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(sec, tls_ciphersuite_t(rawValue: UInt16(LD_TLS_CIPHERSUITE))!)
        let pskData = Data(LD_TLS_PSK_SECRET.utf8)
        let pskId = Data(LD_TLS_PSK_IDENTITY.utf8)
        pskData.withUnsafeBytes { keyBuf in
            pskId.withUnsafeBytes { idBuf in
                let kd = DispatchData(bytes: keyBuf)
                let id = DispatchData(bytes: idBuf)
                sec_protocol_options_add_pre_shared_key(sec, kd as __DispatchData, id as __DispatchData)
            }
        }

        let params = NWParameters(tls: tlsOpts, tcp: tcpOpts)
        params.allowLocalEndpointReuse = true

        let nwPort: NWEndpoint.Port = (portVal == 0) ? .any : (NWEndpoint.Port(rawValue: portVal) ?? 47890)
        let l = try NWListener(using: params, on: nwPort)

        if !selfTestMode {
            l.service = NWListener.Service(name: cachedHostName, type: LD_BONJOUR_TYPE)
        }

        l.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                let actual = l.port?.rawValue ?? portVal
                self.status.listening = true
                self.status.actualPort = actual
                HostLog.info("HostServer listening on port \(actual)")
                self.startUdpListener(preferredPort: self.selfTestMode ? 0 : actual) { [weak self] in
                    guard let self = self else { return }
                    if self.selfTestMode {
                        print("LANDESK_SELFTEST_PORT=\(actual)")
                        fflush(stdout)
                    }
                }
            case .failed(let err):
                HostLog.error("LanDesk listener failed: \(err.localizedDescription)")
                self.status.listening = false
            case .cancelled:
                self.status.listening = false
            default:
                break
            }
        }

        l.newConnectionHandler = { [weak self] conn in
            self?.acceptConnection(conn)
        }

        l.start(queue: networkQueue)
        self.listener = l

        if !selfTestMode {
            clipboard.enabled = config.clipboardEnabled
            clipboard.start()
        }

        let t = DispatchSource.makeTimerSource(queue: networkQueue)
        t.schedule(deadline: .now() + 1, repeating: 1.0)
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            let fps = self.sentFrames
            let mbps = (Double(self.sentBytes) * 8.0) / 1_000_000.0
            let inEv = self.recvInputEvents
            self.sentFrames = 0
            self.sentBytes = 0
            self.recvInputEvents = 0
            if let sess = self.activeSession, sess.authenticated {
                self.status.activeFps = fps
                self.status.activeMbps = (mbps * 10.0).rounded() / 10.0
                if !self.selfTestMode {
                    self.refreshSecureInputOnMain()
                    self.sendSessionState(sess: sess, force: false)
                    self.heartbeatTicks &+= 1
                    if self.heartbeatTicks % 10 == 0 {
                        let transport = self.isUdpTransportActive() ? "udp" : "tcp"
                        HostLog.info("heartbeat fps=\(fps) mbps=\(self.status.activeMbps) inEv=\(inEv) transport=\(transport) vd=\(self.status.virtualDisplayActive) locked=\(self.lastReportedScreenLocked ?? false) secureInput=\(self.cachedSecureInput)")
                    }
                }
            } else {
                self.status.activeFps = 0
                self.status.activeMbps = 0
            }
        }
        t.resume()
        statsTimer = t
    }

    func stop() {
        statsTimer?.cancel()
        statsTimer = nil
        clipboard.stop()
        listener?.cancel()
        listener = nil
        udpListener?.cancel()
        udpListener = nil
        actualUdpPort = 0
        resetUdpSession()
        let pending = Array(pendingSessions.values)
        pendingSessions.removeAll()
        for p in pending {
            p.close()
        }
        disconnectActiveClient()
        virtualDisplay.disable()
        status.virtualDisplayActive = false
    }

    func reconfigureMedia(reason: String = "manual") {
        networkQueue.async { [weak self] in
            guard let self = self, let sess = self.activeSession, sess.authenticated, !self.selfTestMode else { return }
            self.reconfigureGeneration &+= 1
            let gen = self.reconfigureGeneration
            let prev = self.pipelineTask
            prev?.cancel()
            HostLog.info("Scheduling reconfigureMedia reason=\(reason) gen=\(gen)")
            self.pipelineTask = Task { [weak self] in
                _ = await prev?.value
                // Short debounce lets rapid toggles coalesce cleanly
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled, let self = self else { return }
                await self.startCapturePipeline(for: sess, generation: gen, reason: reason)
            }
        }
    }

    func setVirtualDisplayEnabled(_ enabled: Bool) {
        config.virtualDisplayEnabled = enabled
        if !enabled {
            virtualDisplay.disable()
            status.virtualDisplayActive = false
        }
        reconfigureMedia()
    }

    func setClipboardEnabled(_ enabled: Bool) {
        config.clipboardEnabled = enabled
        clipboard.enabled = enabled
    }

    private func startUdpListener(preferredPort: UInt16, onReady: (@Sendable () -> Void)? = nil) {
        udpListener?.cancel()
        udpListener = nil

        let udpParams = NWParameters.udp
        udpParams.allowLocalEndpointReuse = true

        var createdListener: NWListener?
        if preferredPort != 0, let p = NWEndpoint.Port(rawValue: preferredPort) {
            createdListener = try? NWListener(using: udpParams, on: p)
        }
        if createdListener == nil {
            createdListener = try? NWListener(using: udpParams, on: .any)
        }
        guard let ul = createdListener else {
            HostLog.error("Failed to create UDP media listener")
            onReady?()
            return
        }

        var didFireReady = false
        let fireReadyOnce = {
            if !didFireReady {
                didFireReady = true
                onReady?()
            }
        }

        ul.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                let uPort = ul.port?.rawValue ?? preferredPort
                self.udpStateLock.lock()
                self.actualUdpPort = uPort
                self.udpStateLock.unlock()
                HostLog.info("UDP media listener ready on port \(uPort)")
                fireReadyOnce()
            case .failed(let err):
                HostLog.error("UDP media listener failed: \(err.localizedDescription)")
                self.udpStateLock.lock()
                self.actualUdpPort = 0
                self.udpStateLock.unlock()
                fireReadyOnce()
            default:
                break
            }
        }
        ul.newConnectionHandler = { [weak self] conn in
            self?.acceptUdpConnection(conn)
        }
        ul.start(queue: udpQueue)
        self.udpListener = ul
    }

    private func acceptUdpConnection(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self = self, let conn = conn else { return }
            switch state {
            case .failed, .cancelled:
                self.udpStateLock.lock()
                let wasCurrent = (self.activeUdpConn === conn)
                if wasCurrent {
                    self.activeUdpConn = nil
                    self.udpTransportActive = false
                }
                self.udpStateLock.unlock()
                if wasCurrent {
                    HostLog.info("UDP connection closed; falling back to TCP")
                    self.networkQueue.async { [weak self] in
                        guard let self = self, let sess = self.activeSession, sess.authenticated else { return }
                        self.sendTransportModeControl(sess: sess, mode: "tcp")
                        if !self.selfTestMode {
                            self.capture.requestImmediateFrame()
                            self.encoder.forceKeyframe(reencodeLastFrame: true)
                        }
                    }
                }
            default:
                break
            }
        }
        conn.start(queue: udpQueue)
        udpReceiveLoop(conn)
    }

    private func udpReceiveLoop(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self = self else { return }
            if error != nil {
                conn.cancel()
                return
            }
            if let data = data, data.count >= Int(LD_UDP_HEADER_SIZE + LD_UDP_TAG_SIZE) {
                self.handleUdpDatagram(data, on: conn)
            }
            self.udpReceiveLoop(conn)
        }
    }

    private func sealUdpPacket(key: Data, header: inout LDUdpHeader, payload: UnsafePointer<UInt8>?) -> Data? {
        guard key.count == Int(LD_UDP_KEY_SIZE) else { return nil }
        let totalCap = Int(LD_UDP_HEADER_SIZE) + Int(header.payloadLen) + Int(LD_UDP_TAG_SIZE)
        var out = Data(count: totalCap)
        var outLen = 0
        let ok = out.withUnsafeMutableBytes { outRaw -> Bool in
            guard let outPtr = outRaw.bindMemory(to: UInt8.self).baseAddress else { return false }
            return key.withUnsafeBytes { keyRaw -> Bool in
                guard let keyPtr = keyRaw.bindMemory(to: UInt8.self).baseAddress else { return false }
                return ld_udp_seal_packet(keyPtr, &header, payload, outPtr, totalCap, &outLen)
            }
        }
        guard ok, outLen == totalCap else { return nil }
        return out
    }

    private func handleUdpDatagram(_ data: Data, on conn: NWConnection) {
        udpStateLock.lock()
        let sid = udpSessionId
        let key = udpKey
        udpStateLock.unlock()
        guard sid != 0, key.count == Int(LD_UDP_KEY_SIZE) else { return }

        var hdr = LDUdpHeader()
        var plain = [UInt8](repeating: 0, count: Int(LD_UDP_MAX_CHUNK))
        let opened = data.withUnsafeBytes { inRaw -> Bool in
            guard let inPtr = inRaw.bindMemory(to: UInt8.self).baseAddress else { return false }
            return key.withUnsafeBytes { keyRaw -> Bool in
                guard let keyPtr = keyRaw.bindMemory(to: UInt8.self).baseAddress else { return false }
                return ld_udp_open_packet(keyPtr, inPtr, data.count, &hdr, &plain, plain.count)
            }
        }
        guard opened, hdr.sessionId == sid, hdr.type == UInt8(LDUdpHello.rawValue) else { return }

        var ackHdr = LDUdpHeader()
        ackHdr.type = UInt8(LDUdpAck.rawValue)
        ackHdr.flags = 0
        ackHdr.sessionId = sid
        ackHdr.frameId = hdr.frameId
        ackHdr.shardIdx = 0
        ackHdr.shardCount = 1
        ackHdr.timestampMs = 0
        ackHdr.payloadLen = 0
        ackHdr.origLen = 0
        if let ackPkt = sealUdpPacket(key: key, header: &ackHdr, payload: nil) {
            conn.send(content: ackPkt, completion: .idempotent)
        }

        udpStateLock.lock()
        let oldConn = activeUdpConn
        let wasActive = udpTransportActive
        activeUdpConn = conn
        udpTransportActive = true
        udpStateLock.unlock()

        if oldConn !== conn, let prev = oldConn {
            prev.cancel()
        }
        if !wasActive || oldConn !== conn {
            HostLog.info("UDP video transport activated for session \(sid)")
            networkQueue.async { [weak self] in
                guard let self = self, let sess = self.activeSession, sess.authenticated else { return }
                self.sendTransportModeControl(sess: sess, mode: "udp")
                if !self.selfTestMode {
                    self.capture.requestImmediateFrame()
                    self.encoder.forceKeyframe(reencodeLastFrame: true)
                }
            }
        }
    }

    @discardableResult
    private func sendVideoFrameOverUDP(frameData: Data, isKey: Bool, tsMs: UInt32) -> Bool {
        let maxChunk = Int(LD_UDP_MAX_CHUNK)
        let chunkCount = max(1, (frameData.count + maxChunk - 1) / maxChunk)
        guard chunkCount <= Int(LD_UDP_MAX_CHUNKS) else { return false }

        udpStateLock.lock()
        let active = udpTransportActive
        let conn = activeUdpConn
        let sid = udpSessionId
        let key = udpKey
        let cfg = lastVideoConfigData
        var frameId: UInt32 = 0
        if active && conn != nil && sid != 0 && key.count == Int(LD_UDP_KEY_SIZE) {
            udpFrameSeq &+= 1
            if udpFrameSeq == 0 { udpFrameSeq = 1 }
            frameId = udpFrameSeq
        }
        udpStateLock.unlock()

        guard active, let udpConn = conn, frameId != 0, key.count == Int(LD_UDP_KEY_SIZE) else {
            return false
        }

        var packets: [Data] = []
        packets.reserveCapacity(chunkCount + (chunkCount + Int(LD_UDP_FEC_GROUP) - 1) / Int(LD_UDP_FEC_GROUP) + 1)

        if isKey, let cfgData = cfg, cfgData.count > 0, cfgData.count <= maxChunk {
            var cfgHdr = LDUdpHeader()
            cfgHdr.type = UInt8(LDUdpVideoConfig.rawValue)
            cfgHdr.flags = 1
            cfgHdr.sessionId = sid
            cfgHdr.frameId = frameId
            cfgHdr.shardIdx = 0
            cfgHdr.shardCount = 1
            cfgHdr.timestampMs = tsMs
            cfgHdr.payloadLen = UInt16(cfgData.count)
            cfgHdr.origLen = UInt16(cfgData.count)
            let pkt: Data? = cfgData.withUnsafeBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
                return sealUdpPacket(key: key, header: &cfgHdr, payload: ptr)
            }
            if let pkt = pkt {
                packets.append(pkt)
            }
        }

        frameData.withUnsafeBytes { raw in
            let base = raw.bindMemory(to: UInt8.self).baseAddress
            for i in 0..<chunkCount {
                let offset = i * maxChunk
                let shardLen = min(maxChunk, frameData.count - offset)
                var hdr = LDUdpHeader()
                hdr.type = UInt8(LDUdpVideoChunk.rawValue)
                hdr.flags = isKey ? 1 : 0
                hdr.sessionId = sid
                hdr.frameId = frameId
                hdr.shardIdx = UInt16(i)
                hdr.shardCount = UInt16(chunkCount)
                hdr.timestampMs = tsMs
                hdr.payloadLen = UInt16(shardLen)
                hdr.origLen = UInt16(shardLen)
                if let pkt = sealUdpPacket(key: key, header: &hdr, payload: shardLen > 0 ? base?.advanced(by: offset) : nil) {
                    packets.append(pkt)
                }
            }

            let groupSize = Int(LD_UDP_FEC_GROUP)
            var gStart = 0
            while gStart < chunkCount {
                let gLen = min(groupSize, chunkCount - gStart)
                var maxLen = 0
                for j in 0..<gLen {
                    let sOff = (gStart + j) * maxChunk
                    let sLen = min(maxChunk, frameData.count - sOff)
                    if sLen > maxLen { maxLen = sLen }
                }
                if maxLen > 0, let base = base {
                    var parity = [UInt8](repeating: 0, count: maxLen)
                    var xorLen: UInt16 = 0
                    for j in 0..<gLen {
                        let sOff = (gStart + j) * maxChunk
                        let sLen = min(maxChunk, frameData.count - sOff)
                        xorLen ^= UInt16(sLen)
                        for b in 0..<sLen {
                            parity[b] ^= base[sOff + b]
                        }
                    }
                    var fecHdr = LDUdpHeader()
                    fecHdr.type = UInt8(LDUdpVideoFec.rawValue)
                    fecHdr.flags = isKey ? 1 : 0
                    fecHdr.sessionId = sid
                    fecHdr.frameId = frameId
                    fecHdr.shardIdx = UInt16(gStart)
                    fecHdr.shardCount = UInt16(gLen)
                    fecHdr.timestampMs = tsMs
                    fecHdr.payloadLen = UInt16(maxLen)
                    fecHdr.origLen = xorLen
                    let fecPkt = parity.withUnsafeBufferPointer { pRaw -> Data? in
                        sealUdpPacket(key: key, header: &fecHdr, payload: pRaw.baseAddress)
                    }
                    if let fecPkt = fecPkt {
                        packets.append(fecPkt)
                    }
                }
                gStart += groupSize
            }
        }

        let batchSize = 16
        var idx = 0
        while idx < packets.count {
            let end = min(idx + batchSize, packets.count)
            udpConn.batch {
                for p in packets[idx..<end] {
                    udpConn.send(content: p, completion: .contentProcessed { [weak self, weak udpConn] err in
                        if let err = err {
                            HostLog.error("UDP send error: \(err.localizedDescription)")
                            self?.udpQueue.async {
                                udpConn?.cancel()
                            }
                        }
                    })
                }
            }
            idx = end
            if idx < packets.count {
                usleep(300)
            }
        }
        return true
    }

    private func acceptConnection(_ conn: NWConnection) {
        let sess = ClientSession(connection: conn, queue: networkQueue)
        pendingSessions[ObjectIdentifier(sess)] = sess
        sess.onNeedKeyframe = { [weak self] in
            guard let self = self else { return }
            self.capture.requestImmediateFrame()
            self.encoder.forceKeyframe(reencodeLastFrame: true)
        }
        sess.onVideoSent = { [weak self] byteCount in
            guard let self = self else { return }
            self.sentFrames += 1
            self.sentBytes += byteCount
        }
        sess.onPacket = { [weak self, weak sess] header, payload in
            guard let self = self, let sess = sess else { return }
            self.handlePacket(sess: sess, header: header, payload: payload)
        }
        sess.onClose = { [weak self, weak sess] in
            guard let self = self, let sess = sess else { return }
            self.pendingSessions.removeValue(forKey: ObjectIdentifier(sess))
            if self.activeSession === sess {
                self.cleanupSession()
            }
        }
        sess.start()
    }

    private func acquireSleepAssertion() {
        guard !selfTestMode, sleepAssertionID == 0 else { return }
        var aid: IOPMAssertionID = 0
        let reason = "LanDesk active remote desktop session" as CFString
        let type = kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString
        if IOPMAssertionCreateWithName(type, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &aid) == kIOReturnSuccess {
            sleepAssertionID = aid
        }
    }

    private func releaseSleepAssertion() {
        guard sleepAssertionID != 0 else { return }
        IOPMAssertionRelease(sleepAssertionID)
        sleepAssertionID = 0
    }

    static func currentSessionLockState(cachedSecureInput: Bool? = nil) -> (locked: Bool, secureInput: Bool) {
        let dict = CGSessionCopyCurrentDictionary() as? [String: Any]
        let locked = (dict?["CGSSessionScreenIsLocked"] as? Bool)
            ?? ((dict?["CGSSessionScreenIsLocked"] as? Int ?? 0) != 0)
        let secure: Bool
        if Thread.isMainThread {
            secure = IsSecureEventInputEnabled()
        } else {
            secure = cachedSecureInput ?? false
        }
        return (locked, secure)
    }

    private func refreshSecureInputOnMain() {
        DispatchQueue.main.async { [weak self] in
            let sec = IsSecureEventInputEnabled()
            self?.networkQueue.async {
                self?.cachedSecureInput = sec
            }
        }
    }

    private func wakeDisplayIfNeeded(force: Bool = false) {
        guard !selfTestMode else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = now >= lastWakeAtNs ? (now - lastWakeAtNs) : 3_000_000_000
        guard force || (elapsed >= 3_000_000_000 && CGDisplayIsAsleep(CGMainDisplayID()) != 0) else {
            return
        }
        lastWakeAtNs = now
        var aid: IOPMAssertionID = 0
        let reason = "LanDesk remote user activity" as CFString
        if IOPMAssertionDeclareUserActivity(reason, kIOPMUserActiveLocal, &aid) == kIOReturnSuccess, aid != 0 {
            IOPMAssertionRelease(aid)
        }
    }

    private func sendSessionState(sess: ClientSession, force: Bool = false) {
        guard !selfTestMode, sess.authenticated else { return }
        let st = Self.currentSessionLockState(cachedSecureInput: cachedSecureInput)
        let justUnlocked = (lastReportedScreenLocked == true && !st.locked)
        if force || lastReportedScreenLocked != st.locked || lastReportedSecureInput != st.secureInput {
            lastReportedScreenLocked = st.locked
            lastReportedSecureInput = st.secureInput
            HostLog.info("sessionState locked=\(st.locked) secureInput=\(st.secureInput)")
            let msg: [String: Any] = [
                "event": "sessionState",
                "screenLocked": st.locked,
                "secureInput": st.secureInput
            ]
            if let data = try? JSONSerialization.data(withJSONObject: msg) {
                sess.send(type: UInt8(LDMsgControl.rawValue), flags: 0, payload: data, tsMs: 0, isVideoDelta: false)
            }
        }
        if justUnlocked {
            reconfigureMedia(reason: "unlocked")
            capture.requestImmediateFrame()
            encoder.forceKeyframe(reencodeLastFrame: true)
        }
    }

    private func cleanupSession() {
        HostLog.info("Cleaning up session")
        reconfigureGeneration &+= 1
        let prev = pipelineTask
        prev?.cancel()
        setPipelineReady(false)
        activeSession = nil
        lastReportedScreenLocked = nil
        lastReportedSecureInput = nil
        heartbeatTicks = 0
        captureRestartCount = 0
        status.clientName = nil
        status.activeFps = 0
        status.activeMbps = 0
        fileReceiver.cancelAll()
        injector.resetState()
        releaseSleepAssertion()
        if !selfTestMode {
            encoder.invalidate()
            virtualDisplay.disable()
            status.virtualDisplayActive = false
            pipelineTask = Task { [weak self] in
                _ = await prev?.value
                await self?.capture.stop()
            }
        } else {
            pipelineTask = nil
        }
        resetUdpSession()
    }

    private func disconnectActiveClient() {
        let old = activeSession
        cleanupSession()
        old?.close()
    }

    private func handlePacket(sess: ClientSession, header: LDFrameHeader, payload: Data) {
        let type = LDMsgType(rawValue: UInt32(header.type))

        switch type {
        case LDMsgHello:
            handleHello(sess: sess, payload: payload)
        case LDMsgPing:
            sess.send(type: UInt8(LDMsgPong.rawValue), flags: 0, payload: payload, tsMs: header.timestampMs, isVideoDelta: false)
        case LDMsgMouseEvent:
            guard sess.authenticated, !selfTestMode else { return }
            recvInputEvents += 1
            capture.noteUserInput()
            payload.withUnsafeBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                var ev = LDMousePayload()
                if ld_read_mouse(ptr, payload.count, &ev) {
                    if ev.subtype == UInt8(LDMouseLeftDown.rawValue) || ev.subtype == UInt8(LDMouseRightDown.rawValue) {
                        wakeDisplayIfNeeded(force: false)
                    }
                    injector.handleMouse(ev)
                }
            }
        case LDMsgKeyEvent:
            guard sess.authenticated, !selfTestMode else { return }
            recvInputEvents += 1
            capture.noteUserInput()
            payload.withUnsafeBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                var ev = LDKeyPayload()
                if ld_read_key(ptr, payload.count, &ev) {
                    if ev.subtype == UInt8(LDKeyDown.rawValue) {
                        wakeDisplayIfNeeded(force: false)
                    }
                    injector.handleKey(ev)
                }
            }
        case LDMsgClipboard:
            guard sess.authenticated, payload.count >= 2 else { return }
            let kind = payload[0]
            let content = payload.subdata(in: 1..<payload.count)
            if selfTestMode {
                // Echo back in selftest mode so loopback test verifies exact round-trip
                sess.send(type: UInt8(LDMsgClipboard.rawValue), flags: 0, payload: payload, tsMs: header.timestampMs, isVideoDelta: false)
            } else {
                clipboard.applyRemote(kind: kind, content: content)
            }
        case LDMsgControl:
            guard sess.authenticated else { return }
            handleControl(sess: sess, jsonData: payload)
        case LDMsgFileBegin:
            guard sess.authenticated else { return }
            let res = fileReceiver.handleBegin(payload)
            if !res.ok {
                let ack: [String: Any] = ["id": res.id, "phase": "begin", "ok": false, "error": res.error ?? "失败"]
                if let d = try? JSONSerialization.data(withJSONObject: ack) {
                    sess.send(type: UInt8(LDMsgFileAck.rawValue), flags: 0, payload: d, tsMs: 0, isVideoDelta: false)
                }
            }
        case LDMsgFileChunk:
            guard sess.authenticated else { return }
            fileReceiver.handleChunk(payload)
        case LDMsgFileEnd:
            guard sess.authenticated else { return }
            fileReceiver.handleEnd(payload) { ackObj in
                if let d = try? JSONSerialization.data(withJSONObject: ackObj) {
                    sess.send(type: UInt8(LDMsgFileAck.rawValue), flags: 0, payload: d, tsMs: 0, isVideoDelta: false)
                }
            }
        default:
            break
        }
    }

    private func handleHello(sess: ClientSession, payload: Data) {
        let obj = (try? JSONSerialization.jsonObject(with: payload) as? [String: Any]) ?? [:]
        let clientPin = obj["pin"] as? String ?? ""
        let clientName = obj["clientName"] as? String ?? "远程 Mac"
        let clientId = obj["clientId"] as? String ?? ""
        let trustToken = obj["trustToken"] as? String ?? ""
        let trustThisDevice = obj["trustThisDevice"] as? Bool ?? false
        let expectedPin = overridePin ?? config.pin

        if !clientId.isEmpty && !trustToken.isEmpty {
            let trusted = selfTestMode
                ? (selfTestTrustTokens[clientId] == trustToken)
                : config.isTrusted(clientId: clientId, token: trustToken)
            if trusted {
                completeAuthentication(sess: sess, clientName: clientName, helloObj: obj, issuedTrustToken: nil)
                return
            }
        }

        if !selfTestMode && !config.requirePin {
            completeAuthentication(sess: sess, clientName: clientName, helloObj: obj, issuedTrustToken: nil)
            return
        }

        if clientPin == expectedPin {
            var newToken: String? = nil
            if trustThisDevice && !clientId.isEmpty {
                if selfTestMode {
                    let tok = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                    selfTestTrustTokens[clientId] = tok
                    newToken = tok
                } else {
                    newToken = config.addTrustedClient(id: clientId, name: clientName)
                }
            }
            completeAuthentication(sess: sess, clientName: clientName, helloObj: obj, issuedTrustToken: newToken)
            return
        }

        if !selfTestMode && config.allowApprovalPrompt && clientPin.isEmpty, let approvalHandler = onApprovalRequest {
            let sessKey = ObjectIdentifier(sess)
            let pendingId = clientId.isEmpty ? UUID().uuidString : clientId
            sess.onClose = { [weak self, weak sess] in
                guard let self = self else { return }
                self.pendingSessions.removeValue(forKey: sessKey)
                DispatchQueue.main.async {
                    self.onApprovalDismissed?(pendingId)
                }
                if let s = sess, self.activeSession === s {
                    self.cleanupSession()
                }
            }
            sendWelcome(
                sess: sess,
                ok: false,
                pendingApproval: true,
                error: "等待被控端主人点击允许...",
                screenW: 0,
                screenH: 0,
                scale: 1.0
            )
            DispatchQueue.main.async { [weak self, weak sess] in
                guard let self = self else { return }
                approvalHandler(clientName, pendingId) { decision in
                    self.networkQueue.async {
                        guard let sess = sess, self.pendingSessions[sessKey] === sess else { return }
                        switch decision {
                        case .trustAlways:
                            let token = !clientId.isEmpty ? self.config.addTrustedClient(id: clientId, name: clientName) : nil
                            self.completeAuthentication(sess: sess, clientName: clientName, helloObj: obj, issuedTrustToken: token)
                        case .allowOnce:
                            self.completeAuthentication(sess: sess, clientName: clientName, helloObj: obj, issuedTrustToken: nil)
                        case .deny:
                            self.sendWelcome(sess: sess, ok: false, error: "被控端已拒绝此次连接请求", screenW: 0, screenH: 0, scale: 1.0)
                            self.networkQueue.asyncAfter(deadline: .now() + 0.2) {
                                sess.close()
                            }
                        }
                    }
                }
            }
            return
        }

        sendWelcome(sess: sess, ok: false, error: "配对码错误，请核对被控端菜单栏上的 6 位数字", screenW: 0, screenH: 0, scale: 1.0)
        networkQueue.asyncAfter(deadline: .now() + 0.2) {
            sess.close()
        }
    }

    private func completeAuthentication(sess: ClientSession, clientName: String, helloObj: [String: Any], issuedTrustToken: String?) {
        pendingSessions.removeValue(forKey: ObjectIdentifier(sess))
        pendingIssuedTrustToken = issuedTrustToken

        // Restore normal close handler now that authentication succeeded
        sess.onClose = { [weak self, weak sess] in
            guard let self = self, let sess = sess else { return }
            self.pendingSessions.removeValue(forKey: ObjectIdentifier(sess))
            if self.activeSession === sess {
                self.cleanupSession()
            }
        }

        // Apply optional client-requested quality overrides only after auth
        if let mbps = helloObj["bitrateMbps"] as? Int, mbps >= 4 && mbps <= 60 {
            config.bitrateMbps = mbps
        }
        if let fps = helloObj["fps"] as? Int, (fps == 30 || fps == 60) {
            config.fps = fps
        }
        if let audio = helloObj["audioEnabled"] as? Bool {
            config.audioEnabled = audio
        }
        if let mw = helloObj["maxCaptureWidth"] as? Int, (mw == 1920 || mw == 2560 || mw == 2880 || mw == 3840) {
            config.maxCaptureWidth = mw
        }
        if let cw = helloObj["clientPixelWidth"] as? Int, let ch = helloObj["clientPixelHeight"] as? Int, cw >= 1280, ch >= 800 {
            preferredClientPixelWidth = cw
            preferredClientPixelHeight = ch
        } else {
            preferredClientPixelWidth = 0
            preferredClientPixelHeight = 0
        }

        if let prev = activeSession, prev !== sess {
            prev.close()
        }
        activeSession = sess
        sess.authenticated = true
        status.clientName = clientName

        resetUdpSession()
        let udpCapable = (helloObj["udpCapable"] as? Bool) ?? false
        udpStateLock.lock()
        let uPort = actualUdpPort
        if udpCapable && uPort > 0 {
            var sid: UInt32 = 0
            while sid == 0 {
                _ = withUnsafeMutableBytes(of: &sid) { SecRandomCopyBytes(kSecRandomDefault, 4, $0.baseAddress!) }
            }
            var keyBytes = Data(count: Int(LD_UDP_KEY_SIZE))
            let secStatus = keyBytes.withUnsafeMutableBytes { raw -> OSStatus in
                guard let ptr = raw.baseAddress else { return errSecAllocate }
                return SecRandomCopyBytes(kSecRandomDefault, Int(LD_UDP_KEY_SIZE), ptr)
            }
            if secStatus == errSecSuccess {
                udpSessionId = sid
                udpKey = keyBytes
            }
        }
        udpStateLock.unlock()

        if selfTestMode {
            sendWelcome(
                sess: sess,
                ok: true,
                error: nil,
                screenW: 2880,
                screenH: 1800,
                scale: 2.0,
                trustToken: pendingIssuedTrustToken
            )
            pendingIssuedTrustToken = nil
            return
        }

        HostLog.info("Client authenticated name=\(clientName) fps=\(config.fps) mbps=\(config.bitrateMbps) maxW=\(config.maxCaptureWidth) vd=\(config.virtualDisplayEnabled) clientPx=\(preferredClientPixelWidth)x\(preferredClientPixelHeight)")
        acquireSleepAssertion()
        wakeDisplayIfNeeded(force: true)
        reconfigureGeneration &+= 1
        let gen = reconfigureGeneration
        let prevTask = pipelineTask
        prevTask?.cancel()
        pipelineTask = Task { [weak self] in
            _ = await prevTask?.value
            await self?.startCapturePipeline(for: sess, generation: gen, reason: "connect")
        }
    }

    private func startCapturePipeline(for sess: ClientSession, generation: UInt64, reason: String) async {
        setPipelineReady(false)
        guard shouldContinuePipeline(for: sess, generation: generation) else { return }

        let (selDispID, cw, ch) = networkQueue.sync {
            (self.selectedDisplayID, self.preferredClientPixelWidth, self.preferredClientPixelHeight)
        }
        var targetID = selDispID != 0 ? selDispID : CGMainDisplayID()
        if config.virtualDisplayEnabled {
            let preset = config.virtualDisplayPreset
            let vdWidth: Int
            let vdHeight: Int
            if preset == .auto && cw >= 1280 && ch >= 800 {
                vdWidth = max(1280, min(3840, cw)) & ~1
                vdHeight = max(800, min(2400, ch)) & ~1
            } else {
                vdWidth = preset.width
                vdHeight = preset.height
            }
            let vdHiDPI = (vdWidth >= 2000)
            let vid = virtualDisplay.enable(
                withWidth: UInt(vdWidth),
                height: UInt(vdHeight),
                refreshRate: 60.0,
                hiDPI: vdHiDPI,
                name: "LanDesk Virtual"
            )
            if vid != 0 {
                targetID = vid
                networkQueue.async { [weak self] in self?.status.virtualDisplayActive = true }
            } else {
                networkQueue.async { [weak self] in self?.status.virtualDisplayActive = false }
            }
        } else {
            virtualDisplay.disable()
            networkQueue.async { [weak self] in self?.status.virtualDisplayActive = false }
        }

        let physicalDisplays = await ScreenCaptureManager.listPhysicalDisplays(excluding: virtualDisplay.activeDisplayID)
        let displayPayload: [[Any]] = physicalDisplays.map { d in
            [UInt32(d.id), d.name, d.width, d.height, d.isMain]
        }

        guard shouldContinuePipeline(for: sess, generation: generation) else { return }

        do {
            let dims = try await capture.start(displayID: targetID, fps: config.fps, maxWidth: config.maxCaptureWidth, audioEnabled: config.audioEnabled, showCursor: config.showRemoteCursor)
            guard shouldContinuePipeline(for: sess, generation: generation) else {
                HostLog.info("Pipeline superseded after capture.start (gen=\(generation), reason=\(reason)); stopping capture")
                await capture.stop()
                return
            }
            injector.activeDisplayID = capture.activeDisplayID
            encoder.configure(width: dims.width, height: dims.height, fps: config.fps, bitrateMbps: config.bitrateMbps)
            sess.resetVideoFlowState()
            networkQueue.sync {
                let tokenToSend = self.pendingIssuedTrustToken
                self.pendingIssuedTrustToken = nil
                self.sendWelcome(
                    sess: sess,
                    ok: true,
                    error: nil,
                    screenW: dims.width,
                    screenH: dims.height,
                    scale: dims.scale,
                    displays: displayPayload,
                    activeDisplayId: UInt32(self.capture.activeDisplayID),
                    trustToken: tokenToSend
                )
            }
            setPipelineReady(true)
            capture.requestImmediateFrame()
            encoder.forceKeyframe(reencodeLastFrame: false)
            HostLog.info("Capture pipeline ready reason=\(reason) display=\(capture.activeDisplayID) dims=\(dims.width)x\(dims.height) fps=\(config.fps) mbps=\(config.bitrateMbps) vd=\(status.virtualDisplayActive)")
        } catch is CancellationError {
            HostLog.info("Capture pipeline cancelled (gen=\(generation), reason=\(reason))")
        } catch {
            HostLog.error("LanDesk capture.start failed (\(reason)): \(error.localizedDescription)")
            guard shouldContinuePipeline(for: sess, generation: generation) else { return }
            let errMsg = CGPreflightScreenCaptureAccess()
                ? "切换画面失败：\(error.localizedDescription)"
                : "屏幕录制权限未授权：请前往 系统设置 → 隐私与安全性 → 屏幕录制 勾选 LanDeskHost"
            networkQueue.sync {
                self.sendWelcome(
                    sess: sess,
                    ok: true,
                    error: errMsg,
                    screenW: 1920,
                    screenH: 1080,
                    scale: 1.0,
                    displays: displayPayload,
                    activeDisplayId: UInt32(targetID),
                    trustToken: nil
                )
            }
        }
    }

    private func sendWelcome(
        sess: ClientSession,
        ok: Bool,
        pendingApproval: Bool = false,
        error: String?,
        screenW: Int,
        screenH: Int,
        scale: Double,
        displays: [[Any]]? = nil,
        activeDisplayId: UInt32 = 0,
        trustToken: String? = nil
    ) {
        let lockSt = selfTestMode ? (locked: false, secureInput: false) : Self.currentSessionLockState(cachedSecureInput: cachedSecureInput)
        if !selfTestMode {
            lastReportedScreenLocked = lockSt.locked
            lastReportedSecureInput = lockSt.secureInput
        }
        var obj: [String: Any] = [
            "ok": ok,
            "hostName": cachedHostName,
            "screenWidth": screenW,
            "screenHeight": screenH,
            "scaleFactor": scale,
            "audioSampleRate": 48000,
            "audioChannels": 2,
            "virtualDisplayActive": status.virtualDisplayActive,
            "showRemoteCursor": config.showRemoteCursor,
            "accessibilityGranted": AXIsProcessTrusted(),
            "screenLocked": lockSt.locked,
            "secureInput": lockSt.secureInput,
            "fps": config.fps,
            "bitrateMbps": config.bitrateMbps,
            "tlsEncrypted": true
        ]
        if pendingApproval {
            obj["pendingApproval"] = true
        }
        if activeDisplayId != 0 {
            obj["activeDisplayId"] = activeDisplayId
        }
        if let displays = displays, !displays.isEmpty {
            obj["displays"] = displays.map { arr in
                [
                    "id": arr[0],
                    "name": arr[1],
                    "width": arr[2],
                    "height": arr[3],
                    "isMain": arr[4]
                ]
            }
        }
        if let trustToken = trustToken, !trustToken.isEmpty {
            obj["trustToken"] = trustToken
        }
        if ok {
            udpStateLock.lock()
            let uPort = actualUdpPort
            let sid = udpSessionId
            let key = udpKey
            udpStateLock.unlock()
            if uPort > 0 && sid != 0 && key.count == Int(LD_UDP_KEY_SIZE) {
                obj["udpPort"] = Int(uPort)
                obj["udpSessionId"] = sid
                obj["udpKey"] = key.base64EncodedString()
            }
        }
        if let error = error {
            obj["error"] = error
        }
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            sess.send(type: UInt8(LDMsgWelcome.rawValue), flags: 0, payload: data, tsMs: 0, isVideoDelta: false)
        }
    }

    private func handleControl(sess: ClientSession, jsonData: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let cmd = obj["cmd"] as? String else { return }

        switch cmd {
        case "requestKeyframe":
            HostLog.info("requestKeyframe from client")
            capture.requestImmediateFrame()
            encoder.forceKeyframe(reencodeLastFrame: true)
        case "setQuality":
            if let mbps = obj["bitrateMbps"] as? Int {
                config.bitrateMbps = mbps
                encoder.updateBitrate(mbps)
            }
            if let fps = obj["fps"] as? Int, (fps == 30 || fps == 60), fps != config.fps {
                config.fps = fps
                reconfigureMedia(reason: "setQuality:fps:\(fps)")
            }
        case "setAudio":
            if let en = obj["enabled"] as? Bool, en != config.audioEnabled {
                config.audioEnabled = en
                reconfigureMedia(reason: "setAudio:\(en)")
            }
        case "setVirtualDisplay":
            if let en = obj["enabled"] as? Bool {
                setVirtualDisplayEnabled(en)
            }
        case "setRemoteCursor":
            if let en = obj["enabled"] as? Bool, en != config.showRemoteCursor {
                config.showRemoteCursor = en
                reconfigureMedia(reason: "setRemoteCursor:\(en)")
            }
        case "setResolution":
            if let mw = obj["maxWidth"] as? Int, (mw == 1920 || mw == 2560 || mw == 2880 || mw == 3840) {
                if mw != config.maxCaptureWidth {
                    config.maxCaptureWidth = mw
                    reconfigureMedia(reason: "setResolution:\(mw)")
                } else {
                    HostLog.info("Ignored redundant setResolution:\(mw)")
                }
            }
        case "selectDisplay":
            if let rawID = obj["displayId"] as? NSNumber {
                selectedDisplayID = CGDirectDisplayID(rawID.uint32Value)
                config.virtualDisplayEnabled = false
                virtualDisplay.disable()
                status.virtualDisplayActive = false
                reconfigureMedia(reason: "selectDisplay:\(rawID.uint32Value)")
            }
        case "setVideoTransport":
            if let mode = obj["mode"] as? String, mode == "tcp" {
                udpStateLock.lock()
                let connToClose = activeUdpConn
                activeUdpConn = nil
                udpTransportActive = false
                udpStateLock.unlock()
                connToClose?.cancel()
                sendTransportModeControl(sess: sess, mode: "tcp")
                if !selfTestMode {
                    capture.requestImmediateFrame()
                    encoder.forceKeyframe(reencodeLastFrame: true)
                }
            }
        case "selftestSendUdpFrame":
            if selfTestMode {
                var testData = Data(count: 16384)
                testData.withUnsafeMutableBytes { raw in
                    guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                    for i in 0..<16384 {
                        ptr[i] = UInt8(i & 0xFF)
                    }
                }
                udpQueue.async { [weak self] in
                    _ = self?.sendVideoFrameOverUDP(frameData: testData, isKey: true, tsMs: 777)
                }
            }
        default:
            break
        }
    }

    // MARK: - Framed TCP Session

    private final class ClientSession {
        let connection: NWConnection
        let queue: DispatchQueue
        var authenticated = false
        var onPacket: ((LDFrameHeader, Data) -> Void)?
        var onClose: (() -> Void)?
        var onNeedKeyframe: (() -> Void)?
        var onVideoSent: ((Int) -> Void)?

        private var recvBuffer = Data()
        private var recvOffset = 0
        private var pendingVideoWrites = 0
        private var pendingVideoBytes = 0
        private var waitingForKeyframe = false
        private var lastCongestionKeyframeNs: UInt64 = 0
        private var closed = false

        init(connection: NWConnection, queue: DispatchQueue) {
            self.connection = connection
            self.queue = queue
        }

        func start() {
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .cancelled:
                    self?.close()
                default:
                    break
                }
            }
            connection.start(queue: queue)
            readLoop()
        }

        func close() {
            queue.async {
                guard !self.closed else { return }
                self.closed = true
                self.connection.cancel()
                self.onClose?()
            }
        }

        func resetVideoFlowState() {
            queue.async {
                self.waitingForKeyframe = false
                self.lastCongestionKeyframeNs = 0
            }
        }

        func send(type: UInt8, flags: UInt8, payload: Data, tsMs: UInt32, isVideoDelta: Bool) {
            queue.async {
                guard !self.closed else { return }
                let isVideoPacket = (type == UInt8(LDMsgVideoFrame.rawValue))
                let isVideoKeyframe = isVideoPacket && ((flags & 1) != 0)
                if isVideoKeyframe {
                    self.waitingForKeyframe = false
                } else if isVideoDelta {
                    // Never send P-frames after a dropped P-frame; wait for clean IDR keyframe
                    if self.waitingForKeyframe {
                        if self.pendingVideoWrites <= 2 {
                            let nowNs = DispatchTime.now().uptimeNanoseconds
                            let elapsed = nowNs >= self.lastCongestionKeyframeNs ? (nowNs - self.lastCongestionKeyframeNs) : 600_000_000
                            if elapsed >= 600_000_000 {
                                self.lastCongestionKeyframeNs = nowNs
                                HostLog.info("Host TCP drained (pendingWrites=\(self.pendingVideoWrites)); requesting IDR recovery")
                                self.onNeedKeyframe?()
                            }
                        }
                        return
                    }
                    if self.pendingVideoWrites >= 16 || self.pendingVideoBytes >= 4_000_000 {
                        self.waitingForKeyframe = true
                        let nowNs = DispatchTime.now().uptimeNanoseconds
                        let elapsed = nowNs >= self.lastCongestionKeyframeNs ? (nowNs - self.lastCongestionKeyframeNs) : 400_000_000
                        if elapsed >= 400_000_000 {
                            self.lastCongestionKeyframeNs = nowNs
                            HostLog.info("Host congestion drop: pendingWrites=\(self.pendingVideoWrites) pendingBytes=\(self.pendingVideoBytes)")
                            self.onNeedKeyframe?()
                        }
                        return
                    }
                }
                var packet = Data(count: Int(LD_HEADER_SIZE) + payload.count)
                packet.withUnsafeMutableBytes { raw in
                    guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                    ld_write_header(ptr, type, flags, UInt32(payload.count), tsMs)
                    if !payload.isEmpty {
                        payload.copyBytes(to: ptr.advanced(by: Int(LD_HEADER_SIZE)), count: payload.count)
                    }
                }
                let packetBytes = packet.count
                if isVideoPacket {
                    self.pendingVideoWrites += 1
                    self.pendingVideoBytes += packetBytes
                    self.onVideoSent?(payload.count)
                }
                self.connection.send(content: packet, completion: .contentProcessed { [weak sess = self] err in
                    sess?.queue.async {
                        if isVideoPacket {
                            sess?.pendingVideoWrites = max(0, (sess?.pendingVideoWrites ?? 1) - 1)
                            sess?.pendingVideoBytes = max(0, (sess?.pendingVideoBytes ?? packetBytes) - packetBytes)
                        }
                        if err != nil {
                            sess?.close()
                        }
                    }
                })
            }
        }

        private func readLoop() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 262144) { [weak self] data, _, isComplete, error in
                guard let self = self else { return }
                if let data = data, !data.isEmpty {
                    self.recvBuffer.append(data)
                    self.drainPackets()
                }
                if isComplete || error != nil {
                    self.close()
                    return
                }
                self.readLoop()
            }
        }

        private func drainPackets() {
            let hdrLen = Int(LD_HEADER_SIZE)
            while recvBuffer.count - recvOffset >= hdrLen {
                var hdr = LDFrameHeader()
                let valid = recvBuffer.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
                    return ld_read_header(base.advanced(by: recvOffset), &hdr)
                }
                if !valid {
                    close()
                    return
                }
                let totalLen = hdrLen + Int(hdr.length)
                if recvBuffer.count - recvOffset < totalLen {
                    break
                }
                let payloadStart = recvOffset + hdrLen
                let payloadEnd = recvOffset + totalLen
                let payload = recvBuffer.subdata(in: payloadStart..<payloadEnd)
                recvOffset = payloadEnd
                onPacket?(hdr, payload)
            }
            if recvOffset == recvBuffer.count {
                recvBuffer.removeAll(keepingCapacity: true)
                recvOffset = 0
            } else if recvOffset >= 65536 {
                recvBuffer.removeSubrange(0..<recvOffset)
                recvOffset = 0
            }
        }
    }
}
