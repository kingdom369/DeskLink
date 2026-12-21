import Foundation
import AppKit
import CoreGraphics
import Carbon
import ApplicationServices

/// event tap 回调（C 函数指针，不能捕获上下文，转给 Core.shared）
private func tapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                         refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    Core.shared.handleTap(type, event)
}

/// 总调度：连接、模式（本机 / 控制对方 / 被对方控制）、event tap、心跳。全部在主线程。
final class Core: NSObject, PeerConnDelegate {
    static let shared = Core()

    enum Mode: String { case local, controlling, controlled }

    var settings = Settings.load()
    let injector = Injector()
    let server = Server()
    private(set) var mainConn: PeerConn?
    private(set) var fileConn: PeerConn?
    private(set) var mode = Mode.local { didSet { NetHints.shared.setCrossing(mode != .local) } }
    private(set) var rttMs: Int = -1 { didSet { NetHints.shared.setRtt(rttMs) } }
    private(set) var tapOK = false
    private(set) var secureInputWarning = false
    private(set) var lastNotice = ""
    var peerName: String { mainConn?.peerName ?? "" }

    var ui: StatusUI!
    var clip: ClipManager!
    var drop: DropStrip!
    var debugServer: DebugServer?
    private var debugFlag = false

    private var tap: CFMachPort?
    private var tapWarned = false
    private var heartbeat: Timer?

    // 控制对方时
    private var pendingDX = 0.0, pendingDY = 0.0, flushScheduled = false
    private(set) var remoteHeld = Set<UInt32>()
    private var skipMoves = 0
    private var enterPos = 0.5
    private var prevApp: NSRunningApplication?
    private var covers: [NSWindow] = []
    private var cursorHidden = false
    private let localSrc = CGEventSource(stateID: .combinedSessionState)

    // 本机模式下物理按着的键
    private var localHeldVKs = Set<UInt16>()
    private var localHeldMods = Set<UInt16>()

    // 被控时检测本机真实输入
    private var takeoverAccum = 0.0
    private var takeoverAccumAt: TimeInterval = 0

    private(set) var sentCount = 0
    /// 调试口比对用：进入远控次数、收到 RETURN 次数
    private(set) var remoteCount = 0
    private(set) var returnCount = 0
    /// 连接代数：每次 main 连接变化 +1，延迟发送的位移只发给同一代连接
    private var connGen = 0
    /// 远控时按下的键当时映射成了什么（抬起用同一个映射，防 CONFIG 中途改 swapCtrlCmd）
    private var downMap: [UInt32: UInt32] = [:]

    // MARK: 启动

