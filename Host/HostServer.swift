import Foundation
import Network
import Security
import CoreGraphics
import ApplicationServices
import IOKit.pwr_mgt
import Carbon.HIToolbox

final class HostServer {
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
    private var listener: NWListener?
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
    private var reconfigureGeneration: UInt64 = 0
    private var reconfigureTask: Task<Void, Never>?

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
    private var statsTimer: DispatchSourceTimer?

    init(selfTestMode: Bool = false, overridePort: UInt16? = nil, overridePin: String? = nil) {
        self.selfTestMode = selfTestMode
        self.overridePort = overridePort
        self.overridePin = overridePin
        setupCallbacks()
    }

    private func setupCallbacks() {
        encoder.onConfig = { [weak self] cfgData in
            self?.activeSession?.send(type: UInt8(LDMsgVideoConfig.rawValue), flags: 0, payload: cfgData, tsMs: 0, isVideoDelta: false)
        }
        encoder.onFrame = { [weak self] frameData, isKey, tsMs in
            guard let self = self, let sess = self.activeSession, sess.authenticated else { return }
            self.sentFrames += 1
            self.sentBytes += frameData.count
            sess.send(type: UInt8(LDMsgVideoFrame.rawValue), flags: isKey ? 1 : 0, payload: frameData, tsMs: tsMs, isVideoDelta: !isKey)
        }
        capture.onVideoFrame = { [weak self] pb, pts, tsMs in
            self?.encoder.encode(pixelBuffer: pb, pts: pts, timestampMs: tsMs)
        }
        capture.onAudioPCM = { [weak self] pcm, tsMs in
            guard let self = self, let sess = self.activeSession, sess.authenticated else { return }
            sess.send(type: UInt8(LDMsgAudioPCM.rawValue), flags: 0, payload: pcm, tsMs: tsMs, isVideoDelta: false)
        }
        capture.onError = { msg in
            NSLog("LanDesk capture error: %@", msg)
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
                if self.selfTestMode {
                    print("LANDESK_SELFTEST_PORT=\(actual)")
                    fflush(stdout)
                }
            case .failed(let err):
                NSLog("LanDesk listener failed: %@", err.localizedDescription)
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
            self.sentFrames = 0
            self.sentBytes = 0
            if let sess = self.activeSession, sess.authenticated {
                self.status.activeFps = fps
                self.status.activeMbps = (mbps * 10.0).rounded() / 10.0
                if !self.selfTestMode {
                    self.sendSessionState(sess: sess, force: false)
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
        let pending = Array(pendingSessions.values)
        pendingSessions.removeAll()
        for p in pending {
            p.close()
        }
        disconnectActiveClient()
        virtualDisplay.disable()
        status.virtualDisplayActive = false
    }

    func reconfigureMedia() {
        networkQueue.async { [weak self] in
            guard let self = self, let sess = self.activeSession, sess.authenticated, !self.selfTestMode else { return }
            self.reconfigureGeneration &+= 1
            let gen = self.reconfigureGeneration
            self.reconfigureTask?.cancel()
            self.reconfigureTask = Task { [weak self] in
                // Short debounce lets rapid toggles coalesce cleanly
                try? await Task.sleep(nanoseconds: 40_000_000)
                guard !Task.isCancelled, let self = self else { return }
                await self.startCapturePipeline(for: sess, generation: gen)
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

    private func acceptConnection(_ conn: NWConnection) {
        let sess = ClientSession(connection: conn, queue: networkQueue)
        pendingSessions[ObjectIdentifier(sess)] = sess
        sess.onNeedKeyframe = { [weak self] in
            self?.encoder.forceKeyframe()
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

    static func currentSessionLockState() -> (locked: Bool, secureInput: Bool) {
        let dict = CGSessionCopyCurrentDictionary() as? [String: Any]
        let locked = (dict?["CGSSessionScreenIsLocked"] as? Bool)
            ?? ((dict?["CGSSessionScreenIsLocked"] as? Int ?? 0) != 0)
        return (locked, IsSecureEventInputEnabled())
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
        let st = Self.currentSessionLockState()
        let justUnlocked = (lastReportedScreenLocked == true && !st.locked)
        if force || lastReportedScreenLocked != st.locked || lastReportedSecureInput != st.secureInput {
            lastReportedScreenLocked = st.locked
            lastReportedSecureInput = st.secureInput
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
            reconfigureMedia()
            encoder.forceKeyframe()
        }
    }

    private func cleanupSession() {
        reconfigureTask?.cancel()
        reconfigureTask = nil
        activeSession = nil
        lastReportedScreenLocked = nil
        lastReportedSecureInput = nil
        status.clientName = nil
        status.activeFps = 0
        status.activeMbps = 0
        fileReceiver.cancelAll()
        injector.resetState()
        releaseSleepAssertion()
        if !selfTestMode {
            Task {
                await capture.stop()
            }
            encoder.invalidate()
            virtualDisplay.disable()
            status.virtualDisplayActive = false
        }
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
            capture.noteUserInput()
            wakeDisplayIfNeeded(force: false)
            payload.withUnsafeBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                var ev = LDMousePayload()
                if ld_read_mouse(ptr, payload.count, &ev) {
                    injector.handleMouse(ev)
                }
            }
        case LDMsgKeyEvent:
            guard sess.authenticated, !selfTestMode else { return }
            capture.noteUserInput()
            wakeDisplayIfNeeded(force: false)
            payload.withUnsafeBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                var ev = LDKeyPayload()
                if ld_read_key(ptr, payload.count, &ev) {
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

        acquireSleepAssertion()
        wakeDisplayIfNeeded(force: true)
        reconfigureGeneration &+= 1
        let gen = reconfigureGeneration
        reconfigureTask?.cancel()
        reconfigureTask = Task { [weak self] in
            await self?.startCapturePipeline(for: sess, generation: gen)
        }
    }

    private func startCapturePipeline(for sess: ClientSession, generation: UInt64) async {
        guard sess === activeSession, sess.authenticated, generation == reconfigureGeneration else { return }
        var targetID = selectedDisplayID != 0 ? selectedDisplayID : CGMainDisplayID()
        if config.virtualDisplayEnabled {
            let preset = config.virtualDisplayPreset
            let vdWidth: Int
            let vdHeight: Int
            if preset == .auto && preferredClientPixelWidth >= 1280 && preferredClientPixelHeight >= 800 {
                vdWidth = max(1280, min(3840, preferredClientPixelWidth)) & ~1
                vdHeight = max(800, min(2400, preferredClientPixelHeight)) & ~1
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
                status.virtualDisplayActive = true
            } else {
                status.virtualDisplayActive = false
            }
        } else {
            virtualDisplay.disable()
            status.virtualDisplayActive = false
        }

        let physicalDisplays = await ScreenCaptureManager.listPhysicalDisplays(excluding: virtualDisplay.activeDisplayID)
        let displayPayload: [[Any]] = physicalDisplays.map { d in
            [UInt32(d.id), d.name, d.width, d.height, d.isMain]
        }

        do {
            let dims = try await capture.start(displayID: targetID, fps: config.fps, maxWidth: config.maxCaptureWidth, audioEnabled: config.audioEnabled, showCursor: config.showRemoteCursor)
            guard sess === activeSession, sess.authenticated, generation == reconfigureGeneration else { return }
            injector.activeDisplayID = capture.activeDisplayID
            encoder.configure(width: dims.width, height: dims.height, fps: config.fps, bitrateMbps: config.bitrateMbps)
            encoder.forceKeyframe()
            let tokenToSend = pendingIssuedTrustToken
            pendingIssuedTrustToken = nil
            sendWelcome(
                sess: sess,
                ok: true,
                error: nil,
                screenW: dims.width,
                screenH: dims.height,
                scale: dims.scale,
                displays: displayPayload,
                activeDisplayId: UInt32(capture.activeDisplayID),
                trustToken: tokenToSend
            )
        } catch {
            NSLog("LanDesk capture.start failed: %@", error.localizedDescription)
            let errMsg = CGPreflightScreenCaptureAccess()
                ? "切换画面失败：\(error.localizedDescription)"
                : "屏幕录制权限未授权：请前往 系统设置 → 隐私与安全性 → 屏幕录制 勾选 LanDeskHost"
            sendWelcome(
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
        let lockSt = selfTestMode ? (locked: false, secureInput: false) : Self.currentSessionLockState()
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
            encoder.forceKeyframe()
        case "setQuality":
            if let mbps = obj["bitrateMbps"] as? Int {
                config.bitrateMbps = mbps
                encoder.updateBitrate(mbps)
            }
            if let fps = obj["fps"] as? Int, (fps == 30 || fps == 60), fps != config.fps {
                config.fps = fps
                reconfigureMedia()
            }
        case "setAudio":
            if let en = obj["enabled"] as? Bool {
                config.audioEnabled = en
                reconfigureMedia()
            }
        case "setVirtualDisplay":
            if let en = obj["enabled"] as? Bool {
                setVirtualDisplayEnabled(en)
            }
        case "setRemoteCursor":
            if let en = obj["enabled"] as? Bool {
                config.showRemoteCursor = en
                reconfigureMedia()
            }
        case "setResolution":
            if let mw = obj["maxWidth"] as? Int, (mw == 1920 || mw == 2560 || mw == 2880 || mw == 3840) {
                config.maxCaptureWidth = mw
                reconfigureMedia()
            }
        case "selectDisplay":
            if let rawID = obj["displayId"] as? NSNumber {
                selectedDisplayID = CGDirectDisplayID(rawID.uint32Value)
                config.virtualDisplayEnabled = false
                virtualDisplay.disable()
                status.virtualDisplayActive = false
                reconfigureMedia()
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

        private var recvBuffer = Data()
        private var recvOffset = 0
        private var pendingVideoWrites = 0
        private var pendingVideoBytes = 0
        private var waitingForKeyframe = false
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
                        return
                    }
                    if self.pendingVideoWrites >= 3 || self.pendingVideoBytes >= 1_500_000 {
                        self.waitingForKeyframe = true
                        self.onNeedKeyframe?()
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
