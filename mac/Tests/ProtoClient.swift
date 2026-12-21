// 协议测试客户端：在 Mac 本机扮演 Windows（I 方），连 127.0.0.1:24810，按协议逐项测。
// 编译：swiftc -O -swift-version 5 Tests/ProtoClient.swift Sources/Util.swift Sources/Crypto.swift -o var/protoclient
// 用法：protoclient <DuoInput 可执行文件路径> [--with-enter]
import Foundation
import CryptoKit
import AppKit

setvbuf(stdout, nil, _IONBF, 0)
let appBin = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/Applications/DuoInput.app/Contents/MacOS/DuoInput"
let withEnter = CommandLine.arguments.contains("--with-enter")
var failures = 0
func ok(_ name: String, _ cond: Bool, _ detail: String = "") {
    if !cond { failures += 1 }
    print("\(cond ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : "  — \(detail)")")
}
func sh(_ cmd: String) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/bash")
    p.arguments = ["-c", "export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8; " + cmd]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try! p.run()
    p.waitUntilExit()
    return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
}

// MARK: 阻塞 socket

final class Sock {
    let fd: Int32
    init?(port: UInt16) {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if r != 0 { close(fd); return nil }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(4))
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }
    func write(_ d: Data) {
        d.withUnsafeBytes { p in
            var off = 0
            while off < d.count {
                let n = Darwin.write(fd, p.baseAddress! + off, d.count - off)
                if n <= 0 { return }
                off += n
            }
        }
    }
    func read(_ n: Int) -> Data? {
        var out = Data(count: n)
        var got = 0
        while got < n {
            let r = out.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + got, n - got) }
            if r <= 0 { return nil }
            got += r
        }
        return out
    }
    func readFrame() -> Data? {
        guard let l = read(4) else { return nil }
        var r = Reader(l)
        let len = Int(try! r.be(UInt32.self))
        return read(len)
    }
    func writePlain(_ p: Data) { var f = Data(); f.appendBE(UInt32(p.count)); f.append(p); write(f) }
    private var closed = false
    func shutdown() { if !closed { closed = true; Darwin.close(fd) } }
    deinit { shutdown() }
}

// MARK: 一条加密会话

final class Session {
    let s: Sock
    let fc: FrameCrypto
    let peerId: Data
    let lock = NSLock()
    init(s: Sock, fc: FrameCrypto, peerId: Data) { self.s = s; self.fc = fc; self.peerId = peerId }
    func send(_ type: UInt8, _ body: Data) {
        lock.lock(); defer { lock.unlock() }
        var pt = Data([type]); pt.append(body)
        s.write(fc.seal(pt))
    }
    func recv() -> (UInt8, Data)? {
        guard let f = s.readFrame(), let pt = try? fc.open(f) else { return nil }
        return (pt[pt.startIndex], pt.subdata(in: (pt.startIndex + 1)..<pt.endIndex))
    }
}

let myKey = P256.Signing.PrivateKey()
let myId = myKey.publicKey.rawRepresentation

var lastMacStatus: UInt8 = 0

