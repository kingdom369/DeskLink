import Foundation
import AppKit
import SwiftUI
import ServiceManagement
import UserNotifications
import ApplicationServices
import Carbon

// MARK: - 菜单栏

final class StatusUI: NSObject, NSMenuDelegate {
    unowned let core: Core
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let stateLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let latencyLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let clipLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let addrLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let warnLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var loginItem: NSMenuItem!
    private var settingsWindow: NSWindow?
    private var model: SettingsModel?
    private var lastTitle = ""
    private var notifyAuthorized = false

    init(core: Core) { self.core = core }

    func setup() {
        menu.delegate = self
        for l in [stateLine, latencyLine, clipLine, warnLine, addrLine] { l.isEnabled = false; menu.addItem(l) }
        menu.addItem(.separator())
        menu.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "锁定两台", action: #selector(lockBoth), keyEquivalent: "").target = self
        loginItem = menu.addItem(withTitle: "开机自启", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(withTitle: "权限检查", action: #selector(checkPerms), keyEquivalent: "").target = self
        menu.addItem(withTitle: "打开日志", action: #selector(openLog), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 DuoInput", action: #selector(quit), keyEquivalent: "q").target = self
        item.menu = menu
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, _ in
            DispatchQueue.main.async { self.notifyAuthorized = ok }
        }
        update()
    }

    private enum Look { case off, on, active, warn }

    func update() {
        let look: Look
        var text = "键鼠"
        if !core.tapOK {
            look = .warn; text = "键鼠 !"
        } else if core.mainConn?.isReady != true {
            look = .off
        } else if core.mode == .controlling {
            look = .active; text = "键鼠 → Win"
        } else if core.mode == .controlled {
            look = .active; text = "键鼠 ← Win"
        } else {
            look = .on
        }
        if core.mainConn?.isReady == true, core.rttMs >= 0 { text += " \(core.rttMs)ms" }
        let key = "\(look)|\(text)"
        guard key != lastTitle else { return }
        lastTitle = key
        let color: NSColor
        switch look {
        case .off: color = .secondaryLabelColor
        case .on: color = .systemGreen
        case .active: color = .systemBlue
        case .warn: color = .systemRed
        }
        let s = NSMutableAttributedString(string: "● ", attributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 11)])
        s.append(NSAttributedString(string: text, attributes: [.font: NSFont.menuBarFont(ofSize: 0)]))
        item.button?.attributedTitle = s
    }

    func menuWillOpen(_ menu: NSMenu) {
        if let c = core.mainConn, c.isReady {
            stateLine.title = "已连接：\(c.peerName)（\(c.remoteDescription)）"
        } else {
            stateLine.title = core.server.listening ? "未连接（在 24810 端口等 Windows 连过来）" : "未连接（端口没监听上）"
        }
        switch core.mode {
        case .controlling: latencyLine.title = "正在控制 Windows（⌃⌥⇧Esc 立刻拉回）"
        case .controlled: latencyLine.title = "Windows 正在控制这台 Mac"
        case .local: latencyLine.title = "Windows 在 Mac 的\(sideName(core.settings.peerSide))边" + (core.rttMs >= 0 ? "，延迟 \(core.rttMs) ms" : "")
        }
        let cs = core.clip.statusText
        clipLine.title = cs.isEmpty ? "剪贴板同步：正常" : cs
        var warns: [String] = []
        if !core.tapOK || !AXIsProcessTrusted() { warns.append("缺辅助功能权限") }
        if !CGPreflightListenEventAccess() { warns.append("缺输入监控权限") }
        if core.secureInputWarning || IsSecureEventInputEnabled() { warns.append("有程序开着安全输入") }
        warnLine.title = warns.isEmpty ? "权限正常" : "⚠️ " + warns.joined(separator: "、")
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        let ips = localLANAddresses()
        addrLine.title = ips.isEmpty ? "本机地址：没连网" : "本机地址：" + ips.joined(separator: "、") + "（填到 Windows 设置里）"
    }

    private func sideName(_ s: String) -> String {
        ["left": "左", "right": "右", "top": "上", "bottom": "下"][s] ?? s
    }

