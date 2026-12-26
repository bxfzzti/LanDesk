import Foundation
import Network
import CryptoKit

final class LanShareServer {
    private static let maxConcurrentConnections = 8
    private static let maxRequestHeaderBytes = 8192

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.landesk.share.http")
    private var activeConnections: Int = 0
    private(set) var isRunning: Bool = false
    private(set) var actualPort: UInt16 = UInt16(LD_SHARE_PORT)

    private func locateClientZip() -> URL? {
        let fileName = "LanDeskClient-macOS11+-Universal.zip"
        if let resURL = Bundle.main.resourceURL?.appendingPathComponent(fileName),
           FileManager.default.fileExists(atPath: resURL.path) {
            return resURL
        }
        let exeDir = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).deletingLastPathComponent()
        let candidates = [
            exeDir.appendingPathComponent(fileName),
            exeDir.deletingLastPathComponent().appendingPathComponent("Resources/\(fileName)"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("dist/\(fileName)"),
            exeDir.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("dist/\(fileName)")
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func sha256Hex(of fileURL: URL) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            let chunk = (try? fh.read(upToCount: 65536)) ?? nil
            guard let data = chunk, !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func sanitizeHostHeader(_ raw: String) -> String {
        let fallback = "\(HostConfig.localIPv4Addresses().first ?? "127.0.0.1"):\(self.actualPort)"
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 128 else { return fallback }
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 48 && v <= 57) || // 0-9
                     (v >= 65 && v <= 90) || // A-Z
                     (v >= 97 && v <= 122) || // a-z
                     v == 46 || v == 45 || v == 58 || v == 91 || v == 93 // . - : [ ]
            if !ok { return fallback }
        }
        return trimmed
    }

    @discardableResult
    func start() throws -> String {
        let (_, url) = try startOnPort(UInt16(LD_SHARE_PORT))
        return url
    }

    func startOnPort(_ portVal: UInt16) throws -> (port: UInt16, url: String) {
        stop()
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let nwPort: NWEndpoint.Port = (portVal == 0) ? .any : (NWEndpoint.Port(rawValue: portVal) ?? 47891)
        let l = try NWListener(using: params, on: nwPort)

        let readySem = DispatchSemaphore(value: 0)
        var resolvedPort: UInt16 = portVal

        l.stateUpdateHandler = { [weak self] st in
            switch st {
            case .ready:
                resolvedPort = l.port?.rawValue ?? portVal
                self?.actualPort = resolvedPort
                self?.isRunning = true
                readySem.signal()
            case .failed, .cancelled:
                self?.isRunning = false
                readySem.signal()
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            self?.handleHTTPConnection(conn)
        }
        l.start(queue: queue)
        listener = l
        _ = readySem.wait(timeout: .now() + 2.0)

        let ip = HostConfig.localIPv4Addresses().first ?? "127.0.0.1"
        return (resolvedPort, "http://\(ip):\(resolvedPort)")
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    private func handleHTTPConnection(_ conn: NWConnection) {
        if activeConnections >= Self.maxConcurrentConnections {
            conn.cancel()
            return
        }
        activeConnections += 1
        var released = false
        let releaseConn: () -> Void = { [weak self] in
            if !released {
                released = true
                conn.cancel()
                if let self = self, self.activeConnections > 0 {
                    self.activeConnections -= 1
                }
            }
        }

        let timeoutWork = DispatchWorkItem {
            releaseConn()
        }
        queue.asyncAfter(deadline: .now() + 8.0, execute: timeoutWork)

        conn.start(queue: queue)
        var requestBuf = Data()
        func readHeaders() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
                guard let self = self, !released else {
                    timeoutWork.cancel()
                    releaseConn()
                    return
                }
                if let data = data, !data.isEmpty {
                    requestBuf.append(data)
                }
                let headerEnd = Data("\r\n\r\n".utf8)
                let hasEnd = requestBuf.range(of: headerEnd) != nil
                if !hasEnd && !isComplete && error == nil && requestBuf.count < Self.maxRequestHeaderBytes {
                    readHeaders()
                    return
                }
                timeoutWork.cancel()
                guard requestBuf.count <= Self.maxRequestHeaderBytes else {
                    self.sendPlainResponse(conn, status: "431 Request Header Fields Too Large", body: "Header Too Large", onDone: releaseConn)
                    return
                }
                let reqText = String(data: requestBuf, encoding: .utf8) ?? ""
                let firstLine = reqText.components(separatedBy: "\r\n").first ?? ""
                let parts = firstLine.split(separator: " ")
                let rawPath = parts.count >= 2 ? String(parts[1]) : "/"
                let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"

                var rawHostHeader = ""
                for line in reqText.components(separatedBy: "\r\n") {
                    if line.lowercased().hasPrefix("host:") {
                        rawHostHeader = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        break
                    }
                }
                let hostHeader = self.sanitizeHostHeader(rawHostHeader)

                if path == "/LanDeskClient.zip" || path == "/LanDeskClient-macOS11+-Universal.zip" {
                    self.sendZipResponse(conn, onDone: releaseConn)
                } else if path == "/update.sh" {
                    self.sendUpdateScriptResponse(conn, hostHeader: hostHeader, onDone: releaseConn)
                } else if path == "/" || path == "/index.html" {
                    self.sendIndexResponse(conn, hostHeader: hostHeader, onDone: releaseConn)
                } else {
                    self.sendPlainResponse(conn, status: "404 Not Found", body: "Not Found", onDone: releaseConn)
                }
            }
        }
        readHeaders()
    }

