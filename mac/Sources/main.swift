import Foundation
import AppKit
import ServiceManagement

let args = CommandLine.arguments

func argAfter(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}

if args.contains("--selftest") {
    let def = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Projects/shared-mouse-keyboard/protocol/test-vectors.json").path
    let path = argAfter("--selftest").flatMap { $0.hasPrefix("--") ? nil : $0 } ?? def
    exit(SelfTest.run(path: path))
}

if args.contains("--print-identity") {
    print(Identity.shared.pub64.base64EncodedString())
    exit(0)
}

if let i = args.firstIndex(of: "--trust") {
    guard i + 3 < args.count, let id = Data(base64Encoded: args[i + 1]), id.count == 64 else {
        print("用法：DeskLink --trust <64 字节公钥 base64> <名字> <os>")
        exit(2)
    }
    TrustStore.add(id64: id, name: args[i + 2], os: args[i + 3])
    print("已信任：\(args[i + 2])（\(args[i + 3])）")
    exit(0)
}

if let i = args.firstIndex(of: "--untrust") {
    guard i + 1 < args.count else { print("用法：DeskLink --untrust <公钥 base64>"); exit(2) }
    TrustStore.remove(id: args[i + 1])
    print("已移除信任")
    exit(0)
}

// 命令行开关开机自启（远程收尾用；平时用菜单栏「开机自启」）：--login-item on|off|status
if let i = args.firstIndex(of: "--login-item") {
    let op = i + 1 < args.count ? args[i + 1] : "status"
    do {
        if op == "on" { try SMAppService.mainApp.register() }
        if op == "off" { try SMAppService.mainApp.unregister() }
    } catch { print("失败：\(error)"); exit(1) }
    let s = SMAppService.mainApp.status
    print("开机自启：" + (s == .enabled ? "已开" : s == .requiresApproval ? "等你在系统设置里批准" : s == .notRegistered ? "没开" : "找不到"))
    exit(0)
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        let me = Bundle.main.bundleIdentifier ?? "com.viatree.duoinput"
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: me)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if !others.isEmpty {
            Log.w("已经有一个 DuoInput 在运行（pid \(others.map { $0.processIdentifier })），本实例退出")
            NSApp.terminate(nil)
            return
        }
        Log.echoToStdout = args.contains("--verbose")
        Core.shared.start(debug: args.contains("--debug"))
    }

    func applicationWillTerminate(_ n: Notification) {
        Core.shared.resetModes(reason: "程序退出")
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
