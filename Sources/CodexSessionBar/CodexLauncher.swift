import AppKit

/// 管理 Codex 桌面版（ChatGPT.app，bundle id com.openai.codex）的调试端口启动。
@MainActor
enum CodexLauncher {
    static let bundleId = "com.openai.codex"

    static var appURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId)
    }

    static var running: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first
    }

    /// 从主进程命令行读 --remote-debugging-port
    static func debugPort(of app: NSRunningApplication) -> Int? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-o", "args=", "-p", String(app.processIdentifier)]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        let args = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard let range = args.range(of: #"--remote-debugging-port=(\d+)"#, options: .regularExpression) else { return nil }
        return Int(args[range].split(separator: "=").last ?? "")
    }

    /// 选一个 127.0.0.1 上空闲的高位端口
    static func freePort() -> Int {
        for _ in 0..<50 {
            let port = Int.random(in: 49_152...64_999)
            if isFree(port) { return port }
        }
        return 49_333
    }

    private static func isFree(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    /// 以调试端口启动；Codex 已在运行时参数不会生效，调用方先确认它已退出
    static func launch(port: Int) async throws {
        guard let appURL else { throw NSError(domain: "CodexSessionBar", code: 1, userInfo: [NSLocalizedDescriptionKey: "找不到 Codex 桌面版"]) }
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = ["--remote-debugging-port=\(port)"]
        config.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
    }

    /// 正常退出（等同 ⌘Q），最多等 timeout 秒
    static func quit(_ app: NSRunningApplication, timeout: Double = 15) async -> Bool {
        app.terminate()
        let deadline = Date().addingTimeInterval(timeout)
        while !app.isTerminated, Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return app.isTerminated
    }
}