/// 协议 v1.1 握手。myStatus：本方信任状态 2/3；earlyReady：在发信任状态前就先发 READY（测「早到的 READY 不断开」）
/// pairReply：Mac 要配对时本方回什么（nil = 不回，直接返回 nil）
func handshake(channel: String, key: P256.Signing.PrivateKey = myKey, tamperCommit: Bool = false,
               myStatus: UInt8 = 2, earlyReady: Bool = false, pairReply: UInt8? = nil) -> Session? {
    lastMacStatus = 0
    guard let s = Sock(port: 24810) else { print("连不上 24810"); return nil }
    let eph = P256.KeyAgreement.PrivateKey()
    let hello: [String: Any] = ["v": 1, "os": "windows", "name": "ProtoTest", "id": key.publicKey.rawRepresentation.base64EncodedString(),
                                "eph": eph.publicKey.rawRepresentation.base64EncodedString(),
                                "nonce": K.random(32).base64EncodedString(), "channel": channel, "caps": ["clip"]]
    let helloI = try! JSONSerialization.data(withJSONObject: hello)
    var c = Data("SKM1".utf8); c.append(0x01); c.append(tamperCommit ? K.random(32) : K.sha256(helloI))
    s.writePlain(c)
    guard let hr = s.readFrame(), hr.count > 5, hr[4] == 0x02 else { return nil }
    let helloR = hr.subdata(in: 5..<hr.count)
    var h = Data("SKM1".utf8); h.append(0x03); h.append(helloI)
    s.writePlain(h)
    let j = try! JSONSerialization.jsonObject(with: helloR) as! [String: Any]
    let rId = Data(base64Encoded: j["id"] as! String)!
    let rEph = try! P256.KeyAgreement.PublicKey(rawRepresentation: Data(base64Encoded: j["eph"] as! String)!)
    let Z = try! eph.sharedSecretFromKeyAgreement(with: rEph).withUnsafeBytes { Data($0) }
    let keys = SessionKeys(helloI: helloI, helloR: helloR, Z: Z)
    let fc = FrameCrypto(sendEnc: keys.encI, sendMac: keys.macI, recvEnc: keys.encR, recvMac: keys.macR)
    let sess = Session(s: s, fc: fc, peerId: rId)
    var signed = Data("SharedKM auth".utf8); signed.append(UInt8(ascii: "I")); signed.append(keys.T)
    sess.send(0x01, (try! key.signature(for: signed)).rawRepresentation)
    guard let (t, body) = sess.recv(), t == 0x01 else { return nil }
    var rs = Data("SharedKM auth".utf8); rs.append(UInt8(ascii: "R")); rs.append(keys.T)
    guard Identity.verify(pub64: rId, msg: rs, sig: body) else { print("R 签名验证失败"); return nil }
    if earlyReady { sess.send(0x03, Data()) }
    sess.send(0x02, Data([myStatus]))
    var sentReady = earlyReady
    while let (t2, b2) = sess.recv() {
        switch t2 {
        case 0x02:
            let v = b2.first ?? 255
            if v == 2 || v == 3 {
                lastMacStatus = v
                if v == 2 && myStatus == 2 {
                    if !sentReady { sess.send(0x03, Data()); sentReady = true }
                } else {
                    guard let r = pairReply else { return nil }
                    sess.send(0x02, Data([r]))
                    if r == 0 { _ = sess.recv(); return nil }
                }
            } else if v == 1 {
                if !sentReady { sess.send(0x03, Data()); sentReady = true }
            } else { return nil }
        case 0x03:
            if !sentReady { sess.send(0x03, Data()) }
            return sess
        case 0x04:
            sess.send(0x05, b2)
        default:
            break
        }
    }
    return nil
}

func debugCmd(_ json: String) -> [String: Any] {
    let out = sh("printf '%s\\n' '\(json)' | nc -w 3 127.0.0.1 24811")
    return (try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any]) ?? [:]
}

// ---------- 开测 ----------
let idB64 = myId.base64EncodedString()
print(sh("\"\(appBin)\" --trust \(idB64) ProtoTest windows").trimmingCharacters(in: .whitespacesAndNewlines))
func finish(_ code: Int32) -> Never {
    _ = sh("\"\(appBin)\" --untrust \(idB64)")   // 顶层 defer 遇到 exit 不执行，这里显式清
    exit(code)
}
let origClip = sh("pbpaste")

// 反例 1：承诺对不上 → 被断开
do {
    let bad = handshake(channel: "main", tamperCommit: true)
    ok("承诺对不上时被拒绝", bad == nil)
}
// 反例 2：没配对的设备开 file 通道 → 被断开
do {
    let stranger = P256.Signing.PrivateKey()
    let s = handshake(channel: "file", key: stranger)
    ok("未配对设备的 file 通道被拒绝（Mac 发状态 3、不弹窗）", s == nil && lastMacStatus == 3, "Mac 状态=\(lastMacStatus)")
}

// 反例 3：本方说不信任对方（3）的 file 通道 → Mac 发 2 但仍断开
do {
    let s3 = handshake(channel: "file", myStatus: 3)
    ok("file 通道本方状态 3 → 断开（Mac 发的状态是 2）", s3 == nil && lastMacStatus == 2, "Mac 状态=\(lastMacStatus)")
}
// 配对流程（走调试口的测试自动应答，不在真界面弹窗）
do {
    let r0 = debugCmd("{\"cmd\":\"auto-pair\",\"answer\":\"reject\"}")
    ok("调试口打开测试自动应答", (r0["ok"] as? Bool) == true, "\(r0)")
    let stranger = P256.Signing.PrivateKey()
    let a1 = handshake(channel: "main", key: stranger, pairReply: 1)
    ok("未配对设备：Mac 发状态 3、自动拒绝 → 断开", a1 == nil && lastMacStatus == 3, "Mac 状态=\(lastMacStatus)")

    _ = debugCmd("{\"cmd\":\"auto-pair\",\"answer\":\"accept\"}")
    let stranger2 = P256.Signing.PrivateKey()
    let a2 = handshake(channel: "main", key: stranger2, pairReply: 1)
    let sid = stranger2.publicKey.rawRepresentation.base64EncodedString()
    let trustedNow = (try? JSONSerialization.jsonObject(with: Data(sh("cat ~/Library/Application\\ Support/DuoInput/trusted.json").utf8)) as? [[String: Any]]) ?? []
    ok("双方确认 → 写进信任列表 → READY", a2 != nil && lastMacStatus == 3 && trustedNow.contains { ($0["id"] as? String) == sid })
    a2?.s.shutdown()
    _ = sh("\"\(appBin)\" --untrust \(sid)")
    Thread.sleep(forTimeInterval: 0.3)

    let a3 = handshake(channel: "main", myStatus: 3, pairReply: 1)
    let lg = sh("tail -15 ~/Library/Logs/DuoInput/duoinput.log")
    ok("Mac 已信任、对方不信任 → Mac 也进配对（本机 2 对方 3）→ 确认后 READY", a3 != nil && lastMacStatus == 2 && lg.contains("本机 2 对方 3"))
    a3?.s.shutdown()

    let r9 = debugCmd("{\"cmd\":\"auto-pair\",\"answer\":\"off\"}")
    ok("测试自动应答已关", (r9["autoPair"] as? String) == "off")
    Thread.sleep(forTimeInterval: 0.3)
}

