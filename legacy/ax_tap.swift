import AppKit
import CoreGraphics
import ServiceManagement

// MARK: - 常量

let qKeyCode: Int64 = 12
let magicTag: Int64 = 0x5155_4152_44  // "QUARD" — 标记本程序自己发出的合成事件
let bundleID = "com.kinoda.quitguard"

// MARK: - 设置

/// ⌘Q 被拦截后的行为
enum QuitMode: Int {
    /// 轻按不退出，按住 holdMs 才退出
    case holdQuit = 0
    /// 彻底失效：任何按法都不退出，只能用 App 菜单退出
    case neverQuit = 1
}

enum Settings {
    private static let d = UserDefaults.standard

    static var enabled: Bool {
        get { d.object(forKey: "enabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "enabled") }
    }
    static var mode: QuitMode {
        get { QuitMode(rawValue: d.object(forKey: "quitMode") as? Int ?? QuitMode.neverQuit.rawValue) ?? .neverQuit }
        set { d.set(newValue.rawValue, forKey: "quitMode") }
    }
    static var holdMs: Int {
        get { d.object(forKey: "holdMs") as? Int ?? 450 }
        set { d.set(newValue, forKey: "holdMs") }
    }
    static var doubleTap: Bool {
        get { d.object(forKey: "doubleTap") as? Bool ?? true }
        set { d.set(newValue, forKey: "doubleTap") }
    }
    static var sound: Bool {
        get { d.object(forKey: "sound") as? Bool ?? true }
        set { d.set(newValue, forKey: "sound") }
    }
    static let doubleTapWindow: CFTimeInterval = 0.55
}

// MARK: - 日志

enum Log {
    static let url = URL(fileURLWithPath: "/tmp/quitguard.log")

    static func w(_ s: String) {
        let line = "\(Date().formatted(date: .numeric, time: .standard)) \(s)\n"
        guard let data = line.data(using: .utf8) else { return }
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            h.seekToEndOfFile()
            h.write(data)
        }
        FileHandle.standardError.write(data)
    }
}

// MARK: - 拦截器

final class QuitGuard {
    static let shared = QuitGuard()

    private(set) var installed = false
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    private let lock = NSLock()
    private var isDown = false
    private var didFire = false
    private var downAt: CFTimeInterval = 0
    private var lastTapAt: CFTimeInterval = 0
    private var holdWork: DispatchWorkItem?
    private var probeUntil: CFTimeInterval = 0
    private var probeHit = false

