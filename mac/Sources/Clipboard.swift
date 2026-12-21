import Foundation
import AppKit

struct OfferItem {
    let i: Int
    let path: String
    let size: UInt64
    let dir: Bool
}

struct OfferIn {
    let id: String
    let kind: String
    let items: [OfferItem]
    let total: UInt64
}

private enum OutSource {
    case data(Data)
    case file(URL)
}

/// 剪贴板同步 + 文件拉取/提供（协议第 7 节）。
/// 剪贴板读写在主线程；文件收发状态全部在 fq 上。
final class ClipManager {
    unowned let core: Core
    private let fq = DispatchQueue(label: "duoinput.files")

    // 剪贴板（主线程）
    private var lastChange = NSPasteboard.general.changeCount
    private var ownChange = -1
    private var timer: Timer?
    private var pendingFiles: OfferIn?
    private var hasPending = false

    // 发出去的通告（fq 和主线程都用，加锁）
    private let outLock = NSLock()
    private var outgoing: [(id: String, sources: [Int: OutSource])] = []

    // 拉取（只在 fq 上）。每个通告一个任务，任务之间并发；任务内部按项顺序拉。
    private final class PullJob {
        let offer: OfferIn
        let dest: URL
        let clipboard: Bool          // 剪贴板拉取（新通告来了要取消）；drop 为 false
        let done: (Bool, String) -> Void
        var cancelled = false
        var idx = 0
        var handle: FileHandle?
        var part: URL?
        var target: URL?
        var written: UInt64 = 0
        var bytesDone: UInt64 = 0
        init(offer: OfferIn, dest: URL, clipboard: Bool, done: @escaping (Bool, String) -> Void) {
            self.offer = offer; self.dest = dest; self.clipboard = clipboard; self.done = done
        }
    }
    private var jobs: [String: PullJob] = [:]     // offer id → 任务
    private var conn: PeerConn?

    // 提供（只在 fq 上）。每个 FILE_GET 一条流，块交错发在同一条 file 通道上。
    private final class OutStream {
        let id: String
        let index: Int
        var cancelled = false
        init(id: String, index: Int) { self.id = id; self.index = index }
    }
    private var streams: [String: OutStream] = [:]   // "id#index" → 流

    // 发送闸门：所有提供流共用，同一时刻只有 1 块在途（≤128KB），等 send completion 再放下一块
    private var gateBusy = false
    private var gateQueue: [() -> Void] = []
    /// 最近一次因跨屏键鼠输入暂停了多少毫秒
    private var lastPauseMs = 0

    private let lockStatus = NSLock()
    private var _status = ""
    var statusText: String { lockStatus.lock(); defer { lockStatus.unlock() }; return _status }
    private func setStatus(_ s: String) { lockStatus.lock(); _status = s; lockStatus.unlock() }

    /// 本地（不跨屏）每块 128KB；跨屏时 16KB（同时只 1 块在途，在途 ≤32KB）
    static let chunkLocal = 128 * 1024
    static let chunkCrossing = 16 * 1024
    static let yieldMinItem: UInt64 = 1024 * 1024
    static let inlineTextMax = 256 * 1024
    static let maxClipJSON = 4 * 1024 * 1024

    // MARK: 校验（协议第 7 节，防路径穿越）