    @objc private func openSettings() {
        if settingsWindow == nil {
            let m = SettingsModel(core: core)
            model = m
            let host = NSHostingController(rootView: SettingsView(m: m))
            let w = NSWindow(contentViewController: host)
            w.title = "DuoInput 设置"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            settingsWindow = w
        } else {
            model?.reload()
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.center()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func settingsChangedExternally() { model?.reload() }

    @objc private func lockBoth() { core.lockBoth() }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                Log.i("已取消开机自启")
            } else {
                try SMAppService.mainApp.register()
                Log.i("已设为开机自启")
            }
        } catch {
            Log.e("开机自启设置失败：\(error)")
            notify("开机自启设置失败：\(error.localizedDescription)")
        }
    }

    @objc private func checkPerms() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let ax = AXIsProcessTrustedWithOptions(opts)
        let listen = CGRequestListenEventAccess()
        let post = CGRequestPostEventAccess()
        Log.i("权限检查：辅助功能=\(ax) 输入监控=\(listen) 发送事件=\(post)")
        if !core.tapOK { core.installTap() }
        _ = PromptPanel.show(title: "权限检查", message: """
        辅助功能：\(ax ? "已给" : "没给")
        输入监控：\(listen ? "已给" : "没给")
        发送事件：\(post ? "已给" : "没给")

        没给的请到「系统设置 → 隐私与安全性」里，在「辅助功能」和「输入监控」两项里打开「DuoInput」。
        """, buttons: [("好", {})])
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(Paths.logs.appendingPathComponent("duoinput.log"))
    }

    @objc private func quit() {
        core.resetModes(reason: "退出")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
    }

    // MARK: 配对、通知

    private var pairingTag: String?
    private var pairingPanel: PromptPanel?

    /// 配对窗（不阻塞主线程）；连接关掉（超时/对方拒绝）时 dismissPairing 会把它关掉
    func showPairing(tag: String, peerName: String, code: String, decide: @escaping (Bool) -> Void) {
        if pairingTag != nil {
            Log.w("已有配对窗在等，新的配对请求（\(tag)）先拒绝")
            decide(false)
            return
        }
        pairingTag = tag
        pairingPanel = PromptPanel.show(
            title: "和「\(peerName)」配对",
            message: "配对码：\(code)\n\n请看另一台电脑上显示的是不是也是这 6 位数字。一致才点「一致」。",
            buttons: [("一致", { [weak self] in self?.pairingDone(); decide(true) }),
                      ("不一致", { [weak self] in self?.pairingDone(); decide(false) })])
    }

    private func pairingDone() {
        pairingTag = nil
        pairingPanel = nil
    }

    func dismissPairing(tag: String) {
        guard pairingTag == tag else { return }
        Log.i("配对连接已关闭，关掉配对弹窗")
        pairingPanel?.close()
        pairingDone()
    }

    func notify(_ text: String) {
        Log.i("通知：\(text)")
        let c = UNMutableNotificationContent()
        c.title = "DuoInput"
        c.body = text
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil)
        UNUserNotificationCenter.current().add(req) { _ in }
    }
}

// MARK: - 设置窗口

final class SettingsModel: ObservableObject {
    unowned let core: Core
    @Published var s: Settings { didSet { if !reloading { core.applySettings(s) } } }
    private var reloading = false

    init(core: Core) {
        self.core = core
        s = core.settings
    }

    func reload() {
        reloading = true
        s = core.settings
        reloading = false
    }

    var maxGB: Double {
        get { Double(s.maxFileBytes) / 1_073_741_824 }
        set { s.maxFileBytes = UInt64(max(0.1, newValue) * 1_073_741_824) }
    }

    var paired: [TrustedPeer] { TrustStore.load() }
}

struct SettingsView: View {
    @ObservedObject var m: SettingsModel
    @State private var pairedList: [TrustedPeer] = TrustStore.load()

