import Foundation
import CryptoKit
import Darwin

final class FileReceiver {
    private static let maxConcurrentTransfers = 8
    private static let maxTransferBytes: UInt64 = 10 * 1024 * 1024 * 1024 // 10 GB

    private struct ActiveTransfer {
        let id: String
        let safeFileName: String
        let dirURL: URL
        let tempURL: URL
        let handle: FileHandle
        var expectedSize: UInt64
        var expectedSha256: String
        var receivedBytes: UInt64
        var hasher: SHA256
    }

    private var active: [String: ActiveTransfer] = [:]
    private let queue = DispatchQueue(label: "com.landesk.filereceiver")
    var onTransferFinished: ((String, URL) -> Void)?

    private static func isValidTransferID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        for scalar in id.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 48 && v <= 57) || // 0-9
                     (v >= 65 && v <= 90) || // A-Z
                     (v >= 97 && v <= 122) || // a-z
                     v == 45 || v == 95      // - _
            if !ok { return false }
        }
        return true
    }

    private static func sanitizeFileName(_ rawName: String) -> String {
        let base = URL(fileURLWithPath: rawName).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty || base == "." || base == ".." {
            return "file.bin"
        }
        return base
    }

    private static func isURL(_ url: URL, containedIn dir: URL) -> Bool {
        let canonDir = dir.standardizedFileURL.resolvingSymlinksInPath().path
        let canonTarget = url.standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = canonDir.hasSuffix("/") ? canonDir : (canonDir + "/")
        return canonTarget.hasPrefix(prefix)
    }

    func handleBegin(_ jsonData: Data) -> (id: String, ok: Bool, error: String?) {
        guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let id = obj["id"] as? String,
              let rawName = obj["name"] as? String else {
            return ("", false, "无效文件头")
        }
        guard Self.isValidTransferID(id) else {
            return ("", false, "无效传输标识")
        }
        let expectedSize = (obj["size"] as? NSNumber)?.uint64Value ?? 0
        guard expectedSize <= Self.maxTransferBytes else {
            return (id, false, "文件超过大小上限")
        }
        let expectedSha = (obj["sha256"] as? String ?? "").lowercased()
        let safeName = Self.sanitizeFileName(rawName)
        let dir = HostConfig.shared.transfersDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let tempURL = dir.appendingPathComponent(".\(id).part")
        guard Self.isURL(tempURL, containedIn: dir) else {
            return (id, false, "非法临时文件路径")
        }

        return queue.sync {
            if self.active[id] != nil {
                return (id, false, "传输会话已存在")
            }
            if self.active.count >= Self.maxConcurrentTransfers {
                return (id, false, "并发传输数量已达上限")
            }
            // Remove any stale unowned .part file only after verifying path containment
            if FileManager.default.fileExists(atPath: tempURL.path) {
                try? FileManager.default.removeItem(at: tempURL)
            }
            let fd = Darwin.open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, S_IRUSR | S_IWUSR)
            guard fd >= 0 else {
                let err = String(cString: strerror(errno))
                return (id, false, err)
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            active[id] = ActiveTransfer(
                id: id,
                safeFileName: safeName,
                dirURL: dir,
                tempURL: tempURL,
                handle: handle,
                expectedSize: expectedSize,
                expectedSha256: expectedSha,
                receivedBytes: 0,
                hasher: SHA256()
            )
            return (id, true, nil)
        }
    }

    func handleChunk(_ payload: Data) {
        // Payload format: [1B idLen][idBytes][chunkBytes]
        guard payload.count >= 2 else { return }
        let idLen = Int(payload[0])
        guard idLen > 0, idLen <= 64, payload.count >= 1 + idLen else { return }
        guard let id = String(data: payload[1..<(1 + idLen)], encoding: .utf8),
              Self.isValidTransferID(id) else { return }
        let chunk = payload.subdata(in: (1 + idLen)..<payload.count)

        queue.async {
            guard var t = self.active[id] else { return }
            let nextTotal = t.receivedBytes.addingReportingOverflow(UInt64(chunk.count))
            if nextTotal.overflow || nextTotal.partialValue > t.expectedSize {
                try? t.handle.close()
                try? FileManager.default.removeItem(at: t.tempURL)
                self.active.removeValue(forKey: id)
                return
            }
            do {
                try t.handle.write(contentsOf: chunk)
                t.hasher.update(data: chunk)
                t.receivedBytes = nextTotal.partialValue
                self.active[id] = t
            } catch {
                try? t.handle.close()
                try? FileManager.default.removeItem(at: t.tempURL)
                self.active.removeValue(forKey: id)
            }
        }
    }

    func handleEnd(_ jsonData: Data, completion: @escaping ([String: Any]) -> Void) {
        guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let id = obj["id"] as? String,
              Self.isValidTransferID(id) else {
            completion(["id": "", "ok": false, "error": "无效结束包"])
            return
        }

        queue.async {
            guard let t = self.active.removeValue(forKey: id) else {
                completion(["id": id, "ok": false, "error": "传输会话不存在"])
                return
            }
            try? t.handle.close()
            let actualSha = t.hasher.finalize().map { String(format: "%02x", $0) }.joined()
            if t.receivedBytes != t.expectedSize || (!t.expectedSha256.isEmpty && actualSha != t.expectedSha256) {
                try? FileManager.default.removeItem(at: t.tempURL)
                completion([
                    "id": id,
                    "ok": false,
                    "error": "校验失败 (\(t.receivedBytes)/\(t.expectedSize))"
                ])
                return
            }
            let destURL = self.uniqueDestinationURL(in: t.dirURL, fileName: t.safeFileName)
            guard Self.isURL(destURL, containedIn: t.dirURL) else {
                try? FileManager.default.removeItem(at: t.tempURL)
                completion(["id": id, "ok": false, "error": "非法目标路径"])
                return
            }
            do {
                try FileManager.default.moveItem(at: t.tempURL, to: destURL)
                let savedName = destURL.lastPathComponent
                DispatchQueue.main.async {
                    self.onTransferFinished?(savedName, destURL)
                }
                completion([
                    "id": id,
                    "ok": true,
                    "savedName": savedName,
                    "savedPath": destURL.path,
                    "bytes": t.receivedBytes
                ])
            } catch {
                try? FileManager.default.removeItem(at: t.tempURL)
                completion(["id": id, "ok": false, "error": error.localizedDescription])
            }
        }
    }

    func cancelAll() {
        queue.async {
            for (_, t) in self.active {
                try? t.handle.close()
                try? FileManager.default.removeItem(at: t.tempURL)
            }
            self.active.removeAll()
        }
    }

    private func uniqueDestinationURL(in dir: URL, fileName: String) -> URL {
        let base = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        let ext = URL(fileURLWithPath: fileName).pathExtension
        var candidate = dir.appendingPathComponent(fileName)
        var n = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let nextName = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            candidate = dir.appendingPathComponent(nextName)
            n += 1
        }
        return candidate
    }
}