    private func sendUpdateScriptResponse(_ conn: NWConnection, hostHeader: String, onDone: @escaping () -> Void) {
        let baseURL = "http://\(hostHeader)"
        let shaLine: String
        if let zipURL = locateClientZip(), let sha = Self.sha256Hex(of: zipURL) {
            shaLine = """
            EXPECTED_SHA="\(sha)"
            ACTUAL_SHA="$(shasum -a 256 "$TMP_DIR/LanDeskClient.zip" | awk '{print $1}')"
            if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
              echo "✗ 下载校验失败 (SHA-256 不匹配)" >&2
              exit 1
            fi
            """
        } else {
            shaLine = ""
        }
        let script = """
        #!/bin/bash
        set -euo pipefail
        echo "正在从 \(baseURL) 下载最新版 LanDeskClient..."
        TMP_DIR="$(mktemp -d)"
        trap 'rm -rf "$TMP_DIR"' EXIT
        curl -fSL "\(baseURL)/LanDeskClient.zip" -o "$TMP_DIR/LanDeskClient.zip"
        \(shaLine)
        ditto -xk "$TMP_DIR/LanDeskClient.zip" "$TMP_DIR"
        pkill -TERM -x LanDeskClient 2>/dev/null || true
        sleep 0.5
        rm -rf /Applications/LanDeskClient.app
        cp -R "$TMP_DIR/LanDeskClient.app" /Applications/LanDeskClient.app
        xattr -cr /Applications/LanDeskClient.app
        echo "✓ 已更新 /Applications/LanDeskClient.app，正在启动..."
        open /Applications/LanDeskClient.app
        """
        sendPlainResponse(conn, status: "200 OK", contentType: "text/plain; charset=utf-8", body: script, onDone: onDone)
    }

    private func sendZipResponse(_ conn: NWConnection, onDone: @escaping () -> Void) {
        guard let zipURL = locateClientZip(),
              let attrs = try? FileManager.default.attributesOfItem(atPath: zipURL.path),
              let fileSize = (attrs[.size] as? NSNumber)?.intValue,
              fileSize > 0,
              let fh = try? FileHandle(forReadingFrom: zipURL) else {
            sendPlainResponse(
                conn,
                status: "404 Not Found",
                body: "Client zip not bundled. Download from https://desk.dayai.vip",
                onDone: onDone
            )
            return
        }
        let header = "HTTP/1.1 200 OK\r\n" +
            "Content-Type: application/zip\r\n" +
            "Content-Disposition: attachment; filename=\"LanDeskClient-macOS11+-Universal.zip\"\r\n" +
            "Content-Length: \(fileSize)\r\n" +
            "Connection: close\r\n\r\n"

        func streamNextChunk() {
            let chunk = (try? fh.read(upToCount: 262144)) ?? nil
            guard let data = chunk, !data.isEmpty else {
                try? fh.close()
                onDone()
                return
            }
            conn.send(content: data, completion: .contentProcessed { err in
                if err != nil {
                    try? fh.close()
                    onDone()
                    return
                }
                streamNextChunk()
            })
        }

        conn.send(content: Data(header.utf8), completion: .contentProcessed { err in
            if err != nil {
                try? fh.close()
                onDone()
                return
            }
            streamNextChunk()
        })
    }

