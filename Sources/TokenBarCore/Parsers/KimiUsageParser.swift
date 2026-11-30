import Foundation

/// Parses current Kimi Code sessions at `~/.kimi-code/sessions/**/wire.jsonl`
/// and legacy sessions at `~/.kimi/sessions/**/wire.jsonl`.
///
/// Current `usage.record` rows contain one independent model invocation with
/// nested usage fields and a `turn` or `session` scope. Missing scope is treated
/// as `session` for replay compatibility. Legacy rows use FLAT usage fields:
/// `input_other` (input excluding cache), `output`, `input_cache_read`,
/// `input_cache_creation`. Mapping: `input = input_other`,
/// `cacheRead = input_cache_read`, `cacheCreation = input_cache_creation`.
/// `inputIncludesCached == false` — input is already cache-exclusive.
///
/// Implemented as a NATIVE parser (not declarative) so usage is attributed to
/// `AgentKind.kimi` rather than the generic `.custom` agent — see CONTRACT.md§AgentKind.
public enum KimiUsageParser {
    private struct Tokens: Equatable {
        let input: Int
        let output: Int
        let cacheRead: Int
        let cacheCreation: Int

        init(_ usage: [String: Any]) {
            input = intValue(usage["inputOther"] ?? usage["input_other"])
            output = intValue(usage["output"])
            cacheRead = intValue(usage["inputCacheRead"] ?? usage["input_cache_read"])
            cacheCreation = intValue(usage["inputCacheCreation"] ?? usage["input_cache_creation"])
        }
    }

    private struct Timing {
        let tokens: Tokens
        let start: Int64
        let end: Int64
    }

    private struct UsageRow {
        let lineNumber: Int
        let object: [String: Any]
        let fields: [String: Any]
        let tokens: Tokens
    }

    public static func parse(
        lines: [JSONLLineRecord],
        fileURL: URL
    ) -> ParseResult {
        let sourcePath = fileURL.path
        var events: [UsageEvent] = []
        let sessionID = resolveSessionID(fileURL: fileURL)
        let stateProjectPath = resolveStateProjectPath(fileURL: fileURL)
        var request: (step: String, startedAt: Int64)?
        var pending: UsageRow?
        var completed: Timing?

        func emit(_ row: UsageRow, timing: Timing? = nil) {
            let timing = timing.flatMap { $0.tokens == row.tokens ? $0 : nil }
            let projectPath = stateProjectPath ?? (row.object["cwd"] as? String)
            let recordID = (row.object["id"] as? String)
                ?? (row.object["message_id"] as? String)
                ?? "line-\(row.lineNumber)"
            events.append(UsageEvent(
                id: "\(sourcePath)#kimi#\(recordID)",
                agent: .kimi,
                projectPath: projectPath,
                projectName: projectPath
                    .map { URL(fileURLWithPath: $0).lastPathComponent }
                    .flatMap { $0.isEmpty ? nil : $0 } ?? "kimi",
                sessionId: sessionID,
                timestamp: resolveTimestamp(row.object) ?? .distantPast,
                inputTokens: max(row.tokens.input, 0),
                outputTokens: max(row.tokens.output, 0),
                cacheReadTokens: max(row.tokens.cacheRead, 0),
                cacheCreationTokens: max(row.tokens.cacheCreation, 0),
                reasoningTokens: nil,
                modelName: (row.object["model"] as? String) ?? (row.fields["model"] as? String),
                sourcePath: sourcePath,
                parser: .kimi,
                confidence: 1,
                generationStartMs: timing?.start,
                generationEndMs: timing?.end
            ))
        }

        func resetRequest() {
            if let pending { emit(pending) }
            pending = nil
            completed = nil
            request = nil
        }

        for line in lines {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty,
                  let data = text.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                continue
            }

            if let type = object["type"] {
                switch type as? String {
                case "llm.request":
                    resetRequest()
                    if let step = object["turnStep"] as? String,
                       let start = (object["time"] as? NSNumber)?.int64Value, start > 0 {
                        request = (step, start)
                    }
                    continue
                case "turn.cancel", "turn.ended":
                    resetRequest()
                    continue
                case "context.append_loop_event":
                    if let event = object["event"] as? [String: Any] {
                        switch event["type"] as? String {
                        case "step.begin":
                            resetRequest()
                        case "step.end":
                            let timing = request.flatMap {
                                stepTiming(event, expectedStep: $0.step, start: $0.startedAt, entry: object)
                            }
                            request = nil
                            if let pending {
                                emit(pending, timing: timing)
                                completed = nil
                            } else {
                                completed = timing
                            }
                            pending = nil
                        default:
                            break
                        }
                    }
                    continue
                case "usage.record":
                    break
                default:
                    continue
                }
                // Only usage.record is a token event. step.end mirrors its
                // counts and serves only to associate explicit timing.
                if let rawScope = object["usageScope"] {
                    guard let scope = rawScope as? String,
                          scope == "turn" || scope == "session" else {
                        resetRequest()
                        continue
                    }
                }
            }

            // Current usage is nested and camelCase; legacy usage may be
            // flat or nested and snake_case.
            let fields = (object["usage"] as? [String: Any]) ?? object
            let tokens = Tokens(fields)
            guard tokens.input + tokens.output + tokens.cacheRead + tokens.cacheCreation > 0 else { continue }

            let row = UsageRow(lineNumber: line.lineNumber, object: object, fields: fields, tokens: tokens)
            if let pending { emit(pending) }
            pending = nil
            if let completed {
                emit(row, timing: completed)
            } else if request != nil {
                pending = row
            } else {
                emit(row)
            }
            completed = nil
        }

