import Foundation
import AppKit
import CoreGraphics
import IOKit.pwr_mgt

// MARK: - 屏幕几何（CG 全局坐标：主屏左上为原点，单位是点）

enum Screens {
    static var displays: [CGRect] = query()

    private static func query() -> [CGRect] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let rects = ids.prefix(Int(count)).map { CGDisplayBounds($0) }
        return rects.isEmpty ? [CGRect(x: 0, y: 0, width: 1440, height: 900)] : rects
    }

    @discardableResult
    static func refresh() -> [CGRect] {
        displays = query()
        return displays
    }

    static var union: CGRect { displays.reduce(CGRect.null) { $0.union($1) } }

    static func display(containing p: CGPoint) -> CGRect? {
        displays.first { p.x >= $0.minX && p.x < $0.maxX && p.y >= $0.minY && p.y < $0.maxY }
    }

    static func nearest(to p: CGPoint) -> CGRect {
        if let d = display(containing: p) { return d }
        return displays.min { dist($0, p) < dist($1, p) }!
    }

    private static func dist(_ r: CGRect, _ p: CGPoint) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - (r.maxX - 1))
        let dy = max(r.minY - p.y, 0, p.y - (r.maxY - 1))
        return dx * dx + dy * dy
    }

    static func clamp(_ p: CGPoint, to r: CGRect) -> CGPoint {
        CGPoint(x: min(max(p.x, r.minX), r.maxX - 1), y: min(max(p.y, r.minY), r.maxY - 1))
    }

    /// 某块屏在 side 那条边外面紧挨着还有没有别的屏（在 along 位置）
    static func hasNeighbor(of d: CGRect, side: String, at p: CGPoint) -> Bool {
        let probe: CGPoint
        switch side {
        case "left": probe = CGPoint(x: d.minX - 1, y: p.y)
        case "right": probe = CGPoint(x: d.maxX, y: p.y)
        case "top": probe = CGPoint(x: p.x, y: d.minY - 1)
        default: probe = CGPoint(x: p.x, y: d.maxY)
        }
        return display(containing: probe) != nil
    }

    /// 点 p 在整条边上的位置（0..1，上/左为 0）
    static func edgePos(_ p: CGPoint, side: String) -> Double {
        let u = union
        if side == "left" || side == "right" {
            return Double(max(0, min(1, (p.y - u.minY) / max(u.height, 1))))
        }
        return Double(max(0, min(1, (p.x - u.minX) / max(u.width, 1))))
    }

    /// 在 side 那条最外侧的边上取 pos 对应的点（往里缩 inset 点）
    static func pointOnEdge(side: String, pos: Double, inset: CGFloat = 1) -> CGPoint {
        let u = union
        if side == "left" || side == "right" {
            let y = u.minY + CGFloat(pos) * (u.height - 1)
            let cands = displays.filter { y >= $0.minY && y < $0.maxY }
            let list = cands.isEmpty ? displays : cands
            if side == "left" {
                let d = list.min { $0.minX < $1.minX }!
                return clamp(CGPoint(x: d.minX + inset, y: y), to: d)
            } else {
                let d = list.max { $0.maxX < $1.maxX }!
                return clamp(CGPoint(x: d.maxX - 1 - inset, y: y), to: d)
            }
        } else {
            let x = u.minX + CGFloat(pos) * (u.width - 1)
            let cands = displays.filter { x >= $0.minX && x < $0.maxX }
            let list = cands.isEmpty ? displays : cands
            if side == "top" {
                let d = list.min { $0.minY < $1.minY }!
                return clamp(CGPoint(x: x, y: d.minY + inset), to: d)
            } else {
                let d = list.max { $0.maxY < $1.maxY }!
                return clamp(CGPoint(x: x, y: d.maxY - 1 - inset), to: d)
            }
        }
    }
}

// MARK: - 被控时往 Mac 注入事件

