import Foundation
import CryptoKit

final class FileReceiver {
    private struct ActiveTransfer {
        let id: String
        let fileName: String
        let tempURL: URL
        let destURL: URL
        let handle: FileHandle
        var expectedSize: UInt64
        var expectedSha256: String
        var receivedBytes: UInt64
        var hasher: SHA256
    }

    private var active: [String: ActiveTransfer] = [:]
    private let queue = DispatchQueue(label: "com.landesk.filereceiver")
    var onTransferFinished: ((String, URL) -> Void)?

    func handleBegin(_ jsonData: Data) -> (id: String, ok: Bool, error: String?) {
        guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let id = obj["id"] as? String,
              let rawName = obj["name"] as? String else {
            return ("", false, "无效文件头")
        }
        let expectedSize = (obj["size"] as? NSNumber)?.uint64Value ?? 0
        let expectedSha = (obj["sha256"] as? String ?? "").lowercased()

        let sanitized = URL(fileURLWithPath: rawName).lastPathComponent.replacingOccurrences(of: "/", with: "_")
        let safeName = sanitized.isEmpty ? "file.bin" : sanitized
        let dir = HostConfig.shared.transfersDirectory
        let destURL = uniqueDestinationURL(in: dir, fileName: safeName)
        let tempURL = dir.appendingPathComponent(".\(id).part")

        return queue.sync {
            do {
                if FileManager.default.fileExists(atPath: tempURL.path) {
                    try? FileManager.default.removeItem(at: tempURL)
                }
                FileManager.default.createFile(atPath: tempURL.path, contents: nil)
                let handle = try FileHandle(forWritingTo: tempURL)
                active[id] = ActiveTransfer(
                    id: id,
                    fileName: destURL.lastPathComponent,
                    tempURL: tempURL,
                    destURL: destURL,
                    handle: handle,
                    expectedSize: expectedSize,
                    expectedSha256: expectedSha,
                    receivedBytes: 0,
                    hasher: SHA256()
                )
                return (id, true, nil)
            } catch {
                return (id, false, error.localizedDescription)
            }
        }
    }

    func handleChunk(_ payload: Data) {
        // Payload format: [36B transferId ASCII padded] or [1B idLen][idBytes][chunkBytes]
        guard payload.count >= 2 else { return }
        let idLen = Int(payload[0])
        guard payload.count >= 1 + idLen else { return }
        guard let id = String(data: payload[1..<(1 + idLen)], encoding: .utf8) else { return }
        let chunk = payload.subdata(in: (1 + idLen)..<payload.count)

        queue.async {
            guard var t = self.active[id] else { return }
            do {
                try t.handle.write(contentsOf: chunk)
                t.hasher.update(data: chunk)
                t.receivedBytes += UInt64(chunk.count)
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
              let id = obj["id"] as? String else {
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
            do {
                try FileManager.default.moveItem(at: t.tempURL, to: t.destURL)
                DispatchQueue.main.async {
                    self.onTransferFinished?(t.fileName, t.destURL)
                }
                completion([
                    "id": id,
                    "ok": true,
                    "savedName": t.fileName,
                    "savedPath": t.destURL.path,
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
