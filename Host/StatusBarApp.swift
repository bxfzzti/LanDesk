import AppKit
import CoreGraphics

final class HostPopoverController: NSViewController {
    private let server: HostServer
    private let shareServer: LanShareServer
    private let config = HostConfig.shared

    private var statusBadge = NSTextField(labelWithString: "等待局域网连接...")
    private var ipLabel = NSTextField(labelWithString: "")
    private var pinLabel = NSTextField(labelWithString: "")
    private var screenPermLabel = NSTextField(labelWithString: "")
    private var axPermLabel = NSTextField(labelWithString: "")
    private var trustedLabel = NSTextField(labelWithString: "已信任设备：0 台")
    private var clearTrustedBtn: NSButton!
    private var shareStatusLabel = NSTextField(labelWithString: "关闭（开启后可供同 Wi-Fi 的 Mac 浏览器直接下载 Client）")
    private var copyShareURLBtn: NSButton!
    private var activeShareURL: String = ""
    private var transferLabel = NSTextField(labelWithString: "暂无文件传输")

    private var requirePinSwitch = NSSwitch()
    private var allowApprovalSwitch = NSSwitch()
    private var shareSwitch = NSSwitch()
    private var bitratePopup = NSPopUpButton()
    private var resPopup = NSPopUpButton()
    private var fpsSegmented = NSSegmentedControl(labels: ["30 fps", "60 fps"], trackingMode: .selectOne, target: nil, action: nil)
    private var audioSwitch = NSSwitch()
    private var vdSwitch = NSSwitch()
    private var vdPresetPopup = NSPopUpButton()
    private var clipboardSwitch = NSSwitch()
    private var autoLaunchSwitch = NSSwitch()

    private var permTimer: Timer?

