import Foundation

/// 连上 Codex 主窗口页面：注入 bar.js、接收页面报告的当前对话 id、轮询对应 rollout 并把摘要推给页面。
@MainActor
final class Injector {
    enum State: Equatable { case idle, waiting, connected }

    private let port: Int
    private let script: String
    private var client: CDPClient?
    private var reader: ThreadGroup?
    private var pollTimer: Timer?
    private var retryTask: Task<Void, Never>?
    private var pricing = Pricing.load()
    private var stopped = false

    var onStateChange: ((State) -> Void)?
    private(set) var state: State = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }

    init(port: Int, script: String) {
        self.port = port
        self.script = script
    }

    func start() {
        stopped = false
        state = .waiting
        scheduleAttach(after: 0)
    }

    func stop() {
        stopped = true
        retryTask?.cancel()
        pollTimer?.invalidate()
        pollTimer = nil
        client?.close()
        client = nil
        state = .idle
    }

    private func scheduleAttach(after seconds: Double) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
            guard let self, !Task.isCancelled, !self.stopped else { return }
            await self.attach()
        }
    }

    private func attach() async {
        guard let wsURL = await pageWebSocketURL() else {
            state = .waiting
            scheduleAttach(after: 1)
            return
        }
        let c = CDPClient(url: wsURL)
        client = c
        c.onEvent = { [weak self] method, params in self?.handleEvent(method, params) }
        c.onClose = { [weak self] in
            guard let self, self.client === c else { return }
            self.client = nil
            self.pollTimer?.invalidate()
            self.pollTimer = nil
            self.state = .waiting
            if !self.stopped { self.scheduleAttach(after: 1) }
        }
        c.connect()
        do {
            try await c.send("Runtime.enable")
            try await c.send("Page.enable")
            try await c.send("Runtime.addBinding", ["name": "__csbHost"])
            try await c.send("Page.addScriptToEvaluateOnNewDocument", ["source": script])
            // MessagePort 的监听要在页面脚本建立连接之前装好，已加载的页面需要重载一次
            let probe = try await c.send("Runtime.evaluate", [
                "expression": """
                window.__csb ? (window.__csb.currentId ?? '') : \
                { reload: document.querySelector('[data-above-composer-conversation-id]')?.dataset.aboveComposerConversationId ?? '' }
                """,
                "returnByValue": true,
            ])
            let value = (probe["result"] as? [String: Any])?["value"]
            if let r = value as? [String: Any] {
                try await c.send("Page.reload")
                // 重载会回到首页，回到原来打开的对话
                if let id = r["reload"] as? String, !id.isEmpty,
                   let idJSON = try? JSONSerialization.data(withJSONObject: [id]) {
                    let arg = String(decoding: idJSON, as: UTF8.self).dropFirst().dropLast()
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    try await c.send("Runtime.evaluate", [
                        "expression": "window.__csb?.openThread(\(arg))",
                        "awaitPromise": true,
                    ])
                }
            } else if let id = value as? String, !id.isEmpty {
                follow(threadId: id)
            }
            state = .connected
            startPolling()
        } catch {
            c.close()
        }
    }

    private func pageWebSocketURL() async -> URL? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/json/list") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
        else { return nil }
        let page = list.first {
            ($0["type"] as? String) == "page" && (($0["url"] as? String)?.hasPrefix("app://-/index.html") ?? false)
        }
        return (page?["webSocketDebuggerUrl"] as? String).flatMap(URL.init(string:))
    }

    private func handleEvent(_ method: String, _ params: [String: Any]) {
        guard method == "Runtime.bindingCalled", (params["name"] as? String) == "__csbHost",
              let payload = params["payload"] as? String,
              let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
              (obj["type"] as? String) == "thread"
        else { return }
        if let id = obj["id"] as? String {
            follow(threadId: id)
        } else {
            reader = nil
        }
    }

    private func follow(threadId: String) {
        // 同一对话再次上报说明页面重载过，页面里的摘要已清空，重新推一次
        guard reader?.threadId != threadId else {
            pushIfChanged(force: true)
            return
        }
        reader = ThreadGroup(threadId: threadId)
        pricing = Pricing.load()
        pushIfChanged(force: true)
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pushIfChanged(force: false) }
        }
    }

    private var pricingStamp: Date?

    /// prices.json 改过就重新读，改价格不用重启
    private func reloadPricingIfNeeded() -> Bool {
        let stamp = (try? FileManager.default.attributesOfItem(atPath: Pricing.configURL.path))?[.modificationDate] as? Date
        guard stamp != pricingStamp else { return false }
        pricingStamp = stamp
        pricing = Pricing.load()
        return true
    }

    private func pushIfChanged(force: Bool) {
        guard let reader, let client else { return }
        let changed = reader.poll() || reloadPricingIfNeeded()
        guard changed || force, reader.hasData else { return }
        let summary = reader.summary(pricing: pricing)
        guard let data = try? JSONSerialization.data(withJSONObject: summary),
              let idData = try? JSONSerialization.data(withJSONObject: [reader.threadId])
        else { return }
        let id = String(decoding: idData, as: UTF8.self).dropFirst().dropLast()
        let expr = "window.__csb && window.__csb.setRollout(\(id), \(String(decoding: data, as: UTF8.self)))"
        Task { try? await client.send("Runtime.evaluate", ["expression": expr]) }
    }
}
