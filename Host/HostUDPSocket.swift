import Foundation
import Darwin

final class HostUDPSocket {
    let udpQueue = DispatchQueue(label: "com.landesk.server.udp", qos: .userInitiated)
    private let udpSendQueue = DispatchQueue(label: "com.landesk.server.udp.send", qos: .userInitiated)
    private let stateLock = NSLock()

    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private(set) var boundPort: UInt16 = 0

    // Protected by stateLock for safe concurrent access between udpQueue (recv/ACK) & udpSendQueue (paced send)
    private var sessionId: UInt32 = 0
    private var sessionGen: UInt64 = 0
    private var sessionKey: Data = Data()
    private var cryptoCtx = LDUdpCryptoCtx()
    private var expectedPeerIP: String? = nil
    private var lastHelloSeq: UInt32 = 0
    private var hasLastHelloSeq = false
    private var hasPeer = false
    private var peerAddr = sockaddr_storage()
    private var peerAddrLen: socklen_t = 0
    private var transportActive = false
    private var sendErrorStreak = 0
    private var sendErrorWindowStartNs: UInt64 = 0

    // Accessed strictly on udpSendQueue
    private var sendSessionGen: UInt64 = 0
    private var videoFrameSeq: UInt32 = 0
    private var tileFrameSeq: UInt32 = 0
    private var audioPacketSeq: UInt32 = 0
    private var cursorPacketSeq: UInt32 = 0