guard let main = handshake(channel: "main", earlyReady: true) else { print("FAIL main 握手（早发 READY）"); finish(1) }
ok("main 握手：早到的 READY 不断开，双方状态 2 → READY", lastMacStatus == 2)

// 后台读线程：自动回 PONG，其余消息放进队列
let qLock = NSCondition()
var inbox: [(UInt8, Data)] = []
var alive = true
Thread.detachNewThread {
    while alive, let (t, b) = main.recv() {
        if t == 0x04 { main.send(0x05, b); continue }
        qLock.lock(); inbox.append((t, b)); qLock.signal(); qLock.unlock()
    }
    alive = false
}
func waitMsg(_ type: UInt8, timeout: TimeInterval = 3) -> Data? {
    let deadline = Date().addingTimeInterval(timeout)
    qLock.lock(); defer { qLock.unlock() }
    while true {
        if let i = inbox.firstIndex(where: { $0.0 == type }) { return inbox.remove(at: i).1 }
        if !qLock.wait(until: deadline) { return nil }
    }
}

// CONFIG
if let cfg = waitMsg(0x06), let j = try? JSONSerialization.jsonObject(with: cfg) as? [String: Any] {
    ok("收到 Mac 的 CONFIG", j["peerSide"] != nil && j["addrs"] != nil, String(decoding: cfg, as: UTF8.self))
} else { ok("收到 Mac 的 CONFIG", false) }
main.send(0x06, try! JSONSerialization.data(withJSONObject: ["rev": 0, "peerSide": "right", "swapCtrlCmd": true, "name": "ProtoTest"]))

// PING/PONG
var pb = Data(); pb.appendBE(UInt64(424242))
main.send(0x04, pb)
if let pong = waitMsg(0x05) { var r = Reader(pong); ok("PING→PONG 原样回", (try? r.be(UInt64.self)) == 424242) }
else { ok("PING→PONG 原样回", false) }

// 心跳：保持 3 秒不断（读线程在回 PONG）
Thread.sleep(forTimeInterval: 3)
let st = debugCmd("{\"cmd\":\"status\"}")
ok("3 秒后仍连接、对端名正确", (st["connected"] as? Bool) == true && (st["peer"] as? String) == "ProtoTest", "\(st["peer"] ?? "") rtt=\(st["rttMs"] ?? "")")
ok("CONFIG 后 Mac 的 peerSide=left", (st["peerSide"] as? String) == "left")

// 剪贴板：对方发来小段文字
let marker = "SKM-TEST-\(Int.random(in: 100000...999999))"
main.send(0x40, try! JSONSerialization.data(withJSONObject: ["id": UUID().uuidString, "kind": "text", "text": marker, "items": [], "total": marker.utf8.count]))
Thread.sleep(forTimeInterval: 0.5)
ok("对方文字写进 Mac 剪贴板", sh("pbpaste") == marker)
// 不应回传（防回环）
Thread.sleep(forTimeInterval: 0.6)
ok("写入后不回传", waitMsg(0x40, timeout: 0.2) == nil)

// file 通道
guard let file = handshake(channel: "file") else { print("FAIL file 通道握手"); finish(1) }
ok("file 通道握手", true)
Thread.sleep(forTimeInterval: 0.3)
ok("调试口看到 file 通道", (debugCmd("{\"cmd\":\"status\"}")["fileChannel"] as? Bool) == true)

