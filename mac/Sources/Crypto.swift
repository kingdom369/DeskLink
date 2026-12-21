import Foundation
import CryptoKit
import CommonCrypto
import Security

// MARK: - 基础密码学（只用系统自带 CryptoKit / CommonCrypto）

enum K {
    static func sha256(_ d: Data) -> Data { Data(SHA256.hash(data: d)) }

    static func hmac(_ key: Data, _ msg: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: key)))
    }

    /// HKDF-Expand（RFC 5869），自己用 HMAC 写，两端逐字节一致。
    static func hkdfExpand(prk: Data, info: Data, length: Int) -> Data {
        var okm = Data()
        var t = Data()
        var counter: UInt8 = 1
        while okm.count < length {
            var m = t
            m.append(info)
            m.append(counter)
            t = hmac(prk, m)
            okm.append(t)
            counter &+= 1
        }
        return Data(okm.prefix(length))
    }

    static func random(_ n: Int) -> Data {
        var d = Data(count: n)
        let ok = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }
        precondition(ok == errSecSuccess, "SecRandomCopyBytes 失败")
        return d
    }

    static func ctEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }

    /// AES-256-CBC + PKCS7（CommonCrypto）。
    static func aesCBC(encrypt: Bool, key: Data, iv: Data, _ input: Data) -> Data? {
        var out = Data(count: input.count + kCCBlockSizeAES128)
        let outCap = out.count
        var moved = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            input.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                                CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyPtr.baseAddress, key.count,
                                ivPtr.baseAddress,
                                inPtr.baseAddress, input.count,
                                outPtr.baseAddress, outCap,
                                &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = moved
        return out
    }
}

// MARK: - 会话密钥派生（协议第 2 节）

struct SessionKeys {
    let T: Data
    let S: Data
    let PRK: Data
    let OKM: Data
    var encI: Data { OKM.subdata(in: 0..<32) }
    var macI: Data { OKM.subdata(in: 32..<64) }
    var encR: Data { OKM.subdata(in: 64..<96) }
    var macR: Data { OKM.subdata(in: 96..<128) }
    let code: String

    static let info = Data("SharedKM v1 session keys".utf8)

    init(helloI: Data, helloR: Data, Z: Data) {
        var th = helloI
        th.append(helloR)
        T = K.sha256(th)
        S = K.sha256(Z)
        PRK = K.hmac(T, S)
        OKM = K.hkdfExpand(prk: PRK, info: SessionKeys.info, length: 128)
        var pc = Data("SharedKM pair".utf8)
        pc.append(T)
        let h = K.sha256(pc)
        let v = (UInt32(h[0]) << 24) | (UInt32(h[1]) << 16) | (UInt32(h[2]) << 8) | UInt32(h[3])
        code = String(format: "%06u", v % 1_000_000)
    }
}

// MARK: - 加密帧（协议第 3 节）

final class FrameCrypto {
    private let sendEnc: Data, sendMac: Data, recvEnc: Data, recvMac: Data
    private(set) var sendSeq: UInt64 = 0
    private(set) var recvSeq: UInt64 = 0
    static let maxLen = 8 * 1024 * 1024

    init(sendEnc: Data, sendMac: Data, recvEnc: Data, recvMac: Data) {
        self.sendEnc = sendEnc; self.sendMac = sendMac
        self.recvEnc = recvEnc; self.recvMac = recvMac
    }

    /// 返回完整帧（含 4 字节长度）。iv 只给自测用。
    func seal(_ plaintext: Data, iv fixedIV: Data? = nil) -> Data {
        let iv = fixedIV ?? K.random(16)
        let ct = K.aesCBC(encrypt: true, key: sendEnc, iv: iv, plaintext)!
        var macInput = Data()
        macInput.appendBE(sendSeq)
        macInput.append(iv)
        macInput.append(ct)
        let mac = K.hmac(sendMac, macInput)
        var frame = Data()
        frame.appendBE(UInt32(8 + 16 + ct.count + 32))
        frame.appendBE(sendSeq)
        frame.append(iv)
        frame.append(ct)
        frame.append(mac)
        sendSeq &+= 1
        return frame
    }

    /// body = 长度之后的全部字节；返回明文（type + body）。
    func open(_ body: Data) throws -> Data {
        guard body.count >= 8 + 16 + 16 + 32 else { throw PErr.bad("加密帧太短") }
        var r = Reader(body)
        let seq = try r.be(UInt64.self)
        let iv = try r.bytes(16)
        let ct = try r.bytes(body.count - 8 - 16 - 32)
        let mac = try r.bytes(32)
        var macInput = Data()
        macInput.appendBE(seq)
        macInput.append(iv)
        macInput.append(ct)
        guard K.ctEqual(K.hmac(recvMac, macInput), mac) else { throw PErr.bad("MAC 校验失败") }
        guard seq == recvSeq else { throw PErr.bad("序号不对：期望 \(recvSeq) 收到 \(seq)") }
        guard let pt = K.aesCBC(encrypt: false, key: recvEnc, iv: iv, ct), !pt.isEmpty else {
            throw PErr.bad("解密失败")
        }
        recvSeq &+= 1
        return pt
    }
}

// MARK: - 身份与信任

final class Identity {
    static let shared = Identity()
    let key: P256.Signing.PrivateKey
    var pub64: Data { key.publicKey.rawRepresentation }

    private init() {
        let url = Paths.support.appendingPathComponent("identity.key")
        if let d = try? Data(contentsOf: url), d.count == 32,
           let k = try? P256.Signing.PrivateKey(rawRepresentation: d) {
            key = k
        } else {
            key = P256.Signing.PrivateKey()
            FileManager.default.createFile(atPath: url.path, contents: key.rawRepresentation,
                                           attributes: [.posixPermissions: 0o600])
            Log.i("生成了新的身份密钥")
        }
    }

