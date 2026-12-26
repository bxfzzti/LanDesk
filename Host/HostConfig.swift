import Foundation
import Security

enum VirtualDisplayPreset: String, CaseIterable {
    case auto        = "auto"
    case mbp13       = "2560x1600"
    case mbp15       = "2880x1800"
    case compact1610 = "3360x2100"
    case qhd         = "2560x1440"
    case fhd         = "1920x1080"

    var label: String {
        switch self {
        case .auto:        return "自动匹配主控屏幕（推荐）"
        case .mbp13:       return "2560×1600 HiDPI (16:10)"
        case .mbp15:       return "2880×1800 HiDPI (16:10)"
        case .compact1610: return "1680×1050 HiDPI (16:10 紧凑文字)"
        case .qhd:         return "2560×1440 HiDPI (16:9)"
        case .fhd:         return "1920×1080 (16:9)"
        }
    }

    var width: Int {
        switch self {
        case .auto:        return 2560
        case .mbp13:       return 2560
        case .mbp15:       return 2880
        case .compact1610: return 3360
        case .qhd:         return 2560
        case .fhd:         return 1920
        }
    }

    var height: Int {
        switch self {
        case .auto:        return 1600
        case .mbp13:       return 1600
        case .mbp15:       return 1800
        case .compact1610: return 2100
        case .qhd:         return 1440
        case .fhd:         return 1080
        }
    }
}

final class HostConfig {
    static let shared = HostConfig()

    private let defaults = UserDefaults.standard
    private let plistName = "com.landesk.host.plist"

    private enum Key {
        static let pin = "ld.host.pin"
        static let requirePin = "ld.host.requirePin"
        static let allowApprovalPrompt = "ld.host.allowApprovalPrompt"
        static let trustedClients = "ld.host.trustedClients"
        static let port = "ld.host.port"
        static let fps = "ld.host.fps"
        static let bitrateMbps = "ld.host.bitrateMbps"
        static let audioEnabled = "ld.host.audioEnabled"
        static let virtualDisplayEnabled = "ld.host.virtualDisplayEnabled"
        static let virtualDisplayPreset = "ld.host.virtualDisplayPreset"
        static let clipboardEnabled = "ld.host.clipboardEnabled"
        static let showRemoteCursor = "ld.host.showRemoteCursor"
        static let maxCaptureWidth = "ld.host.maxCaptureWidth"
    }

    var pin: String {
        get {
            if let existing = defaults.string(forKey: Key.pin), existing.count == 6 {
                return existing
            }
            let generated = Self.generatePin()
            defaults.set(generated, forKey: Key.pin)
            return generated
        }
        set {
            defaults.set(newValue, forKey: Key.pin)
        }
    }

    var requirePin: Bool {
        get { defaults.object(forKey: Key.requirePin) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.requirePin) }
    }

    var allowApprovalPrompt: Bool {
        get { defaults.object(forKey: Key.allowApprovalPrompt) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.allowApprovalPrompt) }
    }

    private var trustedClientsMap: [String: [String: String]] {
        get { defaults.dictionary(forKey: Key.trustedClients) as? [String: [String: String]] ?? [:] }
        set { defaults.set(newValue, forKey: Key.trustedClients) }
    }

    var trustedClientCount: Int {
        trustedClientsMap.count
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        if ab.isEmpty { return true }
        return ab.withUnsafeBytes { ap in
            bb.withUnsafeBytes { bp in
                timingsafe_bcmp(ap.baseAddress!, bp.baseAddress!, ab.count) == 0
            }
        }
    }

    static func generateSecureHexToken(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        if SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes) == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
    }

    func isTrusted(clientId: String, token: String) -> Bool {
        guard !clientId.isEmpty, !token.isEmpty,
              let entry = trustedClientsMap[clientId],
              let expected = entry["token"] else {
            return false
        }
        return Self.constantTimeEquals(expected, token)
    }

    @discardableResult
    func addTrustedClient(id: String, name: String) -> String {
        let token = Self.generateSecureHexToken(byteCount: 32)
        var map = trustedClientsMap
        map[id] = [
            "name": name,
            "token": token,
            "addedAt": ISO8601DateFormatter().string(from: Date())
        ]
        trustedClientsMap = map
        return token
    }

    func clearTrustedClients() {
        defaults.removeObject(forKey: Key.trustedClients)
    }

    var port: UInt16 {
        get {
            let v = defaults.integer(forKey: Key.port)
            return (v > 0 && v <= 65535) ? UInt16(v) : UInt16(LD_DEFAULT_PORT)
        }
        set { defaults.set(Int(newValue), forKey: Key.port) }
    }

    var fps: Int {
        get {
            let v = defaults.integer(forKey: Key.fps)
            return (v == 30 || v == 60) ? v : 60
        }
        set { defaults.set(newValue, forKey: Key.fps) }
    }

    var bitrateMbps: Int {
        get {
            let v = defaults.integer(forKey: Key.bitrateMbps)
            return v > 0 ? v : 25
        }
        set { defaults.set(max(4, min(60, newValue)), forKey: Key.bitrateMbps) }
    }

    var audioEnabled: Bool {
        get { defaults.object(forKey: Key.audioEnabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.audioEnabled) }
    }

    var virtualDisplayEnabled: Bool {
        get { defaults.object(forKey: Key.virtualDisplayEnabled) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Key.virtualDisplayEnabled) }
    }

    var virtualDisplayPreset: VirtualDisplayPreset {
        get {
            if let raw = defaults.string(forKey: Key.virtualDisplayPreset),
               let p = VirtualDisplayPreset(rawValue: raw) {
                return p
            }
            return .auto
        }
        set { defaults.set(newValue.rawValue, forKey: Key.virtualDisplayPreset) }
    }

    var clipboardEnabled: Bool {
        get { defaults.object(forKey: Key.clipboardEnabled) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.clipboardEnabled) }
    }

    var showRemoteCursor: Bool {
        get { defaults.object(forKey: Key.showRemoteCursor) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Key.showRemoteCursor) }
    }

    var maxCaptureWidth: Int {
        get {
            let v = defaults.integer(forKey: Key.maxCaptureWidth)
            return (v == 1920 || v == 2560 || v == 2880 || v == 3840) ? v : 2560
        }
        set { defaults.set(newValue, forKey: Key.maxCaptureWidth) }
    }

    var transfersDirectory: URL {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
        let dir = downloads.appendingPathComponent("LanDesk Transfers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    func regeneratePin() -> String {
        let next = Self.generatePin()
        pin = next
        return next
    }

    private static func generatePin() -> String {
        String(format: "%06d", Int.random(in: 100000...999999))
    }

    // MARK: - LaunchAgent Auto-Start

    private var launchAgentURL: URL {
        let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
        return lib.appendingPathComponent("LaunchAgents", isDirectory: true).appendingPathComponent(plistName)
    }

    var autoLaunchEnabled: Bool {
        FileManager.default.fileExists(atPath: launchAgentURL.path)
    }

    func setAutoLaunch(_ enabled: Bool) throws {
        if enabled {
            let exe = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments[0]
            let dir = launchAgentURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": "com.landesk.host",
                "ProgramArguments": [exe],
                "LimitLoadToSessionType": ["Aqua"],
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: launchAgentURL)
        } else {
            if FileManager.default.fileExists(atPath: launchAgentURL.path) {
                try FileManager.default.removeItem(at: launchAgentURL)
            }
        }
    }

    static func localIPv4Addresses() -> [String] {
        var results: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return results }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: current.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if !results.contains(ip) {
                    results.append(ip)
                }
            }
        }
        return results
    }
}
