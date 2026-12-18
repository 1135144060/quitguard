import AppKit
import Carbon.HIToolbox
import ServiceManagement

// ⌘Q 防误触：用 Carbon 全局热键抢占 ⌘Q（不需要辅助功能权限）。
// 三种模式：完全屏蔽 / 连按两次才退出 / 关闭防护。
// 菜单栏图标可以隐藏，隐藏后双击 App 打开设置窗口。

let logPath = "/tmp/quitguard.log"

func logLine(_ s: String) {
    let df = DateFormatter()
    df.dateFormat = "HH:mm:ss"
    let line = "\(df.string(from: Date())) \(s)\n"
    let url = URL(fileURLWithPath: logPath)
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
        h.closeFile()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// 在自身 bounds 里水平 + 垂直居中绘制文字（NSTextField 做不到精确居中）
final class HintView: NSView {
    var text: String = ""
    var font: NSFont = .systemFont(ofSize: 15, weight: .medium)

    override func draw(_ dirtyRect: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
        ]
        let str = NSAttributedString(string: text, attributes: attrs)
        let size = str.size()
        let rect = NSRect(x: (bounds.width - size.width) / 2,
                          y: (bounds.height - size.height) / 2,
                          width: size.width,
                          height: size.height)
        str.draw(in: rect)
    }
}

final class QuitGuard: NSObject, NSApplicationDelegate {
    enum Mode: String {
        case block   // ⌘Q 完全无效
        case double  // 连按两次才退出
        case off     // 原生行为
    }

    // MARK: - 状态

    var statusItem: NSStatusItem?
    var hotKeyRef: EventHotKeyRef?
    var lastPress: Date?
    var hintPanel: NSPanel?
    var hideWorkItem: DispatchWorkItem?
    let confirmWindow: TimeInterval = 1.2
    var hintDuration: TimeInterval = 1.1

    var mode: Mode = Mode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .block
    var showHintEnabled = (UserDefaults.standard.object(forKey: "showHint") as? Bool) ?? true
    var hideStatusBarIcon = (UserDefaults.standard.object(forKey: "hideStatusBarIcon") as? Bool) ?? false

    var modeItems: [NSMenuItem] = []
    var settingsWindow: NSWindow?
    var modeSegment: NSSegmentedControl?
    var hintSwitch: NSSwitch?
    var hideSwitch: NSSwitch?
    var loginSwitch: NSSwitch?

    // MARK: - 生命周期