    func start(debug: Bool) {
        debugFlag = debug
        injector.settings = { [unowned self] in self.settings }
        clip = ClipManager(core: self)
        drop = DropStrip(core: self)
        ui = StatusUI(core: self)
        ui.setup()
        Screens.refresh()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { _ in Screens.refresh() }
        let wc = NSWorkspace.shared.notificationCenter
        wc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Screens.refresh()
            self?.screenStateChanged("唤醒")
        }
        wc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screenStateChanged("睡眠")
        }
        wc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screenStateChanged("切换用户")
        }
        // 锁屏通知不是正式 API（DTS 说只能当提示用），收到就松键，不靠它做别的
        DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"),
                                                            object: nil, queue: .main) { [weak self] _ in
            self?.screenStateChanged("锁屏")
        }
        DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"),
                                                            object: nil, queue: .main) { _ in
            Log.i("解锁")
        }
        server.delegate = self
        server.start()
        installTap()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(heartbeat!, forMode: .common)
        clip.start()
        updateDebugPort()
        Log.i("DuoInput 启动；Windows 在 Mac 的 \(settings.peerSide) 边")
    }

    func updateDebugPort() {
        let want = debugFlag || settings.debugPort
        if want, debugServer == nil {
            debugServer = DebugServer(core: self)
            debugServer?.start()
        } else if !want, let d = debugServer {
            d.stop()
            debugServer = nil
        }
    }

    // MARK: event tap

    func installTap() {
        guard tap == nil else { return }
        var mask: CGEventMask = 0
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                    .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged,
                                    .otherMouseDragged, .scrollWheel, .keyDown, .keyUp, .flagsChanged]
        for t in types { mask |= CGEventMask(1) << CGEventMask(t.rawValue) }
        mask |= CGEventMask(1) << 14   // NX_SYSDEFINED（媒体键）
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: tapCallback, userInfo: nil) else {
            if !tapWarned {
                tapWarned = true
                Log.w("建 event tap 失败（多半是没给辅助功能权限），每 3 秒自动重试")
                if !AXIsProcessTrusted() {
                    // 弹一次系统授权提示，把本程序加进「辅助功能」列表，用户只需打开开关
                    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                    _ = AXIsProcessTrustedWithOptions(opts)
                }
            }
            tapOK = false
            ui?.update()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.installTap() }
            return
        }
        tap = t
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        tapOK = true
        tapWarned = false
        Log.i("event tap 已建好")
        ui?.update()
    }

    func handleTap(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            Log.w("event tap 被系统停用（\(type.rawValue)），立即重开")
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return pass
        }
        let ours = event.getIntegerValueField(.eventSourceUserData) == kMagic
        if type == .leftMouseDown || type == .leftMouseUp || type == .leftMouseDragged {
            drop.track(type, event.location)
        }
        switch mode {
        case .local:
            if !ours {
                trackLocal(type, event)
                if type == .mouseMoved { checkCrossing(event) }
            }
            return pass
        case .controlled:
            if !ours { checkTakeover(type, event) }
            return pass
        case .controlling:
            if ours { return pass }
            return forward(type, event) ? nil : pass
        }
    }

    // MARK: 本机模式

    private func trackLocal(_ type: CGEventType, _ e: CGEvent) {
        let vk = UInt16(e.getIntegerValueField(.keyboardEventKeycode))
        switch type {
        case .keyDown: localHeldVKs.insert(vk)
        case .keyUp: localHeldVKs.remove(vk)
        case .flagsChanged:
            if let m = KeyMap.modByVK[vk] {
                if e.flags.rawValue & m.device != 0 { localHeldMods.insert(vk) } else { localHeldMods.remove(vk) }
            }
        default: break
        }
        if type != .mouseMoved || abs(e.getDoubleValueField(.mouseEventDeltaX)) + abs(e.getDoubleValueField(.mouseEventDeltaY)) > 2 {
            clip.becameActiveIfPending()
        }
    }

    private func checkCrossing(_ e: CGEvent) {
        guard mainConn?.isReady == true, !drop.isVisible else { return }
        let loc = e.location
        let dx = e.getDoubleValueField(.mouseEventDeltaX)
        let dy = e.getDoubleValueField(.mouseEventDeltaY)
        let d = Screens.nearest(to: loc)
        let side = settings.peerSide
        let pushing: Bool
        switch side {
        case "left": pushing = dx < 0 && loc.x <= d.minX + 0.5
        case "right": pushing = dx > 0 && loc.x >= d.maxX - 1.5
        case "top": pushing = dy < 0 && loc.y <= d.minY + 0.5
        default: pushing = dy > 0 && loc.y >= d.maxY - 1.5
        }
        guard pushing, !Screens.hasNeighbor(of: d, side: side, at: loc) else { return }
        if settings.blockCorners {
            let c: CGFloat = 20
            if side == "left" || side == "right" {
                if loc.y < d.minY + c || loc.y > d.maxY - 1 - c { return }
            } else {
                if loc.x < d.minX + c || loc.x > d.maxX - 1 - c { return }
            }
        }
        let need: CGEventFlags?
        switch settings.crossModifier {
        case "shift": need = .maskShift
        case "ctrl": need = .maskControl
        case "alt": need = .maskAlternate
        case "cmd": need = .maskCommand
        default: need = nil
        }
        if let need = need, !e.flags.contains(need) { return }
        startControlling(pos: Screens.edgePos(loc, side: side), at: loc)
    }

    // MARK: 控制对方

    private func startControlling(pos: Double, at loc: CGPoint) {
        guard let c = mainConn, c.isReady else { return }
        mode = .controlling
        remoteCount += 1
        enterPos = pos
        // 锁屏/睡眠/安全输入期间可能漏了抬起：用系统真实按键状态校准
        calibrateLocalKeys()
        // 本机补抬起按着的键，修饰键带过去
        var mods: UInt32 = 0
        for vk in localHeldMods {
            if let m = KeyMap.modByVK[vk] { mods |= 1 << (m.hid - 0xE0) }
        }
        for vk in localHeldVKs { postLocalKey(vk, down: false) }
        releaseLocalMods()
        localHeldVKs.removeAll()
        remoteHeld.removeAll()
        downMap.removeAll()
        var sendMods: UInt32 = 0
        for bit in 0..<8 where mods & (1 << UInt32(bit)) != 0 {
            let orig = KeyMap.usage(page: KeyMap.pageKeyboard, 0xE0 + UInt32(bit))
            let mapped = settings.swapCtrlCmd ? KeyMap.swapCtrlCmd(orig) : orig
            downMap[orig] = mapped
            remoteHeld.insert(mapped)
            sendMods |= 1 << ((mapped & 0xFFFF) - 0xE0)
        }
        var b = Data(); b.appendF32(Float(pos)); b.appendBE(sendMods)
        send(MsgType.ENTER, b)
        hideCursor(near: loc)
        secureInputWarning = IsSecureEventInputEnabled()
        if secureInputWarning {
            Log.w("进入远控时 Mac 开着安全输入，键盘可能发不过去")
            notify("Mac 上有程序开着「安全输入」（多半是密码框），键盘按键可能发不到 Windows。")
        }
        Log.i(String(format: "开始控制 Windows（pos=%.3f mods=%d）", pos, sendMods))
        ui.update()
    }

    /// 退出远控。returnPos=nil 表示回到进入时的位置。
    func stopControlling(returnPos: Double?, sendLeave: Bool) {
        guard mode == .controlling else { return }
        flushMoves()
        if sendLeave { send(MsgType.LEAVE, Data()) }
        mode = .local
        let p = Screens.pointOnEdge(side: settings.peerSide, pos: returnPos ?? enterPos, inset: 3)
        showCursor(at: p)
        // 对方那边松开了；本机物理还按着的修饰键补按下，组合键能接着用
        let hid = CGEventSource.flagsState(.hidSystemState).rawValue
        for (orig, _) in downMap {
            if orig >> 16 == KeyMap.pageKeyboard, let m = KeyMap.modByHID[orig & 0xFFFF], hid & m.device != 0 {
                localHeldMods.insert(m.vk)
                postLocalKey(m.vk, down: true)
            }
        }
        remoteHeld.removeAll()
        downMap.removeAll()
        secureInputWarning = false
        Log.i("退出远控\(returnPos != nil ? "（光标回来了）" : "")")
        clip.becameActive()
        ui.update()
    }

    /// 本机补发一个键。修饰键用 flagsChanged，flags 取 localHeldMods 当前集合（调用方先改集合）。
    private func postLocalKey(_ vk: UInt16, down: Bool) {
        guard let e = CGEvent(keyboardEventSource: localSrc, virtualKey: vk, keyDown: down) else { return }
        if KeyMap.modByVK[vk] != nil {
            e.type = .flagsChanged
            var raw: UInt64 = 0
            for h in localHeldMods {
                if let mm = KeyMap.modByVK[h] { raw |= mm.mask.rawValue | mm.device }
            }
            e.flags = CGEventFlags(rawValue: raw)
        }
        e.setIntegerValueField(.eventSourceUserData, value: kMagic)
        e.post(tap: .cghidEventTap)
    }

    /// 一个个松开本机修饰键，每次的 flags 是剩下的那些。
    /// Mac 上单独按下再松开 ⌘/⌥/⌃ 系统没有默认动作（没有 Windows 那种 Alt 激活菜单栏），所以不用插假键。
    private func releaseLocalMods() {
        for vk in Array(localHeldMods) {
            localHeldMods.remove(vk)
            postLocalKey(vk, down: false)
        }
    }

    /// 用系统真实按键状态校准本地按键记录（防锁屏/睡眠/安全输入期间漏掉抬起）
    private func calibrateLocalKeys() {
        let hid = CGEventSource.flagsState(.hidSystemState).rawValue
        localHeldMods = Set(localHeldMods.filter { vk in
            guard let m = KeyMap.modByVK[vk] else { return false }
            return hid & m.device != 0
        })
        // 记录里漏掉、但实际按着的修饰键也补上
        for m in KeyMap.mods where hid & m.device != 0 { localHeldMods.insert(m.vk) }
        localHeldVKs = Set(localHeldVKs.filter { CGEventSource.keyState(.hidSystemState, key: $0) })
    }

    /// 锁屏/唤醒/切换用户：本地按键记录清空
    func clearLocalKeys() {
        localHeldVKs.removeAll()
        localHeldMods.removeAll()
    }

    private func hideCursor(near loc: CGPoint) {
        CGAssociateMouseAndMouseCursorPosition(0)
        prevApp = NSWorkspace.shared.frontmostApplication
        if prevApp?.bundleIdentifier == Bundle.main.bundleIdentifier { prevApp = nil }
        covers = NSScreen.screens.map { s in
            let w = NSWindow(contentRect: s.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.level = .screenSaver
            w.isOpaque = false
            w.backgroundColor = NSColor(white: 0, alpha: 0.01)
            w.hasShadow = false
            w.ignoresMouseEvents = false
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            w.isReleasedWhenClosed = false
            w.orderFrontRegardless()
            return w
        }
        NSApp.activate(ignoringOtherApps: true)
        if !cursorHidden { NSCursor.hide(); cursorHidden = true }
        let d = Screens.nearest(to: loc)
        CGWarpMouseCursorPosition(CGPoint(x: d.midX, y: d.midY))
        skipMoves = 2
    }

    private func showCursor(at p: CGPoint) {
        CGWarpMouseCursorPosition(p)
        CGAssociateMouseAndMouseCursorPosition(1)
        if cursorHidden { NSCursor.unhide(); cursorHidden = false }
        for w in covers { w.orderOut(nil) }
        covers.removeAll()
        if let app = prevApp { app.activate(options: []) }
        prevApp = nil
    }

    /// 远控时把本机事件转发出去。返回 true = 吞掉。
    private func forward(_ type: CGEventType, _ e: CGEvent) -> Bool {
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if skipMoves > 0 { skipMoves -= 1; return true }
            let dx = e.getDoubleValueField(.mouseEventDeltaX)
            let dy = e.getDoubleValueField(.mouseEventDeltaY)
            if abs(dx) > 400 || abs(dy) > 400 { return true }   // warp 后的离群跳变
            pendingDX += dx; pendingDY += dy
            if !flushScheduled {
                flushScheduled = true
                let gen = connGen
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.004) { [weak self] in
                    guard let self = self, self.connGen == gen else { return }
                    self.flushMoves()
                }
            }
            return true
        case .leftMouseDown, .leftMouseUp:
            sendButton(1, down: type == .leftMouseDown); return true
        case .rightMouseDown, .rightMouseUp:
            sendButton(2, down: type == .rightMouseDown); return true
        case .otherMouseDown, .otherMouseUp:
            let n = e.getIntegerValueField(.mouseEventButtonNumber)
            let b: UInt8 = n == 3 ? 4 : (n == 4 ? 5 : 3)
            sendButton(b, down: type == .otherMouseDown); return true
        case .scrollWheel:
            flushMoves()
            let cont = e.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            let dy: Int32, dx: Int32
            if cont {
                dy = Int32((e.getDoubleValueField(.scrollWheelEventPointDeltaAxis1) * 12).rounded())
                dx = Int32((-e.getDoubleValueField(.scrollWheelEventPointDeltaAxis2) * 12).rounded())
            } else {
                dy = Int32((e.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) * 120).rounded())
                dx = Int32((-e.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2) * 120).rounded())
            }
            if dy != 0 || dx != 0 {
                var b = Data(); b.appendBE(dy); b.appendBE(dx); b.append(cont ? 1 : 0)
                send(MsgType.WHEEL, b)
            }
            return true
        case .keyDown, .keyUp:
            let vk = UInt16(e.getIntegerValueField(.keyboardEventKeycode))
            let down = type == .keyDown
            let need: CGEventFlags = [.maskControl, .maskAlternate, .maskShift]
            // 热键判定用系统真实修饰键状态（不信本程序自己的记录）
            let real = CGEventSource.flagsState(.hidSystemState)
            if down, vk == KeyMap.vkEscape, real.intersection([.maskControl, .maskAlternate, .maskShift, .maskCommand]) == need {
                Log.i("救命热键：退出远控")
                stopControlling(returnPos: nil, sendLeave: true)
                return true
            }
            let rep = e.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if let c = KeyMap.vkMediaToConsumer[vk] {
                sendKey(KeyMap.usage(page: KeyMap.pageConsumer, c), down: down, rep: rep)
            } else if let h = KeyMap.vkToHID[vk] {
                sendKey(KeyMap.usage(page: KeyMap.pageKeyboard, h), down: down, rep: rep)
            }
            return true
        case .flagsChanged:
            let vk = UInt16(e.getIntegerValueField(.keyboardEventKeycode))
            if vk == KeyMap.vkCapsLock {
                sendKey(KeyMap.usage(page: KeyMap.pageKeyboard, 0x39), down: true, rep: false)
                sendKey(KeyMap.usage(page: KeyMap.pageKeyboard, 0x39), down: false, rep: false)
            } else if let m = KeyMap.modByVK[vk] {
                sendKey(KeyMap.usage(page: KeyMap.pageKeyboard, m.hid), down: e.flags.rawValue & m.device != 0, rep: false)
            }
            return true
        default:
            if type.rawValue == 14, let ns = NSEvent(cgEvent: e), ns.subtype.rawValue == 8 {
                let d1 = ns.data1
                let nx = (d1 & 0xFFFF_0000) >> 16
                let state = (d1 & 0xFF00) >> 8
                if let c = KeyMap.nxToConsumer[nx] {
                    sendKey(KeyMap.usage(page: KeyMap.pageConsumer, c), down: state == 0xA, rep: d1 & 1 != 0)
                    return true
                }
            }
            return false
        }
    }

    func flushMoves() {
        flushScheduled = false
        guard pendingDX != 0 || pendingDY != 0 else { return }
        var b = Data(); b.appendF32(Float(pendingDX)); b.appendF32(Float(pendingDY))
        pendingDX = 0; pendingDY = 0
        send(MsgType.MOVE, b)
    }

    private func sendButton(_ btn: UInt8, down: Bool) {
        flushMoves()
        send(MsgType.BUTTON, Data([btn, down ? 1 : 0]))
    }

    private func sendKey(_ usage: UInt32, down: Bool, rep: Bool) {
        flushMoves()
        let u: UInt32
        if down {
            u = downMap[usage] ?? (settings.swapCtrlCmd ? KeyMap.swapCtrlCmd(usage) : usage)
            downMap[usage] = u
            remoteHeld.insert(u)
        } else {
            u = downMap.removeValue(forKey: usage) ?? (settings.swapCtrlCmd ? KeyMap.swapCtrlCmd(usage) : usage)
            remoteHeld.remove(u)
        }
        var b = Data(); b.appendBE(u); b.append(down ? 1 : 0); b.append(rep ? 1 : 0)
        send(MsgType.KEY, b)
    }

    // MARK: 被控

    private func checkTakeover(_ type: CGEventType, _ e: CGEvent) {
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let now = ProcessInfo.processInfo.systemUptime
            if now - takeoverAccumAt > 0.5 { takeoverAccum = 0 }
            takeoverAccumAt = now
            takeoverAccum += abs(e.getDoubleValueField(.mouseEventDeltaX)) + abs(e.getDoubleValueField(.mouseEventDeltaY))
            if takeoverAccum > 3 { takeover() }
        case .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
            takeover()
        default: break
        }
    }

    private func takeover() {
        guard mode == .controlled else { return }
        send(MsgType.TAKEOVER, Data())
        injector.releaseAll()
        mode = .local
        Log.i("本机有人在用，收回控制（TAKEOVER）")
        clip.becameActive()
        ui.update()
    }

    private func handleEnter(pos: Double, mods: UInt32) {
        if mode == .controlling { stopControlling(returnPos: nil, sendLeave: false) }
        mode = .controlled
        takeoverAccum = 0
        injector.enter(side: settings.peerSide, pos: pos, mods: mods)
        Log.i(String(format: "Windows 进来了（pos=%.3f mods=%d）", pos, mods))
        clip.becameActive()
        ui.update()
    }

    /// 锁屏/睡眠/唤醒/切换用户：
    /// - 被控中：松开所有注入的键，但保持被控（笔记本还要能在 Mac 锁屏界面输密码）
    /// - 控制对方中：退出远控
    /// - 本地按键记录清空
    private func screenStateChanged(_ why: String) {
        Log.i("\(why)：松开按键、清本地按键记录")
        clearLocalKeys()
        switch mode {
        case .controlled: injector.releaseAll()
        case .controlling: stopControlling(returnPos: nil, sendLeave: true)
        case .local: break
        }
        ui?.update()
    }

    /// 断线、换连接、退出：不管什么状态都回到本机并松开所有键
    func resetModes(reason: String) {
        if mode == .controlling { stopControlling(returnPos: nil, sendLeave: mainConn?.isReady == true) }
        if mode == .controlled {
            injector.releaseAll()
            mode = .local
        }
        Log.i("状态复位：\(reason)")
        ui?.update()
    }

    // MARK: 心跳

    private func tick() {
        if let c = mainConn, c.isReady {
            if monoMs() &- c.lastRecv > 1500 {
                Log.w("心跳超时，断开")
                c.close("心跳超时")
            } else {
                var b = Data(); b.appendBE(monoMs())
                c.send(MsgType.PING, b)
                if mode == .controlling {
                    var k = Data([UInt8(min(remoteHeld.count, 255))])
                    for u in remoteHeld.prefix(255) { k.appendBE(u) }
                    c.send(MsgType.KEYSYNC, k)
                }
            }
        }
        ui.update()
    }

    // MARK: 发送

    func send(_ type: UInt8, _ body: Data) {
        guard let c = mainConn, c.isReady else { return }
        sentCount += 1
        if mode == .controlling, type == MsgType.MOVE || type == MsgType.KEY || type == MsgType.BUTTON || type == MsgType.WHEEL {
            NetHints.shared.markInput()   // 跨屏键鼠输入：文件流让路
        }
        c.send(type, body)
    }

    func sendConfig() {
        let j: [String: Any] = [
            "rev": settings.rev, "peerSide": settings.peerSide, "swapCtrlCmd": settings.swapCtrlCmd,
            "addrs": localLANAddresses(), "name": hostDisplayName(),
        ]
        if let d = try? JSONSerialization.data(withJSONObject: j) { send(MsgType.CONFIG, d) }
    }

    /// 设置窗口改了设置
    func applySettings(_ new: Settings) {
        let layoutChanged = new.peerSide != settings.peerSide || new.swapCtrlCmd != settings.swapCtrlCmd
        settings = new
        if layoutChanged {
            settings.rev = nowMs()
            sendConfig()
        }
        settings.save()
        updateDebugPort()
        ui.update()
    }

    // MARK: PeerConnDelegate

    func connReady(_ c: PeerConn) {
        // 仅 --debug：本机回环的测试连接在用时，外来连接先拒绝（防止和自动重连互相顶掉）
        if debugFlag, !c.isLoopback {
            let cur = c.channel == "file" ? fileConn : mainConn
            if let cur = cur, cur.isReady, cur.isLoopback {
                c.close("本机调试测试占用中，稍后重连")
                return
            }
        }
        if c.channel == "file" {
            if let old = fileConn, old !== c { old.close("被新的 file 通道替换") }
            fileConn = c
            Log.i("file 通道就绪")
            clip.fileConnReady(c)
        } else {
            if let old = mainConn, old !== c {
                resetModes(reason: "换连接")
                old.close("被新的 main 连接替换")
            }
            // 换连接：上一条连接攒下的位移作废，不会发到新连接上
            connGen &+= 1
            pendingDX = 0; pendingDY = 0; flushScheduled = false
            mainConn = c
            rttMs = -1
            Log.i("已连接：\(c.peerName)（\(c.remoteDescription)）")
            sendConfig()
            notify("已连接 \(c.peerName)")
        }
        ui.update()
    }

    func connClosed(_ c: PeerConn, reason: String) {
        ui.dismissPairing(tag: c.tag)
        if c === mainConn {
            connGen &+= 1
            pendingDX = 0; pendingDY = 0
            mainConn = nil
            rttMs = -1
            resetModes(reason: "断线：\(reason)")
        }
        if c === fileConn {
            fileConn = nil
            clip.fileConnLost()
        }
        ui.update()
    }

    /// 测试专用：自动应答配对（"accept"/"reject"），只在 --debug 启动、且连接来自 127.0.0.1 时生效
    var testAutoPair: String?
    var debugEnabled: Bool { debugFlag }

    func connNeedsPairing(_ c: PeerConn, code: String) {
        if debugFlag, c.isLoopback, let a = testAutoPair {
            Log.i("[\(c.tag)] 测试自动应答配对：\(a == "accept" ? "接受" : "拒绝")（不弹窗，配对码 \(code)）")
            c.pairDecision(a == "accept")
            return
        }
        ui.showPairing(tag: c.tag, peerName: c.peerName, code: code) { accept in c.pairDecision(accept) }
    }

    func connMessage(_ c: PeerConn, _ type: UInt8, _ body: Data) {
        if c.channel == "file" {
            clip.handleFileMessage(c, type, body)
            return
        }
        guard c === mainConn else { return }
        if mode == .controlled, type == MsgType.MOVE || type == MsgType.KEY || type == MsgType.BUTTON || type == MsgType.WHEEL {
            NetHints.shared.markInput()
        }
        var r = Reader(body)
        do {
            switch type {
            case MsgType.PONG:
                let t = try r.be(UInt64.self)
                let now = monoMs()
                if t <= now { rttMs = Int(now - t) }
            case MsgType.CONFIG:
                handleConfig(body)
            case MsgType.ENTER:
                let pos = Double(try r.f32())
                let mods = try r.be(UInt32.self)
                handleEnter(pos: pos, mods: mods)
            case MsgType.LEAVE:
                if mode == .controlled {
                    injector.releaseAll()
                    mode = .local
                    Log.i("Windows 收回控制（LEAVE）")
                    ui.update()
                }
            case MsgType.RETURN:
                let pos = Double(try r.f32())
                if mode == .controlling { returnCount += 1 }
                stopControlling(returnPos: pos, sendLeave: false)
            case MsgType.TAKEOVER:
                if mode == .controlling {
                    Log.i("Windows 那边有人在用（TAKEOVER）")
                    stopControlling(returnPos: nil, sendLeave: false)
                }
            case MsgType.MOVE:
                let dx = try r.f32(), dy = try r.f32()
                guard mode == .controlled else { return }
                if let rp = injector.move(dx: dx, dy: dy, peerSide: settings.peerSide) {
                    var b = Data(); b.appendF32(Float(rp))
                    send(MsgType.RETURN, b)
                    injector.releaseAll()
                    mode = .local
                    Log.i(String(format: "光标回到 Windows（pos=%.3f）", rp))
                    ui.update()
                }
            case MsgType.BUTTON:
                let b = try r.u8(), d = try r.u8()
                if mode == .controlled { injector.button(b, down: d != 0) }
            case MsgType.WHEEL:
                let dy = try r.be(Int32.self), dx = try r.be(Int32.self), f = try r.u8()
                if mode == .controlled { injector.wheel(dy: dy, dx: dx, continuous: f & 1 != 0) }
            case MsgType.KEY:
                let u = try r.be(UInt32.self), d = try r.u8(), rep = try r.u8()
                if mode == .controlled { injector.key(u, down: d != 0, repeat: rep != 0) }
            case MsgType.KEYSYNC:
                let n = Int(try r.u8())
                var set = Set<UInt32>()
                for _ in 0..<n { set.insert(try r.be(UInt32.self)) }
                if mode == .controlled { injector.keySync(set) }
            case MsgType.CLIP:
                clip.handleOffer(body)
            case MsgType.LOCK:
                Log.i("对方要求锁屏")
                lockScreen()
            case MsgType.NOTICE:
                let s = String(decoding: body, as: UTF8.self)
                lastNotice = s
                notify(s)
            default:
                Log.w(String(format: "未知消息 0x%02x", type))
            }
        } catch {
            Log.w(String(format: "消息 0x%02x 解析失败：%@", type, "\(error)"))
        }
    }

    private func handleConfig(_ body: Data) {
        guard let j = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return }
        let rev = (j["rev"] as? NSNumber)?.uint64Value ?? 0
        // Mac 永远是 R：rev 相同时以 I（Windows）为准
        guard rev >= settings.rev else {
            Log.i("对方 CONFIG 比本机旧（\(rev) < \(settings.rev)），保留本机")
            return
        }
        var changed = false
        if let side = j["peerSide"] as? String {
            let mine = Settings.opposite(side)
            if mine != settings.peerSide { settings.peerSide = mine; changed = true }
        }
        if let sw = j["swapCtrlCmd"] as? Bool, sw != settings.swapCtrlCmd { settings.swapCtrlCmd = sw; changed = true }
        if rev != settings.rev { settings.rev = rev; changed = true }
        if changed {
            settings.save()
            ui.settingsChangedExternally()
            Log.i("采用对方布局：Windows 在 Mac 的 \(settings.peerSide) 边，交换 Ctrl/⌘=\(settings.swapCtrlCmd)")
        }
    }

    // MARK: 其它

    func lockScreen() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["displaysleepnow"]
        try? p.run()
    }

    func lockBoth() {
        send(MsgType.LOCK, Data())
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.lockScreen() }
    }

    func notify(_ text: String) { ui?.notify(text) }

    /// 调试口：不经过 tap，合成一串无害事件发给 Windows
    func testSend(n: Int) -> [String: Any] {
        guard mainConn?.isReady == true else { return ["ok": false, "error": "未连接"] }
        var counts: [String: Int] = [:]
        var b = Data(); b.appendF32(0.5); b.appendBE(UInt32(0))
        send(MsgType.ENTER, b); counts["ENTER"] = 1
        for i in 0..<n {
            var m = Data(); m.appendF32(i % 2 == 0 ? 1 : -1); m.appendF32(0)
            send(MsgType.MOVE, m)
        }
        counts["MOVE"] = n
        let f18 = KeyMap.usage(page: KeyMap.pageKeyboard, 0x6D)
        let presses = max(1, min(n / 10, 50))
        for _ in 0..<presses {
            var kd = Data(); kd.appendBE(f18); kd.append(1); kd.append(0); send(MsgType.KEY, kd)
            var ku = Data(); ku.appendBE(f18); ku.append(0); ku.append(0); send(MsgType.KEY, ku)
        }
        counts["KEY_DOWN"] = presses; counts["KEY_UP"] = presses
        send(MsgType.LEAVE, Data()); counts["LEAVE"] = 1
        Log.i("test-send 发完：\(counts)")
        return ["ok": true, "sent": counts]
    }
}
