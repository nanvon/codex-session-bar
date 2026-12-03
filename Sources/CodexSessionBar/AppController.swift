import AppKit

/// 后台常驻（无菜单栏图标）：跟踪 Codex 的启动和退出，保证它带调试端口运行，并驱动 Injector。
@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    /// install.sh 安装时如果退出了正在运行的 Codex，会留下这个标记，助手启动后用调试端口把它重新打开
    static let launchMarker = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CodexSessionBar/launch-codex")

    private var injector: Injector?
    private var currentPort: Int?
    private var launchingByUs = false
    private var switching = false
    private let script: String

    init(script: String) {
        self.script = script
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(appLaunched(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(appTerminated(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)

        if let app = CodexLauncher.running {
            if let port = CodexLauncher.debugPort(of: app) {
                attach(port: port)
            } else if let launched = app.launchDate, Date().timeIntervalSince(launched) < 30 {
                // 登录时 Codex 和助手几乎同时启动，助手还没开始监听就错过了启动通知：刚打开的直接切换
                Log.write("Codex 刚启动且没有调试端口，退出后以调试端口重新打开")
                Task { await restartWithPort(app) }
            } else {
                Log.write("Codex 正在运行但没有调试端口，下次启动 Codex 时生效")
            }
        } else if FileManager.default.fileExists(atPath: Self.launchMarker.path) {
            try? FileManager.default.removeItem(at: Self.launchMarker)
            Task { await launchWithPort() }
        }
    }

    @objc private func appLaunched(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == CodexLauncher.bundleId else { return }
        if let port = CodexLauncher.debugPort(of: app) {
            launchingByUs = false
            attach(port: port)
        } else if !launchingByUs && !switching {
            // 从 Dock、Spotlight 或自动更新重启时没有调试端口：刚启动、还没开始用，直接切换
            Log.write("Codex 启动时没有调试端口，退出后以调试端口重新打开")
            Task { await restartWithPort(app) }
        }
    }

    @objc private func appTerminated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == CodexLauncher.bundleId else { return }
        injector?.stop()
        injector = nil
        currentPort = nil
    }

    private func attach(port: Int) {
        guard currentPort != port || injector == nil else { return }
        injector?.stop()
        currentPort = port
        Log.write("连接 Codex，端口 \(port)")
        let inj = Injector(port: port, script: script)
        inj.onStateChange = { state in Log.write("连接状态：\(state)") }
        injector = inj
        inj.start()
    }

    private func launchWithPort() async {
        let port = CodexLauncher.freePort()
        launchingByUs = true
        do {
            try await CodexLauncher.launch(port: port)
        } catch {
            launchingByUs = false
            Log.write("启动 Codex 失败：\(error.localizedDescription)")
        }
    }

    private func restartWithPort(_ app: NSRunningApplication) async {
        switching = true
        defer { switching = false }
        guard await CodexLauncher.quit(app) else {
            Log.write("Codex 没有在 15 秒内退出，放弃切换")
            return
        }
        await launchWithPort()
    }
}

enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/CodexSessionBar.log")

    static func write(_ text: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(text)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            // 超过 1MB 从头写
            if ((try? h.seekToEnd()) ?? 0) > 1_048_576 { try? h.truncate(atOffset: 0) }
            try? h.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}