final class Injector {
    private let src: CGEventSource? = CGEventSource(stateID: .privateState)
    private(set) var pos = CGPoint.zero
    private var fx: Double = 0, fy: Double = 0       // 小数部分累计
    private(set) var heldKeys = Set<UInt32>()        // 注入过且没抬起的 HID usage（不含修饰键）
    private var heldModVKs = Set<UInt16>()
    private(set) var heldButtons = Set<UInt8>()
    private var capsOn = false
    private var lastClickBtn: UInt8 = 0
    private var lastClickTime: TimeInterval = 0
    private var lastClickPos = CGPoint.zero
    private var clickCount: Int64 = 1
    private var wheelRemV: Double = 0, wheelRemH: Double = 0
    private(set) var injectCount = 0
    var logEnabled = false
    private var logHandle: FileHandle?

    var settings: () -> Settings = { Settings() }

    // MARK: 日志（调试口 inject-log）

    func setLog(_ on: Bool) {
        logEnabled = on
        if on {
            let u = Paths.injectLog
            if !FileManager.default.fileExists(atPath: u.path) {
                FileManager.default.createFile(atPath: u.path, contents: nil)
            }
            logHandle = try? FileHandle(forWritingTo: u)
            _ = try? logHandle?.seekToEnd()
        } else {
            try? logHandle?.close()
            logHandle = nil
        }
    }

    private func log(_ s: String) {
        guard logEnabled, let h = logHandle else { return }
        h.write(Data("\(nowMs()) \(s)\n".utf8))
    }

    // MARK: 修饰键状态

    var currentFlags: CGEventFlags {
        var raw: UInt64 = 0
        for vk in heldModVKs {
            if let m = KeyMap.modByVK[vk] { raw |= m.mask.rawValue | m.device }
        }
        if capsOn { raw |= CGEventFlags.maskAlphaShift.rawValue }
        return CGEventFlags(rawValue: raw)
    }

    private func post(_ e: CGEvent) {
        e.setIntegerValueField(.eventSourceUserData, value: kMagic)
        e.post(tap: .cghidEventTap)
        injectCount += 1
        declareUserActive()
    }

    // 模拟出来的事件叫不醒黑掉的屏幕（12-21 实测），每秒最多一次向系统声明「用户在用」：
    // IOPMAssertionDeclareUserActivity 会点亮屏幕、推迟黑屏（IOPMLib.h 官方说明）
    private var lastActive: UInt64 = 0
    private var activeID: IOPMAssertionID = 0
    private func declareUserActive() {
        let now = DispatchTime.now().uptimeNanoseconds
        if now &- lastActive < 1_000_000_000 { return }
        lastActive = now
        _ = IOPMAssertionDeclareUserActivity("DuoInput 远程键鼠" as CFString, kIOPMUserActiveLocal, &activeID)
    }

    // MARK: 进入 / 离开

    func enter(side: String, pos p: Double, mods: UInt32) {
        Screens.refresh()
        pos = Screens.pointOnEdge(side: side, pos: p, inset: 1)
        fx = 0; fy = 0
        moveTo(pos, dx: 0, dy: 0)
        for bit in 0..<8 where mods & (1 << UInt32(bit)) != 0 {
            key(KeyMap.usage(page: KeyMap.pageKeyboard, 0xE0 + UInt32(bit)), down: true, repeat: false)
        }
        log("ENTER side=\(side) pos=\(String(format: "%.4f", p)) mods=\(mods)")
    }

    /// 松开所有注入过的键和鼠标键
    func releaseAll() {
        for b in heldButtons { button(b, down: false) }
        for u in heldKeys { key(u, down: false, repeat: false) }
        for vk in heldModVKs {
            if let m = KeyMap.modByVK[vk] { key(KeyMap.usage(page: KeyMap.pageKeyboard, m.hid), down: false, repeat: false) }
        }
        heldKeys.removeAll(); heldModVKs.removeAll(); heldButtons.removeAll()
        log("RELEASE_ALL")
    }

