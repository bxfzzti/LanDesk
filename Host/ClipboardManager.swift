import AppKit
import CryptoKit

final class ClipboardManager {
    private var timer: Timer?
    private var lastChangeCount: Int = NSPasteboard.general.changeCount
    private var lastDigestHex: String = ""
    var enabled: Bool = true
    var onLocalChange: ((UInt8, Data) -> Void)?

    func start() {
        stop()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.lastChangeCount = NSPasteboard.general.changeCount
            self.timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak mgr = self] _ in
                mgr?.poll()
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func applyRemote(kind: UInt8, content: Data) {
        guard enabled, !content.isEmpty else { return }
        let digest = Self.sha256Hex(content, kind: kind)
        guard digest != lastDigestHex else { return }

        DispatchQueue.main.async {
            let pb = NSPasteboard.general
            self.lastDigestHex = digest
            pb.clearContents()
            if kind == UInt8(LDClipboardText.rawValue), let str = String(data: content, encoding: .utf8) {
                pb.setString(str, forType: .string)
            } else if kind == UInt8(LDClipboardPNG.rawValue) {
                pb.setData(content, forType: .png)
            }
            self.lastChangeCount = pb.changeCount
        }
    }

    private func poll() {
        guard enabled else { return }
        let pb = NSPasteboard.general
        let cc = pb.changeCount
        guard cc != lastChangeCount else { return }
        lastChangeCount = cc

        if let str = pb.string(forType: .string), let data = str.data(using: .utf8), !data.isEmpty, data.count <= 2 * 1024 * 1024 {
            let kind = UInt8(LDClipboardText.rawValue)
            let digest = Self.sha256Hex(data, kind: kind)
            if digest != lastDigestHex {
                lastDigestHex = digest
                onLocalChange?(kind, data)
            }
            return
        }

        if let png = pb.data(forType: .png), !png.isEmpty, png.count <= 10 * 1024 * 1024 {
            let kind = UInt8(LDClipboardPNG.rawValue)
            let digest = Self.sha256Hex(png, kind: kind)
            if digest != lastDigestHex {
                lastDigestHex = digest
                onLocalChange?(kind, png)
            }
        }
    }

    private static func sha256Hex(_ data: Data, kind: UInt8) -> String {
        var hasher = SHA256()
        hasher.update(data: Data([kind]))
        hasher.update(data: data)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