    func sign(_ msg: Data) -> Data {
        (try! key.signature(for: msg)).rawRepresentation
    }

    static func verify(pub64: Data, msg: Data, sig: Data) -> Bool {
        guard let pk = try? P256.Signing.PublicKey(rawRepresentation: pub64),
              let s = try? P256.Signing.ECDSASignature(rawRepresentation: sig) else { return false }
        return pk.isValidSignature(s, for: msg)
    }
}

struct TrustedPeer: Codable {
    var id: String
    var name: String
    var os: String
}

enum TrustStore {
    private static var url: URL { Paths.support.appendingPathComponent("trusted.json") }

    static func load() -> [TrustedPeer] {
        guard let d = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([TrustedPeer].self, from: d)) ?? []
    }

    static func save(_ list: [TrustedPeer]) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(list) {
            try? d.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    static func contains(_ id64: Data) -> Bool {
        let b = id64.base64EncodedString()
        return load().contains { $0.id == b }
    }

    static func add(id64: Data, name: String, os: String) {
        var list = load()
        let b = id64.base64EncodedString()
        list.removeAll { $0.id == b }
        list.append(TrustedPeer(id: b, name: name, os: os))
        save(list)
    }

    static func remove(id: String) {
        var list = load()
        list.removeAll { $0.id == id }
        save(list)
    }
}

// MARK: - 自测（--selftest）

enum SelfTest {
    static func run(path: String) -> Int32 {
        guard let data = FileManager.default.contents(atPath: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let input = root["input"] as? [String: Any] else {
            print("读不到测试数据：\(path)")
            return 2
        }
        let expected = root["expected"] as? [String: Any] ?? [:]
        var fails = 0
        func s(_ k: String) -> String { input[k] as? String ?? "" }
        func check(_ name: String, _ value: String) {
            if let e = expected[name] as? String {
                let ok = e.lowercased() == value
                if !ok { fails += 1 }
                print("\(name) \(value) \(ok ? "OK" : "不一致（期望 \(e)）")")
            } else {
                print("\(name) \(value) （无期望值）")
            }
        }

        do {
            let privI = try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(hexString: s("privI"))!)
            let privR = try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(hexString: s("privR"))!)
            let pubIok = privI.publicKey.rawRepresentation.hex == s("pubI").lowercased()
            let pubRok = privR.publicKey.rawRepresentation.hex == s("pubR").lowercased()
            if !pubIok { fails += 1 }
            if !pubRok { fails += 1 }
            print("pubI \(pubIok ? "OK" : "不一致")")
            print("pubR \(pubRok ? "OK" : "不一致")")

            // 双向算 Z 必须一致
            let zI = try privI.sharedSecretFromKeyAgreement(with: privR.publicKey).withUnsafeBytes { Data($0) }
            let zR = try privR.sharedSecretFromKeyAgreement(with: privI.publicKey).withUnsafeBytes { Data($0) }
            if zI != zR { fails += 1; print("Z 两个方向不一致！") }
            check("Z", zI.hex)

            let helloI = Data(s("helloI_utf8").utf8)
            let helloR = Data(s("helloR_utf8").utf8)
            let keys = SessionKeys(helloI: helloI, helloR: helloR, Z: zI)
            check("S", keys.S.hex)
            check("T", keys.T.hex)
            check("PRK", keys.PRK.hex)
            check("OKM", keys.OKM.hex)
            check("encI", keys.encI.hex)
            check("macI", keys.macI.hex)
            check("encR", keys.encR.hex)
            check("macR", keys.macR.hex)
            check("code", keys.code)

            // I 方向加密一帧，再用 R 视角解开
            let fcI = FrameCrypto(sendEnc: keys.encI, sendMac: keys.macI, recvEnc: keys.encR, recvMac: keys.macR)
            let pt = Data(hexString: s("frame_plaintext"))!
            let frame = fcI.seal(pt, iv: Data(hexString: s("iv"))!)
            check("frame", frame.hex)
            let fcR = FrameCrypto(sendEnc: keys.encR, sendMac: keys.macR, recvEnc: keys.encI, recvMac: keys.macI)
            let back = try fcR.open(frame.subdata(in: 4..<frame.count))
            let rt = back == pt
            if !rt { fails += 1 }
            print("frame_roundtrip \(rt ? "OK" : "不一致")")

            // 自己签名、自己验
            let msg = Data("SharedKM selftest".utf8)
            let k = P256.Signing.PrivateKey()
            let sig = (try k.signature(for: msg)).rawRepresentation
            let selfOK = Identity.verify(pub64: k.publicKey.rawRepresentation, msg: msg, sig: sig)
            if !selfOK { fails += 1 }
            print("mac_sig_len \(sig.count) self_verify \(selfOK ? "OK" : "失败")")
            print("mac_sample_sig pub \(k.publicKey.rawRepresentation.hex)")
            print("mac_sample_sig sig \(sig.hex)")

            // 验 Windows 签的样本
            if let ws = expected["windows_sample_sig"] as? [String: Any],
               let p = ws["pub"] as? String, let m = ws["msg_ascii"] as? String, let sg = ws["sig"] as? String {
                let ok = Identity.verify(pub64: Data(hexString: p)!, msg: Data(m.utf8), sig: Data(hexString: sg)!)
                if !ok { fails += 1 }
                print("windows_sample_sig \(ok ? "OK（CryptoKit 验证通过）" : "验证失败")")
            }
        } catch {
            print("自测出错：\(error)")
            return 3
        }
        print(fails == 0 ? "SELFTEST PASS" : "SELFTEST FAIL (\(fails))")
        return fails == 0 ? 0 : 1
    }
}