    func install() {
        guard tap == nil else { return }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << CGEventType.keyUp.rawValue)
            | CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        guard let t = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                return Unmanaged<QuitGuard>.fromOpaque(refcon)
                    .takeUnretainedValue()
                    .handle(type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            Log.w("tapCreate failed (accessibility not granted yet)")
            return
        }
        guard let s = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0) else {
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), s, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        tap = t
        source = s
        installed = true
        Log.w("event tap installed")
    }

    /// 外部切换模式时，取消进行中的长按计时
    func cancelHoldNow() { cancelHold() }

    func uninstall() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        tap = nil
        source = nil
        installed = false
        Log.w("event tap removed")
    }

    // 事件回调（主线程）
    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            Log.w("tap re-enabled after \(type == .tapDisabledByTimeout ? "timeout" : "user input")")
            return Unmanaged.passUnretained(event)
        }
        // 自己合成的退出事件：放行，避免递归
        if event.getIntegerValueField(.eventSourceUserData) == magicTag {
            return Unmanaged.passUnretained(event)
        }

        if type == .flagsChanged {
            if !event.flags.contains(.maskCommand) {
                lock.lock()
                let was = isDown
                isDown = false
                didFire = false
                lock.unlock()
                if was { cancelHold() }
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown || type == .keyUp else {
            return Unmanaged.passUnretained(event)
        }
        guard event.getIntegerValueField(.keyboardEventKeycode) == qKeyCode else {
            return Unmanaged.passUnretained(event)
        }
        // ⌘⌥Q / ⌘⇧Q / ⌘⌃Q 之类的组合原样放行
        let flags = event.flags
        if flags.contains(.maskShift) || flags.contains(.maskAlternate) || flags.contains(.maskControl) {
            return Unmanaged.passUnretained(event)
        }

        if type == .keyDown {
            guard flags.contains(.maskCommand), Settings.enabled else {
                return Unmanaged.passUnretained(event)
            }
            lock.lock()
            if isDown {  // 长按产生的自动重复，吞掉
                lock.unlock()
                return nil
            }
            isDown = true
            didFire = false
            downAt = CACurrentMediaTime()
            if CACurrentMediaTime() < probeUntil { probeHit = true }
            lock.unlock()
            Log.w("cmd-q down (suppressed)")
            if Settings.mode == .holdQuit { scheduleHold() }
            return nil
        }

        // keyUp
        lock.lock()
        let was = isDown
        let fired = didFire
        isDown = false
        didFire = false
        lock.unlock()
        cancelHold()
        guard was else { return Unmanaged.passUnretained(event) }
        if fired { return nil }

        if Settings.mode == .neverQuit {
            Log.w("cmd-q blocked (never-quit mode)")
            if Settings.sound { NSSound(named: NSSound.Name("Tink"))?.play() }
            return nil
        }

        let now = CACurrentMediaTime()
        let isDouble = Settings.doubleTap && (now - lastTapAt) < Settings.doubleTapWindow
        lastTapAt = isDouble ? 0 : now
        if isDouble {
            Log.w("double tap -> quit")
            postQuit()
        } else if Settings.sound {
            NSSound(named: NSSound.Name("Tink"))?.play()
        }
        return nil
    }

    /// 发一对「不带标记」的 ⌘Q，验证拦截器确实吃到了事件（不会真的退出任何 App）
    func selfTest(completion: @escaping (Bool) -> Void) {
        guard installed else { completion(false); return }
        lock.lock()
        probeUntil = CACurrentMediaTime() + 2
        probeHit = false
        lock.unlock()

        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: true) {
            down.flags = .maskCommand
            down.post(tap: .cghidEventTap)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
            if let up = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: false) {
                up.flags = .maskCommand
                up.post(tap: .cghidEventTap)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let hit = self.probeHit
            self.lock.unlock()
            completion(hit)
        }
    }

    private func scheduleHold() {
        cancelHold()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let fire = self.isDown && !self.didFire && Settings.enabled
            if fire { self.didFire = true }
            self.lock.unlock()
            if fire { self.postQuit() }
        }
        holdWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Settings.holdMs), execute: item)
    }

    private func cancelHold() {
        holdWork?.cancel()
        holdWork = nil
    }

    /// 发一个「真正」的 ⌘Q 给当前前台 App
    private func postQuit() {
        Log.w("quit triggered")
        let src = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: false) else {
            return
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.setIntegerValueField(.eventSourceUserData, value: magicTag)
        up.setIntegerValueField(.eventSourceUserData, value: magicTag)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}

