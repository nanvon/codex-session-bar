import Foundation

/// 极简 Chrome DevTools Protocol 客户端：按 id 匹配请求和响应，其余消息作为事件回调。
@MainActor
final class CDPClient: NSObject, URLSessionWebSocketDelegate {
    enum CDPError: Error { case closed, protocolError(String) }

    private var session: URLSession!
    private var task: URLSessionWebSocketTask!
    private var nextId = 0
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private(set) var isOpen = false

    var onEvent: ((String, [String: Any]) -> Void)?
    var onClose: (() -> Void)?

    init(url: URL) {
        super.init()
        session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        task = session.webSocketTask(with: url)
        // Codex 的 rollout 摘要和注入脚本都不大，但 CDP 事件可能较大
        task.maximumMessageSize = 64 * 1024 * 1024
    }

    func connect() {
        isOpen = true
        task.resume()
        receive()
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
        failAll()
        onClose?()
    }

    @discardableResult
    func send(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        guard isOpen else { throw CDPError.closed }
        nextId += 1
        let id = nextId
        let data = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        let text = String(decoding: data, as: UTF8.self)
        return try await withCheckedThrowingContinuation { cont in
            pending[id] = cont
            task.send(.string(text)) { [weak self] error in
                guard let error else { return }
                Task { @MainActor in
                    self?.pending.removeValue(forKey: id)?.resume(throwing: error)
                }
            }
        }
    }

    private func receive() {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .failure:
                    self.close()
                case .success(let message):
                    self.handle(message)
                    if self.isOpen { self.receive() }
                }
            }
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        let data: Data
        switch message {
        case .string(let s): data = Data(s.utf8)
        case .data(let d): data = d
        @unknown default: return
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let id = obj["id"] as? Int, let cont = pending.removeValue(forKey: id) {
            if let err = obj["error"] as? [String: Any] {
                cont.resume(throwing: CDPError.protocolError(err["message"] as? String ?? "unknown"))
            } else {
                cont.resume(returning: obj["result"] as? [String: Any] ?? [:])
            }
        } else if let method = obj["method"] as? String {
            onEvent?(method, obj["params"] as? [String: Any] ?? [:])
        }
    }

    private func failAll() {
        let all = pending
        pending.removeAll()
        for cont in all.values { cont.resume(throwing: CDPError.closed) }
    }

    nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        Task { @MainActor in self.close() }
    }
}
