import Foundation
import AppKit

/// 魔数：所有本程序注入的事件都在 eventSourceUserData 里打上它，自己的 tap 看到就放行。
let kMagic: Int64 = 0x534B_4D31

// MARK: - 字节工具

extension Data {
    init?(hexString: String) {
        let s = hexString.replacingOccurrences(of: " ", with: "")
        guard s.count % 2 == 0 else { return nil }
        var out = Data(capacity: s.count / 2)
        var idx = s.startIndex
        while idx < s.endIndex {
            let next = s.index(idx, offsetBy: 2)
            guard let b = UInt8(s[idx..<next], radix: 16) else { return nil }
            out.append(b)
            idx = next
        }
        self = out
    }

    var hex: String { map { String(format: "%02x", $0) }.joined() }

    mutating func appendBE<T: FixedWidthInteger>(_ v: T) {
        var b = v.bigEndian
        Swift.withUnsafeBytes(of: &b) { append(contentsOf: $0) }
    }

    mutating func appendF32(_ f: Float) { appendBE(f.bitPattern) }

    mutating func appendShortString(_ s: String) {
        let d = Data(s.utf8)
        append(UInt8(Swift.min(d.count, 255)))
        append(d.prefix(255))
    }
}

enum PErr: Error, CustomStringConvertible {
    case short
    case bad(String)
    var description: String {
        switch self {
        case .short: return "数据不够长"
        case .bad(let s): return s
        }
    }
}

/// 顺序读取大端数据。
struct Reader {
    private let d: [UInt8]
    private(set) var o = 0
    init(_ data: Data) { d = [UInt8](data) }

    var remaining: Int { d.count - o }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw PErr.short }
        defer { o += 1 }
        return d[o]
    }

    mutating func be<T: FixedWidthInteger>(_: T.Type) throws -> T {
        let n = MemoryLayout<T>.size
        guard remaining >= n else { throw PErr.short }
        var v: T = 0
        for i in 0..<n { v = (v << 8) | T(d[o + i]) }
        o += n
        return v
    }

    mutating func f32() throws -> Float { Float(bitPattern: try be(UInt32.self)) }

    mutating func bytes(_ n: Int) throws -> Data {
        guard n >= 0, remaining >= n else { throw PErr.short }
        defer { o += n }
        return Data(d[o..<(o + n)])
    }

    mutating func shortString() throws -> String {
        let n = Int(try u8())
        return String(decoding: try bytes(n), as: UTF8.self)
    }

    mutating func rest() -> Data {
        defer { o = d.count }
        return Data(d[o...])
    }
}

/// 墙上时间（毫秒）：只用于 CONFIG 的 rev 和日志
func nowMs() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

/// 单调时钟（毫秒）：所有超时、心跳、延迟都用它，不受改系统时间影响
func monoMs() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