        if let pending { emit(pending) }
        return ParseResult(events: events, warnings: [])
    }

    private static func stepTiming(
        _ event: [String: Any],
        expectedStep: String,
        start: Int64,
        entry: [String: Any]
    ) -> Timing? {
        let finish = event["finishReason"] as? String
        guard finish != "error", finish != "aborted", finish != "abort",
              let turn = event["turnId"] as? String, let step = event["step"] as? Int,
              expectedStep == "\(turn).\(step)",
              let usage = event["usage"] as? [String: Any],
              let first = (event["llmFirstTokenLatencyMs"] as? NSNumber)?.int64Value, first >= 0,
              let stream = (event["llmStreamDurationMs"] as? NSNumber)?.int64Value, stream >= 0,
              let stepEnd = (entry["time"] as? NSNumber)?.int64Value, stepEnd > 0
        else { return nil }
        let (duration, durationOverflow) = first.addingReportingOverflow(stream)
        let (end, endOverflow) = start.addingReportingOverflow(duration)
        // Step completion can follow tool execution. Anchor the measured
        // TTFT + stream duration at llm.request, outside the tool interval.
        guard !durationOverflow, !endOverflow, duration > 0, end - stepEnd <= 1_000 else { return nil }
        return Timing(tokens: Tokens(usage), start: start, end: end)
    }

    /// Current files live below `<sessionId>/agents/<agentId>/wire.jsonl`.
    /// Legacy files use `<sessionId>/wire.jsonl`.
    private static func resolveSessionID(fileURL: URL) -> String {
        var directory = fileURL.deletingLastPathComponent()
        while directory.path != "/" {
            if directory.lastPathComponent.hasPrefix("session_") {
                return directory.lastPathComponent
            }
            directory.deleteLastPathComponent()
        }
        let parent = fileURL.deletingLastPathComponent().lastPathComponent
        return parent.isEmpty ? fileURL.deletingPathExtension().lastPathComponent : parent
    }

    private static func resolveStateProjectPath(fileURL: URL) -> String? {
        var directory = fileURL.deletingLastPathComponent()
        while directory.path != "/" {
            if directory.lastPathComponent.hasPrefix("session_") {
                let stateURL = directory.appendingPathComponent("state.json")
                guard let data = try? Data(contentsOf: stateURL),
                      let state = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    return nil
                }
                return (state["workDir"] as? String)
                    ?? (state["custom"] as? [String: Any])?["cwd"] as? String
            }
            directory.deleteLastPathComponent()
        }
        return nil
    }

    private static func intValue(_ raw: Any?) -> Int {
        if let n = raw as? NSNumber { return n.intValue }
        if let n = raw as? Int { return n }
        if let s = raw as? String, let n = Int(s) { return n }
        return 0
    }

    private static func resolveTimestamp(_ object: [String: Any]) -> Date? {
        if let n = object["time"] as? NSNumber {
            return Date(timeIntervalSince1970: n.doubleValue / 1000.0)
        }
        if let n = object["timestamp"] as? NSNumber {
            return Date(timeIntervalSince1970: n.doubleValue / 1000.0)
        }
        if let iso = object["timestamp"] as? String {
            return ISO8601Fast.parseUTC(iso) ?? iso8601WithFractional.date(from: iso) ?? iso8601NoFractional.date(from: iso)
        }
        return nil
    }

    nonisolated(unsafe) private static let iso8601WithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    nonisolated(unsafe) private static let iso8601NoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
}
