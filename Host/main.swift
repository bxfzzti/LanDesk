import AppKit

let args = CommandLine.arguments
if args.contains("--selftest") {
    var testPort: UInt16 = 0
    var testPin = "123456"
    if let idx = args.firstIndex(of: "--port"), idx + 1 < args.count, let p = UInt16(args[idx + 1]) {
        testPort = p
    }
    if let idx = args.firstIndex(of: "--pin"), idx + 1 < args.count {
        testPin = args[idx + 1]
    }
    let testServer = HostServer(selfTestMode: true, overridePort: testPort, overridePin: testPin)
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    termSrc.setEventHandler { testServer.stop(); exit(0) }
    termSrc.resume()
    let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    intSrc.setEventHandler { testServer.stop(); exit(0) }
    intSrc.resume()
    do {
        try testServer.start()
        RunLoop.main.run()
    } catch {
        fputs("SelfTest start failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
