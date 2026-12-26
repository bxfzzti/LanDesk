import Foundation
import Network
import Security
import CoreGraphics
import ApplicationServices
import IOKit.pwr_mgt
import Carbon.HIToolbox
import Compression

final class HostServer: @unchecked Sendable {
    enum ApprovalDecision {
        case trustAlways
        case allowOnce
        case deny
    }

    struct StatusSnapshot: Equatable {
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
    private let inputQueue = DispatchQueue(label: "com.landesk.server.input", qos: .userInteractive)
    private let udpSocket = HostUDPSocket()
    private var listener: NWListener?
    private var actualUdpPort: UInt16 = 0
    private var udpSessionId: UInt32 = 0
    private var udpKey: Data = Data()
    private var udpTransportActive: Bool = false
    private var lastVideoConfigData: Data?
    private let udpStateLock = NSLock()
    private var pendingSessions: [ObjectIdentifier: ClientSession] = [:]
    private var fileSessions: [ObjectIdentifier: ClientSession] = [:]
    private let sessionLock = NSLock()
    private var _activeSession: ClientSession?
    private var activeSession: ClientSession? {
        get {
            sessionLock.lock()
            let s = _activeSession
            sessionLock.unlock()
            return s
        }
        set {
            sessionLock.lock()
            _activeSession = newValue
            sessionLock.unlock()
        }
    }

    private let capture = ScreenCaptureManager()
    private let encoder = VideoEncoder()
    private let audioEncoder = AudioEncoder()
    private let cursorTracker = CursorTracker()
    private let dirtyTileEncoder = DirtyTileEncoder()
    private let injector = InputInjector()
    private let clipboard = ClipboardManager()
    private let fileReceiver = FileReceiver()
    private let virtualDisplay = LDVirtualDisplayController()

    private var activeVideoCodec: VideoCodecMode = .h264
    private var audioCodecAACELD: Bool = false
    private var cursorPlaneActive: Bool = false
    private var dirtyTileActive: Bool = false
    private var clientMetalCapable: Bool = false
    private var activeFileToken: String = ""
    private var hasEmittedFirstVideoKeyframe: Bool = false
    private let mediaFlagsLock = NSLock()

