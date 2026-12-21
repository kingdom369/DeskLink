import Foundation
import Network
import CryptoKit

enum MsgType {
    static let AUTH: UInt8 = 0x01
    static let PAIR: UInt8 = 0x02
    static let READY: UInt8 = 0x03
    static let PING: UInt8 = 0x04
    static let PONG: UInt8 = 0x05
    static let CONFIG: UInt8 = 0x06
    static let ENTER: UInt8 = 0x10
    static let LEAVE: UInt8 = 0x11
    static let RETURN: UInt8 = 0x12
    static let TAKEOVER: UInt8 = 0x13
    static let MOVE: UInt8 = 0x20
    static let BUTTON: UInt8 = 0x21
    static let WHEEL: UInt8 = 0x22
    static let KEY: UInt8 = 0x30
    static let KEYSYNC: UInt8 = 0x31
    static let CLIP: UInt8 = 0x40
    static let LOCK: UInt8 = 0x50
    static let NOTICE: UInt8 = 0x51
    static let FILE_GET: UInt8 = 0x60
    static let FILE_CHUNK: UInt8 = 0x61
    static let FILE_END: UInt8 = 0x62
    static let FILE_ERR: UInt8 = 0x63
    static let FILE_CANCEL: UInt8 = 0x64
}

protocol PeerConnDelegate: AnyObject {
    /// 主线程调用
    func connReady(_ c: PeerConn)
    /// main 通道：主线程；file 通道：在连接自己的队列上
    func connMessage(_ c: PeerConn, _ type: UInt8, _ body: Data)
    /// 主线程调用
    func connClosed(_ c: PeerConn, reason: String)
    /// 主线程调用：需要用户比对配对码
    func connNeedsPairing(_ c: PeerConn, code: String)
}

/// 一条进来的 TCP 连接（Mac 永远是 R：监听方）。
final class PeerConn {
    enum Phase { case waitCommit, waitHelloI, secured, closed }

    let nw: NWConnection
    let q: DispatchQueue
    weak var delegate: PeerConnDelegate?
    let tag: String

    // 握手后的信息（只在 q 上写；ready 之后只读）
    private(set) var channel = "?"
    private(set) var peerName = ""
    private(set) var peerOS = ""
    private(set) var peerId = Data()
    private(set) var pairCode = ""

    private var phase = Phase.waitCommit
    private var commit = Data()
    private var helloR = Data()
    private let eph = P256.KeyAgreement.PrivateKey()
    private var crypto: FrameCrypto?
    private var T = Data()
    private var gotAuth = false
    private var sentReady = false
    private var gotReady = false
    private var myAccept = false
    private var peerAccept = false
    private var trusted = false
    /// 信任状态（协议 4.2）：2 = 已信任对方，3 = 还不信任
    private var myStatus: UInt8 = 0
    private var peerStatus: UInt8 = 0
    private var pairingStarted = false
    private var closedNotified = false
    /// 关闭之前自己持有自己（NWListener 不替我们持有）
    private var selfRef: PeerConn?

    private let lock = NSLock()
    private var _lastRecv = monoMs()
    private var _ready = false
    var lastRecv: UInt64 { lock.lock(); defer { lock.unlock() }; return _lastRecv }
    var isReady: Bool { lock.lock(); defer { lock.unlock() }; return _ready }

    init(_ nw: NWConnection) {
        self.nw = nw
        tag = String(UUID().uuidString.prefix(6))
        q = DispatchQueue(label: "duoinput.conn.\(tag)")
    }

    /// 连接是不是从本机回环来的（测试用的自动应答配对只认这种）
    var isLoopback: Bool {
        if case let .hostPort(host, _) = nw.endpoint {
            let h = "\(host)"
            return h == "127.0.0.1" || h == "::1" || h.hasPrefix("127.0.0.1%") || h.hasPrefix("::1%")
        }
        return false
    }