    var body: some View {
        Form {
            Section("屏幕摆放") {
                Picker("Windows 在 Mac 的", selection: $m.s.peerSide) {
                    Text("左边").tag("left"); Text("右边").tag("right")
                    Text("上边").tag("top"); Text("下边").tag("bottom")
                }
                Toggle("屏蔽屏幕四角（角落不穿越）", isOn: $m.s.blockCorners)
                Picker("穿越时需要按住", selection: $m.s.crossModifier) {
                    Text("不用").tag("none"); Text("⇧ Shift").tag("shift"); Text("⌃ Control").tag("ctrl")
                    Text("⌥ Option").tag("alt"); Text("⌘ Command").tag("cmd")
                }
            }
            Section("键盘和鼠标") {
                Toggle("交换 Ctrl 和 ⌘（Windows 的 Ctrl+C = Mac 的 ⌘C）", isOn: $m.s.swapCtrlCmd)
                HStack {
                    Text("鼠标速度（Windows 控制 Mac 时）")
                    Slider(value: $m.s.mouseSpeed, in: 0.3...3.0)
                    Text(String(format: "%.1f×", m.s.mouseSpeed)).monospacedDigit().frame(width: 40)
                }
                HStack {
                    Text("滚轮速度")
                    Slider(value: $m.s.scrollSpeed, in: 0.3...3.0)
                    Text(String(format: "%.1f×", m.s.scrollSpeed)).monospacedDigit().frame(width: 40)
                }
                Toggle("上下滚动反向", isOn: $m.s.invertScrollV)
                Toggle("左右滚动反向", isOn: $m.s.invertScrollH)
            }
            Section("剪贴板和文件") {
                Toggle("同步文字", isOn: $m.s.syncText)
                Toggle("同步图片", isOn: $m.s.syncImage)
                Toggle("同步文件和文件夹", isOn: $m.s.syncFiles)
                HStack {
                    Text("单次文件上限")
                    Slider(value: Binding(get: { m.maxGB }, set: { m.maxGB = $0 }), in: 0.5...32, step: 0.5)
                    Text(String(format: "%.1f GB", m.maxGB)).monospacedDigit().frame(width: 60)
                }
            }
            Section("已配对的电脑") {
                if pairedList.isEmpty {
                    Text("还没有配对").foregroundColor(.secondary)
                }
                ForEach(pairedList, id: \.id) { p in
                    HStack {
                        Text("\(p.name)（\(p.os)）")
                        Spacer()
                        Button("取消配对") {
                            TrustStore.remove(id: p.id)
                            pairedList = TrustStore.load()
                        }
                    }
                }
            }
            Section("高级") {
                Toggle("调试口（127.0.0.1:24811，只在测试时开）", isOn: $m.s.debugPort)
                Text("救命热键：⌃⌥⇧Esc 立刻把键鼠拉回 Mac").font(.footnote).foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 640)
    }
}

// MARK: - 不阻塞主线程的提示窗（NSAlert.runModal 会堵住主队列：连接、心跳都停）

final class PromptPanel: NSObject, NSWindowDelegate {
    private static var open: [PromptPanel] = []
    private let window: NSPanel
    private var actions: [() -> Void] = []
    private var finished = false

    private init(title: String, message: String, buttons: [(String, () -> Void)]) {
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 180),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = title
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.delegate = self
        let v = NSView(frame: window.contentRect(forFrameRect: window.frame))
        let label = NSTextField(wrappingLabelWithString: message)
        label.font = .systemFont(ofSize: 13)
        label.frame = NSRect(x: 20, y: 60, width: 380, height: 100)
        v.addSubview(label)
        var x: CGFloat = 400
        for (i, b) in buttons.enumerated() {
            let btn = NSButton(title: b.0, target: self, action: #selector(clicked(_:)))
            btn.tag = i
            btn.bezelStyle = .rounded
            btn.sizeToFit()
            btn.frame.size.width = max(btn.frame.width, 90)
            x -= btn.frame.width
            btn.frame.origin = NSPoint(x: x, y: 16)
            x -= 10
            if i == 0 { btn.keyEquivalent = "\r" }
            v.addSubview(btn)
            actions.append(b.1)
        }
        window.contentView = v
    }

    @discardableResult
    static func show(title: String, message: String, buttons: [(String, () -> Void)]) -> PromptPanel {
        let p = PromptPanel(title: title, message: message, buttons: buttons)
        open.append(p)
        p.window.center()
        NSApp.activate(ignoringOtherApps: true)
        p.window.makeKeyAndOrderFront(nil)
        return p
    }

    @objc private func clicked(_ sender: NSButton) {
        guard !finished else { return }
        finished = true
        let a = actions[sender.tag]
        close()
        a()
    }

    /// 程序关闭（不触发任何按钮动作）
    func close() {
        finished = true
        window.orderOut(nil)
        window.close()
        PromptPanel.open.removeAll { $0 === self }
    }

    /// 用户点了窗口的关闭按钮 = 选最后一个按钮（「不一致」/「好」）
    func windowWillClose(_ notification: Notification) {
        guard !finished else { return }
        finished = true
        PromptPanel.open.removeAll { $0 === self }
        actions.last?()
    }
}
