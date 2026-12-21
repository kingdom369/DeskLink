import Foundation

/// 本机设置，存 ~/Library/Application Support/DuoInput/settings.json。缺字段用默认值。
struct Settings: Codable {
    /// 从 Mac 看，Windows 在哪边：left / right / top / bottom
    var peerSide = "left"
    /// 布局最后修改时间（毫秒），CONFIG 用
    var rev: UInt64 = 0
    var swapCtrlCmd = true
    var mouseSpeed = 1.0
    var scrollSpeed = 1.0
    var invertScrollV = false
    var invertScrollH = false
    var blockCorners = true
    /// 穿越需按住：none / shift / ctrl / alt / cmd
    var crossModifier = "none"
    var syncText = true
    var syncImage = true
    var syncFiles = true
    var maxFileBytes: UInt64 = 4 * 1024 * 1024 * 1024
    var debugPort = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Settings()
        peerSide = (try? c.decodeIfPresent(String.self, forKey: .peerSide)) ?? d.peerSide
        rev = (try? c.decodeIfPresent(UInt64.self, forKey: .rev)) ?? d.rev
        swapCtrlCmd = (try? c.decodeIfPresent(Bool.self, forKey: .swapCtrlCmd)) ?? d.swapCtrlCmd
        mouseSpeed = (try? c.decodeIfPresent(Double.self, forKey: .mouseSpeed)) ?? d.mouseSpeed
        scrollSpeed = (try? c.decodeIfPresent(Double.self, forKey: .scrollSpeed)) ?? d.scrollSpeed
        invertScrollV = (try? c.decodeIfPresent(Bool.self, forKey: .invertScrollV)) ?? d.invertScrollV
        invertScrollH = (try? c.decodeIfPresent(Bool.self, forKey: .invertScrollH)) ?? d.invertScrollH
        blockCorners = (try? c.decodeIfPresent(Bool.self, forKey: .blockCorners)) ?? d.blockCorners
        crossModifier = (try? c.decodeIfPresent(String.self, forKey: .crossModifier)) ?? d.crossModifier
        syncText = (try? c.decodeIfPresent(Bool.self, forKey: .syncText)) ?? d.syncText
        syncImage = (try? c.decodeIfPresent(Bool.self, forKey: .syncImage)) ?? d.syncImage
        syncFiles = (try? c.decodeIfPresent(Bool.self, forKey: .syncFiles)) ?? d.syncFiles
        maxFileBytes = (try? c.decodeIfPresent(UInt64.self, forKey: .maxFileBytes)) ?? d.maxFileBytes
        debugPort = (try? c.decodeIfPresent(Bool.self, forKey: .debugPort)) ?? d.debugPort
    }

    private static var url: URL { Paths.support.appendingPathComponent("settings.json") }

    static func load() -> Settings {
        guard let d = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(Settings.self, from: d) else { return Settings() }
        return s
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(self) { try? d.write(to: Settings.url, options: .atomic) }
    }

    static func opposite(_ side: String) -> String {
        switch side {
        case "left": return "right"
        case "right": return "left"
        case "top": return "bottom"
        case "bottom": return "top"
        default: return "left"
        }
    }
}
