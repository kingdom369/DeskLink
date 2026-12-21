import Foundation
import AppKit

/// 左键按住拖到朝向 Windows 的那条边时，贴边出现一条细窗口接收文件拖放。
final class DropStrip {
    unowned let core: Core
    private var panel: NSPanel?
    private var view: DropView?
    private var leftDown = false
    private(set) var isVisible = false
    private var shownDisplay = CGRect.null

    static let thin: CGFloat = 6
    static let wide: CGFloat = 220

    init(core: Core) { self.core = core }

    func track(_ type: CGEventType, _ p: CGPoint) {
        switch type {
        case .leftMouseDown:
            leftDown = true
        case .leftMouseUp:
            leftDown = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self = self, !self.leftDown else { return }
                self.hide()
            }
        case .leftMouseDragged:
            guard leftDown, core.mainConn?.isReady == true else { return }
            let d = Screens.nearest(to: p)
            let side = core.settings.peerSide
            let near: Bool
            switch side {
            case "left": near = p.x <= d.minX + 2
            case "right": near = p.x >= d.maxX - 3
            case "top": near = p.y <= d.minY + 2
            default: near = p.y >= d.maxY - 3
            }
            if near, !Screens.hasNeighbor(of: d, side: side, at: p) {
                if !isVisible || shownDisplay != d { show(on: d, side: side) }
            }
        default:
            break
        }
    }

    /// CG 全局坐标（左上原点）→ Cocoa 坐标（左下原点，以主屏为准）
    private func cocoaRect(_ r: CGRect) -> NSRect {
        let mainH = CGDisplayBounds(CGMainDisplayID()).height
        return NSRect(x: r.minX, y: mainH - r.maxY, width: r.width, height: r.height)
    }

    private func stripRect(_ d: CGRect, side: String, thickness t: CGFloat) -> CGRect {
        switch side {
        case "left": return CGRect(x: d.minX, y: d.minY, width: t, height: d.height)
        case "right": return CGRect(x: d.maxX - t, y: d.minY, width: t, height: d.height)
        case "top": return CGRect(x: d.minX, y: d.minY, width: d.width, height: t)
        default: return CGRect(x: d.minX, y: d.maxY - t, width: d.width, height: t)
        }
    }

    private func show(on d: CGRect, side: String) {
        shownDisplay = d
        if panel == nil {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .popUpMenu
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.ignoresMouseEvents = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.isReleasedWhenClosed = false
            let v = DropView(frame: .zero)
            v.strip = self
            p.contentView = v
            panel = p
            view = v
        }
        view?.side = side
        view?.peerName = core.peerName.isEmpty ? "Windows" : core.peerName
        setThickness(DropStrip.thin)
        panel?.orderFrontRegardless()
        isVisible = true
    }

    func setThickness(_ t: CGFloat) {
        guard let p = panel, let side = view?.side else { return }
        p.setFrame(cocoaRect(stripRect(shownDisplay, side: side, thickness: t)), display: true)
        view?.needsDisplay = true
    }

    func hide() {
        panel?.orderOut(nil)
        isVisible = false
        view?.highlighted = false
    }

    func dropped(_ urls: [URL]) {
        Log.i("文件拖到了边缘：\(urls.count) 项")
        core.clip.offerFiles(urls, kind: "drop")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.hide() }
    }
}

final class DropView: NSView {
    weak var strip: DropStrip?
    var side = "left"
    var peerName = "Windows"
    var highlighted = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let c = highlighted ? NSColor.systemBlue.withAlphaComponent(0.85) : NSColor.systemBlue.withAlphaComponent(0.45)
        c.setFill()
        bounds.fill()
        guard highlighted else { return }
        let text = "松手发送到 \(peerName)" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 15), .foregroundColor: NSColor.white]
        let size = text.size(withAttributes: attrs)
        text.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2), withAttributes: attrs)
    }

    private func fileURLs(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !fileURLs(sender).isEmpty else { return [] }
        highlighted = true
        strip?.setThickness(DropStrip.wide)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileURLs(sender).isEmpty ? [] : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        highlighted = false
        strip?.setThickness(DropStrip.thin)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = fileURLs(sender)
        highlighted = false
        guard !urls.isEmpty else { return false }
        strip?.dropped(urls)
        return true
    }
}
