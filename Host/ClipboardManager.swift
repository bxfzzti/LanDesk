import AppKit
import CryptoKit

final class ClipboardManager {
    private var timer: Timer?
    private var lastChangeCount: Int = 0
    private var lastDigestHex: String = ""
    private var _enabled: Bool = true
    var enabled: Bool {
        get {
            if Thread.isMainThread { return _enabled }
            return DispatchQueue.main.sync { _enabled }
        }
        set {
            DispatchQueue.main.async { [weak self] in
                self?._enabled = newValue
            }
        }
    }
    var shouldPoll: (() -> Bool)?
    var onLocalChange: ((UInt8, Data) -> Void)?

    func start() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.timer?.invalidate()
            self.timer = nil
            self.lastDigestHex = ""
            self.lastChangeCount = NSPasteboard.general.changeCount
            self.timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak mgr = self] _ in
                mgr?.poll()
            }
        }
    }

    func resetForNewSession() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.lastDigestHex = ""
            self.lastChangeCount = NSPasteboard.general.changeCount
        }
    }

    func stop() {
        DispatchQueue.main.async { [weak self] in
            self?.timer?.invalidate()
            self?.timer = nil
        }
    }

    func applyRemote(kind: UInt8, content: Data) {
        guard !content.isEmpty else { return }
        let digest = Self.sha256Hex(content, kind: kind)

        DispatchQueue.main.async { [weak self] in
            guard let self = self, self._enabled else { return }
            guard digest != self.lastDigestHex else { return }

            let pb = NSPasteboard.general
            if kind == UInt8(LDClipboardText.rawValue) {
                guard let str = String(data: content, encoding: .utf8) else { return }
                self.lastDigestHex = digest
                pb.clearContents()
                pb.setString(str, forType: .string)
                self.lastChangeCount = pb.changeCount
            } else if kind == UInt8(LDClipboardPNG.rawValue) {
                self.lastDigestHex = digest
                pb.clearContents()
                pb.setData(content, forType: .png)
                self.lastChangeCount = pb.changeCount
            }
        }
    }

    private func poll() {
        guard _enabled else { return }
        if let canPoll = shouldPoll, !canPoll() { return }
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
            return
        }

        // Unsupported pasteboard change (e.g. Finder file / TIFF): clear lastDigestHex
        // so copying the previous text again syncs properly.
        lastDigestHex = ""
    }

    private static func sha256Hex(_ data: Data, kind: UInt8) -> String {
        var hasher = SHA256()
        hasher.update(data: Data([kind]))
        hasher.update(data: data)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
