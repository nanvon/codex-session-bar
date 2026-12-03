import Foundation

private let sessionsRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions")

/// 增量读取一个对话的 rollout jsonl（~/.codex/sessions/**/rollout-*-<threadId>.jsonl）。
final class RolloutReader {
    struct Turn {
        var startMs: Double?
        var durationMs: Double?
        var ttftMs: Double?
        var output = 0
        var records = 0
        /// 已结束请求的耗时之和：每次请求从上一个工具结果（或轮次开始）算到它的 token 记录，含首字时间
        var genMs: Double = 0
        /// 当前请求的开始时间：最近一次工具结果或 token 记录
        var stepStartMs: Double?
    }

    /// 最近一次 task_started 的轮次，工具结果记到它身上
    private var currentTurnId: String?

    let threadId: String
    private(set) var url: URL?
    private var offset: UInt64 = 0
    private var partial = Data()

    private(set) var turns: [String: Turn] = [:]
    private(set) var turnOrder: [String] = []
    private(set) var totals: [String: Int]?
    private(set) var lastUsageTotal: Int?
    private(set) var contextWindow: Int?
    private(set) var model: String?

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    init(threadId: String, url: URL? = nil) {
        self.threadId = threadId
        self.url = url
    }

    /// 读新增内容；有变化返回 true
    func poll() -> Bool {
        if url == nil { url = SessionIndex.shared.url(of: threadId) }
        guard let url, let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if size < offset { reset() }
        guard size > offset else { return false }
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return false }
        offset += UInt64(data.count)
        partial.append(data)
        var changed = false
        while let nl = partial.firstIndex(of: 0x0A) {
            let line = partial[partial.startIndex..<nl]
            partial.removeSubrange(partial.startIndex...nl)
            if parse(line) { changed = true }
        }
        return changed
    }

    private func reset() {
        offset = 0
        partial.removeAll()
        turns.removeAll()
        turnOrder.removeAll()
        currentTurnId = nil
        totals = nil
        lastUsageTotal = nil
        contextWindow = nil
    }

    private func turn(_ id: String) -> Turn {
        if turns[id] == nil { turnOrder.append(id) }
        return turns[id] ?? Turn()
    }

    private func parse(_ line: Data) -> Bool {
        guard !line.isEmpty,
              let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let type = obj["type"] as? String,
              let payload = obj["payload"] as? [String: Any]
        else { return false }

        let ts = (obj["timestamp"] as? String).flatMap { Self.iso.date(from: $0) }.map { $0.timeIntervalSince1970 * 1000 }

        switch type {
        case "token_usage_record":
            guard let id = payload["turn_id"] as? String else { return false }
            var t = turn(id)
            t.output += int((payload["usage"] as? [String: Any])?["output_tokens"])
            t.records += 1
            if let ts, let start = t.stepStartMs ?? t.startMs, ts > start {
                t.genMs += ts - start
            }
            if let ts { t.stepStartMs = ts }
            turns[id] = t
            return true
        case "response_item":
            // 工具结果写入后模型才发下一次请求；并行工具取最后一个结果
            guard let id = currentTurnId, let ts, let itemType = payload["type"] as? String,
                  itemType.hasSuffix("_output"), var t = turns[id] else { return false }
            t.stepStartMs = ts
            turns[id] = t
            return true
        case "turn_context":
            if let m = payload["model"] as? String { model = m; return true }
            return false
        case "event_msg":
            switch payload["type"] as? String {
            case "task_started":
                guard let id = payload["turn_id"] as? String else { return false }
                var t = turn(id)
                currentTurnId = id
                // 行时间戳精确到毫秒，started_at 只到秒
                if let ts {
                    t.startMs = ts
                } else if let s = payload["started_at"] as? Double {
                    t.startMs = s * 1000
                }
                if let w = payload["model_context_window"] as? Int { contextWindow = w }
                turns[id] = t
                return true
            case "task_complete":
                guard let id = payload["turn_id"] as? String else { return false }
                var t = turn(id)
                t.durationMs = payload["duration_ms"] as? Double
                t.ttftMs = payload["time_to_first_token_ms"] as? Double
                turns[id] = t
                return true
            case "token_count":
                guard let info = payload["info"] as? [String: Any] else { return false }
                if let total = info["total_token_usage"] as? [String: Any] {
                    totals = [
                        "input": int(total["input_tokens"]),
                        "cached": int(total["cached_input_tokens"]),
                        "output": int(total["output_tokens"]),
                        "total": int(total["total_tokens"]),
                    ]
                }
                if let last = info["last_token_usage"] as? [String: Any] {
                    lastUsageTotal = int(last["total_tokens"])
                }
                if let w = info["model_context_window"] as? Int { contextWindow = w }
                return true
            default:
                return false
            }
        default:
            return false
        }
    }

    private func int(_ v: Any?) -> Int {
        (v as? Int) ?? Int((v as? Double) ?? 0)
    }

    /// 已结束的轮次区间 [开始, 结束]，毫秒
    var finishedIntervals: [[Double]] {
        turns.values.compactMap { t in
            guard let s = t.startMs, let d = t.durationMs else { return nil }
            return [s, s + d]
        }
    }
}

