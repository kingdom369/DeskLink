import Foundation
import Network
import CoreGraphics

/// 本机调试口 127.0.0.1:24811：一行 JSON 命令，回一行 JSON。默认关闭。
final class DebugServer {
    unowned let core: Core
    private var listener: NWListener?

    init(core: Core) { self.core = core }

    func start() {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 24811)
        params.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] c in self?.serve(c) }
            l.stateUpdateHandler = { st in
                if case .ready = st { Log.i("调试口已开：127.0.0.1:24811") }
                if case .failed(let e) = st { Log.e("调试口失败：\(e)") }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            Log.e("调试口建不起来：\(error)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        Log.i("调试口已关")
    }

    private func serve(_ c: NWConnection) {
        c.start(queue: .main)
        var buf = Data()
        var pending = 0          // 还没回复的命令数（sim-input 是异步的）
        var inputClosed = false
        func maybeClose() { if inputClosed && pending == 0 { c.cancel() } }
        func readMore() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
                guard let self = self else { return }
                if let d = data { buf.append(d) }
                while let nl = buf.firstIndex(of: 0x0A) {
                    let line = buf.subdata(in: buf.startIndex..<nl)
                    buf.removeSubrange(buf.startIndex...nl)
                    pending += 1
                    self.handle(line) { reply in
                        var out = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data("{}".utf8)
                        out.append(0x0A)
                        c.send(content: out, completion: .contentProcessed { _ in
                            pending -= 1
                            maybeClose()
                        })
                    }
                }
                if done || err != nil { inputClosed = true; maybeClose(); return }
                readMore()
            }
        }
        readMore()
    }

    private func handle(_ line: Data, reply: @escaping ([String: Any]) -> Void) {
        guard let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let cmd = j["cmd"] as? String else { reply(["ok": false, "error": "要 {\"cmd\":...}"]); return }
        if cmd == "sim-input" {
            guard core.debugEnabled else { reply(["ok": false, "error": "只在 --debug 启动时可用"]); return }
            guard let steps = j["steps"] as? [[String: Any]], steps.count <= 10_000 else {
                reply(["ok": false, "error": "steps 要是数组，最多 10000 步"]); return
            }
            SimInput.run(steps, core: core) { r in DispatchQueue.main.async { reply(r) } }
            return
        }
        reply(handleSync(cmd, j))
    }

    private func handleSync(_ cmd: String, _ j: [String: Any]) -> [String: Any] {
        switch cmd {
        case "status":
            let c = core.mainConn
            return [
                "ok": true,
                "connected": c?.isReady == true,
                "peer": c?.peerName ?? "",
                "remote": c?.remoteDescription ?? "",
                "fileChannel": core.fileConn?.isReady == true,
                "mode": core.mode.rawValue,
                "rttMs": core.rttMs,
                "peerSide": core.settings.peerSide,
                "swapCtrlCmd": core.settings.swapCtrlCmd,
                "tapOK": core.tapOK,
                "listening": core.server.listening,
                "injectCount": core.injector.injectCount,
                "sentCount": core.sentCount,
                "remoteHeld": core.remoteHeld.map { String(format: "%08x", $0) },
                "injectorHeldKeys": core.injector.heldKeys.map { String(format: "%08x", $0) },
                "lanAddrs": localLANAddresses(),
                "cursor": { () -> [Double] in
                    let p = CGEvent(source: nil)?.location ?? .zero
                    return [Double(p.x), Double(p.y)]
                }(),
                "injectorPos": [Double(core.injector.pos.x), Double(core.injector.pos.y)],
                "remoteCount": core.remoteCount,
                "returnCount": core.returnCount,
            ]
        case "inject-log":
            let on = (j["on"] as? Bool) ?? true
            core.injector.setLog(on)
            return ["ok": true, "on": on, "path": Paths.injectLog.path]
        case "clip-status":
            var r = core.clip.debugStatus()
            r["ok"] = true
            return r
        case "auto-pair":
            // 测试专用：只在 --debug 启动时可用，只对 127.0.0.1 来的连接生效
            guard core.debugEnabled else { return ["ok": false, "error": "只在 --debug 启动时可用"] }
            let a = j["answer"] as? String ?? "off"
            core.testAutoPair = (a == "accept" || a == "reject") ? a : nil
            return ["ok": true, "autoPair": core.testAutoPair ?? "off"]
        case "net-hint":
            // 测试专用：{"crossing":true|false|null,"rtt":N|null,"moving":true|false}
            // crossing:true 默认同时视为「手一直在动」（moving 可单独设 false）；null = 取消覆盖
            guard core.debugEnabled else { return ["ok": false, "error": "只在 --debug 启动时可用"] }
            NetHints.shared.setOverride(crossing: j["crossing"] as? Bool, rtt: (j["rtt"] as? NSNumber)?.intValue,
                                        moving: j["moving"] as? Bool)
            let snap = NetHints.shared.snapshot
            return ["ok": true, "crossing": snap.crossing, "rtt": snap.rtt, "moving": snap.inputRecent]
        case "clip-activate":
            // 测试用：当作 Mac 成了光标所在的那台，去拉待拉的文件（不动光标）
            core.clip.becameActive()
            return ["ok": true]
        case "test-send":
            let n = (j["n"] as? Int) ?? 100
            return core.testSend(n: max(1, min(n, 100_000)))
        default:
            return ["ok": false, "error": "不认识的命令 \(cmd)"]
        }
    }
}