    // MARK: 鼠标

    /// 返回非 nil = 光标被推出了朝向对方的边（pos 0..1），调用方发 RETURN
    func move(dx: Float, dy: Float, peerSide: String) -> Double? {
        let s = settings().mouseSpeed
        fx += Double(dx) * s
        fy += Double(dy) * s
        let ix = fx.rounded(.towardZero), iy = fy.rounded(.towardZero)
        fx -= ix; fy -= iy
        log("MOVE \(dx) \(dy)")
        if ix == 0 && iy == 0 { return nil }
        let cur = pos
        let target = CGPoint(x: cur.x + CGFloat(ix), y: cur.y + CGFloat(iy))
        if Screens.display(containing: target) != nil {
            moveTo(target, dx: ix, dy: iy)
            return nil
        }
        let d = Screens.nearest(to: cur)
        var exited: String?
        if target.x < d.minX { exited = "left" } else if target.x >= d.maxX { exited = "right" }
        if target.y < d.minY { exited = exited ?? "top" } else if target.y >= d.maxY { exited = exited ?? "bottom" }
        if let ex = exited, ex == peerSide, heldButtons.isEmpty, !Screens.hasNeighbor(of: d, side: ex, at: cur) {
            return Screens.edgePos(cur, side: ex)
        }
        moveTo(Screens.clamp(target, to: d), dx: ix, dy: iy)
        return nil
    }