/// 主对话加上它的子代理（含自动审批 guardian）；摘要口径与 Claude mod 一致：
/// 速度、首字、本轮耗时、上下文只看主对话，token、缓存命中、花费、累计耗时含子代理。
final class ThreadGroup {
    let main: RolloutReader
    private var children: [String: RolloutReader] = [:]

    init(threadId: String) {
        main = RolloutReader(threadId: threadId)
    }

    var threadId: String { main.threadId }

    /// 有变化返回 true
    func poll() -> Bool {
        var changed = main.poll()
        for (id, url) in SessionIndex.shared.descendants(of: main.threadId) where children[id] == nil {
            children[id] = RolloutReader(threadId: id, url: url)
            changed = true
        }
        for r in children.values where r.poll() { changed = true }
        return changed
    }

    var hasData: Bool { main.url != nil }

    func summary(pricing: Pricing) -> [String: Any] {
        var out: [String: Any] = [:]
        var turnDict: [String: Any] = [:]
        for id in main.turnOrder.suffix(8) {
            guard let t = main.turns[id] else { continue }
            var d: [String: Any] = ["output": t.output, "records": t.records, "genMs": t.genMs]
            if let v = t.stepStartMs ?? t.startMs { d["stepStartMs"] = v }
            if let v = t.durationMs { d["durationMs"] = v }
            if let v = t.ttftMs { d["ttftMs"] = v }
            turnDict[id] = d
        }
        out["turns"] = turnDict
        if let last = main.turnOrder.last(where: { main.turns[$0]?.durationMs != nil }) { out["lastTurnId"] = last }
        if let used = main.lastUsageTotal, let window = main.contextWindow { out["ctx"] = ["used": used, "window": window] }

        let readers = [main] + Array(children.values)
        out["intervals"] = merge(readers.flatMap(\.finishedIntervals))
        out["children"] = Array(children.keys)

        var totals = ["input": 0, "cached": 0, "output": 0, "total": 0]
        var cost = 0.0
        var costKnown = true
        var any = false
        for r in readers {
            guard let t = r.totals else { continue }
            any = true
            for (k, v) in t { totals[k, default: 0] += v }
            if let m = r.model, let c = pricing.cost(model: m, totals: t) {
                cost += c
            } else {
                costKnown = false
            }
        }
        if any {
            out["totals"] = totals
            out["cost"] = costKnown ? cost : NSNull()
        }
        return out
    }

    private func merge(_ list: [[Double]]) -> [[Double]] {
        var result: [[Double]] = []
        for i in list.sorted(by: { $0[0] < $1[0] }) {
            if let last = result.last, i[0] <= last[1] {
                result[result.count - 1][1] = max(last[1], i[1])
            } else {
                result.append(i)
            }
        }
        return result
    }
}

/// rollout 文件索引：对话 id → 文件，以及子代理的父对话（session_meta.parent_thread_id）。
final class SessionIndex {
    static let shared = SessionIndex()