/// 调试口 sim-input：自己用 CGEvent 往 cghidEventTap 发「不带魔数」的事件，让自己的 tap 当真实输入处理。
/// 只发移动和按键，不发点击。只在 --debug 启动时可用（调试口本身只绑 127.0.0.1）。
enum SimInput {
    private static let q = DispatchQueue(label: "duoinput.sim")

    static func run(_ steps: [[String: Any]], core: Core, done: @escaping ([String: Any]) -> Void) {
        q.async {
            let src = CGEventSource(stateID: .hidSystemState)
            var heldMods = Set<UInt16>()
            var executed = 0, events = 0
            let deadline = DispatchTime.now() + .seconds(60)
            func modeIsControlling() -> Bool { DispatchQueue.main.sync { core.mode == .controlling } }
            func cursor() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }
            func post(_ e: CGEvent) {
                e.setIntegerValueField(.eventSourceUserData, value: 0)   // 故意不带魔数
                e.post(tap: .cghidEventTap)
                events += 1
            }
            for st in steps {
                if DispatchTime.now() > deadline { break }
                if let w = st["warp"] as? [Double], w.count == 2 {
                    CGWarpMouseCursorPosition(CGPoint(x: w[0], y: w[1]))
                } else if let m = st["move"] as? [Double], m.count == 2 {
                    let n = max(1, min((st["n"] as? Int) ?? 1, 5000))
                    let ms = max(0, min((st["ms"] as? Int) ?? 8, 1000))
                    for _ in 0..<n {
                        let cur = cursor()
                        // 远控中光标被冻住：位置不动，只带 delta
                        let loc = modeIsControlling() ? cur : CGPoint(x: cur.x + m[0], y: cur.y + m[1])
                        if let e = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: loc, mouseButton: .left) {
                            e.setIntegerValueField(.mouseEventDeltaX, value: Int64(m[0]))
                            e.setIntegerValueField(.mouseEventDeltaY, value: Int64(m[1]))
                            post(e)
                        }
                        if ms > 0 { usleep(useconds_t(ms * 1000)) }
                    }
                } else if let k = (st["key"] as? NSNumber)?.uint32Value {
                    let down = (st["down"] as? Bool) ?? true
                    let id = k > 0xFFFF ? (k & 0xFFFF) : k
                    guard (k >> 16 == 0 || k >> 16 == KeyMap.pageKeyboard), let vk = KeyMap.hidToVK[id] else { executed += 1; continue }
                    guard let e = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: down) else { executed += 1; continue }
                    if KeyMap.modByVK[vk] != nil {
                        if down { heldMods.insert(vk) } else { heldMods.remove(vk) }
                        var raw: UInt64 = 0
                        for h in heldMods { if let mm = KeyMap.modByVK[h] { raw |= mm.mask.rawValue | mm.device } }
                        e.type = .flagsChanged
                        e.flags = CGEventFlags(rawValue: raw)
                    } else {
                        var raw: UInt64 = 0
                        for h in heldMods { if let mm = KeyMap.modByVK[h] { raw |= mm.mask.rawValue | mm.device } }
                        e.flags = CGEventFlags(rawValue: raw)
                    }
                    post(e)
                } else if let ms = st["sleep"] as? Int {
                    usleep(useconds_t(max(0, min(ms, 10_000)) * 1000))
                } else {
                    done(["ok": false, "error": "第 \(executed + 1) 步看不懂（不支持点击）", "executed": executed, "events": events])
                    return
                }
                executed += 1
            }
            done(["ok": true, "executed": executed, "events": events])
        }
    }
}
