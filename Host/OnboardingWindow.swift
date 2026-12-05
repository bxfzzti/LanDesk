import AppKit
import CoreGraphics

final class HostOnboardingWindowController: NSWindowController {
    private let screenBadge = NSTextField(labelWithString: "")
    private let axBadge = NSTextField(labelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "请完成以下 2 项授权，即可让局域网内的另一台 Mac 顺畅连接与控制。")
    private var pollTimer: Timer?
    private var autoCloseScheduled = false

    convenience init() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "欢迎使用 LanDesk Host"
        win.level = .floating
        win.center()
        self.init(window: win)
        buildUI()
        refreshState()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshState()
        }
    }

    deinit {
        pollTimer?.invalidate()
    }

    private func buildUI() {
        guard let root = window?.contentView else { return }

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 20, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        let title = NSTextField(labelWithString: "欢迎使用 LanDesk Host · 仅需 2 步授权")
        title.font = NSFont.systemFont(ofSize: 16, weight: .bold)
        stack.addArrangedSubview(title)

        summaryLabel.font = NSFont.systemFont(ofSize: 12.5)
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.lineBreakMode = .byWordWrapping
        summaryLabel.maximumNumberOfLines = 2
        summaryLabel.preferredMaxLayoutWidth = 392
        stack.addArrangedSubview(summaryLabel)

        stack.addArrangedSubview(makeStepCard(
            step: "1. 屏幕录制权限",
            desc: "用于捕获本机高清画面与系统声音推送给主控 Mac。",
            badge: screenBadge,
            action: #selector(grantScreen)
        ))

        stack.addArrangedSubview(makeStepCard(
            step: "2. 辅助功能权限",
            desc: "用于将主控 Mac 的鼠标、触摸板和键盘快捷键注入本机。",
            badge: axBadge,
            action: #selector(grantAx)
        ))

        let foot = NSStackView()
        foot.orientation = .horizontal
        let skipBtn = NSButton(title: "稍后再说", target: self, action: #selector(dismissLater))
        skipBtn.bezelStyle = .rounded
        foot.addArrangedSubview(NSView())
        foot.addArrangedSubview(skipBtn)
        stack.addArrangedSubview(foot)
        foot.widthAnchor.constraint(equalToConstant: 392).isActive = true
    }

    private func makeStepCard(step: String, desc: String, badge: NSTextField, action: Selector) -> NSView {
        let box = NSBox()
        box.boxType = .custom
        box.borderWidth = 1
        box.cornerRadius = 10
        box.borderColor = NSColor.separatorColor
        box.fillColor = NSColor.controlBackgroundColor
        box.translatesAutoresizingMaskIntoConstraints = false
        box.widthAnchor.constraint(equalToConstant: 392).isActive = true

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        box.contentView?.addSubview(row)
        if let cv = box.contentView {
            NSLayoutConstraint.activate([
                row.topAnchor.constraint(equalTo: cv.topAnchor),
                row.leadingAnchor.constraint(equalTo: cv.leadingAnchor),
                row.trailingAnchor.constraint(equalTo: cv.trailingAnchor),
                row.bottomAnchor.constraint(equalTo: cv.bottomAnchor)
            ])
        }

        let left = NSStackView()
        left.orientation = .vertical
        left.alignment = .leading
        left.spacing = 3
        let t = NSTextField(labelWithString: step)
        t.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let d = NSTextField(labelWithString: desc)
        d.font = NSFont.systemFont(ofSize: 11.5)
        d.textColor = .secondaryLabelColor
        d.lineBreakMode = .byWordWrapping
        d.preferredMaxLayoutWidth = 225
        left.addArrangedSubview(t)
        left.addArrangedSubview(d)

        badge.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let btn = NSButton(title: "前往授权", target: self, action: action)
        btn.bezelStyle = .rounded
        btn.controlSize = .small

        row.addArrangedSubview(left)
        row.addArrangedSubview(NSView())
        row.addArrangedSubview(badge)
        row.addArrangedSubview(btn)
        return box
    }

    private func refreshState() {
        let sOK = CGPreflightScreenCaptureAccess()
        screenBadge.stringValue = sOK ? "✓ 已授权" : "未授权"
        screenBadge.textColor = sOK ? .systemGreen : .systemOrange

        let aOK = AXIsProcessTrusted()
        axBadge.stringValue = aOK ? "✓ 已授权" : "未授权"
        axBadge.textColor = aOK ? .systemGreen : .systemOrange

        if sOK && aOK && !autoCloseScheduled {
            autoCloseScheduled = true
            summaryLabel.stringValue = "✓ 权限已全部就绪，窗口即将自动关闭..."
            summaryLabel.textColor = .systemGreen
            pollTimer?.invalidate()
            pollTimer = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.close()
            }
        }
    }

    @objc private func grantScreen() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func grantAx() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func dismissLater() {
        pollTimer?.invalidate()
        pollTimer = nil
        close()
    }
}