    private struct Entry { let threadId: String; let parent: String?; let url: URL }
    private var byPath: [String: Entry] = [:]
    private var lastScan = Date.distantPast

    private func rescanIfNeeded() {
        guard Date().timeIntervalSince(lastScan) >= 3 else { return }
        lastScan = Date()
        guard let e = FileManager.default.enumerator(at: sessionsRoot, includingPropertiesForKeys: nil) else { return }
        for case let url as URL in e where url.pathExtension == "jsonl" && byPath[url.path] == nil {
            guard let meta = Self.readMeta(url) else { continue }
            byPath[url.path] = Entry(threadId: meta.id, parent: meta.parent, url: url)
        }
    }

    func url(of threadId: String) -> URL? {
        if let hit = byPath.values.first(where: { $0.threadId == threadId }) { return hit.url }
        lastScan = .distantPast
        rescanIfNeeded()
        return byPath.values.first(where: { $0.threadId == threadId })?.url
    }

    /// 所有后代对话（子代理的子代理也算）
    func descendants(of threadId: String) -> [(String, URL)] {
        rescanIfNeeded()
        var result: [(String, URL)] = []
        var queue = [threadId]
        var seen: Set<String> = [threadId]
        while let id = queue.popLast() {
            for e in byPath.values where e.parent == id && !seen.contains(e.threadId) {
                seen.insert(e.threadId)
                result.append((e.threadId, e.url))
                queue.append(e.threadId)
            }
        }
        return result
    }

    private static func readMeta(_ url: URL) -> (id: String, parent: String?)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var data = Data()
        while data.count < 1_048_576, let chunk = try? handle.read(upToCount: 65_536), !chunk.isEmpty {
            data.append(chunk)
            if chunk.contains(0x0A) { break }
        }
        guard let nl = data.firstIndex(of: 0x0A),
              let obj = (try? JSONSerialization.jsonObject(with: data[..<nl])) as? [String: Any],
              (obj["type"] as? String) == "session_meta",
              let payload = obj["payload"] as? [String: Any],
              let id = payload["id"] as? String
        else { return nil }
        return (id, payload["parent_thread_id"] as? String)
    }
}

/// 价格（每百万 token 的美元单价）。
/// 先查 ~/.config/codex-session-bar/prices.json（键可写完整模型名，也可去掉代理前缀，大小写不敏感），
/// 再去掉代理前缀到 cc-bar 缓存的官方价格表里精确匹配；都没有时不算花费。
struct Pricing {
    typealias Rate = [String: Double]
    private var custom: [String: Rate] = [:]
    private var catalog: [String: Rate] = [:]

    static let configURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/codex-session-bar/prices.json")

    static func load() -> Pricing {
        var p = Pricing()
        if let data = try? Data(contentsOf: configURL),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for (k, v) in obj {
                guard let rate = v as? [String: Any] else { continue }
                p.custom[k.lowercased()] = rate.compactMapValues { ($0 as? NSNumber)?.doubleValue }
            }
        }
        let catalogURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CCBar/pricing-catalog.json")
        if let data = try? Data(contentsOf: catalogURL),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for source in ["modelsDev", "liteLLM"] {
                guard let rates = (obj[source] as? [String: Any])?["standardRates"] as? [String: [String: Double]] else { continue }
                for (k, v) in rates { p.catalog[k.lowercased()] = v }
            }
        }
        return p
    }

    func rate(for model: String) -> Rate? {
        let full = model.lowercased()
        let bare = full.split(separator: "/").last.map(String.init) ?? full
        return custom[full] ?? custom[bare] ?? catalog[bare]
    }

    func cost(model: String, totals: [String: Int]) -> Double? {
        guard let r = rate(for: model), let inRate = r["input"], let outRate = r["output"] else { return nil }
        let input = Double(totals["input"] ?? 0)
        let cached = Double(totals["cached"] ?? 0)
        let output = Double(totals["output"] ?? 0)
        let cacheRate = r["cacheRead"] ?? inRate
        return ((input - cached) * inRate + cached * cacheRate + output * outRate) / 1_000_000
    }
}