    private func moveTo(_ p: CGPoint, dx: Double, dy: Double) {
        pos = p
        let type: CGEventType
        let btn: CGMouseButton
        if heldButtons.contains(1) { type = .leftMouseDragged; btn = .left }
        else if heldButtons.contains(2) { type = .rightMouseDragged; btn = .right }
        else if !heldButtons.isEmpty { type = .otherMouseDragged; btn = .center }
        else { type = .mouseMoved; btn = .left }
        guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: btn) else { return }
        e.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
        e.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
        e.flags = currentFlags
        post(e)
    }

    func button(_ b: UInt8, down: Bool) {
        let type: CGEventType
        let cgb: CGMouseButton
        var number: Int64 = 0
        switch b {
        case 1: type = down ? .leftMouseDown : .leftMouseUp; cgb = .left
        case 2: type = down ? .rightMouseDown : .rightMouseUp; cgb = .right; number = 1
        case 3: type = down ? .otherMouseDown : .otherMouseUp; cgb = .center; number = 2
        case 4: type = down ? .otherMouseDown : .otherMouseUp; cgb = CGMouseButton(rawValue: 3)!; number = 3
        case 5: type = down ? .otherMouseDown : .otherMouseUp; cgb = CGMouseButton(rawValue: 4)!; number = 4
        default: return
        }
        if down {
            let now = ProcessInfo.processInfo.systemUptime
            let dist = hypot(pos.x - lastClickPos.x, pos.y - lastClickPos.y)
            if b == lastClickBtn, now - lastClickTime <= NSEvent.doubleClickInterval, dist <= 4 {
                clickCount += 1
            } else {
                clickCount = 1
            }
            lastClickBtn = b; lastClickTime = now; lastClickPos = pos
            heldButtons.insert(b)
        } else {
            heldButtons.remove(b)
        }
        guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: pos, mouseButton: cgb) else { return }
        e.setIntegerValueField(.mouseEventButtonNumber, value: number)
        e.setIntegerValueField(.mouseEventClickState, value: clickCount)
        e.flags = currentFlags
        post(e)
        log("BUTTON \(b) \(down ? 1 : 0) click=\(clickCount)")
    }

    /// dy>0 = 向前滚（看上面）；dx>0 = 向右。120 = 一格；连续时 12 = 1 像素。
    func wheel(dy: Int32, dx: Int32, continuous: Bool) {
        let st = settings()
        var vy = Double(dy) * st.scrollSpeed * (st.invertScrollV ? -1 : 1)
        var vx = Double(dx) * st.scrollSpeed * (st.invertScrollH ? -1 : 1)
        log("WHEEL \(dy) \(dx) \(continuous ? 1 : 0)")
        if continuous {
            vy /= 12; vx /= 12
            guard let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2,
                                  wheel1: Int32(vy.rounded()), wheel2: Int32((-vx).rounded()), wheel3: 0) else { return }
            e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            e.flags = currentFlags
            post(e)
        } else {
            wheelRemV += vy / 120
            wheelRemH += vx / 120
            let ly = wheelRemV.rounded(.towardZero), lx = wheelRemH.rounded(.towardZero)
            wheelRemV -= ly; wheelRemH -= lx
            if ly == 0 && lx == 0 { return }
            guard let e = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2,
                                  wheel1: Int32(ly), wheel2: Int32(-lx), wheel3: 0) else { return }
            e.flags = currentFlags
            post(e)
        }
    }

    // MARK: 键盘

    func key(_ usage: UInt32, down: Bool, repeat rep: Bool) {
        let page = usage >> 16, id = usage & 0xFFFF
        log("KEY \(String(format: "%08x", usage)) \(down ? 1 : 0) \(rep ? 1 : 0)")
        if page == KeyMap.pageConsumer {
            if let nx = KeyMap.consumerToNX[id] { media(nx, down: down, usage: usage) }
            return
        }
        guard page == KeyMap.pageKeyboard else { return }
        if let nx = KeyMap.keyboardMediaToNX[id] { media(nx, down: down, usage: usage); return }
        guard let vk = KeyMap.hidToVK[id] else { return }

        if let m = KeyMap.modByVK[vk] {
            if down { heldModVKs.insert(m.vk) } else { heldModVKs.remove(m.vk) }
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: down) else { return }
            e.type = .flagsChanged
            e.flags = currentFlags
            post(e)
            return
        }
        if vk == KeyMap.vkCapsLock {
            guard down, !rep else { return }   // 真键盘只在按下时切换
            capsOn.toggle()
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: true) else { return }
            e.type = .flagsChanged
            e.flags = currentFlags
            post(e)
            return
        }
        if down { heldKeys.insert(usage) } else { heldKeys.remove(usage) }
        guard let e = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: down) else { return }
        var f = currentFlags.rawValue
        if KeyMap.fnFlagVKs.contains(vk) { f |= CGEventFlags.maskSecondaryFn.rawValue }
        if KeyMap.numpadFlagVKs.contains(vk) { f |= CGEventFlags.maskNumericPad.rawValue }
        e.flags = CGEventFlags(rawValue: f)
        if rep { e.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        post(e)
    }

    private func media(_ nx: Int, down: Bool, usage: UInt32) {
        if down { heldKeys.insert(usage) } else { heldKeys.remove(usage) }
        let flags = down ? 0xA00 : 0xB00
        let data1 = (nx << 16) | flags
        guard let ev = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                          modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags)),
                                          timestamp: 0, windowNumber: 0, context: nil,
                                          subtype: 8, data1: data1, data2: -1),
              let cg = ev.cgEvent else { return }
        post(cg)
    }

    /// KEYSYNC：控制方说它那边还按着哪些键；不在列表里的全部松开（只松不按）
    func keySync(_ pressed: Set<UInt32>) {
        for u in heldKeys where !pressed.contains(u) { key(u, down: false, repeat: false) }
        for vk in heldModVKs {
            guard let m = KeyMap.modByVK[vk] else { continue }
            let u = KeyMap.usage(page: KeyMap.pageKeyboard, m.hid)
            if !pressed.contains(u) { key(u, down: false, repeat: false) }
        }
    }

    var isIdle: Bool { heldKeys.isEmpty && heldModVKs.isEmpty && heldButtons.isEmpty }
}