    /// id 只允许 [0-9A-Za-z-]，1–64 个字符
    static func isValidId(_ id: String) -> Bool {
        guard (1...64).contains(id.utf8.count) else { return false }
        return id.utf8.allSatisfy { c in
            (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x2D
        }
    }

    /// 相对路径：不以 / 开头，不含反斜杠、冒号（盘符）、NUL，每段非空且不是 . 或 ..
    static func isSafePath(_ p: String) -> Bool {
        guard !p.isEmpty, p.utf8.count <= 4096, !p.hasPrefix("/"),
              !p.contains("\\"), !p.contains(":"), !p.contains("\u{0}") else { return false }
        for seg in p.split(separator: "/", omittingEmptySubsequences: false) {
            if seg.isEmpty || seg == "." || seg == ".." { return false }
        }
        return true
    }

    /// 标准化后必须仍在 root 里面
    static func isInside(_ target: URL, _ root: URL) -> Bool {
        let t = target.standardizedFileURL.path
        let r = root.standardizedFileURL.path
        return t.hasPrefix(r.hasSuffix("/") ? r : r + "/")
    }

    /// CLIP 发送前检查大小（> 4 MiB 不发，本机提示）
    private func sendClip(_ j: [String: Any]) -> Bool {
        guard let jd = try? JSONSerialization.data(withJSONObject: j) else { return false }
        guard jd.count <= ClipManager.maxClipJSON else {
            Log.w("CLIP 通告 \(jd.count) 字节，超过 4 MiB，不发")
            core.notify("复制的东西太多（清单超过 4 MB），没同步。可以先打成压缩包再复制。")
            return false
        }
        core.send(MsgType.CLIP, jd)
        return true
    }

    init(core: Core) { self.core = core }

    func start() {
        cleanupCache()
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    // MARK: 本机剪贴板变化 → 通告

    private func poll() {
        let pb = NSPasteboard.general
        let cc = pb.changeCount
        guard cc != lastChange else { return }
        lastChange = cc
        if cc == ownChange { return }
        guard core.mainConn?.isReady == true else { return }
        let s = core.settings
        if s.syncFiles,
           let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            offerFiles(urls, kind: "files")
            return
        }
        if s.syncImage, let png = pngFrom(pb) {
            offerData(png, name: "clipboard.png", kind: "image")
            return
        }
        if s.syncText, let str = pb.string(forType: .string), !str.isEmpty {
            let d = Data(str.utf8)
            if d.count <= ClipManager.inlineTextMax {
                let j: [String: Any] = ["id": UUID().uuidString, "kind": "text", "text": str, "items": [], "total": d.count]
                if sendClip(j) { Log.i("剪贴板文字已同步（\(d.count) 字节）") }
            } else {
                offerData(d, name: "clipboard.txt", kind: "text")
            }
        }
    }

    private func pngFrom(_ pb: NSPasteboard) -> Data? {
        if let d = pb.data(forType: .png) { return d }
        if let t = pb.data(forType: .tiff), let rep = NSBitmapImageRep(data: t) {
            return rep.representation(using: .png, properties: [:])
        }
        return nil
    }

    private func register(_ id: String, _ sources: [Int: OutSource]) {
        outLock.lock()
        outgoing.append((id, sources))
        if outgoing.count > 5 { outgoing.removeFirst(outgoing.count - 5) }
        outLock.unlock()
    }

    private func source(_ id: String, _ i: Int) -> OutSource? {
        outLock.lock(); defer { outLock.unlock() }
        return outgoing.first { $0.id == id }?.sources[i]
    }

    private func offerData(_ d: Data, name: String, kind: String) {
        let id = UUID().uuidString
        register(id, [0: .data(d)])
        let j: [String: Any] = ["id": id, "kind": kind,
                                "items": [["i": 0, "path": name, "size": d.count, "dir": false]],
                                "total": d.count]
        if sendClip(j) { Log.i("剪贴板\(kind == "image" ? "图片" : "大段文字")已通告（\(d.count) 字节）") }
    }

    /// 文件/文件夹（剪贴板或拖到边缘）
    func offerFiles(_ urls: [URL], kind: String) {
        let maxBytes = core.settings.maxFileBytes
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            var items: [[String: Any]] = []
            var sources: [Int: OutSource] = [:]
            var total: UInt64 = 0
            func add(_ path: String, _ size: UInt64, _ dir: Bool, _ src: URL?) {
                let i = items.count
                items.append(["i": i, "path": path, "size": size, "dir": dir])
                if let s = src { sources[i] = .file(s) }
                total += size
            }
            for u in urls {
                let base = u.resolvingSymlinksInPath()
                let name = base.lastPathComponent
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: base.path, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    add(name, 0, true, nil)
                    let baseComps = base.pathComponents
                    let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .isRegularFileKey]
                    if let en = fm.enumerator(at: base, includingPropertiesForKeys: keys) {
                        for case let f as URL in en {
                            let rf = f.resolvingSymlinksInPath()
                            let rel = ([name] + rf.pathComponents.dropFirst(baseComps.count)).joined(separator: "/")
                            let v = try? f.resourceValues(forKeys: Set(keys))
                            if v?.isDirectory == true { add(rel, 0, true, nil) }
                            else if v?.isRegularFile == true { add(rel, UInt64(v?.fileSize ?? 0), false, rf) }
                        }
                    }
                } else {
                    let size = (try? fm.attributesOfItem(atPath: base.path)[.size] as? UInt64) ?? 0
                    add(name, size, false, base)
                }
            }
            guard !items.isEmpty else { return }
            DispatchQueue.main.async {
                if total > maxBytes {
                    let gb = String(format: "%.1f", Double(total) / 1_073_741_824)
                    self.core.notify("文件太大（\(gb) GB），超过上限，没同步")
                    Log.w("文件总量 \(total) 超过上限 \(maxBytes)")
                    return
                }
                let id = UUID().uuidString
                let j: [String: Any] = ["id": id, "kind": kind, "items": items, "total": total]
                self.register(id, sources)
                guard self.sendClip(j) else { return }
                Log.i("\(kind == "drop" ? "拖放" : "剪贴板")文件已通告：\(items.count) 项，共 \(total) 字节")
                if kind == "drop" { self.core.notify("正在发送 \(urls.count) 项到 \(self.core.peerName)") }
            }
        }
    }

    // MARK: 收到对方通告

    func handleOffer(_ body: Data) {
        guard let j = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let id = j["id"] as? String, let kind = j["kind"] as? String else { return }
        let items: [OfferItem] = (j["items"] as? [[String: Any]] ?? []).compactMap { d in
            guard let i = (d["i"] as? NSNumber)?.intValue, let p = d["path"] as? String else { return nil }
            return OfferItem(i: i, path: p, size: (d["size"] as? NSNumber)?.uint64Value ?? 0, dir: d["dir"] as? Bool ?? false)
        }
        guard ClipManager.isValidId(id) else {
            Log.w("CLIP id 不合规，整条丢弃：\(id.prefix(80))")
            return
        }
        if let bad = items.first(where: { !ClipManager.isSafePath($0.path) }) {
            Log.w("CLIP 里有不安全的路径，整条丢弃：\(bad.path.prefix(200))")
            return
        }
        let offer = OfferIn(id: id, kind: kind, items: items, total: (j["total"] as? NSNumber)?.uint64Value ?? 0)
        let s = core.settings
        if kind == "text" || kind == "image" || kind == "files" {
            // 新的剪贴板通告：之前没拉完的剪贴板拉取全部取消，待拉的旧 files 通告作废（drop 不动）
            if hasPending { Log.i("新剪贴板通告到了，作废待拉的旧文件通告") }
            pendingFiles = nil
            hasPending = false
            cancelClipboardPulls()
        }
        switch kind {
        case "text":
            guard s.syncText else { return }
            if let t = j["text"] as? String, items.isEmpty {
                writeString(t)
                Log.i("收到对方剪贴板文字（\(t.utf8.count) 字节）")
            } else {
                pull(offer, dest: cacheDir(id), clipboard: true) { ok, _ in
                    guard ok, let f = items.first,
                          let d = try? Data(contentsOf: self.cacheDir(id).appendingPathComponent(f.path)) else { return }
                    self.writeString(String(decoding: d, as: UTF8.self))
                }
            }
        case "image":
            guard s.syncImage, let f = items.first else { return }
            pull(offer, dest: cacheDir(id), clipboard: true) { ok, _ in
                guard ok, let d = try? Data(contentsOf: self.cacheDir(id).appendingPathComponent(f.path)) else { return }
                self.writePNG(d)
                Log.i("收到对方剪贴板图片（\(d.count) 字节）")
            }
        case "files":
            guard s.syncFiles else { return }
            if offer.total > s.maxFileBytes {
                core.notify("对方复制的文件太大，超过上限，没同步")
                return
            }
            pendingFiles = offer
            hasPending = true
            Log.i("对方复制了 \(items.count) 项文件，等光标到 Mac 再拉")
            if core.mode == .controlled { becameActive() }
        case "drop":
            let dir = Paths.caches.appendingPathComponent("drop/\(id)", isDirectory: true)
            core.notify("正在接收 \(core.peerName) 拖过来的文件…")
            pull(offer, dest: dir, clipboard: false) { ok, msg in
                guard ok else { self.core.notify("接收失败：\(msg)"); return }
                self.moveDropToDownloads(offer, from: dir)
            }
        default:
            Log.w("未知剪贴板类型 \(kind)")
        }
    }

    func becameActiveIfPending() {
        if hasPending { becameActive() }
    }

    /// Mac 成了光标所在的那台：拉对方复制的文件
    func becameActive() {
        guard hasPending, let offer = pendingFiles else { return }
        hasPending = false
        pendingFiles = nil
        let dir = cacheDir(offer.id)
        pull(offer, dest: dir, clipboard: true) { ok, msg in
            guard ok else { self.core.notify("文件没收全：\(msg)"); return }
            var seen = Set<String>()
            var urls: [URL] = []
            for it in offer.items {
                let top = String(it.path.split(separator: "/").first ?? "")
                if !top.isEmpty, seen.insert(top).inserted { urls.append(dir.appendingPathComponent(top)) }
            }
            self.writeFiles(urls)
            Log.i("对方复制的 \(urls.count) 项文件已就绪，可以粘贴")
            self.core.notify("\(urls.count) 项文件已就绪，可以粘贴")
        }
    }

    private func moveDropToDownloads(_ offer: OfferIn, from dir: URL) {
        let fm = FileManager.default
        var seen = Set<String>()
        var placed: [URL] = []
        for it in offer.items {
            let top = String(it.path.split(separator: "/").first ?? "")
            guard !top.isEmpty, seen.insert(top).inserted else { continue }
            let src = dir.appendingPathComponent(top)
            let dst = uniqueURL(Paths.downloads.appendingPathComponent(top))
            guard ClipManager.isInside(dst, Paths.downloads), ClipManager.isInside(src, dir) else { continue }
            do { try fm.moveItem(at: src, to: dst); placed.append(dst) } catch { Log.e("移到下载失败：\(error)") }
        }
        try? fm.removeItem(at: dir)
        if !placed.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(placed)
            core.notify("收到 \(placed.count) 项，已放进「下载」")
        }
    }

    private func uniqueURL(_ u: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: u.path) else { return u }
        let ext = u.pathExtension
        let stem = u.deletingPathExtension().lastPathComponent
        let parent = u.deletingLastPathComponent()
        for n in 1...999 {
            let name = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            let c = parent.appendingPathComponent(name)
            if !fm.fileExists(atPath: c.path) { return c }
        }
        return parent.appendingPathComponent(UUID().uuidString + (ext.isEmpty ? "" : "." + ext))
    }

    // MARK: 写剪贴板（主线程）

    private func writeString(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
        ownChange = pb.changeCount; lastChange = ownChange
    }

    private func writePNG(_ d: Data) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.declareTypes([.png, .tiff], owner: nil)
        pb.setData(d, forType: .png)
        if let img = NSImage(data: d), let tiff = img.tiffRepresentation { pb.setData(tiff, forType: .tiff) }
        ownChange = pb.changeCount; lastChange = ownChange
    }

    private func writeFiles(_ urls: [URL]) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls as [NSURL])
        ownChange = pb.changeCount; lastChange = ownChange
    }

    private func cacheDir(_ id: String) -> URL {
        Paths.caches.appendingPathComponent("clip/\(id)", isDirectory: true)
    }

    /// clip 缓存只留最近 3 个
    private func cleanupCache() {
        let fm = FileManager.default
        let root = Paths.caches.appendingPathComponent("clip", isDirectory: true)
        guard let list = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey]) else { return }
        let sorted = list.sorted {
            let a = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return a > b
        }
        for u in sorted.dropFirst(3) { try? fm.removeItem(at: u) }
    }

    // MARK: 拉取（file 通道，fq 上；任务并发，按 (id, index) 分发）

    private func pull(_ offer: OfferIn, dest: URL, clipboard: Bool, done: @escaping (Bool, String) -> Void) {
        let job = PullJob(offer: offer, dest: dest, clipboard: clipboard) { ok, msg in DispatchQueue.main.async { done(ok, msg) } }
        fq.async {
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            self.jobs[offer.id] = job
            self.startItem(job)
        }
        DispatchQueue.main.async { self.cleanupCache() }
    }

    /// 取消所有还没拉完的剪贴板拉取：发 FILE_CANCEL、删 .part（drop 不动）
    private func cancelClipboardPulls() {
        fq.async {
            for (id, j) in self.jobs where j.clipboard {
                j.cancelled = true
                try? j.handle?.close(); j.handle = nil
                if let part = j.part { try? FileManager.default.removeItem(at: part) }
                var b = Data(); b.appendShortString(id)
                if let c = self.conn, c.isReady { c.send(MsgType.FILE_CANCEL, b) }
                self.jobs[id] = nil
                Log.i("取消旧的剪贴板拉取 \(id.prefix(8))（\(j.offer.kind)，已收 \(j.bytesDone + j.written) 字节）")
            }
            self.refreshStatus()
        }
    }

    func fileConnReady(_ c: PeerConn) {
        fq.async {
            self.conn = c
            for s in self.streams.values { s.cancelled = true }
            self.streams.removeAll()
            self.gateBusy = false; self.gateQueue.removeAll()
            for j in self.jobs.values where !j.cancelled { self.requestCurrent(j) }
        }
    }

    func fileConnLost() {
        fq.async {
            self.conn = nil
            for s in self.streams.values { s.cancelled = true }
            self.streams.removeAll()
            self.gateBusy = false; self.gateQueue.removeAll()
            for j in self.jobs.values { try? j.handle?.close(); j.handle = nil }
        }
    }

    private func startItem(_ j: PullJob) {
        guard !j.cancelled else { return }
        let fm = FileManager.default
        while j.idx < j.offer.items.count, j.offer.items[j.idx].dir {
            let d = j.dest.appendingPathComponent(j.offer.items[j.idx].path)
            guard ClipManager.isInside(d, j.dest) else { finish(j, ok: false, msg: "路径越界"); return }
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
            j.idx += 1
        }
        guard j.idx < j.offer.items.count else { finish(j, ok: true, msg: ""); return }
        let it = j.offer.items[j.idx]
        let target = j.dest.appendingPathComponent(it.path)
        guard ClipManager.isInside(target, j.dest) else { finish(j, ok: false, msg: "路径越界"); return }
        try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let part = URL(fileURLWithPath: target.path + ".part")
        j.target = target; j.part = part
        requestCurrent(j)
    }

    /// 按 .part 现有大小请求当前项（断线后续传也走这里）
    private func requestCurrent(_ j: PullJob) {
        guard !j.cancelled, let part = j.part, j.idx < j.offer.items.count else { return }
        let it = j.offer.items[j.idx]
        let fm = FileManager.default
        var have = ((try? fm.attributesOfItem(atPath: part.path)[.size]) as? UInt64) ?? 0
        if have > it.size { try? fm.removeItem(at: part); have = 0 }
        if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
        try? j.handle?.close()
        j.handle = try? FileHandle(forWritingTo: part)
        _ = try? j.handle?.seekToEnd()
        j.written = have
        refreshStatus()
        guard let c = conn, c.isReady else { return }
        var b = Data()
        b.appendShortString(j.offer.id)
        b.appendBE(UInt32(it.i))
        b.appendBE(have)
        c.send(MsgType.FILE_GET, b)
    }

    private func refreshStatus() {
        let active = jobs.values.filter { !$0.cancelled }
        if active.isEmpty { setStatus(""); return }
        if conn?.isReady != true { setStatus("等 file 通道…（\(active.count) 个接收任务）"); return }
        let total = active.reduce(UInt64(0)) { $0 + max($1.offer.total, 1) }
        let done = active.reduce(UInt64(0)) { $0 + $1.bytesDone + $1.written }
        setStatus(String(format: "接收中 %d 个任务，%.0f%%", active.count, Double(done) * 100 / Double(max(total, 1))))
    }

    private func finish(_ j: PullJob, ok: Bool, msg: String) {
        try? j.handle?.close()
        j.handle = nil
        if jobs[j.offer.id] === j { jobs[j.offer.id] = nil }
        refreshStatus()
        if !ok { setStatus("接收失败：\(msg)") }
        if !j.cancelled { j.done(ok, msg) }
    }

    // MARK: file 通道消息（在连接队列上被调用 → 转到 fq）

    func handleFileMessage(_ c: PeerConn, _ type: UInt8, _ body: Data) {
        fq.async { self.fileMessage(c, type, body) }
    }

    /// 按 (id, index) 找到正在拉这一项的任务；找不到返回 nil（消息直接丢）
    private func job(_ id: String, _ index: Int) -> PullJob? {
        guard let j = jobs[id], !j.cancelled, j.idx < j.offer.items.count, j.offer.items[j.idx].i == index else { return nil }
        return j
    }

    private func fileMessage(_ c: PeerConn, _ type: UInt8, _ body: Data) {
        var r = Reader(body)
        do {
            switch type {
            case MsgType.FILE_GET:
                let id = try r.shortString()
                let index = Int(try r.be(UInt32.self))
                let off = try r.be(UInt64.self)
                startStream(c, id, index, off)
            case MsgType.FILE_CANCEL:
                let id = try r.shortString()
                var n = 0
                for (k, s) in streams where s.id == id { s.cancelled = true; streams[k] = nil; n += 1 }
                Log.i("对方取消拉取 \(id.prefix(8))，停掉 \(n) 条发送")
            case MsgType.FILE_CHUNK:
                let id = try r.shortString()
                let index = Int(try r.be(UInt32.self))
                let off = try r.be(UInt64.self)
                let data = r.rest()
                guard let j = job(id, index) else { return }
                guard off == j.written else {
                    Log.w("文件块位置不对（期望 \(j.written) 收到 \(off)），重新请求")
                    requestCurrent(j)
                    return
                }
                j.handle?.write(data)
                j.written += UInt64(data.count)
                if j.written % (8 * 1024 * 1024) < UInt64(data.count) { refreshStatus() }
            case MsgType.FILE_END:
                let id = try r.shortString()
                let index = Int(try r.be(UInt32.self))
                let size = try r.be(UInt64.self)
                guard let j = job(id, index) else { return }
                try? j.handle?.close(); j.handle = nil
                guard j.written == size, let part = j.part, let target = j.target else {
                    finish(j, ok: false, msg: "大小不对（收到 \(j.written)，应为 \(size)）")
                    return
                }
                let fm = FileManager.default
                try? fm.removeItem(at: target)
                do { try fm.moveItem(at: part, to: target) } catch {
                    finish(j, ok: false, msg: "改名失败：\(error)"); return
                }
                j.bytesDone += size
                j.written = 0
                j.idx += 1
                startItem(j)
            case MsgType.FILE_ERR:
                let id = try r.shortString()
                let index = Int(try r.be(UInt32.self))
                let msg = String(decoding: r.rest(), as: UTF8.self)
                if let j = job(id, index) { finish(j, ok: false, msg: msg) }
            default:
                Log.w(String(format: "file 通道未知消息 0x%02x", type))
            }
        } catch {
            Log.w("file 消息解析失败：\(error)")
        }
    }

    // MARK: 提供文件（fq 上；每个 FILE_GET 一条流，可并发）

    private func sendErr(_ c: PeerConn, _ id: String, _ index: Int, _ msg: String) {
        var b = Data(); b.appendShortString(id); b.appendBE(UInt32(index)); b.append(Data(msg.utf8))
        c.send(MsgType.FILE_ERR, b)
    }

    private func startStream(_ c: PeerConn, _ id: String, _ index: Int, _ offset: UInt64) {
        let key = "\(id)#\(index)"
        streams[key]?.cancelled = true        // 同一项重新请求（续传）：旧流作废
        guard let src = source(id, index) else {
            streams[key] = nil
            sendErr(c, id, index, "找不到这一项（可能已过期）")
            return
        }
        let st = OutStream(id: id, index: index)
        streams[key] = st
        switch src {
        case .data(let d):
            guard offset <= UInt64(d.count) else { streams[key] = nil; sendErr(c, id, index, "续传位置超出大小"); return }
            streamData(c, st, d, offset: offset)
        case .file(let u):
            let size = ((try? FileManager.default.attributesOfItem(atPath: u.path)[.size]) as? UInt64)
            guard let size = size, let h = try? FileHandle(forReadingFrom: u) else {
                streams[key] = nil; sendErr(c, id, index, "读不到源文件 \(u.lastPathComponent)"); return
            }
            guard offset <= size else { try? h.close(); streams[key] = nil; sendErr(c, id, index, "续传位置超出大小"); return }
            do { try h.seek(toOffset: offset) } catch {
                try? h.close(); streams[key] = nil; sendErr(c, id, index, "读不到源文件"); return
            }
            streamFile(c, st, h, offset: offset, size: size)
        }
    }

    private func endStream(_ st: OutStream) {
        let key = "\(st.id)#\(st.index)"
        if streams[key] === st { streams[key] = nil }
    }

    private func chunkHeader(_ st: OutStream, _ off: UInt64) -> Data {
        var b = Data(); b.appendShortString(st.id); b.appendBE(UInt32(st.index)); b.appendBE(off)
        return b
    }

    private func sendEnd(_ c: PeerConn, _ st: OutStream, _ size: UInt64) {
        var b = Data(); b.appendShortString(st.id); b.appendBE(UInt32(st.index)); b.appendBE(size)
        c.send(MsgType.FILE_END, b)
        endStream(st)
    }

    // MARK: 发送闸门与让路（fq 上）

    private func acquire(_ f: @escaping () -> Void) {
        if gateBusy { gateQueue.append(f) } else { gateBusy = true; f() }
    }

    private func release() {
        if gateQueue.isEmpty { gateBusy = false } else { gateQueue.removeFirst()() }
    }

    /// 这一块多大：跨屏且大于 1MB 的项 16KB，否则 128KB
    private func chunkSize(itemSize: UInt64) -> Int {
        let h = NetHints.shared.snapshot
        return (h.crossing && itemSize > ClipManager.yieldMinItem) ? ClipManager.chunkCrossing : ClipManager.chunkLocal
    }

    /// 跨屏且最近 1 秒有跨屏键鼠输入 → 完全暂停（每 50ms 查一次，单次最长 30s），手停下来再发
    private func waitForQuiet(itemSize: UInt64, _ st: OutStream, _ go: @escaping () -> Void) {
        guard itemSize > ClipManager.yieldMinItem else { go(); return }
        let start = monoMs()
        func check() {
            if st.cancelled { go(); return }   // 让后面的逻辑收尾
            let h = NetHints.shared.snapshot
            let waited = monoMs() &- start
            if !(h.crossing && h.inputRecent) || waited >= 30_000 {
                if waited > 0 { lastPauseMs = Int(waited) }
                go()
                return
            }
            fq.asyncAfter(deadline: .now() + .milliseconds(50)) { check() }
        }
        check()
    }

    /// 拿到闸门后发一块；completion 回来先放闸门再继续
    private func sendChunk(_ c: PeerConn, _ st: OutStream, _ body: Data, next: @escaping () -> Void, fail: @escaping () -> Void) {
        c.send(MsgType.FILE_CHUNK, body) { ok in
            self.fq.async {
                self.release()
                guard ok, c.isReady, !st.cancelled else { fail(); return }
                next()
            }
        }
    }

    private func streamData(_ c: PeerConn, _ st: OutStream, _ d: Data, offset: UInt64) {
        let total = UInt64(d.count)
        waitForQuiet(itemSize: total, st) {
            self.acquire {
                guard !st.cancelled, c.isReady else { self.release(); self.endStream(st); return }
                guard offset < total else { self.release(); self.sendEnd(c, st, total); return }
                let end = min(offset + UInt64(self.chunkSize(itemSize: total)), total)
                var b = self.chunkHeader(st, offset)
                b.append(d.subdata(in: Int(offset)..<Int(end)))
                self.sendChunk(c, st, b,
                               next: { self.streamData(c, st, d, offset: end) },
                               fail: { st.cancelled = true; self.endStream(st) })
            }
        }
    }

    private func streamFile(_ c: PeerConn, _ st: OutStream, _ h: FileHandle, offset: UInt64, size: UInt64) {
        waitForQuiet(itemSize: size, st) {
            self.acquire {
                guard !st.cancelled, c.isReady else { self.release(); try? h.close(); self.endStream(st); return }
                if offset >= size { self.release(); try? h.close(); self.sendEnd(c, st, size); return }
                let want = Int(min(UInt64(self.chunkSize(itemSize: size)), size - offset))
                let chunk: Data
                do { chunk = try h.read(upToCount: want) ?? Data() } catch {
                    self.release(); try? h.close(); self.endStream(st); self.sendErr(c, st.id, st.index, "读源文件出错"); return
                }
                guard !chunk.isEmpty else {
                    self.release(); try? h.close(); self.endStream(st)
                    self.sendErr(c, st.id, st.index, "源文件变短了（\(offset) < \(size)）"); return
                }
                var b = self.chunkHeader(st, offset)
                b.append(chunk)
                let next = offset + UInt64(chunk.count)
                self.sendChunk(c, st, b,
                               next: { self.streamFile(c, st, h, offset: next, size: size) },
                               fail: { try? h.close(); st.cancelled = true; self.endStream(st) })
            }
        }
    }

    // 调试口用
    func debugStatus() -> [String: Any] {
        var out: [String: Any] = ["status": statusText, "hasPendingFiles": hasPending]
        fq.sync {
            out["pullJobs"] = jobs.values.map { ["id": $0.offer.id, "kind": $0.offer.kind, "idx": $0.idx, "written": $0.written] as [String: Any] }
            out["outStreams"] = Array(streams.keys)
            out["gateQueued"] = gateQueue.count
            out["lastPauseMs"] = lastPauseMs
        }
        outLock.lock(); out["outgoingOffers"] = outgoing.map { $0.id }; outLock.unlock()
        out["changeCount"] = NSPasteboard.general.changeCount
        return out
    }
}