// Mac → 对方：大段文字（> 256 KiB）走 file 通道拉取 + 续传
let big = String(repeating: "共用键鼠-DuoInput-0123456789\n", count: 12000)
let bigData = Data(big.utf8)
let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("skm-big.txt")
try! bigData.write(to: tmp)
_ = sh("pbcopy < \(tmp.path)")
try? FileManager.default.removeItem(at: tmp)
if let offer = waitMsg(0x40, timeout: 2),
   let j = try? JSONSerialization.jsonObject(with: offer) as? [String: Any],
   let id = j["id"] as? String, let items = j["items"] as? [[String: Any]], let first = items.first {
    ok("Mac 大段文字发出通告", (j["kind"] as? String) == "text" && (first["size"] as? Int) == bigData.count, "size=\(first["size"] ?? "")")
    func get(_ offset: UInt64) -> Data? {
        var b = Data(); b.appendShortString(id); b.appendBE(UInt32(0)); b.appendBE(offset)
        file.send(0x60, b)
        var got = Data()
        while let (t, body) = file.recv() {
            var r = Reader(body)
            _ = try? r.shortString(); _ = try? r.be(UInt32.self)
            if t == 0x61 {
                let off = try! r.be(UInt64.self)
                if off != offset + UInt64(got.count) { print("块位置不对 \(off)"); return nil }
                got.append(r.rest())
            } else if t == 0x62 {
                let size = try! r.be(UInt64.self)
                return size == UInt64(bigData.count) ? got : nil
            } else if t == 0x63 { print("FILE_ERR \(String(decoding: r.rest(), as: UTF8.self))"); return nil }
        }
        return nil
    }
    let all = get(0)
    ok("从 0 拉完整，内容一致", all == bigData, "收到 \(all?.count ?? -1) 字节")
    let part = get(100_000)
    ok("从 100000 续传，内容一致", part == bigData.subdata(in: 100_000..<bigData.count))
    // 过期/不存在的项
    var b = Data(); b.appendShortString("no-such-id"); b.appendBE(UInt32(0)); b.appendBE(UInt64(0))
    file.send(0x60, b)
    if let (t, _) = file.recv() { ok("不存在的项回 FILE_ERR", t == 0x63) } else { ok("不存在的项回 FILE_ERR", false) }
} else {
    ok("Mac 大段文字发出通告", false)
}