    init(server: HostServer, shareServer: LanShareServer) {
        self.server = server
        self.shareServer = shareServer
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 372, height: 706))
        self.view = root

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        // Title header
        let title = NSTextField(labelWithString: "LanDesk Host · 局域网被控端")
        title.font = NSFont.systemFont(ofSize: 14, weight: .bold)
        statusBadge.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        statusBadge.textColor = .secondaryLabelColor
        stack.addArrangedSubview(title)
        stack.addArrangedSubview(statusBadge)
        stack.addArrangedSubview(makeSeparator())

        // Network & PIN box
        let netTitle = sectionLabel("局域网地址、配对码与信任授权")
        stack.addArrangedSubview(netTitle)

        ipLabel.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        ipLabel.textColor = .labelColor
        ipLabel.lineBreakMode = .byTruncatingTail
        stack.addArrangedSubview(ipLabel)

        let pinRow = NSStackView()
        pinRow.orientation = .horizontal
        pinRow.spacing = 8
        pinRow.alignment = .centerY
        pinLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 20, weight: .bold)
        let copyBtn = NSButton(title: "复制", target: self, action: #selector(copyPin))
        copyBtn.bezelStyle = .rounded
        let regenBtn = NSButton(title: "刷新", target: self, action: #selector(refreshPin))
        regenBtn.bezelStyle = .rounded
        pinRow.addArrangedSubview(pinLabel)
        pinRow.addArrangedSubview(NSView())
        pinRow.addArrangedSubview(copyBtn)
        pinRow.addArrangedSubview(regenBtn)
        stack.addArrangedSubview(pinRow)
        pinRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true

        stack.addArrangedSubview(makeSwitchRow("需要 6 位配对码连接", control: requirePinSwitch, action: #selector(toggleRequirePin)))
        stack.addArrangedSubview(makeSwitchRow("允许新设备弹窗审批（免输配对码）", control: allowApprovalSwitch, action: #selector(toggleAllowApproval)))

        let trustRow = NSStackView()
        trustRow.orientation = .horizontal
        trustRow.alignment = .centerY
        trustedLabel.font = NSFont.systemFont(ofSize: 12)
        trustedLabel.textColor = .secondaryLabelColor
        clearTrustedBtn = NSButton(title: "清空信任", target: self, action: #selector(clearTrustedDevices))
        clearTrustedBtn.bezelStyle = .rounded
        clearTrustedBtn.controlSize = .small
        trustRow.addArrangedSubview(trustedLabel)
        trustRow.addArrangedSubview(NSView())
        trustRow.addArrangedSubview(clearTrustedBtn)
        stack.addArrangedSubview(trustRow)
        trustRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true

        stack.addArrangedSubview(makeSeparator())

        // Permissions section
        stack.addArrangedSubview(sectionLabel("系统权限状态（首次使用各勾一次）"))
        stack.addArrangedSubview(makePermissionRow(title: "屏幕录制", statusLabel: screenPermLabel, action: #selector(requestScreenPerm)))
        stack.addArrangedSubview(makePermissionRow(title: "辅助功能（键鼠控制）", statusLabel: axPermLabel, action: #selector(requestAxPerm)))
        stack.addArrangedSubview(makeSeparator())

        // Stream & Feature controls
        stack.addArrangedSubview(sectionLabel("串流与高阶设置"))

        bitratePopup.addItems(withTitles: ["10 Mbps（清凉省电）", "15 Mbps（省流）", "25 Mbps（流畅）", "35 Mbps（文字锐利推荐）", "50 Mbps（无损内网）"])
        bitratePopup.target = self
        bitratePopup.action = #selector(changeBitrate)
        stack.addArrangedSubview(makeControlRow("H.264 码率", control: bitratePopup))

        resPopup.addItems(withTitles: ["1920 宽（极速60fps）", "2560 宽（Retina锐利）", "2880 宽（15寸高分）", "3840 宽（4K超清）"])
        resPopup.target = self
        resPopup.action = #selector(changeResolution)
        stack.addArrangedSubview(makeControlRow("画面采集上限", control: resPopup))

        fpsSegmented.target = self
        fpsSegmented.action = #selector(changeFps)
        stack.addArrangedSubview(makeControlRow("目标帧率", control: fpsSegmented))

        stack.addArrangedSubview(makeSwitchRow("传输 Mac 系统声音", control: audioSwitch, action: #selector(toggleAudio)))
        stack.addArrangedSubview(makeSwitchRow("启用自适应 Retina 虚拟屏", control: vdSwitch, action: #selector(toggleVD)))

        vdPresetPopup.addItems(withTitles: VirtualDisplayPreset.allCases.map { $0.label })
        vdPresetPopup.target = self
        vdPresetPopup.action = #selector(changeVDPreset)
        stack.addArrangedSubview(makeControlRow("虚拟屏预设", control: vdPresetPopup))

        stack.addArrangedSubview(makeSwitchRow("双向剪贴板同步", control: clipboardSwitch, action: #selector(toggleClipboard)))
        stack.addArrangedSubview(makeSwitchRow("开机自动启动 Host", control: autoLaunchSwitch, action: #selector(toggleAutoLaunch)))
        stack.addArrangedSubview(makeSeparator())

        // LAN Client Share
        stack.addArrangedSubview(makeSwitchRow("局域网共享客户端下载", control: shareSwitch, action: #selector(toggleLanShare)))
        let shareRow = NSStackView()
        shareRow.orientation = .horizontal
        shareRow.alignment = .centerY
        shareRow.spacing = 8
        shareStatusLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        shareStatusLabel.textColor = .secondaryLabelColor
        shareStatusLabel.lineBreakMode = .byTruncatingMiddle
        copyShareURLBtn = NSButton(title: "复制链接", target: self, action: #selector(copyShareURL))
        copyShareURLBtn.bezelStyle = .rounded
        copyShareURLBtn.controlSize = .small
        copyShareURLBtn.isHidden = true
        shareRow.addArrangedSubview(shareStatusLabel)
        shareRow.addArrangedSubview(NSView())
        shareRow.addArrangedSubview(copyShareURLBtn)
        stack.addArrangedSubview(shareRow)
        shareRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        stack.addArrangedSubview(makeSeparator())

        // Transfers & Footer
        transferLabel.font = NSFont.systemFont(ofSize: 11)
        transferLabel.textColor = .secondaryLabelColor
        transferLabel.lineBreakMode = .byTruncatingMiddle
        stack.addArrangedSubview(transferLabel)

        let footRow = NSStackView()
        footRow.orientation = .horizontal
        footRow.spacing = 8
        let openDirBtn = NSButton(title: "打开接收目录", target: self, action: #selector(openTransfersFolder))
        openDirBtn.bezelStyle = .rounded
        let quitBtn = NSButton(title: "退出 LanDesk Host", target: self, action: #selector(quitApp))
        quitBtn.bezelStyle = .rounded
        footRow.addArrangedSubview(openDirBtn)
        footRow.addArrangedSubview(NSView())
        footRow.addArrangedSubview(quitBtn)
        stack.addArrangedSubview(footRow)
        footRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true

        root.layoutSubtreeIfNeeded()
        let fittedH = max(560, ceil(stack.fittingSize.height))
        self.preferredContentSize = NSSize(width: 372, height: fittedH)
        root.frame = NSRect(x: 0, y: 0, width: 372, height: fittedH)

        refreshUI()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refreshUI()
        permTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refreshPermissions()
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        permTimer?.invalidate()
        permTimer = nil
    }

    func updateStatus(_ snap: HostServer.StatusSnapshot) {
        if let name = snap.clientName {
            statusBadge.stringValue = "🔒 已连接：\(name) · \(snap.activeFps) fps · \(snap.activeMbps) Mbps"
            statusBadge.textColor = .systemGreen
        } else if snap.listening {
            statusBadge.stringValue = "🔒 待命就绪（TLS 加密 · 端口 \(snap.actualPort)）"
            statusBadge.textColor = .systemBlue
        } else {
            statusBadge.stringValue = "○ 服务未启动"
            statusBadge.textColor = .systemRed
        }
        transferLabel.stringValue = snap.lastTransferMessage
        vdSwitch.state = config.virtualDisplayEnabled ? .on : .off
    }

    private func refreshUI() {
        let ips = HostConfig.localIPv4Addresses()
        let ipStr = ips.isEmpty ? "127.0.0.1" : ips.joined(separator: " / ")
        ipLabel.stringValue = "IP: \(ipStr)   端口: \(config.port)"
        pinLabel.stringValue = config.pin
        requirePinSwitch.state = config.requirePin ? .on : .off
        allowApprovalSwitch.state = config.allowApprovalPrompt ? .on : .off
        refreshTrustedCount()

        let mbpsIdx: Int
        switch config.bitrateMbps {
        case ...12: mbpsIdx = 0
        case 13...18: mbpsIdx = 1
        case 19...29: mbpsIdx = 2
        case 30...42: mbpsIdx = 3
        default: mbpsIdx = 4
        }
        bitratePopup.selectItem(at: mbpsIdx)
        let resValues = [1920, 2560, 2880, 3840]
        let resIdx = resValues.firstIndex(of: config.maxCaptureWidth) ?? 1
        resPopup.selectItem(at: resIdx)
        fpsSegmented.selectedSegment = (config.fps == 30) ? 0 : 1
        audioSwitch.state = config.audioEnabled ? .on : .off
        vdSwitch.state = config.virtualDisplayEnabled ? .on : .off
        let presetIdx = VirtualDisplayPreset.allCases.firstIndex(of: config.virtualDisplayPreset) ?? 0
        vdPresetPopup.selectItem(at: presetIdx)
        clipboardSwitch.state = config.clipboardEnabled ? .on : .off
        autoLaunchSwitch.state = config.autoLaunchEnabled ? .on : .off

        shareSwitch.state = shareServer.isRunning ? .on : .off
        copyShareURLBtn.isHidden = !shareServer.isRunning || activeShareURL.isEmpty

        refreshPermissions()
        updateStatus(server.status)
    }

    private func refreshTrustedCount() {
        let count = config.trustedClientCount
        trustedLabel.stringValue = "已信任设备：\(count) 台"
        clearTrustedBtn.isEnabled = count > 0
    }

    private func refreshPermissions() {
        let hasScreen = CGPreflightScreenCaptureAccess()
        screenPermLabel.stringValue = hasScreen ? "已授权" : "未授权"
        screenPermLabel.textColor = hasScreen ? .systemGreen : .systemOrange

        let hasAx = AXIsProcessTrusted()
        axPermLabel.stringValue = hasAx ? "已授权" : "未授权"
        axPermLabel.textColor = hasAx ? .systemGreen : .systemOrange
    }

    // MARK: - Actions

    @objc private func copyPin() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(config.pin, forType: .string)
    }

    @objc private func refreshPin() {
        pinLabel.stringValue = config.regeneratePin()
    }

    @objc private func toggleRequirePin() {
        config.requirePin = (requirePinSwitch.state == .on)
    }

    @objc private func toggleAllowApproval() {
        config.allowApprovalPrompt = (allowApprovalSwitch.state == .on)
    }

    @objc private func clearTrustedDevices() {
        config.clearTrustedClients()
        refreshTrustedCount()
    }

    @objc private func toggleLanShare() {
        if shareSwitch.state == .on {
            do {
                let url = try shareServer.start()
                activeShareURL = url
                shareStatusLabel.stringValue = "打开 \(url) 或终端执行升级命令（点右侧复制）"
                shareStatusLabel.textColor = .systemBlue
                copyShareURLBtn.title = "复制升级命令"
                copyShareURLBtn.isHidden = false
            } catch {
                shareSwitch.state = .off
                shareStatusLabel.stringValue = "启动失败：\(error.localizedDescription)"
                shareStatusLabel.textColor = .systemRed
                copyShareURLBtn.isHidden = true
            }
        } else {
            shareServer.stop()
            activeShareURL = ""
            shareStatusLabel.stringValue = "关闭（开启后可供同 Wi-Fi 的 Mac 浏览器下载或一键升级 Client）"
            shareStatusLabel.textColor = .secondaryLabelColor
            copyShareURLBtn.isHidden = true
        }
    }

    @objc private func copyShareURL() {
        guard !activeShareURL.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString("curl -fsSL \(activeShareURL)/update.sh | bash", forType: .string)
    }

    @objc private func requestScreenPerm() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func requestAxPerm() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func changeBitrate() {
        let values = [10, 15, 25, 35, 50]
        let idx = max(0, min(values.count - 1, bitratePopup.indexOfSelectedItem))
        config.bitrateMbps = values[idx]
        server.updateBitrateLive(values[idx])
    }

    @objc private func changeResolution() {
        let values = [1920, 2560, 2880, 3840]
        let idx = max(0, min(values.count - 1, resPopup.indexOfSelectedItem))
        server.setHostMaxCaptureWidth(values[idx])
    }

    @objc private func changeFps() {
        config.fps = (fpsSegmented.selectedSegment == 0) ? 30 : 60
        server.reconfigureMedia()
    }

    @objc private func toggleAudio() {
        config.audioEnabled = (audioSwitch.state == .on)
        server.reconfigureMedia()
    }

    @objc private func toggleVD() {
        server.setVirtualDisplayEnabled(vdSwitch.state == .on)
    }

    @objc private func changeVDPreset() {
        let all = VirtualDisplayPreset.allCases
        let idx = max(0, min(all.count - 1, vdPresetPopup.indexOfSelectedItem))
        config.virtualDisplayPreset = all[idx]
        if config.virtualDisplayEnabled {
            server.reconfigureMedia()
        }
    }

    @objc private func toggleClipboard() {
        server.setClipboardEnabled(clipboardSwitch.state == .on)
    }

    @objc private func toggleAutoLaunch() {
        do {
            try config.setAutoLaunch(autoLaunchSwitch.state == .on)
        } catch {
            autoLaunchSwitch.state = .off
        }
    }

    @objc private func openTransfersFolder() {
        NSWorkspace.shared.open(config.transfersDirectory)
    }

    @objc private func quitApp() {
        shareServer.stop()
        server.stop()
        NSApp.terminate(nil)
    }

    // MARK: - Layout Helpers

    private func sectionLabel(_ text: String) -> NSTextField {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        lbl.textColor = .secondaryLabelColor
        return lbl
    }

    private func makeSeparator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.widthAnchor.constraint(equalToConstant: 340).isActive = true
        return box
    }

    private func makeSwitchRow(_ title: String, control: NSSwitch, action: Selector) -> NSView {
        control.target = self
        control.action = action
        control.controlSize = .small
        return makeControlRow(title, control: control)
    }

    private func makeControlRow(_ title: String, control: NSView) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        let lbl = NSTextField(labelWithString: title)
        lbl.font = NSFont.systemFont(ofSize: 12.5)
        row.addArrangedSubview(lbl)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(control)
        row.widthAnchor.constraint(equalToConstant: 340).isActive = true
        return row
    }

    private func makePermissionRow(title: String, statusLabel: NSTextField, action: Selector) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        let lbl = NSTextField(labelWithString: title)
        lbl.font = NSFont.systemFont(ofSize: 12.5)
        statusLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let btn = NSButton(title: "前往授权", target: self, action: action)
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        row.addArrangedSubview(lbl)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(statusLabel)
        row.addArrangedSubview(btn)
        row.widthAnchor.constraint(equalToConstant: 340).isActive = true
        return row
    }
}

final class ApprovalPanelController {
    private var panel: NSPanel?
    private var activeClientId: String = ""
    private var completionHandler: ((HostServer.ApprovalDecision) -> Void)?

    func present(clientName: String, clientId: String, completion: @escaping (HostServer.ApprovalDecision) -> Void) {
        if let oldCb = completionHandler {
            completionHandler = nil
            panel?.orderOut(nil)
            panel = nil
            activeClientId = ""
            oldCb(.deny)
        }
        activeClientId = clientId
        completionHandler = completion

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 390, height: 158),
            styleMask: [.titled, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.title = "LanDesk 远程控制请求"
        p.level = .floating
        p.isFloatingPanel = true
        p.center()

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        p.contentView?.addSubview(stack)
        if let cv = p.contentView {
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: cv.topAnchor),
                stack.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: cv.trailingAnchor),
                stack.bottomAnchor.constraint(equalTo: cv.bottomAnchor)
            ])
        }

        let title = NSTextField(labelWithString: "「\(clientName)」请求远程控制这台 Mac")
        title.font = NSFont.systemFont(ofSize: 14, weight: .bold)
        title.lineBreakMode = .byTruncatingMiddle
        stack.addArrangedSubview(title)

        let sub = NSTextField(labelWithString: "若点击「始终信任」，该设备以后无需输入配对码即可直接连接。")
        sub.font = NSFont.systemFont(ofSize: 12)
        sub.textColor = .secondaryLabelColor
        sub.lineBreakMode = .byWordWrapping
        sub.preferredMaxLayoutWidth = 350
        stack.addArrangedSubview(sub)

        let btns = NSStackView()
        btns.orientation = .horizontal
        btns.spacing = 8

        let denyBtn = NSButton(title: "拒绝", target: self, action: #selector(onDeny))
        denyBtn.bezelStyle = .rounded
        denyBtn.keyEquivalent = "\u{1b}"

        let onceBtn = NSButton(title: "允许一次", target: self, action: #selector(onAllowOnce))
        onceBtn.bezelStyle = .rounded

        let trustBtn = NSButton(title: "始终信任", target: self, action: #selector(onTrustAlways))
        trustBtn.bezelStyle = .rounded

        btns.addArrangedSubview(NSView())
        btns.addArrangedSubview(denyBtn)
        btns.addArrangedSubview(onceBtn)
        btns.addArrangedSubview(trustBtn)
        stack.addArrangedSubview(btns)
        btns.widthAnchor.constraint(equalToConstant: 350).isActive = true

        panel = p
        p.orderFrontRegardless()
    }

    func dismissIfMatching(clientId: String) {
        guard !clientId.isEmpty, clientId == activeClientId, let p = panel else { return }
        p.orderOut(nil)
        panel = nil
        activeClientId = ""
        completionHandler = nil
    }

    private func finish(_ decision: HostServer.ApprovalDecision) {
        let cb = completionHandler
        completionHandler = nil
        activeClientId = ""
        panel?.orderOut(nil)
        panel = nil
        cb?(decision)
    }

    @objc private func onDeny() { finish(.deny) }
    @objc private func onAllowOnce() { finish(.allowOnce) }
    @objc private func onTrustAlways() { finish(.trustAlways) }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private let server = HostServer()
    private let shareServer = LanShareServer()
    private let approvalPanel = ApprovalPanelController()
    private var onboardingWC: HostOnboardingWindowController?
    private var popoverVC: HostPopoverController!
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        popoverVC = HostPopoverController(server: server, shareServer: shareServer)
        popover = NSPopover()
        popover.contentViewController = popoverVC
        popover.behavior = .transient

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            btn.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: "LanDesk Host")
            btn.imagePosition = .imageLeading
            btn.title = ""
            btn.action = #selector(togglePopover)
            btn.target = self
        }

        server.onStatusChange = { [weak self] snap in
            self?.popoverVC.updateStatus(snap)
            self?.statusItem.button?.title = snap.clientName != nil ? " 已连" : ""
        }
        server.onApprovalRequest = { [weak self] clientName, clientId, completion in
            self?.approvalPanel.present(clientName: clientName, clientId: clientId, completion: completion)
        }
        server.onApprovalDismissed = { [weak self] clientId in
            self?.approvalPanel.dismissIfMatching(clientId: clientId)
        }

        do {
            try server.start()
        } catch {
            NSLog("LanDesk Host failed to start: %@", error.localizedDescription)
        }

        if !CGPreflightScreenCaptureAccess() || !AXIsProcessTrusted() {
            let wc = HostOnboardingWindowController()
            onboardingWC = wc
            wc.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
        }

        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { [weak self] in
            self?.shareServer.stop()
            self?.server.stop()
            NSApp.terminate(nil)
        }
        term.resume()
        sigTermSource = term

        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intr.setEventHandler { [weak self] in
            self?.shareServer.stop()
            self?.server.stop()
            NSApp.terminate(nil)
        }
        intr.resume()
        sigIntSource = intr
    }

    func applicationWillTerminate(_ notification: Notification) {
        shareServer.stop()
        server.stop()
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let btn = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}