// MARK: - 菜单栏 App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var retryTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.w("launch pid=\(getpid())")
        Log.w("AXIsProcessTrusted=\(AXIsProcessTrusted())")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        refreshIcon()
        requestAccessibilityIfNeeded()
        tryInstall()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.tryInstall()
        }
        if let retryTimer { RunLoop.main.add(retryTimer, forMode: .common) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        QuitGuard.shared.uninstall()
    }

    private func tryInstall() {
        if QuitGuard.shared.installed { return }
        if AXIsProcessTrusted() {
            QuitGuard.shared.install()
            refreshIcon()
        }
    }

    private func requestAccessibilityIfNeeded() {
        if AXIsProcessTrusted() { return }
        // 菜单栏 App 默认不是前台 App，授权弹窗会被系统压掉；
        // 申请时临时切成普通 App 并激活，拿到弹窗后再退回菜单栏模式。
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }

    private func refreshIcon() {
        guard let button = statusItem?.button else { return }
        let name = QuitGuard.shared.installed ? "command" : "exclamationmark.triangle"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Cmd+Q Guard")
        img?.isTemplate = true
        button.image = img
        button.toolTip = QuitGuard.shared.installed ? "Cmd+Q 保护中" : "等待辅助功能授权"
    }

    // MARK: 菜单

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let header = NSMenuItem(title: "Cmd+Q 防误触", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let status = NSMenuItem(
            title: QuitGuard.shared.installed ? "状态：已保护" : "状态：等待辅助功能授权",
            action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)

        menu.addItem(.separator())

        menu.addItem(checkbox("拦截 ⌘Q", Settings.enabled, #selector(toggleEnabled)))

        let modeItem = NSMenuItem(title: "拦截后的行为", action: nil, keyEquivalent: "")
        let modeSub = NSMenu()
        for (mode, name) in [(QuitMode.neverQuit, "⌘Q 完全失效（只能从菜单退出）"),
                             (QuitMode.holdQuit, "按住一会才退出")] {
            let it = NSMenuItem(title: name, action: #selector(setMode(_:)), keyEquivalent: "")
            it.target = self
            it.tag = mode.rawValue
            it.state = Settings.mode == mode ? .on : .off
            modeSub.addItem(it)
        }
        modeItem.submenu = modeSub
        menu.addItem(modeItem)

        let holdItem = NSMenuItem(title: "按住多久才退出", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for ms in [300, 450, 600, 800] {
            let it = NSMenuItem(title: String(format: "%.1f 秒", Double(ms) / 1000),
                                action: #selector(setHold(_:)), keyEquivalent: "")
            it.target = self
            it.tag = ms
            it.state = Settings.holdMs == ms ? .on : .off
            sub.addItem(it)
        }
        holdItem.submenu = sub
        holdItem.isEnabled = Settings.mode == .holdQuit
        menu.addItem(holdItem)

        let doubleItem = checkbox("快速连按两次也退出", Settings.doubleTap, #selector(toggleDoubleTap))
        doubleItem.isEnabled = Settings.mode == .holdQuit
        menu.addItem(doubleItem)
        menu.addItem(checkbox("轻按提示音", Settings.sound, #selector(toggleSound)))

        menu.addItem(.separator())
        menu.addItem(checkbox("登录时自动启动", loginItemEnabled(), #selector(toggleLogin)))

        menu.addItem(.separator())
        let test = NSMenuItem(title: "自测拦截（不会真的退出）", action: #selector(selfTest), keyEquivalent: "")
        test.target = self
        menu.addItem(test)

        let recheck = NSMenuItem(title: "重新检测授权", action: #selector(recheck), keyEquivalent: "")
        recheck.target = self
        menu.addItem(recheck)

        let openAX = NSMenuItem(title: "打开「辅助功能」设置…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        openAX.target = self
        menu.addItem(openAX)

        let logItem = NSMenuItem(title: "查看日志…", action: #selector(openLog), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 QuitGuard", action: #selector(quitApp), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)
    }

    private func checkbox(_ title: String, _ on: Bool, _ action: Selector) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
        it.target = self
        it.state = on ? .on : .off
        return it
    }

    @objc private func toggleEnabled() {
        Settings.enabled.toggle()
        if !Settings.enabled { QuitGuard.shared.uninstall() }
        tryInstall()
        refreshIcon()
    }

    @objc private func setMode(_ sender: NSMenuItem) {
        Settings.mode = QuitMode(rawValue: sender.tag) ?? .neverQuit
        if Settings.mode == .neverQuit { QuitGuard.shared.cancelHoldNow() }
        refreshIcon()
    }

    @objc private func setHold(_ sender: NSMenuItem) {
        Settings.holdMs = sender.tag
    }

    @objc private func toggleDoubleTap() { Settings.doubleTap.toggle() }
    @objc private func toggleSound() { Settings.sound.toggle() }

    @objc private func selfTest() {
        QuitGuard.shared.selfTest { hit in
            let alert = NSAlert()
            alert.messageText = hit ? "拦截正常" : "没有拦截到 ⌘Q"
            let modeText = Settings.mode == .neverQuit
                ? "现在 ⌘Q 被完全拦下，不会退出任何 App（要用 App 菜单里的「退出」）。"
                : "现在轻按 ⌘Q 不会退出，按住 0.45 秒才会退出。"
            alert.informativeText = hit
                ? "刚才那个假的 ⌘Q 被成功吞掉了。" + modeText
                : "拦截器没有收到事件。请确认「辅助功能」里已勾选 QuitGuard，然后重试。"
            alert.runModal()
        }
    }

    @objc private func recheck() {
        QuitGuard.shared.uninstall()
        tryInstall()
        refreshIcon()
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(Log.url)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: 登录项

    private func loginItemEnabled() -> Bool {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return false
    }

    @objc private func toggleLogin() {
        guard #available(macOS 13.0, *) else { return }
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            Log.w("login item failed: \(error)")
            let alert = NSAlert()
            alert.messageText = "设置登录项失败"
            alert.informativeText = "\(error.localizedDescription)\n可把 App 拖到「应用程序」文件夹后再试。"
            alert.runModal()
        }
    }
}

// MARK: - 入口

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