// CLIP 校验：不合规 id、路径穿越 → 整条丢弃
do {
    let bads: [[String: Any]] = [
        ["id": "../../etc", "kind": "files", "items": [["i": 0, "path": "a.txt", "size": 1, "dir": false]], "total": 1],
        ["id": "ok-id-1", "kind": "files", "items": [["i": 0, "path": "../evil.txt", "size": 1, "dir": false]], "total": 1],
        ["id": "ok-id-2", "kind": "files", "items": [["i": 0, "path": "/tmp/evil.txt", "size": 1, "dir": false]], "total": 1],
        ["id": "ok-id-3", "kind": "drop", "items": [["i": 0, "path": "a/./b", "size": 1, "dir": false]], "total": 1],
        ["id": String(repeating: "a", count: 65), "kind": "text", "items": [["i": 0, "path": "x.txt", "size": 1, "dir": false]], "total": 1],
    ]
    for b in bads { main.send(0x40, try! JSONSerialization.data(withJSONObject: b)) }
    Thread.sleep(forTimeInterval: 0.4)
    let lg = sh("tail -30 ~/Library/Logs/DuoInput/duoinput.log")
    let dropped = lg.components(separatedBy: "整条丢弃").count - 1
    ok("5 条不合规 CLIP 全部丢弃", dropped >= 5, "日志里丢弃 \(dropped) 条")
    ok("丢弃后没有待拉文件", (debugCmd("{\"cmd\":\"clip-status\"}")["hasPendingFiles"] as? Bool) == false)
    var sawGet = false
    let deadline = Date().addingTimeInterval(0.5)
    while Date() < deadline {
        // file 通道上不应出现 FILE_GET（Mac 没去拉）
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(file.s.fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        if let (t, _) = file.recv(), t == 0x60 { sawGet = true }
        break
    }
    var tv5 = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(file.s.fd, SOL_SOCKET, SO_RCVTIMEO, &tv5, socklen_t(MemoryLayout<timeval>.size))
    ok("没有为不合规通告发 FILE_GET", !sawGet)
}

// 对方 → Mac：文件夹（files），ENTER 后 Mac 来拉
let srcRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("skm-src-\(Int.random(in: 1000...9999))")
let fm = FileManager.default
try! fm.createDirectory(at: srcRoot.appendingPathComponent("测试夹/sub"), withIntermediateDirectories: true)
try! fm.createDirectory(at: srcRoot.appendingPathComponent("测试夹/empty"), withIntermediateDirectories: true)
let blobA = K.random(3 * 1024 * 1024 + 123)
let blobB = Data("hello 你好\n".utf8)
try! blobA.write(to: srcRoot.appendingPathComponent("测试夹/a.bin"))
try! blobB.write(to: srcRoot.appendingPathComponent("测试夹/sub/b.txt"))
let entries: [(String, Data?)] = [("测试夹", nil), ("测试夹/a.bin", blobA), ("测试夹/empty", nil), ("测试夹/sub", nil), ("测试夹/sub/b.txt", blobB)]
let offerId = UUID().uuidString
var itemsJ: [[String: Any]] = []
for (i, e) in entries.enumerated() { itemsJ.append(["i": i, "path": e.0, "size": e.1?.count ?? 0, "dir": e.1 == nil]) }
let total = blobA.count + blobB.count
main.send(0x40, try! JSONSerialization.data(withJSONObject: ["id": offerId, "kind": "files", "items": itemsJ, "total": total]))
Thread.sleep(forTimeInterval: 0.3)
let cs = debugCmd("{\"cmd\":\"clip-status\"}")
let idleNow = Double(sh("ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print $NF/1000000000; exit}'").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 99
if idleNow < 1 {
    print("INFO Mac 上正有人在动键鼠（idle \(idleNow)s）＝光标就在 Mac，按设计会立刻拉，跳过「先不拉」这项")
} else {
    ok("Mac 记下待拉的文件（光标不在 Mac 时不拉）", (cs["hasPendingFiles"] as? Bool) == true)
}

do {
    if withEnter {
        // ENTER 让 Mac 成为光标所在的那台 → Mac 通过 file 通道来拉（会动光标，只在空闲时）
        var eb = Data(); eb.appendF32(0.5); eb.appendBE(UInt32(0))
        main.send(0x10, eb)
    } else {
        _ = debugCmd("{\"cmd\":\"clip-activate\"}")
    }
    var served = 0
    let fileDeadline = Date().addingTimeInterval(15)
    serveLoop: while Date() < fileDeadline {
        guard let (t, body) = file.recv() else { break }
        guard t == 0x60 else { continue }
        var r = Reader(body)
        let id = try! r.shortString(); let idx = Int(try! r.be(UInt32.self)); let off = try! r.be(UInt64.self)
        guard id == offerId, let data = entries[idx].1 else { print("请求了不该请求的项 \(idx)"); break }
        var o = Int(off)
        while o < data.count {
            let end = min(o + 256 * 1024, data.count)
            var c = Data(); c.appendShortString(id); c.appendBE(UInt32(idx)); c.appendBE(UInt64(o)); c.append(data.subdata(in: o..<end))
            file.send(0x61, c)
            o = end
        }
        var e = Data(); e.appendShortString(id); e.appendBE(UInt32(idx)); e.appendBE(UInt64(data.count))
        file.send(0x62, e)
        served += 1
        if served == 2 { break serveLoop }
    }
    Thread.sleep(forTimeInterval: 1.0)
    let dest = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/DuoInput/clip/\(offerId)")
    let a = try? Data(contentsOf: dest.appendingPathComponent("测试夹/a.bin"))
    let b2 = try? Data(contentsOf: dest.appendingPathComponent("测试夹/sub/b.txt"))
    ok("Mac 拉到的 a.bin 一致（3MB）", a == blobA, "\(a?.count ?? -1) 字节")
    ok("Mac 拉到的 sub/b.txt 一致", b2 == blobB)
    var isDir: ObjCBool = false
    ok("空文件夹也建了", fm.fileExists(atPath: dest.appendingPathComponent("测试夹/empty").path, isDirectory: &isDir) && isDir.boolValue)
    let pbFiles = sh("osascript -e 'POSIX path of (the clipboard as «class furl»)' 2>/dev/null").trimmingCharacters(in: .whitespacesAndNewlines)
    ok("剪贴板里是拉下来的文件夹", pbFiles.hasSuffix("测试夹") || pbFiles.hasSuffix("测试夹/"), pbFiles)
    if withEnter {
        // 本机注入自测：ENTER 在左边缘中间，再右移 40，看真实光标；F18 按下抬起；看注入日志
        _ = debugCmd("{\"cmd\":\"inject-log\",\"on\":true}")
        var eb = Data(); eb.appendF32(0.5); eb.appendBE(UInt32(0)); main.send(0x10, eb)
        Thread.sleep(forTimeInterval: 0.2)
        let c0 = (debugCmd("{\"cmd\":\"status\"}")["cursor"] as? [Double]) ?? []
        for _ in 0..<4 { var m = Data(); m.appendF32(10); m.appendF32(0); main.send(0x20, m) }
        let f18 = UInt32(0x0007_006D)
        var kd = Data(); kd.appendBE(f18); kd.append(1); kd.append(0); main.send(0x30, kd)
        var ku = Data(); ku.appendBE(f18); ku.append(0); ku.append(0); main.send(0x30, ku)
        Thread.sleep(forTimeInterval: 0.3)
        let st2 = debugCmd("{\"cmd\":\"status\"}")
        let c1 = (st2["cursor"] as? [Double]) ?? []
        ok("ENTER 后光标在左边缘", c0.count == 2 && c0[0] <= 3, "\(c0)")
        ok("右移 40 后真实光标 x 增加 ≈40（速度 1.0 时）", c0.count == 2 && c1.count == 2 && abs((c1[0] - c0[0]) - 40) < 2, "\(c0) → \(c1)")
        ok("被控模式", (st2["mode"] as? String) == "controlled")
        main.send(0x11, Data())   // LEAVE
        Thread.sleep(forTimeInterval: 0.2)
        let st3 = debugCmd("{\"cmd\":\"status\"}")
        ok("LEAVE 后回本机、没有按着的键", (st3["mode"] as? String) == "local" && ((st3["injectorHeldKeys"] as? [Any])?.isEmpty ?? false))
        _ = debugCmd("{\"cmd\":\"inject-log\",\"on\":false}")
        let log = sh("tail -12 ~/Library/Logs/DuoInput/inject.log")
        ok("注入日志记下了 ENTER/MOVE/KEY", log.contains("ENTER") && log.contains("MOVE 10.0 0.0") && log.contains("KEY 0007006d 1"), "")
    }
    try? fm.removeItem(at: dest)
}
try? fm.removeItem(at: srcRoot)

// ---------- v1.1 文件通道并发 ----------
func fileRecv(_ timeout: Double) -> (UInt8, Data)? {
    var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - Double(Int(timeout))) * 1_000_000))
    setsockopt(file.s.fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    return file.recv()
}
func parseIdIndex(_ body: Data) -> (String, Int, Reader) {
    var r = Reader(body)
    let id = (try? r.shortString()) ?? ""
    let idx = Int((try? r.be(UInt32.self)) ?? 0)
    return (id, idx, r)
}