    // Recv/ACK buffers strictly on udpQueue
    private let recvBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 1536)
    private let plainBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: Int(LD_UDP_MAX_CHUNK) + 16)
    private let ackScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: Int(LD_UDP_MAX_PACKET) + 16)
    // Send buffers strictly on udpSendQueue
    private let sendScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: Int(LD_UDP_MAX_PACKET) + 16)
    private let fecScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: Int(LD_UDP_MAX_CHUNK) + 16)

    var onHandshakeActivated: (() -> Void)?
    var onTransportLost: (() -> Void)?
    var onInputMouse: ((UInt32, [LDMousePayload]) -> Void)?
    var onInputKey: ((UInt32, [LDKeyPayload]) -> Void)?

    deinit {
        stop()
        recvBuf.deallocate()
        plainBuf.deallocate()
        ackScratch.deallocate()
        sendScratch.deallocate()
        fecScratch.deallocate()
    }

    @discardableResult
    func start(preferredPort: UInt16) -> UInt16 {
        stop()

        let sock = Darwin.socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else {
            HostLog.error("HostUDPSocket socket() failed: errno=\(errno)")
            return 0
        }

        var v6only: Int32 = 0
        setsockopt(sock, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, socklen_t(MemoryLayout<Int32>.size))

        var reuse: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(sock, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))

        for sz in [4 * 1024 * 1024, 2 * 1024 * 1024, 1 * 1024 * 1024, 512 * 1024] {
            var sndBuf = Int32(sz)
            if setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size)) == 0 {
                break
            }
        }
        for sz in [4 * 1024 * 1024, 2 * 1024 * 1024, 1 * 1024 * 1024, 512 * 1024] {
            var rcvBuf = Int32(sz)
            if setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size)) == 0 {
                break
            }
        }

        let flags = fcntl(sock, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        }

        var bound = false
        if preferredPort != 0 {
            bound = bindSocket(sock, port: preferredPort)
        }
        if !bound {
            bound = bindSocket(sock, port: 0)
        }
        guard bound else {
            HostLog.error("HostUDPSocket bind() failed: errno=\(errno)")
            Darwin.close(sock)
            return 0
        }

        var actualAddr = sockaddr_in6()
        var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        var port: UInt16 = preferredPort
        if withUnsafeMutablePointer(to: &actualAddr, { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(sock, sa, &len)
            }
        }) == 0 {
            port = UInt16(bigEndian: actualAddr.sin6_port)
        }

        self.fd = sock
        self.boundPort = port

        let src = DispatchSource.makeReadSource(fileDescriptor: sock, queue: udpQueue)
        src.setEventHandler { [weak self] in
            self?.drainIncomingDatagrams()
        }
        src.setCancelHandler { [sock] in
            Darwin.close(sock)
        }
        self.readSource = src
        src.resume()

        HostLog.info("BSD UDP media socket listening on port \(port) (dual-stack, chunk=\(LD_UDP_MAX_CHUNK)B)")
        return port
    }

    private func bindSocket(_ sock: Int32, port: UInt16) -> Bool {
        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = port.bigEndian
        addr.sin6_addr = in6addr_any
        return withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(sock, sa, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
            }
        }
    }

    func stop() {
        _ = _markQueueOnce
        let work = {
            self.stateLock.lock()
            let oldFd = self.fd
            self.fd = -1
            self.stateLock.unlock()
            // Drain any in-flight sendto on udpSendQueue before closing the socket fd
            self.udpSendQueue.sync {}
            if let src = self.readSource {
                self.readSource = nil
                src.cancel()
            } else if oldFd >= 0 {
                Darwin.close(oldFd)
            }
            self.boundPort = 0
            self.clearSessionOnQueue()
        }
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            work()
        } else {
            udpQueue.sync(execute: work)
        }
    }

    private static let queueKey = DispatchSpecificKey<UInt8>()
    private lazy var _markQueueOnce: Void = {
        udpQueue.setSpecific(key: Self.queueKey, value: 1)
    }()

    private static func normalizeIPString(_ raw: String?) -> String? {
        guard let raw = raw, !raw.isEmpty else { return nil }
        var s = raw.lowercased()
        if let pct = s.firstIndex(of: "%") {
            s = String(s[..<pct])
        }
        if s.hasPrefix("::ffff:") {
            s = String(s.dropFirst(7))
        }
        return s.isEmpty ? nil : s
    }

    private static func ipString(from addr: sockaddr_storage) -> String? {
        var copy = addr
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let saLen: socklen_t = (Int32(copy.ss_family) == AF_INET6)
            ? socklen_t(MemoryLayout<sockaddr_in6>.size)
            : socklen_t(MemoryLayout<sockaddr_in>.size)
        let rc = withUnsafePointer(to: &copy) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getnameinfo(sa, saLen, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            }
        }
        guard rc == 0 else { return nil }
        return normalizeIPString(String(cString: host))
    }

    private func syncSendGenOnSendQueue(_ curGen: UInt64) {
        if sendSessionGen != curGen {
            sendSessionGen = curGen
            videoFrameSeq = 0
            tileFrameSeq = 0
            audioPacketSeq = 0
            cursorPacketSeq = 0
        }
    }

    func configureSession(sessionId: UInt32, key: Data, expectedPeerIP: String? = nil) {
        _ = _markQueueOnce
        let normPeer = Self.normalizeIPString(expectedPeerIP)
        udpQueue.async { [weak self] in
            guard let self = self else { return }
            self.clearSessionOnQueue()
            guard sessionId != 0, key.count == Int(LD_UDP_KEY_SIZE) else { return }
            self.stateLock.lock()
            self.sessionGen &+= 1
            self.sessionId = sessionId
            self.sessionKey = key
            self.expectedPeerIP = normPeer
            self.lastHelloSeq = 0
            self.hasLastHelloSeq = false
            _ = key.withUnsafeBytes { raw -> Bool in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
                return ld_udp_crypto_init(&self.cryptoCtx, ptr)
            }
            self.stateLock.unlock()
        }
    }

    func clearSession() {
        _ = _markQueueOnce
        udpQueue.async { [weak self] in
            self?.clearSessionOnQueue()
        }
    }

    private func clearSessionOnQueue() {
        stateLock.lock()
        self.sessionGen &+= 1
        self.sessionId = 0
        self.sessionKey = Data()
        self.expectedPeerIP = nil
        self.lastHelloSeq = 0
        self.hasLastHelloSeq = false
        if self.cryptoCtx.initialized {
            ld_udp_crypto_destroy(&self.cryptoCtx)
        }
        self.hasPeer = false
        self.peerAddr = sockaddr_storage()
        self.peerAddrLen = 0
        self.transportActive = false
        self.sendErrorStreak = 0
        self.sendErrorWindowStartNs = 0
        stateLock.unlock()
    }

    private func drainIncomingDatagrams() {
        stateLock.lock()
        let curFd = fd
        let sid = sessionId
        let hasCrypto = cryptoCtx.initialized
        stateLock.unlock()

        guard curFd >= 0, sid != 0, hasCrypto else {
            // Still drain socket if stale packets arrive so kqueue doesn't spin
            if curFd >= 0 {
                var dummyAddr = sockaddr_storage()
                var dummyLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                for _ in 0..<16 {
                    let n = withUnsafeMutablePointer(to: &dummyAddr) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            Darwin.recvfrom(curFd, recvBuf, 1536, 0, sa, &dummyLen)
                        }
                    }
                    if n <= 0 { break }
                }
            }
            return
        }

        let minPktLen = Int(LD_UDP_HEADER_SIZE) + Int(LD_UDP_TAG_SIZE)
        for _ in 0..<64 {
            var fromAddr = sockaddr_storage()
            var fromLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &fromAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.recvfrom(curFd, recvBuf, 1536, 0, sa, &fromLen)
                }
            }
            if n < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                break
            }
            if n < minPktLen { continue }

            var hdr = LDUdpHeader()
            stateLock.lock()
            let opened = (sid == sessionId) && cryptoCtx.initialized &&
                         ld_udp_open_packet_ctx(&cryptoCtx, recvBuf, Int(n), &hdr, plainBuf, Int(LD_UDP_MAX_CHUNK))
            stateLock.unlock()
            guard opened, hdr.sessionId == sid else {
                continue
            }

            switch LDUdpPacketType(rawValue: UInt32(hdr.type)) {
            case LDUdpHello:
                let senderIP = Self.ipString(from: fromAddr)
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

                var ackLen: Int = 0
                var acceptedHello = false
                var wasActive = false
                var sealedAck = false
                stateLock.lock()
                let ipAllowed: Bool
                if let exp = expectedPeerIP, let got = senderIP {
                    let isLoopbackPair = (exp == "127.0.0.1" || exp == "::1") && (got == "127.0.0.1" || got == "::1")
                    ipAllowed = (exp == got) || isLoopbackPair
                } else {
                    ipAllowed = true
                }
                let seqFresh = !hasLastHelloSeq || Int32(bitPattern: hdr.frameId &- lastHelloSeq) > 0
                if ipAllowed && seqFresh && sessionId == sid && cryptoCtx.initialized {
                    acceptedHello = true
                    lastHelloSeq = hdr.frameId
                    hasLastHelloSeq = true
                    wasActive = transportActive
                    peerAddr = fromAddr
                    peerAddrLen = fromLen
                    hasPeer = true
                    transportActive = true
                    sendErrorStreak = 0
                    sendErrorWindowStartNs = 0
                    sealedAck = ld_udp_seal_packet_ctx(&cryptoCtx, &ackHdr, nil, ackScratch, Int(LD_UDP_MAX_PACKET), &ackLen)
                }
                stateLock.unlock()

                if acceptedHello && sealedAck {
                    _ = sendDatagramBuffer(ackScratch, to: &fromAddr, addrLen: fromLen, len: ackLen, trackFailures: false)
                }
                if acceptedHello && !wasActive {
                    HostLog.info("BSD UDP video transport activated for session \(sid)")
                    onHandshakeActivated?()
                }

            case LDUdpInputMouse:
                // Format: [4B seq][1B count (1..2)][count * 24B LDMousePayload]
                let plen = Int(hdr.payloadLen)
                guard plen >= 5 else { break }
                let seq = ld_get_u32(plainBuf)
                let count = min(2, Int(plainBuf[4]))
                guard count > 0, plen >= 5 + count * Int(LD_MOUSE_PAYLOAD_SIZE) else { break }
                var list: [LDMousePayload] = []
                list.reserveCapacity(count)
                for i in 0..<count {
                    var ev = LDMousePayload()
                    if ld_read_mouse(plainBuf.advanced(by: 5 + i * Int(LD_MOUSE_PAYLOAD_SIZE)), Int(LD_MOUSE_PAYLOAD_SIZE), &ev) {
                        list.append(ev)
                    }
                }
                if !list.isEmpty {
                    onInputMouse?(seq, list)
                }

            case LDUdpInputKey:
                // Format: [4B seq][1B count (1..2)][count * 12B LDKeyPayload]
                let plen = Int(hdr.payloadLen)
                guard plen >= 5 else { break }
                let seq = ld_get_u32(plainBuf)
                let count = min(2, Int(plainBuf[4]))
                guard count > 0, plen >= 5 + count * Int(LD_KEY_PAYLOAD_SIZE) else { break }
                var list: [LDKeyPayload] = []
                list.reserveCapacity(count)
                for i in 0..<count {
                    var ev = LDKeyPayload()
                    if ld_read_key(plainBuf.advanced(by: 5 + i * Int(LD_KEY_PAYLOAD_SIZE)), Int(LD_KEY_PAYLOAD_SIZE), &ev) {
                        list.append(ev)
                    }
                }
                if !list.isEmpty {
                    onInputKey?(seq, list)
                }

            default:
                break
            }
        }
    }

    @discardableResult
    private func sendDatagramBuffer(
        _ buf: UnsafePointer<UInt8>,
        to addr: inout sockaddr_storage,
        addrLen: socklen_t,
        len: Int,
        trackFailures: Bool = true
    ) -> Bool {
        stateLock.lock()
        let curFd = fd
        stateLock.unlock()
        guard curFd >= 0, len > 0 else { return false }

        for attempt in 0..<4 {
            let sent = withUnsafePointer(to: &addr) { ptr -> ssize_t in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.sendto(curFd, buf, len, 0, sa, addrLen)
                }
            }
            if sent == len {
                if trackFailures {
                    stateLock.lock()
                    sendErrorStreak = 0
                    sendErrorWindowStartNs = 0
                    stateLock.unlock()
                }
                return true
            }
            let err = errno
            if err == ENOBUFS || err == EAGAIN || err == EWOULDBLOCK {
                if attempt < 3 {
                    usleep(20)
                    continue
                }
                return false
            }
            if trackFailures {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                var notifyLost = false
                stateLock.lock()
                if sendErrorStreak == 0 {
                    sendErrorWindowStartNs = nowNs
                }
                sendErrorStreak += 1
                let streak = sendErrorStreak
                let windowNs = nowNs >= sendErrorWindowStartNs ? (nowNs - sendErrorWindowStartNs) : 0
                if streak >= 64 && windowNs >= 1_500_000_000 && transportActive {
                    transportActive = false
                    notifyLost = true
                }
                stateLock.unlock()
                if streak == 1 || streak % 50 == 0 {
                    HostLog.error("HostUDPSocket sendto failed errno=\(err) streak=\(streak)")
                }
                if notifyLost {
                    onTransportLost?()
                }
            }
            return false
        }
        return false
    }

    @discardableResult
    private func sendToActivePeer(header: inout LDUdpHeader, payload: UnsafePointer<UInt8>?) -> Bool {
        var targetAddr = sockaddr_storage()
        var targetLen: socklen_t = 0
        var outLen: Int = 0
        stateLock.lock()
        guard hasPeer, transportActive, cryptoCtx.initialized, sessionId != 0, header.sessionId == sessionId else {
            stateLock.unlock()
            return false
        }
        targetAddr = peerAddr
        targetLen = peerAddrLen
        let ok = ld_udp_seal_packet_ctx(&cryptoCtx, &header, payload, sendScratch, Int(LD_UDP_MAX_PACKET), &outLen)
        stateLock.unlock()
        guard ok else { return false }
        return sendDatagramBuffer(sendScratch, to: &targetAddr, addrLen: targetLen, len: outLen, trackFailures: true)
    }

    func sendVideoFrame(frameData: Data, isKey: Bool, tsMs: UInt32, videoConfig: Data?, completion: @escaping (Bool) -> Void) {
        _ = _markQueueOnce
        udpSendQueue.async { [weak self] in
            guard let self = self else { completion(false); return }
            let ok = self.sendFragmentedOnQueue(
                data: frameData,
                packetType: UInt8(LDUdpVideoChunk.rawValue),
                isKey: isKey,
                tsMs: tsMs,
                withFec: true,
                videoConfig: isKey ? videoConfig : nil,
                isTile: false
            )
            completion(ok)
        }
    }

    func sendDirtyTile(tileData: Data, isRefinement: Bool, tsMs: UInt32, completion: @escaping (Bool) -> Void) {
        _ = _markQueueOnce
        udpSendQueue.async { [weak self] in
            guard let self = self else { completion(false); return }
            let ok = self.sendFragmentedOnQueue(
                data: tileData,
                packetType: UInt8(LDUdpDirtyTileChunk.rawValue),
                isKey: isRefinement,
                tsMs: tsMs,
                withFec: false,
                videoConfig: nil,
                isTile: true
            )
            completion(ok)
        }
    }

    func sendAudioAAC(seq: UInt16, aacData: Data, tsMs: UInt32, completion: @escaping (Bool) -> Void) {
        _ = _markQueueOnce
        udpSendQueue.async { [weak self] in
            guard let self = self else { completion(false); return }
            self.stateLock.lock()
            let sid = self.sessionId
            let curGen = self.sessionGen
            let active = self.hasPeer && self.transportActive && self.cryptoCtx.initialized
            self.stateLock.unlock()
            guard active, sid != 0 else {
                completion(false)
                return
            }
            self.syncSendGenOnSendQueue(curGen)
            let totalLen = 2 + aacData.count
            guard totalLen <= Int(LD_UDP_MAX_CHUNK) else { completion(false); return }

            // [2B seq][aacData] -> pack in fecScratch temporarily to avoid allocation;
            // use monotonic 32-bit audioPacketSeq for hdr.frameId to prevent AES-CTR IV reuse.
            self.audioPacketSeq &+= 1
            if self.audioPacketSeq == 0 { self.audioPacketSeq = 1 }
            ld_put_u16(self.fecScratch, seq)
            aacData.withUnsafeBytes { raw in
                if let ptr = raw.bindMemory(to: UInt8.self).baseAddress {
                    memcpy(self.fecScratch.advanced(by: 2), ptr, aacData.count)
                }
            }
            var hdr = LDUdpHeader()
            hdr.type = UInt8(LDUdpAudioAAC.rawValue)
            hdr.flags = 0
            hdr.sessionId = sid
            hdr.frameId = self.audioPacketSeq
            hdr.shardIdx = 0
            hdr.shardCount = 1
            hdr.timestampMs = tsMs
            hdr.payloadLen = UInt16(totalLen)
            hdr.origLen = UInt16(totalLen)
            let ok = self.sendToActivePeer(header: &hdr, payload: self.fecScratch)
            completion(ok)
        }
    }

    func sendCursorId(cursorId: UInt32, visible: Bool) {
        _ = _markQueueOnce
        udpSendQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let sid = self.sessionId
            let curGen = self.sessionGen
            let active = self.hasPeer && self.transportActive && self.cryptoCtx.initialized
            self.stateLock.unlock()
            guard active, sid != 0 else { return }
            self.syncSendGenOnSendQueue(curGen)
            self.cursorPacketSeq &+= 1
            if self.cursorPacketSeq == 0 { self.cursorPacketSeq = 1 }

            ld_put_u32(self.fecScratch, cursorId)
            self.fecScratch[4] = visible ? 1 : 0
            var hdr = LDUdpHeader()
            hdr.type = UInt8(LDUdpCursorId.rawValue)
            hdr.flags = visible ? 1 : 0
            hdr.sessionId = sid
            hdr.frameId = self.cursorPacketSeq
            hdr.shardIdx = 0
            hdr.shardCount = 1
            hdr.timestampMs = 0
            hdr.payloadLen = 5
            hdr.origLen = 5
            _ = self.sendToActivePeer(header: &hdr, payload: self.fecScratch)
        }
    }

    private func sendFragmentedOnQueue(
        data: Data,
        packetType: UInt8,
        isKey: Bool,
        tsMs: UInt32,
        withFec: Bool,
        videoConfig: Data?,
        isTile: Bool
    ) -> Bool {
        stateLock.lock()
        let sid = sessionId
        let curGen = sessionGen
        let ready = hasPeer && transportActive && cryptoCtx.initialized && sid != 0
        stateLock.unlock()
        guard ready else { return false }
        syncSendGenOnSendQueue(curGen)

        let maxChunk = Int(LD_UDP_MAX_CHUNK)
        let chunkCount = max(1, (data.count + maxChunk - 1) / maxChunk)
        guard chunkCount <= Int(LD_UDP_MAX_CHUNKS) else { return false }

        let frameId: UInt32
        if isTile {
            tileFrameSeq &+= 1
            if tileFrameSeq == 0 { tileFrameSeq = 1 }
            frameId = tileFrameSeq
        } else {
            videoFrameSeq &+= 1
            if videoFrameSeq == 0 { videoFrameSeq = 1 }
            frameId = videoFrameSeq
        }

        if let cfgData = videoConfig, cfgData.count > 0, cfgData.count <= maxChunk {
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
            _ = cfgData.withUnsafeBytes { raw -> Bool in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
                return sendToActivePeer(header: &cfgHdr, payload: ptr)
            }
        }

        var sentAttempted = false
        var failedShards = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                return
            }
            sentAttempted = true
            let groupSize = Int(LD_UDP_FEC_GROUP)
            let numGroups = (chunkCount + groupSize - 1) / groupSize
            let interleaveStride = (numGroups >= 4) ? 4 : ((numGroups >= 2) ? 2 : 1)

            // Deadline-compensated burst pacing with a hard per-frame ceiling so OS timer jitter
            // under heavy host load cannot stretch a single app-switch frame across >16.6ms.
            let frameStartNs = DispatchTime.now().uptimeNanoseconds
            let paceEnabled = (chunkCount > 32)
            let burstPkts = 16
            let burstIntervalNs: UInt64 = 160_000 // 160us per 16 packets (~22KB)
            let maxTotalPaceNs: UInt64 = isKey ? 5_000_000 : 3_500_000
            var pktsSentInFrame = 0
            let paceIfNeeded = {
                pktsSentInFrame += 1
                guard paceEnabled, (pktsSentInFrame % burstPkts) == 0 else { return }
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let elapsedNs = nowNs >= frameStartNs ? (nowNs - frameStartNs) : maxTotalPaceNs
                if elapsedNs >= maxTotalPaceNs { return }
                let burstIdx = UInt64(pktsSentInFrame / burstPkts)
                let targetNs = min(maxTotalPaceNs, burstIdx * burstIntervalNs)
                if targetNs > elapsedNs {
                    let sleepUs = UInt32((targetNs - elapsedNs) / 1000)
                    if sleepUs >= 40 {
                        usleep(min(sleepUs, 500))
                    }
                }
            }

            var gBlock = 0
            while gBlock < numGroups {
                let batchGroups = min(interleaveStride, numGroups - gBlock)
                // Send data shards round-robin across up to 4 FEC groups so a 2-4 packet Wi-Fi
                // burst drop hits at most 1 shard per group and is 100% recovered by XOR-FEC.
                for offsetInGroup in 0..<groupSize {
                    for k in 0..<batchGroups {
                        let i = (gBlock + k) * groupSize + offsetInGroup
                        if i >= chunkCount { continue }
                        let offset = i * maxChunk
                        let shardLen = min(maxChunk, data.count - offset)
                        var hdr = LDUdpHeader()
                        hdr.type = packetType
                        hdr.flags = isKey ? 1 : 0
                        hdr.sessionId = sid
                        hdr.frameId = frameId
                        hdr.shardIdx = UInt16(i)
                        hdr.shardCount = UInt16(chunkCount)
                        hdr.timestampMs = tsMs
                        hdr.payloadLen = UInt16(shardLen)
                        hdr.origLen = UInt16(shardLen)
                        if !sendToActivePeer(header: &hdr, payload: shardLen > 0 ? base.advanced(by: offset) : nil) {
                            failedShards += 1
                        }
                        paceIfNeeded()
                    }
                }

                if withFec {
                    for k in 0..<batchGroups {
                        let gStart = (gBlock + k) * groupSize
                        let gLen = min(groupSize, chunkCount - gStart)
                        var maxLen = 0
                        for j in 0..<gLen {
                            let sOff = (gStart + j) * maxChunk
                            let sLen = min(maxChunk, data.count - sOff)
                            if sLen > maxLen { maxLen = sLen }
                        }
                        if maxLen > 0 {
                            memset(fecScratch, 0, maxLen)
                            var xorLen: UInt16 = 0
                            for j in 0..<gLen {
                                let sOff = (gStart + j) * maxChunk
                                let sLen = min(maxChunk, data.count - sOff)
                                xorLen ^= UInt16(sLen)
                                ld_xor_bytes(fecScratch, base.advanced(by: sOff), sLen)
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
                            _ = sendToActivePeer(header: &fecHdr, payload: fecScratch)
                            paceIfNeeded()
                        }
                    }
                }
                gBlock += batchGroups
            }
        }
        stateLock.lock()
        let stillActive = transportActive && (sessionId == sid)
        stateLock.unlock()
        let tooManyFailed = (chunkCount <= 4) ? (failedShards > 0) : (failedShards * 4 > chunkCount)
        return sentAttempted && stillActive && !tooManyFailed
    }
}
