import AppKit
import Carbon.HIToolbox
import ServiceManagement

// ⌘Q 防误触：用 Carbon 全局热键抢占 ⌘Q（不需要辅助功能权限），
// 连按两次（1.2 秒内）才真正退出当前最前面的 App。
// 相关研究发现：RegisterEventHotKey 只发 “按下” 事件，不发 “松开”，
// 所以做不了“长按”，改用“双击确认”。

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

final class QuitGuard: NSObject, NSApplicationDelegate {
    enum Mode: String {
        case block   // ⌘Q 完全无效
        case double  // 连按两次才退出
        case off     // 原生行为
    }

    var statusItem: NSStatusItem?
    var hotKeyRef: EventHotKeyRef?
    var lastPress: Date?
    var hintPanel: NSPanel?
    let confirmWindow: TimeInterval = 1.2
    var mode: Mode = Mode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .block
    var modeItems: [NSMenuItem] = []

    func applicationDidFinishLaunching(_ n: Notification) {
        logLine("launch pid=\(ProcessInfo.processInfo.processIdentifier) mode=\(mode.rawValue)")
        NSApp.setActivationPolicy(.accessory)
        setupStatusItem()
        installHotKey()
        applyMode()
    }

    func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "⌘Q🛡"
        let menu = NSMenu()
        let header = NSMenuItem(title: "⌘Q 处理方式", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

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
        let login = NSMenuItem(title: "开机自启", action: #selector(toggleLoginItem), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出 QuitGuard", action: #selector(quitSelf), keyEquivalent: ""))
        menu.items.last?.target = self
        item.menu = menu
        statusItem = item
    }

    @objc func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let m = Mode(rawValue: raw) else { return }
        mode = m
        UserDefaults.standard.set(m.rawValue, forKey: "mode")
        for it in modeItems { it.state = ((it.representedObject as? String) == raw) ? .on : .off }
        logLine("mode -> \(raw)")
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

    @objc func toggleLoginItem(_ sender: NSMenuItem) {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                sender.state = .off
                logLine("login item off")
            } else {
                try SMAppService.mainApp.register()
                sender.state = .on
                logLine("login item on")
            }
        } catch {
            logLine("login item error: \(error)")
        }
    }

    @objc func quitSelf() {
        logLine("quit self")
        NSApp.terminate(nil)
    }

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
                self.hideHint()
            }
        }
    }

    func quitFrontmost() {
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        if app.processIdentifier == me {
            logLine("frontmost is self, ignore")
            return
        }
        logLine("quit app=\(app.localizedName ?? "?") pid=\(app.processIdentifier)")
        app.terminate()
    }

    func showHint(_ text: String) {
        hideHint()
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]

        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        let w = label.intrinsicContentSize.width + 36
        let h: CGFloat = 34
        label.frame = NSRect(x: 0, y: 0, width: w, height: h)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        container.layer?.cornerRadius = 10
        container.addSubview(label)
        panel.contentView = container

        let screen = NSScreen.main?.visibleFrame ?? .zero
        panel.setFrame(NSRect(x: screen.midX - w/2, y: screen.maxY - h - 80, width: w, height: h), display: true)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 1
        }
        hintPanel = panel
    }

    func hideHint() {
        hintPanel?.orderOut(nil)
        hintPanel = nil
    }
}

let app = NSApplication.shared
let guardApp = QuitGuard()
app.delegate = guardApp
app.run()
