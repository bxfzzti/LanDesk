import Foundation
import Network

final class LanShareServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.landesk.share.http")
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
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self = self else {
                conn.cancel()
                return
            }
            let reqText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let firstLine = reqText.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : "/"

            var hostHeader = ""
            for line in reqText.components(separatedBy: "\r\n") {
                if line.lowercased().hasPrefix("host:") {
                    hostHeader = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    break
                }
            }
            if hostHeader.isEmpty {
                let ip = HostConfig.localIPv4Addresses().first ?? "127.0.0.1"
                hostHeader = "\(ip):\(self.actualPort)"
            }

            if path == "/LanDeskClient.zip" || path == "/LanDeskClient-macOS11+-Universal.zip" {
                self.sendZipResponse(conn)
            } else if path == "/update.sh" {
                self.sendUpdateScriptResponse(conn, hostHeader: hostHeader)
            } else if path == "/" || path == "/index.html" {
                self.sendIndexResponse(conn, hostHeader: hostHeader)
            } else {
                self.sendPlainResponse(conn, status: "404 Not Found", body: "Not Found")
            }
        }
    }

    private func sendUpdateScriptResponse(_ conn: NWConnection, hostHeader: String) {
        let baseURL = "http://\(hostHeader)"
        let script = """
        #!/bin/bash
        set -euo pipefail
        echo "正在从 \(baseURL) 下载最新版 LanDeskClient..."
        TMP_DIR="$(mktemp -d)"
        trap 'rm -rf "$TMP_DIR"' EXIT
        curl -fSL "\(baseURL)/LanDeskClient.zip" -o "$TMP_DIR/LanDeskClient.zip"
        ditto -xk "$TMP_DIR/LanDeskClient.zip" "$TMP_DIR"
        pkill -TERM -x LanDeskClient 2>/dev/null || true
        sleep 0.5
        rm -rf /Applications/LanDeskClient.app
        cp -R "$TMP_DIR/LanDeskClient.app" /Applications/LanDeskClient.app
        xattr -cr /Applications/LanDeskClient.app
        echo "✓ 已更新 /Applications/LanDeskClient.app，正在启动..."
        open /Applications/LanDeskClient.app
        """
        sendPlainResponse(conn, status: "200 OK", contentType: "text/plain; charset=utf-8", body: script)
    }

    private func sendZipResponse(_ conn: NWConnection) {
        guard let zipURL = locateClientZip(), let zipData = try? Data(contentsOf: zipURL) else {
            sendPlainResponse(
                conn,
                status: "404 Not Found",
                body: "Client zip not bundled. Download from https://desk.dayai.vip"
            )
            return
        }
        let header = "HTTP/1.1 200 OK\r\n" +
            "Content-Type: application/zip\r\n" +
            "Content-Disposition: attachment; filename=\"LanDeskClient-macOS11+-Universal.zip\"\r\n" +
            "Content-Length: \(zipData.count)\r\n" +
            "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(zipData)
        conn.send(content: payload, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func sendIndexResponse(_ conn: NWConnection, hostHeader: String) {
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
        let pin = HostConfig.shared.pin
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
              <div style="margin-top:12px;"><strong>当前主机配对码：</strong><code>\(pin)</code></div>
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
            conn.cancel()
        })
    }

    private func sendPlainResponse(_ conn: NWConnection, status: String, contentType: String = "text/plain; charset=utf-8", body: String) {
        let data = Data(body.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(data)
        conn.send(content: payload, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}