// (a) 拉大文件途中来了新的剪贴板通告（图片）→ 大文件被取消（FILE_CANCEL、删 .part），图片立刻拉
do {
    let bigId = UUID().uuidString
    main.send(0x40, try! JSONSerialization.data(withJSONObject: ["id": bigId, "kind": "files",
        "items": [["i": 0, "path": "big.bin", "size": 50_000_000, "dir": false]], "total": 50_000_000]))
    Thread.sleep(forTimeInterval: 0.2)
    _ = debugCmd("{\"cmd\":\"clip-activate\"}")
    var gotBigGet = false
    while let (t, b) = fileRecv(3) { if t == 0x60, parseIdIndex(b).0 == bigId { gotBigGet = true; break } }
    ok("(a) Mac 开始拉大文件", gotBigGet)
    let junk = K.random(256 * 1024)
    for k in 0..<2 {
        var c = Data(); c.appendShortString(bigId); c.appendBE(UInt32(0)); c.appendBE(UInt64(k * 256 * 1024)); c.append(junk)
        file.send(0x61, c)
    }
    Thread.sleep(forTimeInterval: 0.3)
    let partURL = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/DuoInput/clip/\(bigId)/big.bin.part")
    let partBefore = ((try? fm.attributesOfItem(atPath: partURL.path)[.size]) as? UInt64) ?? 0
    ok("(a) 大文件已收到一部分（.part \(partBefore) 字节）", partBefore == UInt64(2 * 256 * 1024))
    // 新的剪贴板图片通告
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let png = rep.representation(using: .png, properties: [:])!
    let imgId = UUID().uuidString
    let t0 = Date()
    main.send(0x40, try! JSONSerialization.data(withJSONObject: ["id": imgId, "kind": "image",
        "items": [["i": 0, "path": "clipboard.png", "size": png.count, "dir": false]], "total": png.count]))
    var sawCancel = false, sawImgGet = false
    while let (t, b) = fileRecv(3) {
        let (id, idx, _) = parseIdIndex(b)
        if t == 0x64, id == bigId { sawCancel = true }
        if t == 0x60, id == imgId {
            sawImgGet = true
            var c = Data(); c.appendShortString(imgId); c.appendBE(UInt32(idx)); c.appendBE(UInt64(0)); c.append(png)
            file.send(0x61, c)
            var e = Data(); e.appendShortString(imgId); e.appendBE(UInt32(idx)); e.appendBE(UInt64(png.count))
            file.send(0x62, e)
            break
        }
    }
    Thread.sleep(forTimeInterval: 0.4)
    let info = sh("osascript -e 'clipboard info' 2>/dev/null")
    let ms = Int(Date().timeIntervalSince(t0) * 1000)
    ok("(a) 收到大文件的 FILE_CANCEL", sawCancel)
    ok("(a) 图片不排队：立刻发 FILE_GET 并写进剪贴板（\(ms)ms 内）", sawImgGet && info.contains("PNGf"), String(info.prefix(80)))
    ok("(a) 大文件的 .part 删了", !fm.fileExists(atPath: partURL.path))
    let cs2 = debugCmd("{\"cmd\":\"clip-status\"}")
    ok("(a) 没有残留的拉取任务", ((cs2["pullJobs"] as? [Any])?.isEmpty ?? false), "\(cs2["pullJobs"] ?? "")")
    // 发晚了的大文件块应被丢弃（不认识的 (id,index)）
    var late = Data(); late.appendShortString(bigId); late.appendBE(UInt32(0)); late.appendBE(UInt64(512 * 1024)); late.append(junk)
    file.send(0x61, late)
    Thread.sleep(forTimeInterval: 0.2)
    ok("(a) 取消后再到的块被丢弃、不会重建 .part", !fm.fileExists(atPath: partURL.path))
    try? fm.removeItem(at: partURL.deletingLastPathComponent())
}