    // Accessed strictly on inputQueue
    private var lastUdpMouseSeq: UInt32 = 0
    private var hasLastUdpMouseSeq: Bool = false
    private var lastUdpKeySeq: UInt32 = 0
    private var hasLastUdpKeySeq: Bool = false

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
    private var preferredClientScaleFactor: Double = 0.0
    private var preferredClientPhysWidthMm: Double = 0.0
    private var preferredClientPhysHeightMm: Double = 0.0
    private var explicitUserMaxWidth: Int = 0
    private var selectedDisplayID: CGDirectDisplayID = 0
    private var pendingIssuedTrustToken: String? = nil
    private var sleepAssertionID: IOPMAssertionID = 0
    private var processActivity: NSObjectProtocol?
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
            guard status != oldValue else { return }
            let snap = status
            DispatchQueue.main.async { [weak self] in
                self?.onStatusChange?(snap)
            }
        }
    }

    var onStatusChange: ((StatusSnapshot) -> Void)?
    var onApprovalRequest: ((String, String, @escaping (ApprovalDecision) -> Void) -> Void)?
    var onApprovalDismissed: ((String) -> Void)?

    private var sentFrames = 0
    private var sentTiles = 0
    private var sentAudioFrames = 0
    private var sentBytes = 0
    private var recvInputEvents = 0
    private var statsTimer: DispatchSourceTimer?
    private var consecutivePinFailures = 0
    private var pinLockoutUntilNs: UInt64 = 0
    private var stoppedByUser = false
    private var listenerRestartScheduled = false
    private let networkQueueKey = DispatchSpecificKey<UInt8>()
    private lazy var _markNetworkQueueOnce: Void = {
        networkQueue.setSpecific(key: networkQueueKey, value: 1)
    }()

    private func runOnNetworkQueueSync<T>(_ work: () -> T) -> T {
        _ = _markNetworkQueueOnce
        if DispatchQueue.getSpecific(key: networkQueueKey) != nil {
            return work()
        }
        return networkQueue.sync(execute: work)
    }

    private static func remoteIPString(for conn: NWConnection) -> String? {
        let extract: (NWEndpoint) -> String? = { ep in
            guard case .hostPort(let host, _) = ep else { return nil }
            switch host {
            case .ipv4(let v4): return "\(v4)"
            case .ipv6(let v6): return "\(v6)"
            case .name(let name, _): return name
            @unknown default: return nil
            }
        }
        if let ep = conn.currentPath?.remoteEndpoint, let ip = extract(ep) {
            return ip
        }
        return extract(conn.endpoint)
    }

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
        let v = udpTransportActive && udpSessionId != 0
        udpStateLock.unlock()
        return v
    }

    private func resetUdpSession() {
        udpStateLock.lock()
        udpTransportActive = false
        udpSessionId = 0
        udpKey = Data()
        lastVideoConfigData = nil
        udpStateLock.unlock()
        udpSocket.clearSession()
    }

    private func setHasFirstKeyframe(_ val: Bool) {
        mediaFlagsLock.lock()
        hasEmittedFirstVideoKeyframe = val
        mediaFlagsLock.unlock()
    }

    private func hasFirstKeyframe() -> Bool {
        mediaFlagsLock.lock()
        let v = hasEmittedFirstVideoKeyframe
        mediaFlagsLock.unlock()
        return v
    }

    private func sendTransportModeControl(sess: ClientSession, mode: String) {
        let msg: [String: Any] = ["event": "transportMode", "mode": mode]
        if let data = try? JSONSerialization.data(withJSONObject: msg) {
            sess.send(type: UInt8(LDMsgControl.rawValue), flags: 0, payload: data, tsMs: 0, isVideoDelta: false)
        }
    }

    private func sendDirtyTilePacket(_ pkt: Data, isRefinement: Bool, tsMs: UInt32) {
        guard let sess = activeSession, sess.authenticated else { return }
        let maxUdpFrame = Int(LD_UDP_MAX_CHUNKS) * Int(LD_UDP_MAX_CHUNK)
        if isUdpTransportActive() && pkt.count <= maxUdpFrame {
            udpSocket.sendDirtyTile(tileData: pkt, isRefinement: isRefinement, tsMs: tsMs) { [weak self] ok in
                guard let self = self else { return }
                if ok {
                    self.networkQueue.async {
                        self.sentTiles += 1
                        self.sentBytes += pkt.count
                    }
                } else {
                    sess.send(type: UInt8(LDMsgDirtyTile.rawValue), flags: isRefinement ? 1 : 0, payload: pkt, tsMs: tsMs, isVideoDelta: false)
                }
            }
            return
        }
        sess.send(type: UInt8(LDMsgDirtyTile.rawValue), flags: isRefinement ? 1 : 0, payload: pkt, tsMs: tsMs, isVideoDelta: false)
    }

    private func setupCallbacks() {
        capture.onAudioSilence = { [weak self] in
            self?.audioEncoder.flushForSilence()
        }
        clipboard.shouldPoll = { [weak self] in
            guard let self = self, let sess = self.activeSession else { return false }
            return sess.authenticated
        }
        udpSocket.onHandshakeActivated = { [weak self] in
            guard let self = self else { return }
            self.udpStateLock.lock()
            self.udpTransportActive = true
            self.udpStateLock.unlock()
            self.networkQueue.async { [weak self] in
                guard let self = self, let sess = self.activeSession, sess.authenticated else { return }
                self.sendTransportModeControl(sess: sess, mode: "udp")
                if !self.selfTestMode {
                    self.capture.requestImmediateFrame()
                    self.encoder.forceKeyframe(reencodeLastFrame: true)
                    if self.cursorPlaneActive {
                        self.cursorTracker.resetClientCache()
                    }
                }
            }
        }
        udpSocket.onTransportLost = { [weak self] in
            guard let self = self else { return }
            self.udpStateLock.lock()
            let wasActive = self.udpTransportActive
            self.udpStateLock.unlock()
            if wasActive {
                HostLog.info("UDP transport lost; falling back to TCP")
                self.resetUdpSession()
                self.networkQueue.async { [weak self] in
                    guard let self = self, let sess = self.activeSession, sess.authenticated else { return }
                    self.sendTransportModeControl(sess: sess, mode: "tcp")
                    if !self.selfTestMode {
                        self.capture.requestImmediateFrame()
                        self.encoder.forceKeyframe(reencodeLastFrame: true)
                    }
                }
            }
        }
        udpSocket.onInputMouse = { [weak self] seq, list in
            guard let self = self else { return }
            self.inputQueue.async { [weak self] in
                guard let self = self else { return }
                let diff = self.hasLastUdpMouseSeq ? Int32(bitPattern: seq &- self.lastUdpMouseSeq) : 1
                guard diff > 0 else { return }
                self.lastUdpMouseSeq = seq
                self.hasLastUdpMouseSeq = true

                let toApply: [LDMousePayload]
                if diff >= 2 && list.count == 2 {
                    toApply = list
                } else if let last = list.last {
                    toApply = [last]
                } else {
                    return
                }

                self.networkQueue.async { [weak self] in
                    self?.recvInputEvents += toApply.count
                }
                if !self.selfTestMode {
                    self.capture.noteUserInput()
                    for ev in toApply {
                        if ev.subtype == UInt8(LDMouseLeftDown.rawValue) || ev.subtype == UInt8(LDMouseRightDown.rawValue) {
                            self.wakeDisplayIfNeeded(force: false)
                        }
                        self.injector.handleMouse(ev)
                    }
                    if self.cursorPlaneActive {
                        self.cursorTracker.checkNow()
                    }
                }
            }
        }
        udpSocket.onInputKey = { [weak self] seq, list in
            guard let self = self else { return }
            self.inputQueue.async { [weak self] in
                guard let self = self else { return }
                let diff = self.hasLastUdpKeySeq ? Int32(bitPattern: seq &- self.lastUdpKeySeq) : 1
                guard diff > 0 else { return }
                self.lastUdpKeySeq = seq
                self.hasLastUdpKeySeq = true

                let toApply: [LDKeyPayload]
                if diff >= 2 && list.count == 2 {
                    toApply = list
                } else if let last = list.last {
                    toApply = [last]
                } else {
                    return
                }

                self.networkQueue.async { [weak self] in
                    self?.recvInputEvents += toApply.count
                }
                if !self.selfTestMode {
                    self.capture.noteUserInput()
                    for ev in toApply {
                        if ev.subtype == UInt8(LDKeyDown.rawValue) {
                            self.wakeDisplayIfNeeded(force: false)
                        }
                        self.injector.handleKey(ev)
                    }
                }
            }
        }

        encoder.onConfig = { [weak self] cfgData in
            guard let self = self else { return }
            self.udpStateLock.lock()
            self.lastVideoConfigData = cfgData
            self.udpStateLock.unlock()
            self.activeSession?.send(type: UInt8(LDMsgVideoConfig.rawValue), flags: 0, payload: cfgData, tsMs: 0, isVideoDelta: false)
        }
        encoder.onFrame = { [weak self] frameData, isKey, tsMs in
            guard let self = self, let sess = self.activeSession, sess.authenticated else { return }
            if isKey {
                self.setHasFirstKeyframe(true)
            }
            let maxUdpFrame = Int(LD_UDP_MAX_CHUNKS) * Int(LD_UDP_MAX_CHUNK)
            if self.isUdpTransportActive() && frameData.count <= maxUdpFrame {
                self.udpStateLock.lock()
                let cfg = isKey ? self.lastVideoConfigData : nil
                self.udpStateLock.unlock()
                self.udpSocket.sendVideoFrame(frameData: frameData, isKey: isKey, tsMs: tsMs, videoConfig: cfg) { [weak self] ok in
                    guard let self = self else { return }
                    if ok {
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
        dirtyTileEncoder.requestOneShotBGRA = { [weak self] done in
            self?.capture.captureOneShotBGRA(completion: done)
        }
        dirtyTileEncoder.onRefinementTileReady = { [weak self] pkt in
            self?.sendDirtyTilePacket(pkt, isRefinement: true, tsMs: 0)
        }
        capture.onVideoFrame = { [weak self] pb, pts, tsMs, dirtyRects in
            guard let self = self, self.isPipelineReady() else { return }
            if self.dirtyTileActive && self.hasFirstKeyframe() {
                if let microPkt = self.dirtyTileEncoder.tryEncodeMicroTile(
                    pixelBuffer: pb,
                    dirtyRects: dirtyRects,
                    screenW: self.capture.pixelWidth,
                    screenH: self.capture.pixelHeight
                ) {
                    self.sendDirtyTilePacket(microPkt, isRefinement: false, tsMs: tsMs)
                    return
                }
            }
            self.encoder.encode(pixelBuffer: pb, pts: pts, timestampMs: tsMs)
            if self.dirtyTileActive {
                self.dirtyTileEncoder.recordVideoFrame(pixelBuffer: pb, dirtyRects: dirtyRects)
            }
        }
        audioEncoder.onEncodedFrame = { [weak self] aacData, seq, tsMs in
            guard let self = self, let sess = self.activeSession, sess.authenticated else { return }
            if self.isUdpTransportActive() {
                self.udpSocket.sendAudioAAC(seq: seq, aacData: aacData, tsMs: tsMs) { [weak self] ok in
                    if ok {
                        self?.networkQueue.async {
                            self?.sentAudioFrames += 1
                            self?.sentBytes += aacData.count
                        }
                    } else {
                        var pkt = Data(capacity: 2 + aacData.count)
                        var seqBE = seq.bigEndian
                        pkt.append(Data(bytes: &seqBE, count: 2))
                        pkt.append(aacData)
                        sess.send(type: UInt8(LDMsgAudioAAC.rawValue), flags: 0, payload: pkt, tsMs: tsMs, isVideoDelta: false)
                        self?.networkQueue.async {
                            self?.sentAudioFrames += 1
                            self?.sentBytes += aacData.count
                        }
                    }
                }
            } else {
                var pkt = Data(capacity: 2 + aacData.count)
                var seqBE = seq.bigEndian
                pkt.append(Data(bytes: &seqBE, count: 2))
                pkt.append(aacData)
                sess.send(type: UInt8(LDMsgAudioAAC.rawValue), flags: 0, payload: pkt, tsMs: tsMs, isVideoDelta: false)
                self.networkQueue.async { [weak self] in
                    self?.sentAudioFrames += 1
                    self?.sentBytes += aacData.count
                }
            }
        }
        capture.onAudioPCM = { [weak self] pcm, tsMs in
            guard let self = self, let sess = self.activeSession, sess.authenticated else { return }
            if self.audioCodecAACELD {
                self.audioEncoder.encode(pcm: pcm, timestampMs: tsMs)
            } else {
                sess.send(type: UInt8(LDMsgAudioPCM.rawValue), flags: 0, payload: pcm, tsMs: tsMs, isVideoDelta: false)
            }
        }
        cursorTracker.onCursorShape = { [weak self] pkt in
            guard let self = self, let sess = self.activeSession, sess.authenticated else { return }
            sess.send(type: UInt8(LDMsgCursorShape.rawValue), flags: 0, payload: pkt, tsMs: 0, isVideoDelta: false)
        }
        cursorTracker.onCursorId = { [weak self] cid, visible in
            guard let self = self, let sess = self.activeSession, sess.authenticated else { return }
            if self.isUdpTransportActive() {
                self.udpSocket.sendCursorId(cursorId: cid, visible: visible)
            } else {
                var ch = LDCursorHeader(
                    cursorId: cid,
                    width: 0,
                    height: 0,
                    hotX: 0,
                    hotY: 0,
                    visible: visible ? 1 : 0,
                    scaleX10: 10,
                    reserved: 0,
                    lz4Len: 0
                )
                var pkt = Data(count: Int(LD_CURSOR_HEADER_SIZE))
                pkt.withUnsafeMutableBytes { raw in
                    if let ptr = raw.bindMemory(to: UInt8.self).baseAddress {
                        ld_write_cursor_header(ptr, &ch)
                    }
                }
                sess.send(type: UInt8(LDMsgCursorShape.rawValue), flags: 0, payload: pkt, tsMs: 0, isVideoDelta: false)
            }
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
            self.networkQueue.async {
                self.status.lastTransferMessage = "已接收：\(name) → 下载/LanDesk Transfers"
            }
        }
    }

    func start() throws {
        stop()
        runOnNetworkQueueSync {
            self.stoppedByUser = false
            self.listenerRestartScheduled = false
        }
        try startListenerLocked()
    }

    private func startListenerLocked() throws {
        let portVal = overridePort ?? config.port
        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        tcpOpts.enableKeepalive = true
        tcpOpts.keepaliveIdle = 5
        tcpOpts.keepaliveInterval = 2
        tcpOpts.keepaliveCount = 3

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
                let uPort = self.udpSocket.start(preferredPort: self.selfTestMode ? 0 : actual)
                self.udpStateLock.lock()
                self.actualUdpPort = uPort
                self.udpStateLock.unlock()
                if self.selfTestMode {
                    print("LANDESK_SELFTEST_PORT=\(actual)")
                    fflush(stdout)
                }
            case .failed(let err):
                HostLog.error("LanDesk listener failed: \(err.localizedDescription)")
                self.status.listening = false
                if !self.selfTestMode && !self.stoppedByUser && !self.listenerRestartScheduled {
                    self.listenerRestartScheduled = true
                    self.listener?.cancel()
                    self.listener = nil
                    self.networkQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                        guard let self = self, !self.stoppedByUser else { return }
                        self.listenerRestartScheduled = false
                        do {
                            try self.startListenerLocked()
                            HostLog.info("LanDesk listener auto-restarted after failure")
                        } catch {
                            HostLog.error("LanDesk listener auto-restart failed: \(error.localizedDescription)")
                        }
                    }
                }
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
            let tiles = self.sentTiles
            let aud = self.sentAudioFrames
            let mbps = (Double(self.sentBytes) * 8.0) / 1_000_000.0
            let inEv = self.recvInputEvents
            self.sentFrames = 0
            self.sentTiles = 0
            self.sentAudioFrames = 0
            self.sentBytes = 0
            if !self.selfTestMode {
                self.recvInputEvents = 0
            }
            if let sess = self.activeSession, sess.authenticated {
                self.status.activeFps = fps
                self.status.activeMbps = (mbps * 10.0).rounded() / 10.0
                if !self.selfTestMode {
                    self.refreshSecureInputOnMain()
                    self.sendSessionState(sess: sess, force: false)
                    self.heartbeatTicks &+= 1
                    if self.heartbeatTicks % 10 == 0 {
                        let transport = self.isUdpTransportActive() ? "udp" : "tcp"
                        HostLog.info("heartbeat fps=\(fps) tile=\(tiles) aud=\(aud) mbps=\(self.status.activeMbps) inEv=\(inEv) codec=\(self.activeVideoCodec.rawValue) transport=\(transport) vd=\(self.status.virtualDisplayActive) locked=\(self.lastReportedScreenLocked ?? false) secureInput=\(self.cachedSecureInput)")
                    }
                }
            } else {
                if self.status.activeFps != 0 || self.status.activeMbps != 0 {
                    self.status.activeFps = 0
                    self.status.activeMbps = 0
                }
            }
        }
        t.resume()
        statsTimer?.cancel()
        statsTimer = t
    }

    func stop() {
        runOnNetworkQueueSync {
            self.stoppedByUser = true
            self.listenerRestartScheduled = false
            self.statsTimer?.cancel()
            self.statsTimer = nil
            self.clipboard.stop()
            self.listener?.cancel()
            self.listener = nil
            self.udpSocket.stop()
            self.udpStateLock.lock()
            self.actualUdpPort = 0
            self.udpStateLock.unlock()
            self.resetUdpSession()
            self.inputQueue.async { [weak self] in
                self?.injector.resetState()
                self?.lastUdpMouseSeq = 0
                self?.hasLastUdpMouseSeq = false
                self?.lastUdpKeySeq = 0
                self?.hasLastUdpKeySeq = false
            }
            let pending = Array(self.pendingSessions.values)
            self.pendingSessions.removeAll()
            for p in pending {
                p.close(reason: "host_stop")
            }
            let files = Array(self.fileSessions.values)
            self.fileSessions.removeAll()
            for f in files {
                f.close(reason: "host_stop")
            }
            self.disconnectActiveClient()
            self.virtualDisplay.disable()
            self.status.virtualDisplayActive = false
            self.status.listening = false
        }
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
        reconfigureMedia(reason: "setVirtualDisplay:\(enabled)")
    }

    func updateBitrateLive(_ mbps: Int) {
        let clamped = max(4, min(60, mbps))
        config.bitrateMbps = clamped
        encoder.updateBitrate(clamped)
    }

    func setHostMaxCaptureWidth(_ maxWidth: Int) {
        let valid = [0, 1280, 1440, 1920, 2560, 2880, 3840]
        let mw = valid.contains(maxWidth) ? maxWidth : 3840
        explicitUserMaxWidth = mw == 0 ? 0 : mw
        config.maxCaptureWidth = mw == 0 ? 3840 : mw
        reconfigureMedia(reason: "hostMenu:\(mw)")
    }

    func setClipboardEnabled(_ enabled: Bool) {
        config.clipboardEnabled = enabled
        clipboard.enabled = enabled
    }

    private func acceptConnection(_ conn: NWConnection) {
        if pendingSessions.count >= 12 {
            HostLog.error("Rejecting incoming connection: too many pending sessions (\(pendingSessions.count))")
            conn.cancel()
            return
        }
        let sess = ClientSession(connection: conn, queue: networkQueue)
        let sessKey = ObjectIdentifier(sess)
        pendingSessions[sessKey] = sess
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
        networkQueue.asyncAfter(deadline: .now() + 15.0) { [weak self, weak sess] in
            guard let self = self, let sess = sess else { return }
            if self.pendingSessions[sessKey] === sess && !sess.authenticated && !sess.awaitingApproval {
                sess.close(reason: "auth_timeout")
            }
        }
    }

    private func acquireSleepAssertion() {
        guard !selfTestMode else { return }
        if processActivity == nil {
            processActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "LanDesk Host active remote desktop session"
            )
        }
        guard sleepAssertionID == 0 else { return }
        var aid: IOPMAssertionID = 0
        let reason = "LanDesk active remote desktop session" as CFString
        let type = kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString
        if IOPMAssertionCreateWithName(type, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &aid) == kIOReturnSuccess {
            sleepAssertionID = aid
        }
    }

    private func releaseSleepAssertion() {
        if let act = processActivity {
            ProcessInfo.processInfo.endActivity(act)
            processActivity = nil
        }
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

    static func computeVirtualDisplayGeometry(clientW: Int, clientH: Int, clientScale: Double, userMaxW: Int) -> (width: Int, height: Int, hiDPI: Bool) {
        let cw = Double(max(1, clientW))
        let ch = Double(max(1, clientH))
        let capH = 2304.0
        let scale: Double
        if userMaxW > 0 {
            let targetW = Double(max(1024, min(3840, userMaxW)))
            scale = min(targetW / cw, capH / ch)
        } else {
            scale = min(1.0, min(3840.0 / cw, capH / ch))
        }
        let vdW = max(1024, Int((cw * scale).rounded())) & ~1
        let vdH = max(600, Int((ch * scale).rounded())) & ~1
        let hiDPI = (clientScale > 0.1) ? (clientScale >= 1.5 && vdW >= 2000) : (vdW >= 2000)
        return (vdW, vdH, hiDPI)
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
        setHasFirstKeyframe(false)
        activeSession = nil
        activeFileToken = ""
        cursorPlaneActive = false
        dirtyTileActive = false
        clientMetalCapable = false
        audioCodecAACELD = false
        lastReportedScreenLocked = nil
        lastReportedSecureInput = nil
        preferredClientPixelWidth = 0
        preferredClientPixelHeight = 0
        preferredClientScaleFactor = 0.0
        preferredClientPhysWidthMm = 0.0
        preferredClientPhysHeightMm = 0.0
        explicitUserMaxWidth = 0
        selectedDisplayID = 0
        heartbeatTicks = 0
        captureRestartCount = 0
        status.clientName = nil
        status.activeFps = 0
        status.activeMbps = 0
        cursorTracker.stop()
        dirtyTileEncoder.cancelPending()
        audioEncoder.reset()
        fileReceiver.cancelAll()
        let files = Array(fileSessions.values)
        fileSessions.removeAll()
        for f in files {
            f.close(reason: "session_cleanup")
        }
        inputQueue.async { [weak self] in
            self?.injector.resetState()
            self?.lastUdpMouseSeq = 0
            self?.hasLastUdpMouseSeq = false
            self?.lastUdpKeySeq = 0
            self?.hasLastUdpKeySeq = false
        }
        releaseSleepAssertion()
        if !selfTestMode {
            encoder.invalidate()
            pipelineTask = Task { [weak self] in
                _ = await prev?.value
                await self?.capture.stop()
                self?.virtualDisplay.disable()
                self?.networkQueue.async {
                    self?.status.virtualDisplayActive = false
                }
            }
        } else {
            pipelineTask = nil
        }
        resetUdpSession()
        inputQueue.async { [weak self] in
            self?.injector.resetState()
            self?.lastUdpMouseSeq = 0
            self?.hasLastUdpMouseSeq = false
            self?.lastUdpKeySeq = 0
            self?.hasLastUdpKeySeq = false
        }
    }

    private func disconnectActiveClient() {
        let old = activeSession
        cleanupSession()
        old?.close(reason: "host_stop")
    }

    private func handlePacket(sess: ClientSession, header: LDFrameHeader, payload: Data) {
        let type = LDMsgType(rawValue: UInt32(header.type))

        switch type {
        case LDMsgHello:
            handleHello(sess: sess, payload: payload)
        case LDMsgPing:
            guard sess.authenticated, payload.count <= 64 else { return }
            sess.send(type: UInt8(LDMsgPong.rawValue), flags: 0, payload: payload, tsMs: header.timestampMs, isVideoDelta: false)
        case LDMsgMouseEvent:
            guard sess.role == .control else { return }
            recvInputEvents += 1
            guard !selfTestMode else { return }
            capture.noteUserInput()
            inputQueue.async { [weak self] in
                guard let self = self else { return }
                payload.withUnsafeBytes { raw in
                    guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                    var ev = LDMousePayload()
                    if ld_read_mouse(ptr, payload.count, &ev) {
                        if ev.subtype == UInt8(LDMouseLeftDown.rawValue) || ev.subtype == UInt8(LDMouseRightDown.rawValue) {
                            self.wakeDisplayIfNeeded(force: false)
                        }
                        self.injector.handleMouse(ev)
                        if self.cursorPlaneActive {
                            self.cursorTracker.checkNow()
                        }
                    }
                }
            }
        case LDMsgKeyEvent:
            guard sess.role == .control else { return }
            recvInputEvents += 1
            guard !selfTestMode else { return }
            capture.noteUserInput()
            inputQueue.async { [weak self] in
                guard let self = self else { return }
                payload.withUnsafeBytes { raw in
                    guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                    var ev = LDKeyPayload()
                    if ld_read_key(ptr, payload.count, &ev) {
                        if ev.subtype == UInt8(LDKeyDown.rawValue) {
                            self.wakeDisplayIfNeeded(force: false)
                        }
                        self.injector.handleKey(ev)
                    }
                }
            }
        case LDMsgClipboard:
            guard sess.role == .control, payload.count >= 2 else { return }
            let kind = payload[0]
            let content = payload.subdata(in: 1..<payload.count)
            if selfTestMode {
                // Echo back in selftest mode so loopback test verifies exact round-trip
                sess.send(type: UInt8(LDMsgClipboard.rawValue), flags: 0, payload: payload, tsMs: header.timestampMs, isVideoDelta: false)
            } else {
                clipboard.applyRemote(kind: kind, content: content)
            }
        case LDMsgControl:
            guard sess.role == .control else { return }
            handleControl(sess: sess, jsonData: payload)
        case LDMsgFileBegin:
            guard sess.role == .control || sess.role == .file else { return }
            let res = fileReceiver.handleBegin(payload)
            if !res.ok {
                let ack: [String: Any] = ["id": res.id, "phase": "begin", "ok": false, "error": res.error ?? "失败"]
                if let d = try? JSONSerialization.data(withJSONObject: ack) {
                    sess.send(type: UInt8(LDMsgFileAck.rawValue), flags: 0, payload: d, tsMs: 0, isVideoDelta: false)
                }
            }
        case LDMsgFileChunk:
            guard sess.role == .control || sess.role == .file else { return }
            fileReceiver.handleChunk(payload)
        case LDMsgFileEnd:
            guard sess.role == .control || sess.role == .file else { return }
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
        // Strict single-Hello per TCP connection prevents pipelined PIN brute-forcing
        if sess.helloReceived || sess.authenticated {
            sess.close(reason: "duplicate_hello")
            return
        }
        sess.helloReceived = true

        let obj = (try? JSONSerialization.jsonObject(with: payload) as? [String: Any]) ?? [:]
        if let role = obj["role"] as? String, role == "file" {
            let tok = obj["fileToken"] as? String ?? ""
            pendingSessions.removeValue(forKey: ObjectIdentifier(sess))
            if !tok.isEmpty && !activeFileToken.isEmpty && HostConfig.constantTimeEquals(tok, activeFileToken) && activeSession != nil {
                sess.role = .file
                fileSessions[ObjectIdentifier(sess)] = sess
                sess.onClose = { [weak self, weak sess] in
                    guard let self = self, let sess = sess else { return }
                    self.fileSessions.removeValue(forKey: ObjectIdentifier(sess))
                }
                let okMsg: [String: Any] = ["ok": true, "role": "file"]
                if let d = try? JSONSerialization.data(withJSONObject: okMsg) {
                    sess.send(type: UInt8(LDMsgWelcome.rawValue), flags: 0, payload: d, tsMs: 0, isVideoDelta: false)
                }
            } else {
                let badMsg: [String: Any] = ["ok": false, "role": "file", "error": "Invalid file token"]
                if let d = try? JSONSerialization.data(withJSONObject: badMsg) {
                    sess.send(type: UInt8(LDMsgWelcome.rawValue), flags: 0, payload: d, tsMs: 0, isVideoDelta: false)
                }
                networkQueue.asyncAfter(deadline: .now() + 0.2) {
                    sess.close(reason: "invalid_file_token")
                }
            }
            return
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        if !selfTestMode && pinLockoutUntilNs > nowNs {
            let remainSec = max(1, Int((pinLockoutUntilNs - nowNs + 999_999_999) / 1_000_000_000))
            sendWelcome(sess: sess, ok: false, error: "配对码错误次数过多，请 \(remainSec) 秒后重试", screenW: 0, screenH: 0, scale: 1.0)
            networkQueue.asyncAfter(deadline: .now() + 0.2) {
                sess.close(reason: "pin_rate_limited")
            }
            return
        }

        let clientPin = obj["pin"] as? String ?? ""
        let clientName = obj["clientName"] as? String ?? "远程 Mac"
        let clientId = obj["clientId"] as? String ?? ""
        let trustToken = obj["trustToken"] as? String ?? ""
        let trustThisDevice = obj["trustThisDevice"] as? Bool ?? false
        let expectedPin = overridePin ?? config.pin

        if !clientId.isEmpty && !trustToken.isEmpty {
            let trusted = selfTestMode
                ? (selfTestTrustTokens[clientId].map { HostConfig.constantTimeEquals($0, trustToken) } ?? false)
                : config.isTrusted(clientId: clientId, token: trustToken)
            if trusted {
                consecutivePinFailures = 0
                pinLockoutUntilNs = 0
                completeAuthentication(sess: sess, clientName: clientName, helloObj: obj, issuedTrustToken: nil)
                return
            }
        }

        if !selfTestMode && !config.requirePin {
            consecutivePinFailures = 0
            pinLockoutUntilNs = 0
            completeAuthentication(sess: sess, clientName: clientName, helloObj: obj, issuedTrustToken: nil)
            return
        }

        if HostConfig.constantTimeEquals(clientPin, expectedPin) {
            consecutivePinFailures = 0
            pinLockoutUntilNs = 0
            var newToken: String? = nil
            if trustThisDevice && !clientId.isEmpty {
                if selfTestMode {
                    let tok = HostConfig.generateSecureHexToken(byteCount: 32)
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
            sess.awaitingApproval = true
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
            networkQueue.asyncAfter(deadline: .now() + 36.0) { [weak self, weak sess] in
                guard let self = self, let sess = sess else { return }
                if self.pendingSessions[sessKey] === sess && !sess.authenticated {
                    sess.close(reason: "approval_timeout")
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
                                sess.close(reason: "approval_denied")
                            }
                        }
                    }
                }
            }
            return
        }

        if !selfTestMode {
            consecutivePinFailures += 1
            if consecutivePinFailures >= 5 {
                pinLockoutUntilNs = DispatchTime.now().uptimeNanoseconds + 30_000_000_000
                HostLog.error("PIN brute-force lockout triggered for 30s (failures=\(consecutivePinFailures))")
            }
        }
        sendWelcome(sess: sess, ok: false, error: "配对码错误，请核对被控端菜单栏上的 6 位数字", screenW: 0, screenH: 0, scale: 1.0)
        networkQueue.asyncAfter(deadline: .now() + 0.2) {
            sess.close(reason: "auth_rejected")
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
        if let mw = helloObj["maxCaptureWidth"] as? Int,
           (mw == 0 || mw == 1280 || mw == 1440 || mw == 1920 || mw == 2560 || mw == 2880 || mw == 3840) {
            if mw == 0 {
                explicitUserMaxWidth = 0
            } else {
                config.maxCaptureWidth = mw
                explicitUserMaxWidth = mw
            }
        } else {
            explicitUserMaxWidth = 0
        }
        if let cw = helloObj["clientPixelWidth"] as? Int, let ch = helloObj["clientPixelHeight"] as? Int, cw >= 1024, ch >= 600 {
            preferredClientPixelWidth = cw
            preferredClientPixelHeight = ch
        } else {
            preferredClientPixelWidth = 0
            preferredClientPixelHeight = 0
        }
        preferredClientScaleFactor = (helloObj["clientScaleFactor"] as? Double)
            ?? ((helloObj["clientScaleFactor"] as? NSNumber)?.doubleValue ?? 0.0)
        preferredClientPhysWidthMm = (helloObj["clientPhysicalWidthMm"] as? Double)
            ?? ((helloObj["clientPhysicalWidthMm"] as? NSNumber)?.doubleValue ?? 0.0)
        preferredClientPhysHeightMm = (helloObj["clientPhysicalHeightMm"] as? Double)
            ?? ((helloObj["clientPhysicalHeightMm"] as? NSNumber)?.doubleValue ?? 0.0)

        if let prev = activeSession, prev !== sess {
            prev.close(reason: "replaced_by_new_session")
        }
        // Close any orphaned secondary file lanes from a previous session
        let staleFiles = Array(fileSessions.values)
        fileSessions.removeAll()
        for f in staleFiles {
            f.close(reason: "replaced_by_new_session")
        }
        fileReceiver.cancelAll()

        sess.role = .control
        sess.awaitingApproval = false
        activeSession = sess
        status.clientName = clientName
        if !selfTestMode {
            clipboard.resetForNewSession()
        }

        resetUdpSession()
        inputQueue.async { [weak self] in
            self?.injector.resetState()
            self?.lastUdpMouseSeq = 0
            self?.hasLastUdpMouseSeq = false
            self?.lastUdpKeySeq = 0
            self?.hasLastUdpKeySeq = false
        }
        let hevcCapable = (helloObj["hevcCapable"] as? Bool) ?? false
        activeVideoCodec = hevcCapable ? .hevc : .h264
        audioCodecAACELD = ((helloObj["audioCodec"] as? String) == "aac-eld")
        cursorPlaneActive = (helloObj["cursorPlaneCapable"] as? Bool) ?? false
        dirtyTileActive = (helloObj["dirtyTileCapable"] as? Bool) ?? false
        clientMetalCapable = (helloObj["metalCapable"] as? Bool) ?? dirtyTileActive
        setHasFirstKeyframe(false)
        audioEncoder.reset()
        dirtyTileEncoder.cancelPending()
        cursorTracker.stop()
        if (helloObj["fileDataLaneCapable"] as? Bool) ?? false {
            activeFileToken = HostConfig.generateSecureHexToken(byteCount: 32)
        } else {
            activeFileToken = ""
        }

        let udpCapable = (helloObj["udpCapable"] as? Bool) ?? false
        let expectedPeerIP = Self.remoteIPString(for: sess.connection)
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
                udpSocket.configureSession(sessionId: sid, key: keyBytes, expectedPeerIP: expectedPeerIP)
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

        HostLog.info("Client authenticated name=\(clientName) fps=\(config.fps) mbps=\(config.bitrateMbps) maxW=\(config.maxCaptureWidth) codec=\(activeVideoCodec.rawValue) aac=\(audioCodecAACELD) cursorPlane=\(cursorPlaneActive) tile=\(dirtyTileActive) metal=\(clientMetalCapable) vd=\(config.virtualDisplayEnabled) clientPx=\(preferredClientPixelWidth)x\(preferredClientPixelHeight)")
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
        await capture.stop()
        guard shouldContinuePipeline(for: sess, generation: generation) else { return }

        let (selDispID, cw, ch, cScale, cPhysW, cPhysH, userMaxW) = networkQueue.sync {
            (self.selectedDisplayID, self.preferredClientPixelWidth, self.preferredClientPixelHeight, self.preferredClientScaleFactor, self.preferredClientPhysWidthMm, self.preferredClientPhysHeightMm, self.explicitUserMaxWidth)
        }
        // Enumerate physical displays BEFORE enabling virtual display mirroring (mirrored slave displays
        // are omitted by SCShareableContent once mirrored onto the virtual display).
        let physicalDisplays = await ScreenCaptureManager.listPhysicalDisplays(excluding: virtualDisplay.activeDisplayID)
        let displayPayload: [[Any]] = physicalDisplays.map { d in
            [UInt32(d.id), d.name, d.width, d.height, d.isMain]
        }

        var targetID = selDispID != 0 ? selDispID : CGMainDisplayID()
        if config.virtualDisplayEnabled {
            let preset = config.virtualDisplayPreset
            let vdWidth: Int
            let vdHeight: Int
            let vdHiDPI: Bool
            if preset == .auto && cw >= 1024 && ch >= 600 {
                let geom = Self.computeVirtualDisplayGeometry(clientW: cw, clientH: ch, clientScale: cScale, userMaxW: userMaxW)
                vdWidth = geom.width
                vdHeight = geom.height
                vdHiDPI = geom.hiDPI
            } else {
                vdWidth = preset.width
                vdHeight = preset.height
                vdHiDPI = (vdWidth >= 2000)
            }
            let vid = virtualDisplay.enable(
                withWidth: UInt(vdWidth),
                height: UInt(vdHeight),
                refreshRate: 60.0,
                hiDPI: vdHiDPI,
                physicalWidthMm: cPhysW,
                physicalHeightMm: cPhysH,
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

        guard shouldContinuePipeline(for: sess, generation: generation) else { return }

        do {
            let showBurnedCursor = cursorPlaneActive ? false : config.showRemoteCursor
            let effectiveMaxW = userMaxW > 0 ? userMaxW : 3840
            let dims = try await capture.start(displayID: targetID, fps: config.fps, maxWidth: effectiveMaxW, audioEnabled: config.audioEnabled, showCursor: showBurnedCursor, preferBGRA: false)
            guard shouldContinuePipeline(for: sess, generation: generation) else {
                HostLog.info("Pipeline superseded after capture.start (gen=\(generation), reason=\(reason)); stopping capture")
                await capture.stop()
                return
            }
            injector.activeDisplayID = capture.activeDisplayID
            setHasFirstKeyframe(false)
            encoder.configure(width: dims.width, height: dims.height, fps: config.fps, bitrateMbps: config.bitrateMbps, codec: activeVideoCodec, matchNativeTransferFunction: clientMetalCapable)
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
            if cursorPlaneActive && !selfTestMode {
                cursorTracker.start()
                cursorTracker.resetClientCache()
            } else {
                cursorTracker.stop()
            }
            capture.requestImmediateFrame()
            encoder.forceKeyframe(reencodeLastFrame: false)
            let mm = CGDisplayScreenSize(capture.activeDisplayID)
            let diagIn = (mm.width * mm.width + mm.height * mm.height).squareRoot() / 25.4
            let physDesc = String(format: "%.1f\"(%.0fx%.0fmm)", diagIn, mm.width, mm.height)
            HostLog.info("Capture pipeline ready reason=\(reason) display=\(capture.activeDisplayID) dims=\(dims.width)x\(dims.height) phys=\(physDesc) fps=\(config.fps) mbps=\(config.bitrateMbps) vd=\(status.virtualDisplayActive)")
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
        if !ok {
            var failObj: [String: Any] = ["ok": false]
            if pendingApproval {
                failObj["pendingApproval"] = true
            }
            if let error = error {
                failObj["error"] = error
            }
            if let data = try? JSONSerialization.data(withJSONObject: failObj) {
                sess.send(type: UInt8(LDMsgWelcome.rawValue), flags: 0, payload: data, tsMs: 0, isVideoDelta: false)
            }
            return
        }

        let lockSt = selfTestMode ? (locked: false, secureInput: false) : Self.currentSessionLockState(cachedSecureInput: cachedSecureInput)
        if !selfTestMode {
            lastReportedScreenLocked = lockSt.locked
            lastReportedSecureInput = lockSt.secureInput
        }
        var obj: [String: Any] = [
            "ok": true,
            "hostName": cachedHostName,
            "screenWidth": screenW,
            "screenHeight": screenH,
            "scaleFactor": scale,
            "audioSampleRate": 48000,
            "audioChannels": 2,
            "virtualDisplayActive": status.virtualDisplayActive,
            "showRemoteCursor": config.showRemoteCursor,
            "cursorPlaneActive": cursorPlaneActive,
            "videoCodec": activeVideoCodec.rawValue,
            "audioCodec": audioCodecAACELD ? "aac-eld" : "pcm",
            "dirtyTileActive": dirtyTileActive,
            "accessibilityGranted": AXIsProcessTrusted(),
            "screenLocked": lockSt.locked,
            "secureInput": lockSt.secureInput,
            "fps": config.fps,
            "bitrateMbps": config.bitrateMbps,
            "tlsEncrypted": true
        ]
        if audioCodecAACELD && !audioEncoder.magicCookie.isEmpty {
            obj["audioCookie"] = audioEncoder.magicCookie.base64EncodedString()
        }
        if !activeFileToken.isEmpty {
            obj["fileToken"] = activeFileToken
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
            var needReconfigReasons: [String] = []
            if let mw = obj["maxWidth"] as? Int,
               (mw == 0 || mw == 1280 || mw == 1440 || mw == 1920 || mw == 2560 || mw == 2880 || mw == 3840) {
                if mw == 0 {
                    if explicitUserMaxWidth != 0 || config.maxCaptureWidth != 3840 {
                        explicitUserMaxWidth = 0
                        config.maxCaptureWidth = 3840
                        needReconfigReasons.append("maxW:auto")
                    }
                } else if mw != explicitUserMaxWidth || mw != capture.pixelWidth {
                    explicitUserMaxWidth = mw
                    config.maxCaptureWidth = mw
                    needReconfigReasons.append("maxW:\(mw)")
                }
            }
            if let mbps = obj["bitrateMbps"] as? Int {
                config.bitrateMbps = mbps
                encoder.updateBitrate(mbps)
            }
            if let fps = obj["fps"] as? Int, (fps == 30 || fps == 60), fps != config.fps {
                config.fps = fps
                needReconfigReasons.append("fps:\(fps)")
            }
            if !needReconfigReasons.isEmpty {
                reconfigureMedia(reason: "setQuality:" + needReconfigReasons.joined(separator: ","))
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
            if let mw = obj["maxWidth"] as? Int,
               (mw == 0 || mw == 1280 || mw == 1440 || mw == 1920 || mw == 2560 || mw == 2880 || mw == 3840) {
                if mw == 0 {
                    explicitUserMaxWidth = 0
                    config.maxCaptureWidth = 3840
                    reconfigureMedia(reason: "setResolution:auto")
                } else {
                    explicitUserMaxWidth = mw
                    if mw != config.maxCaptureWidth || mw != capture.pixelWidth {
                        config.maxCaptureWidth = mw
                        reconfigureMedia(reason: "setResolution:\(mw)")
                    } else {
                        HostLog.info("Ignored redundant setResolution:\(mw)")
                    }
                }
            }
        case "setVideoCodec":
            if let codec = obj["codec"] as? String, codec == "h264", activeVideoCodec != .h264 {
                activeVideoCodec = .h264
                reconfigureMedia(reason: "setVideoCodec:h264")
            }
        case "setMetalCapable":
            if let capable = obj["enabled"] as? Bool, !capable, clientMetalCapable {
                clientMetalCapable = false
                dirtyTileActive = false
                reconfigureMedia(reason: "metalFallback")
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
                resetUdpSession()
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
                udpSocket.sendVideoFrame(frameData: testData, isKey: true, tsMs: 777, videoConfig: nil) { _ in }
            }
        case "selftestSendExtras":
            if selfTestMode {
                // 1. Send AAC-ELD audio frame over UDP
                var pcm = Data(count: 2048)
                pcm.withUnsafeMutableBytes { raw in
                    if let ptr = raw.bindMemory(to: Int16.self).baseAddress {
                        for i in 0..<512 {
                            let v = Int16(sin(Double(i) * 0.05) * 12000.0)
                            ptr[i * 2] = v
                            ptr[i * 2 + 1] = v
                        }
                    }
                }
                if let aac = audioEncoder.encodeSyncForTest(pcm: pcm) {
                    udpSocket.sendAudioAAC(seq: 1, aacData: aac, tsMs: 888) { _ in }
                }
                // 2. Send Cursor shape over TCP + cached CursorId over UDP
                var ch = LDCursorHeader(
                    cursorId: 0xDEADBEEF,
                    width: 2,
                    height: 2,
                    hotX: 1,
                    hotY: 1,
                    visible: 1,
                    scaleX10: 20,
                    reserved: 0,
                    lz4Len: 0
                )
                var rawRgba: [UInt8] = [
                    255, 0, 0, 255,   0, 255, 0, 255,
                    0, 0, 255, 255,   255, 255, 255, 255
                ]
                var lz4Out = [UInt8](repeating: 0, count: 64)
                let csz = compression_encode_buffer(&lz4Out, lz4Out.count, &rawRgba, rawRgba.count, nil, COMPRESSION_LZ4)
                if csz > 0 {
                    ch.lz4Len = UInt32(csz)
                    var cPkt = Data(count: Int(LD_CURSOR_HEADER_SIZE) + csz)
                    cPkt.withUnsafeMutableBytes { raw in
                        if let ptr = raw.bindMemory(to: UInt8.self).baseAddress {
                            ld_write_cursor_header(ptr, &ch)
                            memcpy(ptr.advanced(by: Int(LD_CURSOR_HEADER_SIZE)), lz4Out, csz)
                        }
                    }
                    sess.send(type: UInt8(LDMsgCursorShape.rawValue), flags: 0, payload: cPkt, tsMs: 0, isVideoDelta: false)
                }
                // 3. Send LZ4 dirty tile over UDP
                var tileRaw = [UInt8](repeating: 0, count: 16 * 16 * 4)
                for i in 0..<(16 * 16) {
                    tileRaw[i * 4 + 0] = 0x10
                    tileRaw[i * 4 + 1] = 0x80
                    tileRaw[i * 4 + 2] = 0xF0
                    tileRaw[i * 4 + 3] = 0xFF
                }
                var tileLz4 = [UInt8](repeating: 0, count: tileRaw.count + 256)
                let tcsz = compression_encode_buffer(&tileLz4, tileLz4.count, &tileRaw, tileRaw.count, nil, COMPRESSION_LZ4)
                if tcsz > 0 {
                    var th = LDDirtyTileHeader(x: 4, y: 8, width: 16, height: 16, flags: 1, reserved8: 0, reserved16: 0, rawLen: UInt32(tileRaw.count))
                    var tPkt = Data(count: Int(LD_DIRTY_TILE_HEADER_SIZE) + tcsz)
                    tPkt.withUnsafeMutableBytes { raw in
                        if let ptr = raw.bindMemory(to: UInt8.self).baseAddress {
                            ld_write_dirty_tile_header(ptr, &th)
                            memcpy(ptr.advanced(by: Int(LD_DIRTY_TILE_HEADER_SIZE)), tileLz4, tcsz)
                        }
                    }
                    udpSocket.sendDirtyTile(tileData: tPkt, isRefinement: true, tsMs: 999) { _ in }
                }
            }
        case "selftestGetInputStats":
            if selfTestMode {
                let statsMsg: [String: Any] = ["event": "selftestStats", "recvInputEvents": recvInputEvents]
                if let d = try? JSONSerialization.data(withJSONObject: statsMsg) {
                    sess.send(type: UInt8(LDMsgControl.rawValue), flags: 0, payload: d, tsMs: 0, isVideoDelta: false)
                }
            }
        default:
            break
        }
    }

    // MARK: - Framed TCP Session

    private final class ClientSession {
        enum Role {
            case unauthenticated
            case control
            case file
        }

        private static let maxPreAuthPayload = 16 * 1024

        let connection: NWConnection
        let queue: DispatchQueue
        var role: Role = .unauthenticated
        var authenticated: Bool { role != .unauthenticated }
        var helloReceived = false
        var awaitingApproval = false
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
                case .failed(let err):
                    self?.close(reason: "nw_failed:\(err)")
                case .cancelled:
                    self?.close(reason: "nw_cancelled")
                default:
                    break
                }
            }
            connection.start(queue: queue)
            readLoop()
        }

        func close(reason: String = "unspecified") {
            queue.async {
                guard !self.closed else { return }
                self.closed = true
                if self.authenticated || reason != "host_stop" {
                    HostLog.info("ClientSession closed auth=\(self.authenticated) reason=\(reason)")
                }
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
                        if let err = err {
                            sess?.close(reason: "send_error:\(err)")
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
                if let error = error {
                    self.close(reason: "recv_error:\(error)")
                    return
                }
                if isComplete {
                    self.close(reason: "peer_eof")
                    return
                }
                self.readLoop()
            }
        }

        private func drainPackets() {
            let hdrLen = Int(LD_HEADER_SIZE)
            while !closed && recvBuffer.count - recvOffset >= hdrLen {
                var hdr = LDFrameHeader()
                let valid = recvBuffer.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
                    return ld_read_header(base.advanced(by: recvOffset), &hdr)
                }
                if !valid {
                    close(reason: "invalid_frame_header")
                    return
                }
                if !authenticated && Int(hdr.length) > Self.maxPreAuthPayload {
                    close(reason: "preauth_payload_too_large")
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
                let keepCap = recvBuffer.count <= 1_048_576
                recvBuffer.removeAll(keepingCapacity: keepCap)
                recvOffset = 0
            } else if recvOffset >= 65536 {
                recvBuffer.removeSubrange(0..<recvOffset)
                recvOffset = 0
            }
        }
    }
}
