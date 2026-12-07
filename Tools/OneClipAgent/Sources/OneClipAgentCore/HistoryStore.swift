import Foundation

/// Append-only JSONL history of the CLI's own write operations, stored at
/// `<root>/Application Support/OneClip/Agent/history.jsonl`.
/// Read commands never write here (reads stay side-effect free). The GUI app
/// keeps no persistent history, so GUI operations never appear here — the
/// guide states this openly.
public struct HistoryEntry: Sendable {
    public let timestamp: String
    public let requestID: String
    public let command: String
    public let ok: Bool
    public let errorCode: String?
    public let idempotencyKey: String?
    /// What the write was asked to act on (ID, destination). Compared on retry.
    public let request: AgentJSONValue?
    public let summary: AgentJSONValue?

    public func jsonObject() -> AgentJSONValue {
        var pairs: [(String, AgentJSONValue)] = [
            ("timestamp", .string(timestamp)),
            ("request_id", .string(requestID)),
            ("command", .string(command)),
            ("ok", .bool(ok)),
        ]
        if let errorCode { pairs.append(("error_code", .string(errorCode))) }
        if let idempotencyKey { pairs.append(("idempotency_key", .string(idempotencyKey))) }
        if let request { pairs.append(("request", request)) }
        if let summary { pairs.append(("summary", summary)) }
        return .object(pairs)
    }
}

public struct HistoryStore: Sendable {
    public let store: ArchiveStore

    public init(store: ArchiveStore) { self.store = store }

    public var fileURL: URL { store.agentDirectory.appendingPathComponent("history.jsonl") }
    public var isAvailable: Bool { FileManager.default.fileExists(atPath: fileURL.path) }

    public func append(command: String, requestID: String, ok: Bool, errorCode: String?,
                       idempotencyKey: String?, request: AgentJSONValue? = nil, summary: AgentJSONValue?) {
        let entry = HistoryEntry(timestamp: AgentISO8601.string(from: Date()),
                                 requestID: requestID, command: command, ok: ok,
                                 errorCode: errorCode, idempotencyKey: idempotencyKey,
                                 request: request, summary: summary)
        guard let data = try? JSONSerialization.data(withJSONObject: entry.jsonObject().foundationObject,
                                                     options: [.sortedKeys]) else { return }
        var line = data
        line.append(contentsOf: [0x0A])
        do {
            try FileManager.default.createDirectory(at: store.agentDirectory, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                _ = try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } else {
                try line.write(to: fileURL)
            }
        } catch {
            // History is best-effort: a failed append must not fail the operation.
        }
    }

    public func entries(limit: Int) -> (entries: [HistoryEntry], skippedLines: Int) {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return ([], 0) }
        var parsed: [HistoryEntry] = []
        var skipped = 0
        for line in text.split(separator: "\n") {
            guard let data = String(line).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let timestamp = object["timestamp"] as? String,
                  let requestID = object["request_id"] as? String,
                  let command = object["command"] as? String,
                  let ok = object["ok"] as? Bool else {
                skipped += 1
                continue
            }
            parsed.append(HistoryEntry(
                timestamp: timestamp, requestID: requestID, command: command, ok: ok,
                errorCode: object["error_code"] as? String,
                idempotencyKey: object["idempotency_key"] as? String,
                request: (object["request"]).map { AgentJSONValue(foundation: $0) },
                summary: (object["summary"]).map { AgentJSONValue(foundation: $0) }))
        }
        if limit > 0, parsed.count > limit { parsed = Array(parsed.suffix(limit)) }
        return (parsed, skipped)
    }

    /// Returns the earlier successful result when a retried write matches it in
    /// command and target. A key already used for a different operation is a
    /// `conflict`: replaying it would report success for work that never ran.
    public func replay(idempotencyKey: String, command: String, request: AgentJSONValue) throws -> HistoryEntry? {
        let used = entries(limit: 0).entries.filter { $0.idempotencyKey == idempotencyKey && $0.ok }
        let wanted = request.foundationObject as? NSDictionary
        if let match = used.last(where: {
            $0.command == command && (Self.request(of: $0)?.foundationObject as? NSDictionary) == wanted
        }) {
            return match
        }
        guard let prior = used.last else { return nil }
        var details: [String: AgentJSONValue] = ["prior_command": .string(prior.command)]
        if let priorRequest = Self.request(of: prior) { details["prior_request"] = priorRequest }
        throw AgentError(code: .conflict,
                         message: "This idempotency key was already used for a different operation. Nothing was done; use a new key.",
                         exitCode: .appFailure, details: details)
    }

    /// Entries written before `request` was recorded carry the target in `summary`.
    private static func request(of entry: HistoryEntry) -> AgentJSONValue? {
        if let request = entry.request { return request }
        if entry.command == "seed" || entry.command == "reset" { return .object([]) }
        guard let summary = entry.summary?.foundationObject as? [String: Any],
              let id = summary["id"] as? String else { return nil }
        guard entry.command == "export" else { return .object([("id", .string(id))]) }
        guard let file = summary["destination"] as? String else { return nil }
        let directory = URL(fileURLWithPath: file).deletingLastPathComponent()
        return .object([("id", .string(id)), ("destination_directory", .string(canonicalPath(directory)))])
    }

    /// One spelling for a directory whether or not it exists yet: resolve the
    /// longest existing ancestor and keep the remaining components.
    public static func canonicalPath(_ url: URL) -> String {
        var existing = url.standardizedFileURL
        var missing: [String] = []
        while existing.path != "/" && !FileManager.default.fileExists(atPath: existing.path) {
            missing.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        var path = existing.path
        if let resolved = realpath(path, nil) {
            path = String(cString: resolved)
            free(resolved)
        }
        return missing.reduce(path) { ($0 as NSString).appendingPathComponent($1) }
    }
}