// (b) Mac 当提供方：两个通告的 FILE_GET 并发，块交错收齐
do {
    func macOffer(_ text: String) -> (String, Data)? {
        let d = Data(text.utf8)
        let f = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("skm-b-\(Int.random(in: 1000...9999)).txt")
        try! d.write(to: f)
        _ = sh("pbcopy < \(f.path)")
        try? fm.removeItem(at: f)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if let o = waitMsg(0x40, timeout: 0.5), let j = try? JSONSerialization.jsonObject(with: o) as? [String: Any],
               let id = j["id"] as? String { return (id, d) }
        }
        return nil
    }
    let A = macOffer(String(repeating: "AAAA甲乙丙\n", count: 120_000))
    let B = macOffer(String(repeating: "BBBB丁戊己\n", count: 130_000))
    if let (idA, dA) = A, let (idB, dB) = B {
        for id in [idA, idB] {
            var g = Data(); g.appendShortString(id); g.appendBE(UInt32(0)); g.appendBE(UInt64(0))
            file.send(0x60, g)
        }
        var got: [String: Data] = [idA: Data(), idB: Data()]
        var ended = Set<String>()
        var order: [String] = []
        while ended.count < 2, let (t, b) = fileRecv(5) {
            let (id, _, rr) = parseIdIndex(b)
            var r = rr
            if t == 0x61 { _ = try? r.be(UInt64.self); got[id]?.append(r.rest()); if order.last != id { order.append(id) } }
            else if t == 0x62 { ended.insert(id) }
        }
        ok("(b) 两个通告都收齐、内容一致", got[idA] == dA && got[idB] == dB, "A \(got[idA]?.count ?? 0)/\(dA.count)  B \(got[idB]?.count ?? 0)/\(dB.count)")
        ok("(b) 块是交错到的（不是一个发完才发另一个）", order.count >= 3, "切换 \(order.count - 1) 次")

        // (c) 提供方收到 FILE_CANCEL 立刻停
        var g = Data(); g.appendShortString(idA); g.appendBE(UInt32(0)); g.appendBE(UInt64(0))
        file.send(0x60, g)
        _ = fileRecv(2)                                   // 收到第一块
        var cxl = Data(); cxl.appendShortString(idA)
        file.send(0x64, cxl)
        var afterCancel = 0, sawEnd = false
        while let (t, b) = fileRecv(0.6) {
            if parseIdIndex(b).0 == idA { if t == 0x62 { sawEnd = true } else { afterCancel += 1 } }
        }
        ok("(c) FILE_CANCEL 后停发、不回 END", !sawEnd && afterCancel <= 2, "取消后又到 \(afterCancel) 块（在途的）")
    } else {
        ok("(b) Mac 发出两个大段文字通告", false)
    }
    var tv5 = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(file.s.fd, SOL_SOCKET, SO_RCVTIMEO, &tv5, socklen_t(MemoryLayout<timeval>.size))
}

