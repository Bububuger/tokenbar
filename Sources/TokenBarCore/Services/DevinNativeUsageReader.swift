import Foundation
import GRDB

/// Devin stores the original usage on assistant message nodes. A request
/// can have several identical nodes when its conversation history is copied.
enum DevinNativeUsageReader {
    static let eventIDPrefix = "devin#request#"

    struct Snapshot {
        let events: [UsageEvent]
        let watermark: SourceWatermark
        let incompleteRequests: Int
    }

    private struct Metrics: Decodable {
        let inputTokens: Int?
        let contextInputTokens: Int?
        let outputTokens: Int?
        let cacheReadTokens: Int?
        let cacheCreationTokens: Int?
    }

    private struct MessageMetadata: Decodable {
        let requestId: String?
        let startedGenerationAt: String?
        let createdAt: String?
        let generationModel: String?
        let metrics: Metrics
    }

    static func load(
        path: String,
        watermark: SourceWatermark?,
        referenceDate: Date
    ) throws -> Snapshot? {
        let fingerprint = try JSONLIncrementalReader.fingerprint(at: path)
        var configuration = Configuration()
        configuration.readonly = true
        configuration.busyMode = .timeout(2)
        let queue = try DatabaseQueue(path: path, configuration: configuration)
        return try queue.read { db in
            guard try db.tableExists("message_nodes"), try db.tableExists("sessions"),
                  try Set(db.columns(in: "message_nodes").map(\.name)).isSuperset(
                    of: ["row_id", "session_id", "chat_message"]
                  ) else { return nil }

            // Store SQLite's append cursor in the source watermark. Only
            // new row IDs are read after the first full import.
            let upperRow = try Int64.fetchOne(db, sql: "SELECT MAX(row_id) FROM message_nodes") ?? 0
            let priorRow = watermark?.lastByteOffset ?? 0
            let lowerRow = watermark?.lastInode == fingerprint.inode && priorRow <= upperRow ? priorRow : 0
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let rows = try Row.fetchCursor(db, sql: """
                SELECT m.session_id, s.working_directory, s.model,
                       json_extract(m.chat_message, '$.metadata') AS metadata
                FROM message_nodes m
                LEFT JOIN sessions s ON s.id = m.session_id
                WHERE m.row_id > ? AND m.row_id <= ?
                  AND CASE WHEN json_valid(m.chat_message) THEN
                    json_extract(m.chat_message, '$.role') = 'assistant'
                    AND json_type(m.chat_message, '$.metadata.metrics') = 'object'
                  ELSE 0 END
                ORDER BY m.row_id
                """, arguments: [lowerRow, upperRow])
            var byID: [String: UsageEvent] = [:]
            var incompleteRequests = 0
            while let row = try rows.next() {
                let metadataJSON: String = row["metadata"]
                guard let metadata = try? decoder.decode(MessageMetadata.self, from: Data(metadataJSON.utf8)),
                      let requestID = metadata.requestId, !requestID.isEmpty
                else {
                    incompleteRequests += 1
                    continue
                }
                let startedAt = parseDate(metadata.startedGenerationAt)
                let completedAt = parseDate(metadata.createdAt)
                guard let timestamp = startedAt ?? completedAt
                else {
                    incompleteRequests += 1
                    continue
                }
                let sessionID: String = row["session_id"]
                let id = "\(eventIDPrefix)\(sessionID.utf8.count):\(sessionID)\(requestID)"
                // Compaction can append a new node for an earlier request.
                guard byID[id] == nil else { continue }
                let metrics = metadata.metrics
                let cacheRead = max(metrics.cacheReadTokens ?? 0, 0)
                let cacheCreation = max(metrics.cacheCreationTokens ?? 0, 0)
                let input = max(metrics.inputTokens ?? (metrics.contextInputTokens ?? 0) - cacheRead - cacheCreation, 0)
                let output = max(metrics.outputTokens ?? 0, 0)
                guard input + output + cacheRead + cacheCreation > 0 else { continue }
                let cwd: String? = row["working_directory"]
                let project = cwd.flatMap { $0.isEmpty ? nil : $0 }
                let defaultModel: String? = row["model"]
                let start = startedAt?.tokenBarMillisecondsSince1970
                let end = completedAt?.tokenBarMillisecondsSince1970
                let timed = start.flatMap { start in end.map { $0 > start } } ?? false
                byID[id] = UsageEvent(
                    id: id,
                    agent: .devin,
                    projectPath: project,
                    projectName: project.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "unknown",
                    sessionId: sessionID,
                    timestamp: timestamp,
                    inputTokens: input,
                    outputTokens: output,
                    cacheReadTokens: cacheRead,
                    cacheCreationTokens: cacheCreation,
                    reasoningTokens: nil,
                    modelName: metadata.generationModel ?? defaultModel,
                    actualCostUSD: nil,
                    sourcePath: path,
                    parser: .devin,
                    confidence: 1,
                    generationStartMs: timed ? start : nil,
                    generationEndMs: timed ? end : nil
                )
            }
            return Snapshot(
                events: byID.values.sorted { $0.id < $1.id },
                watermark: SourceWatermark(
                    sourcePath: path,
                    agent: .devin,
                    lastMtime: fingerprint.mtime,
                    lastByteOffset: upperRow,
                    lastEventId: nil,
                    lastInode: fingerprint.inode,
                    updatedAt: referenceDate
                ),
                incompleteRequests: incompleteRequests
            )
        }
    }

    private static func parseDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        return ISO8601Fast.parseUTC(value)
            ?? (try? Date(value, strategy: .iso8601))
            ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
    }
}