// MARK: - 路径

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let support: URL = {
        let fm = FileManager.default
        let u = home.appendingPathComponent("Library/Application Support/DuoInput", isDirectory: true)
        // 改名前叫 SharedKM：第一次运行时把身份、配对、设置整个目录搬过来，不用重新配对
        let old = home.appendingPathComponent("Library/Application Support/SharedKM", isDirectory: true)
        if !fm.fileExists(atPath: u.path), fm.fileExists(atPath: old.path) { try? fm.copyItem(at: old, to: u) }
        try? fm.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static let caches: URL = {
        let u = home.appendingPathComponent("Library/Caches/DuoInput", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static let logs: URL = {
        let u = home.appendingPathComponent("Library/Logs/DuoInput", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static let downloads = home.appendingPathComponent("Downloads", isDirectory: true)
    /// 调试用的注入日志：固定在日志目录，不接受任何外部路径
    static var injectLog: URL { logs.appendingPathComponent("inject.log") }
}

// MARK: - 日志（滚动，最多 5MB × 3）

final class Log {
    private static let q = DispatchQueue(label: "duoinput.log")
    private static var handle: FileHandle?
    private static let maxBytes: UInt64 = 5 * 1024 * 1024
    private static let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()
    static var echoToStdout = false

    private static var file: URL { Paths.logs.appendingPathComponent("duoinput.log") }

    static func i(_ s: String) { write("INFO", s) }
    static func w(_ s: String) { write("WARN", s) }
    static func e(_ s: String) { write("ERR ", s) }

    private static func write(_ level: String, _ s: String) {
        let line = "\(fmt.string(from: Date())) \(level) \(s)\n"
        if echoToStdout { FileHandle.standardError.write(Data(line.utf8)) }
        q.async {
            rotateIfNeeded()
            if handle == nil {
                if !FileManager.default.fileExists(atPath: file.path) {
                    FileManager.default.createFile(atPath: file.path, contents: nil)
                }
                handle = try? FileHandle(forWritingTo: file)
                _ = try? handle?.seekToEnd()
            }
            handle?.write(Data(line.utf8))
        }
    }

    private static func rotateIfNeeded() {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: file.path),
              let size = attrs[.size] as? UInt64, size > maxBytes else { return }
        try? handle?.close()
        handle = nil
        let f2 = Paths.logs.appendingPathComponent("duoinput.2.log")
        let f1 = Paths.logs.appendingPathComponent("duoinput.1.log")
        try? fm.removeItem(at: f2)
        try? fm.moveItem(at: f1, to: f2)
        try? fm.moveItem(at: file, to: f1)
    }
}

// MARK: - 本机局域网 IPv4（不含回环、Tailscale 100.64/10、链路本地）

func localLANAddresses() -> [String] {
    var result: [String] = []
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
    defer { freeifaddrs(ifaddr) }
    var p: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = p {
        defer { p = cur.pointee.ifa_next }
        guard let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
        let flags = Int32(cur.pointee.ifa_flags)
        guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
        let name = String(cString: cur.pointee.ifa_name)
        guard name.hasPrefix("en") else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            let ip = String(cString: host)
            if ip.hasPrefix("169.254.") { continue }
            let parts = ip.split(separator: ".").compactMap { Int($0) }
            if parts.count == 4, parts[0] == 100, (64...127).contains(parts[1]) { continue }
            result.append(ip)
        }
    }
    return result
}

func hostDisplayName() -> String {
    Host.current().localizedName ?? ProcessInfo.processInfo.hostName
}

/// 给文件线程看的「是否跨屏 + main 通道 RTT + 最近有没有跨屏键鼠输入」（主线程写，文件线程读）
final class NetHints {
    static let shared = NetHints()
    private let lock = NSLock()
    private var crossing = false
    private var rtt = -1
    private var lastInputTick: UInt64 = 0
    /// 仅调试口用：强制「跨屏 / RTT」。强制跨屏时同时视为「手一直在动」（方便测暂停）
    private var forceCrossing: Bool?
    private var forceRtt: Int?
    private var forceMoving: Bool?
    func setCrossing(_ v: Bool) { lock.lock(); crossing = v; lock.unlock() }
    func setRtt(_ v: Int) { lock.lock(); rtt = v; lock.unlock() }
    /// 本机作为控制方发出 MOVE/KEY/BUTTON/WHEEL，或作为被控方收到它们
    func markInput() { lock.lock(); lastInputTick = monoMs(); lock.unlock() }
    func setOverride(crossing c: Bool?, rtt r: Int?, moving m: Bool?) {
        lock.lock(); forceCrossing = c; forceRtt = r; forceMoving = m; lock.unlock()
    }
    var snapshot: (crossing: Bool, rtt: Int, inputRecent: Bool) {
        lock.lock(); defer { lock.unlock() }
        let cross = forceCrossing ?? crossing
        let real = lastInputTick > 0 && monoMs() &- lastInputTick < 1000
        let recent = forceCrossing == true ? (forceMoving ?? true) : real
        return (cross, forceRtt ?? rtt, recent)
    }
}
