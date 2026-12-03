import AppKit

/// bar.js 的位置：打包后在 .app 的 Resources 里；swift run 开发时回退到仓库的 Resources/
func loadBarScript() -> String {
    if let url = Bundle.main.url(forResource: "bar", withExtension: "js"),
       let s = try? String(contentsOf: url, encoding: .utf8) {
        return s
    }
    let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/bar.js")
    if let s = try? String(contentsOf: repo, encoding: .utf8) { return s }
    fatalError("找不到 bar.js")
}

// 调试用：只打印某个对话的 rollout 摘要后退出，不连接 Codex
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--dump" {
    let reader = ThreadGroup(threadId: CommandLine.arguments[2])
    _ = reader.poll()
    let summary = reader.summary(pricing: Pricing.load())
    let data = (try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    print(reader.main.url?.path ?? "未找到 rollout")
    print(String(decoding: data, as: UTF8.self))
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let controller = AppController(script: loadBarScript())
    app.delegate = controller
    app.run()
}