    func applicationDidFinishLaunching(_ n: Notification) {
        logLine("launch pid=\(ProcessInfo.processInfo.processIdentifier) mode=\(mode.rawValue) statusItem=\(!hideStatusBarIcon)")
        NSApp.setActivationPolicy(.accessory)
        if !hideStatusBarIcon { buildStatusItem() }
        applyMode()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: - 菜单栏

    func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "⌘Q🛡"
        let menu = NSMenu()

        let settings = NSMenuItem(title: "设置…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())

        let header = NSMenuItem(title: "⌘Q 处理方式", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        modeItems = []
        for (title, m) in [("完全屏蔽（⌘Q 无效）", Mode.block),
                           ("连按两次才退出", Mode.double),
                           ("关闭防护（原生退出）", Mode.off)] {
            let it = NSMenuItem(title: title, action: #selector(selectMode(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = m.rawValue
            it.state = (m == mode) ? .on : .off
            modeItems.append(it)
            menu.addItem(it)
        }

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 QuitGuard", action: #selector(quitSelf), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        statusItem = item
    }

    func applyStatusBarVisibility() {
        if hideStatusBarIcon {
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                statusItem = nil
            }
        } else if statusItem == nil {
            buildStatusItem()
        }
        logLine("hideStatusBarIcon -> \(hideStatusBarIcon), item=\(statusItem != nil)")
    }

    @objc func quitSelf() {
        logLine("quit self")
        NSApp.terminate(nil)
    }

    @objc func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let m = Mode(rawValue: raw) else { return }
        setMode(m)
    }

    func setMode(_ m: Mode) {
        mode = m
        UserDefaults.standard.set(m.rawValue, forKey: "mode")
        for it in modeItems {
            it.state = ((it.representedObject as? String) == m.rawValue) ? .on : .off
        }
        modeSegment?.selectedSegment = [Mode.block, .double, .off].firstIndex(of: m) ?? 0
        logLine("mode -> \(m.rawValue)")
        applyMode()
    }

    func applyMode() {
        switch mode {
        case .off:
            if let ref = hotKeyRef {
                UnregisterEventHotKey(ref)
                hotKeyRef = nil
                logLine("hotkey unregistered")
            }
        case .block, .double:
            if hotKeyRef == nil { installHotKey() }
        }
    }

    // MARK: - 热键

    func installHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let h = InstallEventHandler(GetApplicationEventTarget(), { (_, _, userData) -> OSStatus in
            guard let userData else { return OSStatus(eventNotHandledErr) }
            let g = Unmanaged<QuitGuard>.fromOpaque(userData).takeUnretainedValue()
            g.hotKeyPressed()
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        logLine("installHandler status=\(h)")

        let id = EventHotKeyID(signature: OSType(0x51475531), id: 1)
        let r = RegisterEventHotKey(UInt32(kVK_ANSI_Q), UInt32(cmdKey), id, GetApplicationEventTarget(), 0, &hotKeyRef)
        logLine("registerHotKey status=\(r) ref=\(hotKeyRef != nil)  (0=成功)")
    }

    func hotKeyPressed() {
        if mode == .block {
            showHint("⌘Q 已被屏蔽")
            return
        }
        let now = Date()
        if let last = lastPress, now.timeIntervalSince(last) < confirmWindow {
            lastPress = nil
            hideHint()
            quitFrontmost()
        } else {
            lastPress = now
            showHint("再按一次 ⌘Q 退出")
            DispatchQueue.main.asyncAfter(deadline: .now() + confirmWindow + 0.05) { [weak self] in
                guard let self, let l = self.lastPress, Date().timeIntervalSince(l) >= self.confirmWindow else { return }
                self.lastPress = nil
            }
        }
    }

    func quitFrontmost() {
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            logLine("frontmost is self, ignore")
            return
        }
        logLine("quit app=\(app.localizedName ?? "?") pid=\(app.processIdentifier)")
        app.terminate()
    }

    // MARK: - 提示

    func showHint(_ text: String) {
        guard showHintEnabled else { return }
        hideHint()

        let font = NSFont.systemFont(ofSize: 15, weight: .medium)
        let textSize = (text as NSString).size(withAttributes: [.font: font])
        let padX: CGFloat = 18, padY: CGFloat = 9
        let w = ceil(textSize.width) + padX * 2
        let h = ceil(textSize.height) + padY * 2

        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]

        let container = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.8).cgColor
        container.layer?.cornerRadius = 10

        let view = HintView(frame: container.bounds)
        view.text = text
        view.font = font
        container.addSubview(view)
        panel.contentView = container