    var remoteDescription: String {
        if case let .hostPort(host, port) = nw.endpoint { return "\(host):\(port)" }
        return "\(nw.endpoint)"
    }

    func start() {
        selfRef = self
        nw.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .failed(let e): self.close("连接失败：\(e)")
            case .cancelled: self.close("已断开")
            default: break
            }
        }
        nw.start(queue: q)
        q.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self = self, self.phase != .closed, !self.isReady, !self.waitingForUser else { return }
            self.close("握手超时")
        }
        readFrame()
    }

    private var waitingForUser = false

    // MARK: 读帧

    private func readFrame() {
        nw.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, done, err in
            guard let self = self else { return }
            if let err = err { self.close("读取出错：\(err)"); return }
            guard let data = data, data.count == 4 else {
                self.close(done ? "对方关闭连接" : "读取长度失败"); return
            }
            var r = Reader(data)
            let len = Int((try? r.be(UInt32.self)) ?? 0)
            let limit = self.phase == .secured ? FrameCrypto.maxLen : 65536
            guard len > 0, len <= limit else { self.close("帧长度不对：\(len)"); return }
            self.nw.receive(minimumIncompleteLength: len, maximumLength: len) { body, _, done2, err2 in
                if let err2 = err2 { self.close("读取出错：\(err2)"); return }
                guard let body = body, body.count == len else {
                    self.close(done2 ? "对方关闭连接" : "读取内容失败"); return
                }
                self.lock.lock(); self._lastRecv = monoMs(); self.lock.unlock()
                do {
                    try self.handleFrame(body)
                } catch {
                    self.close("协议错误：\(error)")
                    return
                }
                if self.phase != .closed { self.readFrame() }
            }
        }
    }

    private func sendPlain(_ payload: Data) {
        var f = Data()
        f.appendBE(UInt32(payload.count))
        f.append(payload)
        nw.send(content: f, completion: .contentProcessed { _ in })
    }

    // MARK: 握手

    private func handleFrame(_ body: Data) throws {
        switch phase {
        case .waitCommit:
            guard body.count == 37, body.prefix(4) == Data("SKM1".utf8), body[body.startIndex + 4] == 0x01 else {
                throw PErr.bad("不是 COMMIT")
            }
            commit = body.subdata(in: 5..<37)
            let hello: [String: Any] = [
                "v": 1, "os": "mac", "name": hostDisplayName(),
                "id": Identity.shared.pub64.base64EncodedString(),
                "eph": eph.publicKey.rawRepresentation.base64EncodedString(),
                "nonce": K.random(32).base64EncodedString(),
                // R 在发 HELLO_R 时还不知道对方要哪种通道，填 any，以 I 的为准
                "channel": "any",
                "caps": ["clip", "files", "drop", "lock"],
            ]
            helloR = try JSONSerialization.data(withJSONObject: hello, options: [.sortedKeys])
            var p = Data("SKM1".utf8); p.append(0x02); p.append(helloR)
            sendPlain(p)
            phase = .waitHelloI

        case .waitHelloI:
            guard body.count > 5, body.prefix(4) == Data("SKM1".utf8), body[body.startIndex + 4] == 0x03 else {
                throw PErr.bad("不是 HELLO_I")
            }
            let helloI = body.subdata(in: 5..<body.count)
            guard K.ctEqual(K.sha256(helloI), commit) else { throw PErr.bad("HELLO_I 和承诺对不上") }
            guard let j = try JSONSerialization.jsonObject(with: helloI) as? [String: Any],
                  let idB = j["id"] as? String, let id = Data(base64Encoded: idB), id.count == 64,
                  let ephB = j["eph"] as? String, let peerEph = Data(base64Encoded: ephB), peerEph.count == 64 else {
                throw PErr.bad("HELLO_I 字段不全")
            }
            guard (j["v"] as? Int) == 1 else { throw PErr.bad("协议版本不对") }
            peerId = id
            peerName = j["name"] as? String ?? "?"
            peerOS = j["os"] as? String ?? "?"
            channel = j["channel"] as? String ?? "main"
            let pk = try P256.KeyAgreement.PublicKey(rawRepresentation: peerEph)
            let Z = try eph.sharedSecretFromKeyAgreement(with: pk).withUnsafeBytes { Data($0) }
            let keys = SessionKeys(helloI: helloI, helloR: helloR, Z: Z)
            T = keys.T
            pairCode = keys.code
            crypto = FrameCrypto(sendEnc: keys.encR, sendMac: keys.macR, recvEnc: keys.encI, recvMac: keys.macI)
            phase = .secured
            var signed = Data("SharedKM auth".utf8); signed.append(UInt8(ascii: "R")); signed.append(T)
            send(MsgType.AUTH, Identity.shared.sign(signed))
            Log.i("[\(tag)] 握手：\(peerName)(\(peerOS)) 通道=\(channel) 来自 \(remoteDescription)")

        case .secured:
            guard let crypto = crypto else { throw PErr.bad("没有会话密钥") }
            let pt = try crypto.open(body)
            let type = pt[pt.startIndex]
            let msgBody = pt.subdata(in: (pt.startIndex + 1)..<pt.endIndex)
            try handleSecured(type, msgBody)

        case .closed:
            break
        }
    }

    private func handleSecured(_ type: UInt8, _ body: Data) throws {
        if !isReady {
            switch type {
            case MsgType.AUTH:
                guard !gotAuth else { throw PErr.bad("重复的 AUTH") }
                var signed = Data("SharedKM auth".utf8); signed.append(UInt8(ascii: "I")); signed.append(T)
                guard body.count == 64, Identity.verify(pub64: peerId, msg: signed, sig: body) else {
                    throw PErr.bad("对方身份签名不对")
                }
                gotAuth = true
                trusted = TrustStore.contains(peerId)
                myStatus = trusted ? 2 : 3
                send(MsgType.PAIR, Data([myStatus]))
                try evaluateStatus()
            case MsgType.PAIR:
                guard gotAuth, body.count == 1 else { throw PErr.bad("PAIR 在 AUTH 之前或格式不对") }
                let v = body[body.startIndex]
                switch v {
                case 2, 3:
                    guard peerStatus == 0 else { throw PErr.bad("重复的信任状态") }
                    peerStatus = v
                    try evaluateStatus()
                case 1:
                    guard pairingStarted else { throw PErr.bad("没在配对时收到确认") }
                    peerAccept = true
                    tryFinishPairing()
                case 0:
                    close("对方拒绝配对")
                default:
                    throw PErr.bad("PAIR 值不对：\(v)")
                }
            case MsgType.READY:
                // 早到的 READY 不断开，记下等本方流程走完（协议 4.2）
                guard gotAuth else { throw PErr.bad("READY 在 AUTH 之前") }
                gotReady = true
                checkReady()
            case MsgType.PING:
                send(MsgType.PONG, body)
            case MsgType.PONG:
                break
            default:
                throw PErr.bad(String(format: "READY 前收到不允许的消息 0x%02x", type))
            }
            return
        }
        if type == MsgType.PING {
            send(MsgType.PONG, body)
            return
        }
        if channel == "file" {
            delegate?.connMessage(self, type, body)
        } else {
            DispatchQueue.main.async { self.delegate?.connMessage(self, type, body) }
        }
    }

    /// 双方信任状态都到齐后决定：都 2 → READY；有 3 → 配对（file 通道直接断）
    private func evaluateStatus() throws {
        guard myStatus != 0, peerStatus != 0, !pairingStarted, !sentReady else { return }
        if myStatus == 2 && peerStatus == 2 {
            sendReady()
            return
        }
        if channel == "file" { throw PErr.bad("file 通道有一方未信任（本机 \(myStatus) 对方 \(peerStatus)）") }
        pairingStarted = true
        waitingForUser = true
        let code = pairCode
        Log.i("[\(tag)] 需要配对（本机 \(myStatus) 对方 \(peerStatus)），配对码 \(code)")
        q.asyncAfter(deadline: .now() + 120) { [weak self] in
            guard let self = self, !self.isReady, self.phase != .closed else { return }
            self.close("配对超时")
        }
        DispatchQueue.main.async { self.delegate?.connNeedsPairing(self, code: code) }
    }

    /// 主线程调用：用户在配对弹窗里的决定
    func pairDecision(_ accept: Bool) {
        q.async {
            guard self.phase == .secured, !self.isReady, self.pairingStarted else { return }
            self.send(MsgType.PAIR, Data([accept ? 1 : 0]))
            if !accept {
                self.q.asyncAfter(deadline: .now() + 0.3) { self.close("本机拒绝配对") }
                return
            }
            self.myAccept = true
            self.tryFinishPairing()
        }
    }

    private func tryFinishPairing() {
        guard myAccept, peerAccept, !sentReady else { return }
        TrustStore.add(id64: peerId, name: peerName, os: peerOS)   // 已有则覆盖
        trusted = true
        waitingForUser = false
        Log.i("[\(tag)] 配对完成：\(peerName)")
        sendReady()
    }

    private func sendReady() {
        guard !sentReady else { return }
        sentReady = true
        send(MsgType.READY, Data())
        checkReady()
    }

    private func checkReady() {
        guard sentReady, gotReady, phase == .secured, !isReady else { return }
        lock.lock(); _ready = true; lock.unlock()
        waitingForUser = false
        DispatchQueue.main.async { self.delegate?.connReady(self) }
    }

    // MARK: 发送

    /// 任何线程都可以调。completion 在连接队列上回调（文件流控用）。
    func send(_ type: UInt8, _ body: Data, completion: ((Bool) -> Void)? = nil) {
        let work = {
            guard self.phase == .secured, let c = self.crypto else { completion?(false); return }
            var pt = Data([type])
            pt.append(body)
            let frame = c.seal(pt)
            self.nw.send(content: frame, completion: .contentProcessed { err in completion?(err == nil) })
        }
        if DispatchQueue.getSpecific(key: PeerConn.qKey) == tag { work() } else { q.async(execute: work) }
    }

    private static let qKey = DispatchSpecificKey<String>()
    func markQueue() { q.setSpecific(key: PeerConn.qKey, value: tag) }

    func close(_ reason: String) {
        let work = {
            guard self.phase != .closed else { return }
            self.phase = .closed
            self.lock.lock(); self._ready = false; self.lock.unlock()
            self.nw.cancel()
            Log.i("[\(self.tag)] 关闭（\(self.channel)）：\(reason)")
            if !self.closedNotified {
                self.closedNotified = true
                DispatchQueue.main.async {
                    self.delegate?.connClosed(self, reason: reason)
                    self.selfRef = nil
                }
            }
        }
        if DispatchQueue.getSpecific(key: PeerConn.qKey) == tag { work() } else { q.async(execute: work) }
    }
}

/// TCP 24810 监听。
final class Server {
    private var listener: NWListener?
    weak var delegate: PeerConnDelegate?
    private(set) var listening = false

    func start() {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: params, on: 24810)
            l.newConnectionHandler = { [weak self] conn in
                let pc = PeerConn(conn)
                pc.markQueue()
                pc.delegate = self?.delegate
                pc.start()
            }
            l.stateUpdateHandler = { [weak self] st in
                switch st {
                case .ready:
                    self?.listening = true
                    Log.i("开始监听 TCP 24810")
                case .failed(let e):
                    self?.listening = false
                    Log.e("监听失败：\(e)，3 秒后重试")
                    self?.listener?.cancel()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.start() }
                default: break
                }
            }
            listener = l
            l.start(queue: .main)
        } catch {
            Log.e("建监听失败：\(error)，3 秒后重试")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.start() }
        }
    }
}