    private func sendIndexResponse(_ conn: NWConnection, hostHeader: String, onDone: @escaping () -> Void) {
        let hostName = ProcessInfo.processInfo.hostName
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let zipURL = locateClientZip()
        let sizeMB: String
        if let u = zipURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: u.path),
           let sz = attrs[.size] as? NSNumber {
            sizeMB = String(format: "%.1f MB", sz.doubleValue / (1024.0 * 1024.0))
        } else {
            sizeMB = "未内置离线包（请访问 desk.dayai.vip）"
        }
        let oneLine = "curl -fsSL http://\(hostHeader)/update.sh | bash"
        let html = """
        <!doctype html>
        <html lang="zh-CN">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width,initial-scale=1">
          <title>下载 LanDesk Client · \(hostName)</title>
          <style>
            body{margin:0;background:#f5f5f7;color:#1d1d1f;font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text","PingFang SC",sans-serif;display:flex;align-items:center;justify-content:center;min-height:100vh;padding:24px;}
            .card{max-width:540px;width:100%;background:#fff;border-radius:20px;padding:34px 32px;box-shadow:0 16px 48px rgba(0,0,0,.08);}
            .badge{display:inline-block;padding:4px 10px;border-radius:99px;background:#eef5ff;color:#0071e3;font-size:12px;font-weight:600;}
            h1{margin:14px 0 8px;font-size:26px;letter-spacing:-0.02em;}
            p{color:#6e6e73;font-size:14px;line-height:1.6;}
            .btn{display:block;text-align:center;margin:22px 0 16px;padding:14px 20px;border-radius:12px;background:#0071e3;color:#fff;text-decoration:none;font-weight:600;font-size:15px;}
            .btn:hover{background:#0077ed;}
            .meta{background:#f5f5f7;border-radius:12px;padding:14px 16px;font-size:13px;line-height:1.7;color:#3a3a3c;}
            code{display:block;margin-top:8px;padding:10px 12px;background:#1d1d1f;color:#86efac;border-radius:8px;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px;overflow-x:auto;}
          </style>
        </head>
        <body>
          <div class="card">
            <span class="badge">LanDesk 局域网快传下载</span>
            <h1>LanDesk Client (macOS 11+)</h1>
            <p>来自被控端 <strong>\(hostName)</strong> · Universal（同时兼容 Intel 老款 Mac 与 Apple Silicon）。</p>
            <a class="btn" href="/LanDeskClient.zip">立即下载客户端（\(sizeMB)）</a>
            <div class="meta">
              <div><strong>主控端终端一键自动安装 / 升级（推荐，免手动解压与修复）：</strong><code>\(oneLine)</code></div>
              <div style="margin-top:12px;"><strong>配对码提示：</strong>请在被控端 Mac 顶部菜单栏 LanDesk 图标中查看 6 位配对码（为安全起见，网页端不再明文展示）。</div>
            </div>
          </div>
        </body>
        </html>
        """
        let body = Data(html.utf8)
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in
            onDone()
        })
    }

    private func sendPlainResponse(_ conn: NWConnection, status: String, contentType: String = "text/plain; charset=utf-8", body: String, onDone: @escaping () -> Void) {
        let data = Data(body.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(data)
        conn.send(content: payload, completion: .contentProcessed { _ in
            onDone()
        })
    }
}