        let screen = NSScreen.main?.visibleFrame ?? .zero
        panel.setFrame(NSRect(x: screen.midX - w / 2, y: screen.maxY - h - 80, width: w, height: h), display: true)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 1
        }
        hintPanel = panel

        let item = DispatchWorkItem { [weak self] in self?.hideHint() }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + hintDuration, execute: item)
    }

    func hideHint() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        hintPanel?.orderOut(nil)
        hintPanel = nil
    }

    // MARK: - 设置窗口

    @objc func showSettings() {
        logLine("showSettings")
        if settingsWindow == nil { settingsWindow = buildSettingsWindow() }
        refreshSettings()
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func refreshSettings() {
        modeSegment?.selectedSegment = [Mode.block, .double, .off].firstIndex(of: mode) ?? 0
        hintSwitch?.state = showHintEnabled ? .on : .off
        hideSwitch?.state = hideStatusBarIcon ? .on : .off
        loginSwitch?.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    func buildSettingsWindow() -> NSWindow {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.title = "QuitGuard 设置"
        win.isReleasedWhenClosed = false
        win.center()
        win.level = .normal

        let title = NSTextField(labelWithString: "⌘Q 防误触")
        title.font = .systemFont(ofSize: 15, weight: .semibold)

        let modeLabel = NSTextField(labelWithString: "处理方式：")
        let seg = NSSegmentedControl(labels: ["完全屏蔽", "连按两次", "关闭防护"],
                                     trackingMode: .selectOne, target: self, action: #selector(modeChanged(_:)))
        seg.segmentStyle = .rounded
        modeSegment = seg

        let hintLabel = NSTextField(labelWithString: "按键时显示提示：")
        let hintSw = NSSwitch()
        hintSw.target = self
        hintSw.action = #selector(hintChanged(_:))
        hintSwitch = hintSw

        let hideLabel = NSTextField(labelWithString: "隐藏菜单栏图标：")
        let hideSw = NSSwitch()
        hideSw.target = self
        hideSw.action = #selector(hideChanged(_:))
        hideSwitch = hideSw

        let loginLabel = NSTextField(labelWithString: "开机自启：")
        let loginSw = NSSwitch()
        loginSw.target = self
        loginSw.action = #selector(loginChanged(_:))
        loginSwitch = loginSw

        let quitBtn = NSButton(title: "退出 QuitGuard", target: self, action: #selector(quitSelf))
        quitBtn.bezelStyle = .rounded

        let note = NSTextField(wrappingLabelWithString: "隐藏菜单栏图标后，双击「QuitGuard.app」即可重新打开这个窗口。")
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor

        let grid = NSGridView(views: [
            [modeLabel, seg],
            [hintLabel, hintSw],
            [hideLabel, hideSw],
            [loginLabel, loginSw],
        ])
        grid.rowSpacing = 14
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .leading
        grid.translatesAutoresizingMaskIntoConstraints = false
        title.translatesAutoresizingMaskIntoConstraints = false
        note.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        win.contentView = content
        content.addSubview(title)
        content.addSubview(grid)
        content.addSubview(note)
        quitBtn.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(quitBtn)

        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),

            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            grid.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 18),

            note.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            note.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            note.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 22),
            note.bottomAnchor.constraint(lessThanOrEqualTo: quitBtn.topAnchor, constant: -12),

            quitBtn.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            quitBtn.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
        ])

        win.delegate = self
        refreshSettings()
        return win
    }

    @objc func modeChanged(_ sender: NSSegmentedControl) {
        let modes: [Mode] = [.block, .double, .off]
        guard sender.selectedSegment >= 0, sender.selectedSegment < modes.count else { return }
        setMode(modes[sender.selectedSegment])
    }

    @objc func hintChanged(_ sender: NSSwitch) {
        showHintEnabled = (sender.state == .on)
        UserDefaults.standard.set(showHintEnabled, forKey: "showHint")
        logLine("showHint -> \(showHintEnabled)")
        if !showHintEnabled { hideHint() }
    }

    @objc func hideChanged(_ sender: NSSwitch) {
        hideStatusBarIcon = (sender.state == .on)
        UserDefaults.standard.set(hideStatusBarIcon, forKey: "hideStatusBarIcon")
        applyStatusBarVisibility()
    }

    @objc func loginChanged(_ sender: NSSwitch) {
        do {
            if sender.state == .on {
                try SMAppService.mainApp.register()
                logLine("login item on")
            } else {
                try SMAppService.mainApp.unregister()
                logLine("login item off")
            }
        } catch {
            logLine("login item error: \(error)")
            refreshSettings()
        }
    }
}

extension QuitGuard: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        logLine("settings window closed")
    }
}

let app = NSApplication.shared
let guardApp = QuitGuard()
app.delegate = guardApp

if CommandLine.arguments.contains("--demo") {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
        guardApp.hintDuration = 12
        guardApp.showHint("⌘Q 已被屏蔽")
    }
}

app.run()