// (d) 让路（v1.1 新规则）：本地 128KB 全速；跨屏 16KB 块；跨屏且手在动 → 完全暂停，手停了再发
do {
    func collect(_ id: String, size: Int, firstWindow: Double? = nil, afterFirstWindow: (() -> Void)? = nil)
        -> (ms: Int, maxChunk: Int, chunks: Int, okData: Bool, inWindow: Int) {
        var g = Data(); g.appendShortString(id); g.appendBE(UInt32(0)); g.appendBE(UInt64(0))
        let t0 = Date()
        file.send(0x60, g)
        var maxChunk = 0, n = 0, total = 0, inWindow = 0
        if let w = firstWindow {
            // 这段时间里应当一块都收不到（暂停中）
            let end = Date().addingTimeInterval(w)
            while Date() < end {
                guard let (t, b) = fileRecv(max(0.05, end.timeIntervalSinceNow)) else { continue }
                let (rid, _, rr) = parseIdIndex(b); var r = rr
                if rid == id, t == 0x61 { _ = try? r.be(UInt64.self); let c = r.rest().count; maxChunk = max(maxChunk, c); total += c; n += 1; inWindow += 1 }
            }
            afterFirstWindow?()
        }
        while let (t, b) = fileRecv(15) {
            let (rid, _, rr) = parseIdIndex(b)
            guard rid == id else { continue }
            var r = rr
            if t == 0x61 { _ = try? r.be(UInt64.self); let c = r.rest().count; maxChunk = max(maxChunk, c); total += c; n += 1 }
            if t == 0x62 { break }
        }
        return (Int(Date().timeIntervalSince(t0) * 1000), maxChunk, n, total == size, inWindow)
    }
    let big = String(repeating: "让路测试-yield-0123456789\n", count: 70_000)   // ~2.2MB
    let f = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("skm-d.txt")
    try! Data(big.utf8).write(to: f)
    _ = sh("pbcopy < \(f.path)"); try? fm.removeItem(at: f)
    if let o = waitMsg(0x40, timeout: 2), let j = try? JSONSerialization.jsonObject(with: o) as? [String: Any], let id = j["id"] as? String {
        let size = Data(big.utf8).count
        let local = collect(id, size: size)
        ok("(d) 本地全速：128KB 块、内容完整", local.okData && local.maxChunk == 128 * 1024, "\(local.chunks) 块 \(local.ms)ms")
        _ = debugCmd("{\"cmd\":\"net-hint\",\"crossing\":true,\"moving\":false}")
        let cross = collect(id, size: size)
        ok("(d) 跨屏手没动：16KB 块、内容完整", cross.okData && cross.maxChunk == 16 * 1024, "\(cross.chunks) 块 \(cross.ms)ms")
        _ = debugCmd("{\"cmd\":\"net-hint\",\"crossing\":true}")
        let paused = collect(id, size: size, firstWindow: 1.5) {
            _ = debugCmd("{\"cmd\":\"net-hint\",\"crossing\":null,\"rtt\":null}")
        }
        ok("(d) 跨屏手在动：完全暂停（1.5 秒内 0 块）", paused.inWindow == 0, "暂停窗口内收到 \(paused.inWindow) 块")
        ok("(d) 手停（取消覆盖）后接着发完、内容完整", paused.okData, "\(paused.chunks) 块 共 \(paused.ms)ms")
        let cs = debugCmd("{\"cmd\":\"clip-status\"}")
        let lp = (cs["lastPauseMs"] as? Int) ?? 0
        ok("(d) clip-status 报最近一次暂停 ≥1500ms", lp >= 1500, "lastPauseMs=\(lp)")
        let st = debugCmd("{\"cmd\":\"status\"}")
        ok("(d) 覆盖已取消、仍是本地", (st["mode"] as? String) == "local")
    } else {
        ok("(d) Mac 发出让路测试通告", false)
    }
}

// 调试口 test-send：Mac 合成一串无害事件发过来
qLock.lock(); inbox.removeAll(); qLock.unlock()
let ts = debugCmd("{\"cmd\":\"test-send\",\"n\":40}")
Thread.sleep(forTimeInterval: 0.5)
qLock.lock()
let got = inbox.map { $0.0 }
qLock.unlock()
let nEnter = got.filter { $0 == 0x10 }.count, nMove = got.filter { $0 == 0x20 }.count
let nKey = got.filter { $0 == 0x30 }.count, nLeave = got.filter { $0 == 0x11 }.count
ok("test-send：ENTER 1 / MOVE 40 / KEY 8 / LEAVE 1，顺序对", nEnter == 1 && nMove == 40 && nKey == 8 && nLeave == 1 && got.first == 0x10 && got.last == 0x11,
   "收到 ENTER=\(nEnter) MOVE=\(nMove) KEY=\(nKey) LEAVE=\(nLeave)；调试口回 \(ts["sent"] ?? "")")

// 恢复原剪贴板
let restore = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("skm-restore.txt")
try? Data(origClip.utf8).write(to: restore)
_ = sh("pbcopy < \(restore.path)")
try? fm.removeItem(at: restore)

alive = false
main.s.shutdown(); file.s.shutdown()
Thread.sleep(forTimeInterval: 0.5)
let endSt = debugCmd("{\"cmd\":\"status\"}")
// 断开后：要么未连接，要么已被真的 Windows 自动重连上（对端不再是 ProtoTest）
ok("断开后 ProtoTest 连接已释放", (endSt["connected"] as? Bool) == false || (endSt["peer"] as? String) != "ProtoTest",
   "connected=\(endSt["connected"] ?? "") peer=\(endSt["peer"] ?? "")")
print(failures == 0 ? "ALL PASS" : "FAILURES: \(failures)")
finish(failures == 0 ? 0 : 1)
