import Foundation

public typealias CodexParseWarning = ParseWarning
public typealias CodexParseResult = ParseResult

private typealias CodexParserThrottle = JSONLThrottleTunables

private final class LockedISO8601TimestampParser: @unchecked Sendable {
    private let fractionalFormatter: ISO8601DateFormatter
    private let plainFormatter: ISO8601DateFormatter

    init() {
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.fractionalFormatter = fractionalFormatter

        let plainFormatter = ISO8601DateFormatter()
        plainFormatter.formatOptions = [.withInternetDateTime]
        self.plainFormatter = plainFormatter
    }

    func parse(_ value: String?) -> Date? {
        guard let value else { return nil }
        // Fast hand-rolled UTC parse first (see ISO8601Fast); the ICU-backed
        // ISO8601DateFormatter dominated the parse hot path on large sources.
        if let date = ISO8601Fast.parseUTC(value) {
            return date
        }
        // ISO8601DateFormatter.date(from:) is thread-safe on macOS 10.15+; no
        // lock needed. The previous NSLock serialized every worker through one
        // critical section and dominated the bootstrap parse hot path.
        return fractionalFormatter.date(from: value) ?? plainFormatter.date(from: value)
    }
}

public enum CodexUsageParser {
    private static let timestampParser = LockedISO8601TimestampParser()

    struct ReplayPreflight {
        let isStrictOwner: Bool
        let hasUnlockMarker: Bool

        var shouldDeferNewFile: Bool {
            isStrictOwner && !hasUnlockMarker
        }
    }

    /// Dedup signature for back-to-back `token_count` events that carry
    /// identical `last_token_usage` payloads. Codex's `event_msg` stream
    /// emits the same payload twice (initial + render-complete) ~7 lines
    /// apart, so summing the deltas across raw events double-counts every
    /// turn — observed as a 1.16-1.19× over-count for input tokens on
    /// real rollouts. Skipping the duplicate emission keeps the per-turn
    /// time distribution while restoring the ground-truth totals.
    fileprivate struct UsageDedupKey: Equatable {
        let input: Int
        let cacheRead: Int
        let cacheWrite: Int
        let output: Int
        let reasoning: Int?
    }

    private struct RawUsage: Equatable {
        let input: Int
        let cacheRead: Int
        let cacheWrite: Int
        let output: Int
        let reasoning: Int
        let total: Int?

        var hasNegativeComponent: Bool {
            input < 0
                || cacheRead < 0
                || cacheWrite < 0
                || output < 0
                || reasoning < 0
                || (total ?? 0) < 0
        }
    }

    private struct UsageDedupState {
        let usage: UsageDedupKey
        let cumulativeTotal: RawUsage?
        let lineNumber: Int
    }

    /// Subagent rollout files can embed the parent transcript before the
    /// child's live turn. Token usage and prompts inside that replay are
    /// duplicates of the parent rollout.
    private struct ParentReplayState {
        enum SessionMetadataDisposition: Equatable {
            case apply
            case applyWithMissingUnlockWarning
            case ignoreDuringReplay
        }

        struct OwnerContext {
            let sessionID: String?
            let projectPath: String?
            let modelName: String?
        }

        private var hasOwnerMetadata = false
        private var ownerContext: OwnerContext?

        private(set) var isReplayingParent = false

        mutating func observeSessionMetadata(
            _ payload: [String: Any]?,
            hasUnlockMarker: Bool,
            currentSessionID: String?,
            currentProjectPath: String?,
            currentModelName: String?
        ) -> SessionMetadataDisposition {
            guard let payload else { return .apply }
            if !hasOwnerMetadata {
                hasOwnerMetadata = true
                guard CodexUsageParser.isStrictSubagentOwner(payload) else {
                    return .apply
                }
                ownerContext = OwnerContext(
                    sessionID: payload["id"] as? String ?? currentSessionID,
                    projectPath: payload["cwd"] as? String ?? currentProjectPath,
                    modelName: payload["model"] as? String ?? currentModelName
                )
                guard hasUnlockMarker else {
                    return .applyWithMissingUnlockWarning
                }
                isReplayingParent = true
                return .apply
            }

            if isReplayingParent {
                return .ignoreDuringReplay
            }
            return .apply
        }

        mutating func exitReplayIfTriggered(_ object: [String: Any]) -> OwnerContext? {
            guard isReplayingParent,
                  object["type"] as? String == "inter_agent_communication_metadata",
                  let payload = object["payload"] as? [String: Any],
                  payload["trigger_turn"] as? Bool == true else {
                return nil
            }
            isReplayingParent = false
            return ownerContext
        }

    }

    private struct NormalizedUsage {
        let input: Int
        let cacheRead: Int
        let cacheWrite: Int
        let output: Int
        let reasoning: Int?

        var dedupKey: UsageDedupKey {
            UsageDedupKey(
                input: input,
                cacheRead: cacheRead,
                cacheWrite: cacheWrite,
                output: output,
                reasoning: reasoning
            )
        }
    }

    public static func parse(
        fileURL: URL,
        canonicalActiveRootPath: String? = nil
    ) throws -> CodexParseResult {
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        let lines = text.split(whereSeparator: \.isNewline).enumerated().map {
            JSONLLineRecord(
                text: String($0.element),
                lineNumber: $0.offset + 1,
                startOffset: 0,
                endOffset: 0
            )
        }
        return parse(
            lines: lines,
            fileURL: fileURL,
            canonicalActiveRootPath: canonicalActiveRootPath
        )
    }

    public static func parse(
        lines: [JSONLLineRecord],
        fileURL: URL,
        initialSessionID: String? = nil,
        initialProjectPath: String? = nil,
        canonicalActiveRootPath: String? = nil
    ) -> CodexParseResult {
        let sourcePath = fileURL.path
        let identityPath = stableIdentityPath(
            for: fileURL,
            canonicalActiveRootPath: canonicalActiveRootPath
        )

        var sessionID: String? = initialSessionID
        var projectPath: String? = initialProjectPath
        var modelName: String?
        var events: [UsageEvent] = []
        var prompts: [PromptRecord] = []
        var warnings: [CodexParseWarning] = []
        var lastEmittedUsage: UsageDedupState?
        var previousTotalUsage: RawUsage?
        var parentReplayState = ParentReplayState()
        var latestTurnContextModel: String?
        var generationTiming = GenerationTimingState()
        let hasReplayUnlockMarker = replayPreflight(in: lines).hasUnlockMarker

        for line in lines {
            let lineNumber = line.lineNumber
            let lineText = line.text

            guard let data = lineText.data(using: .utf8) else {
                warnings.append(CodexParseWarning(sourcePath: sourcePath, lineNumber: lineNumber, message: "line is not valid UTF-8"))
                continue
            }

            let object: [String: Any]
            do {
                object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            } catch {
                warnings.append(CodexParseWarning(sourcePath: sourcePath, lineNumber: lineNumber, message: "malformed JSON"))
                continue
            }

            if let type = object["type"] as? String, type == "session_meta" {
                let payload = object["payload"] as? [String: Any]
                let disposition = parentReplayState.observeSessionMetadata(
                    payload,
                    hasUnlockMarker: hasReplayUnlockMarker,
                    currentSessionID: sessionID,
                    currentProjectPath: projectPath,
                    currentModelName: modelName
                )
                if disposition == .ignoreDuringReplay {
                    continue
                }
                sessionID = payload?["id"] as? String ?? sessionID
                projectPath = payload?["cwd"] as? String ?? projectPath
                modelName = payload?["model"] as? String ?? modelName
                lastEmittedUsage = nil
                previousTotalUsage = nil
                generationTiming = GenerationTimingState()
                if disposition == .applyWithMissingUnlockWarning {
                    warnings.append(CodexParseWarning(
                        sourcePath: sourcePath,
                        lineNumber: lineNumber,
                        message: "subagent replay boundary missing; usage parsed without replay filtering"
                    ))
                }
                continue
            }

            if let type = object["type"] as? String, type == "turn_context" {
                let payload = object["payload"] as? [String: Any]
                if let turnModel = payload?["model"] as? String {
                    modelName = turnModel
                    latestTurnContextModel = turnModel
                }
                lastEmittedUsage = nil
                continue
            }

            if let owner = parentReplayState.exitReplayIfTriggered(object) {
                sessionID = owner.sessionID
                projectPath = owner.projectPath
                modelName = latestTurnContextModel ?? owner.modelName
                lastEmittedUsage = nil
                previousTotalUsage = nil
                generationTiming = GenerationTimingState()
                continue
            }

            if !parentReplayState.isReplayingParent {
                generationTiming.observe(object)
            }

            if !parentReplayState.isReplayingParent,
               let prompt = extractUserPrompt(
                object: object,
                sourcePath: sourcePath,
                identityPath: identityPath,
                lineNumber: lineNumber,
                fileURL: fileURL,
                sessionID: sessionID,
                projectPath: projectPath
            ) {
                prompts.append(prompt)
                lastEmittedUsage = nil
                continue
            }

            guard let type = object["type"] as? String, type == "event_msg" else {
                continue
            }

            guard let payload = object["payload"] as? [String: Any],
                  let payloadType = payload["type"] as? String,
                  payloadType == "token_count" else {
                continue
            }
            guard !parentReplayState.isReplayingParent else {
                continue
            }

            guard let info = payload["info"] as? [String: Any] else {
                warnings.append(CodexParseWarning(sourcePath: sourcePath, lineNumber: lineNumber, message: "token_count record missing info"))
                continue
            }

            let lastUsage = info["last_token_usage"] as? [String: Any]
            let totalUsage = info["total_token_usage"] as? [String: Any]
            guard lastUsage != nil || totalUsage != nil else {
                warnings.append(CodexParseWarning(sourcePath: sourcePath, lineNumber: lineNumber, message: "token_count record missing usage"))
                continue
            }

            let parsed = normalizeUsage(
                lastUsage: lastUsage,
                totalUsage: totalUsage,
                previousTotalUsage: &previousTotalUsage
            )
            guard let normalized = parsed.usage else {
                warnings.append(CodexParseWarning(sourcePath: sourcePath, lineNumber: lineNumber, message: "token_count usage fields are incomplete"))
                continue
            }
            if parsed.hadNegativeValue {
                warnings.append(CodexParseWarning(sourcePath: sourcePath, lineNumber: lineNumber, message: "negative token count clamped to 0"))
            }
            guard !parsed.isSynthetic else { continue }

            // Codex emits the same `last_token_usage` twice within ~7 lines
            // (initial + render-complete). Skip exact-match repeats to avoid
            // the 1.16-1.19× over-count observed on real rollouts.
            let dedupKey = normalized.dedupKey
            if isDuplicate(
                usage: dedupKey,
                cumulativeTotal: parsed.cumulativeTotal,
                lineNumber: lineNumber,
                prior: lastEmittedUsage
            ) {
                continue
            }
            lastEmittedUsage = UsageDedupState(
                usage: dedupKey,
                cumulativeTotal: parsed.cumulativeTotal,
                lineNumber: lineNumber
            )

            let timestamp = parseTimestamp(object["timestamp"] as? String) ?? .distantPast
            let timing = generationTiming.consume(
                endMs: timestamp.tokenBarMillisecondsSince1970,
                usage: lastUsage.flatMap(parseRawUsage)
            )
            let normalizedProjectPath = projectPath
            let normalizedProjectName = normalizedProjectPath
                .map { URL(fileURLWithPath: $0).lastPathComponent }
                .flatMap { $0.isEmpty ? nil : $0 }
                ?? "unknown"

            events.append(
                UsageEvent(
                    id: "\(identityPath)#\(lineNumber)",
                    agent: .codex,
                    projectPath: normalizedProjectPath,
                    projectName: normalizedProjectName,
                    sessionId: sessionID ?? fileURL.deletingPathExtension().lastPathComponent,
                    timestamp: timestamp,
                    inputTokens: normalized.input,
                    outputTokens: normalized.output,
                    cacheReadTokens: normalized.cacheRead,
                    cacheCreationTokens: normalized.cacheWrite,
                    reasoningTokens: normalized.reasoning,
                    modelName: modelName,
                    sourcePath: sourcePath,
                    parser: .codex,
                    confidence: 1.0,
                    generationStartMs: timing?.start,
                    generationEndMs: timing?.end
                )
            )
        }

        return CodexParseResult(events: events, prompts: prompts, warnings: warnings)
    }

    public static func parse(
        lines: [JSONLLineRecord],
        fileURL: URL,
        initialSessionID: String? = nil,
        initialProjectPath: String? = nil,
        canonicalActiveRootPath: String? = nil,
        resourceThrottle: IndexingResourceThrottle?
    ) async -> CodexParseResult {
        let sourcePath = fileURL.path
        let identityPath = stableIdentityPath(
            for: fileURL,
            canonicalActiveRootPath: canonicalActiveRootPath
        )

        var sessionID: String? = initialSessionID
        var projectPath: String? = initialProjectPath
        var modelName: String?
        var events: [UsageEvent] = []
        var prompts: [PromptRecord] = []
        var warnings: [CodexParseWarning] = []
        var lastEmittedUsage: UsageDedupState?
        var previousTotalUsage: RawUsage?
        var parentReplayState = ParentReplayState()
        var latestTurnContextModel: String?
        var generationTiming = GenerationTimingState()
        let hasReplayUnlockMarker = replayPreflight(in: lines).hasUnlockMarker
        var sliceStartedAt = Date()
        var linesSinceThrottle = 0

        for line in lines {
            let lineNumber = line.lineNumber
            let lineText = line.text

            guard let data = lineText.data(using: .utf8) else {
                warnings.append(CodexParseWarning(sourcePath: sourcePath, lineNumber: lineNumber, message: "line is not valid UTF-8"))
                continue
            }

            let object: [String: Any]
            do {
                object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            } catch {
                warnings.append(CodexParseWarning(sourcePath: sourcePath, lineNumber: lineNumber, message: "malformed JSON"))
                continue
            }

            if !parentReplayState.isReplayingParent {
                generationTiming.observe(object)
            }
            if let type = object["type"] as? String, type == "session_meta" {
                let payload = object["payload"] as? [String: Any]
                let disposition = parentReplayState.observeSessionMetadata(
                    payload,
                    hasUnlockMarker: hasReplayUnlockMarker,
                    currentSessionID: sessionID,
                    currentProjectPath: projectPath,
                    currentModelName: modelName
                )
                if disposition != .ignoreDuringReplay {
                    sessionID = payload?["id"] as? String ?? sessionID
                    projectPath = payload?["cwd"] as? String ?? projectPath
                    modelName = payload?["model"] as? String ?? modelName
                    lastEmittedUsage = nil
                    previousTotalUsage = nil
                    generationTiming = GenerationTimingState()
                    if disposition == .applyWithMissingUnlockWarning {
                        warnings.append(CodexParseWarning(
                            sourcePath: sourcePath,
                            lineNumber: lineNumber,
                            message: "subagent replay boundary missing; usage parsed without replay filtering"
                        ))
                    }
                }
            } else if let type = object["type"] as? String, type == "turn_context" {
                let payload = object["payload"] as? [String: Any]
                if let turnModel = payload?["model"] as? String {
                    modelName = turnModel
                    latestTurnContextModel = turnModel
                }
                lastEmittedUsage = nil
            } else if let owner = parentReplayState.exitReplayIfTriggered(object) {
                sessionID = owner.sessionID
                projectPath = owner.projectPath
                modelName = latestTurnContextModel ?? owner.modelName
                lastEmittedUsage = nil
                previousTotalUsage = nil
                generationTiming = GenerationTimingState()
            } else if !parentReplayState.isReplayingParent,
                      let prompt = extractUserPrompt(
                object: object,
                sourcePath: sourcePath,
                identityPath: identityPath,
                lineNumber: lineNumber,
                fileURL: fileURL,
                sessionID: sessionID,
                projectPath: projectPath
            ) {
                prompts.append(prompt)
                lastEmittedUsage = nil
            } else if let type = object["type"] as? String, type == "event_msg",
                      let payload = object["payload"] as? [String: Any],
                      let payloadType = payload["type"] as? String,
                      payloadType == "token_count",
                      !parentReplayState.isReplayingParent {
                guard let info = payload["info"] as? [String: Any] else {
                    warnings.append(CodexParseWarning(sourcePath: sourcePath, lineNumber: lineNumber, message: "token_count record missing info"))
                    continue
                }

                let lastUsage = info["last_token_usage"] as? [String: Any]
                let totalUsage = info["total_token_usage"] as? [String: Any]
                guard lastUsage != nil || totalUsage != nil else {
                    warnings.append(CodexParseWarning(sourcePath: sourcePath, lineNumber: lineNumber, message: "token_count record missing usage"))
                    continue
                }

                let parsed = normalizeUsage(
                    lastUsage: lastUsage,
                    totalUsage: totalUsage,
                    previousTotalUsage: &previousTotalUsage
                )
                guard let normalized = parsed.usage else {
                    warnings.append(CodexParseWarning(sourcePath: sourcePath, lineNumber: lineNumber, message: "token_count usage fields are incomplete"))
                    continue
                }
                if parsed.hadNegativeValue {
                    warnings.append(CodexParseWarning(sourcePath: sourcePath, lineNumber: lineNumber, message: "negative token count clamped to 0"))
                }
                guard !parsed.isSynthetic else { continue }

                // Dedup back-to-back identical token_count emissions
                // (Codex emits the same `last_token_usage` twice). See
                // `UsageDedupKey` docs.
                let dedupKey = normalized.dedupKey
                if isDuplicate(
                    usage: dedupKey,
                    cumulativeTotal: parsed.cumulativeTotal,
                    lineNumber: lineNumber,
                    prior: lastEmittedUsage
                ) {
                    // skip duplicate; still counts as a throttle line below
                } else {
                    lastEmittedUsage = UsageDedupState(
                        usage: dedupKey,
                        cumulativeTotal: parsed.cumulativeTotal,
                        lineNumber: lineNumber
                    )
                    let timestamp = parseTimestamp(object["timestamp"] as? String) ?? .distantPast
                    let timing = generationTiming.consume(
                        endMs: timestamp.tokenBarMillisecondsSince1970,
                        usage: lastUsage.flatMap(parseRawUsage)
                    )
                    let normalizedProjectPath = projectPath
                    let normalizedProjectName = normalizedProjectPath
                        .map { URL(fileURLWithPath: $0).lastPathComponent }
                        .flatMap { $0.isEmpty ? nil : $0 }
                        ?? "unknown"

                    events.append(
                        UsageEvent(
                            id: "\(identityPath)#\(lineNumber)",
                            agent: .codex,
                            projectPath: normalizedProjectPath,
                            projectName: normalizedProjectName,
                            sessionId: sessionID ?? fileURL.deletingPathExtension().lastPathComponent,
                            timestamp: timestamp,
                            inputTokens: normalized.input,
                            outputTokens: normalized.output,
                            cacheReadTokens: normalized.cacheRead,
                            cacheCreationTokens: normalized.cacheWrite,
                            reasoningTokens: normalized.reasoning,
                            modelName: modelName,
                            sourcePath: sourcePath,
                            parser: .codex,
                            confidence: 1.0,
                            generationStartMs: timing?.start,
                            generationEndMs: timing?.end
                        )
                    )
                }
            }

            linesSinceThrottle += 1
            if let resourceThrottle, linesSinceThrottle >= CodexParserThrottle.parserLineInterval {
                let active = Date().timeIntervalSince(sliceStartedAt)
                if active >= CodexParserThrottle.activeSliceSeconds {
                    await resourceThrottle.rest(afterActive: active)
                    sliceStartedAt = Date()
                }
                linesSinceThrottle = 0
            }
        }

        if let resourceThrottle {
            await resourceThrottle.rest(afterActive: Date().timeIntervalSince(sliceStartedAt))
        }

        return CodexParseResult(events: events, prompts: prompts, warnings: warnings)
    }

    private static func normalizeUsage(
        lastUsage: [String: Any]?,
        totalUsage: [String: Any]?,
        previousTotalUsage: inout RawUsage?
    ) -> (usage: NormalizedUsage?, cumulativeTotal: RawUsage?, hadNegativeValue: Bool, isSynthetic: Bool) {
        let parsedTotal = totalUsage.flatMap(parseRawUsage)
        defer {
            if let parsedTotal {
                previousTotalUsage = parsedTotal
            }
        }

        let raw: RawUsage
        if let lastUsage {
            guard let parsedLast = parseRawUsage(lastUsage) else {
                return (nil, parsedTotal, false, false)
            }
            raw = parsedLast
        } else if let parsedTotal {
            if let previous = previousTotalUsage, !didReset(current: parsedTotal, previous: previous) {
                raw = RawUsage(
                    input: max(parsedTotal.input - previous.input, 0),
                    cacheRead: max(parsedTotal.cacheRead - previous.cacheRead, 0),
                    cacheWrite: max(parsedTotal.cacheWrite - previous.cacheWrite, 0),
                    output: max(parsedTotal.output - previous.output, 0),
                    reasoning: max(parsedTotal.reasoning - previous.reasoning, 0),
                    total: parsedTotal.total.flatMap { current in
                        previous.total.map { max(current - $0, 0) }
                    }
                )
            } else {
                raw = parsedTotal
            }
        } else {
            return (nil, parsedTotal, false, false)
        }

        let inputClamp = TokenBarNumberFormatting.clampNonNegative(raw.input)
        let readClamp = TokenBarNumberFormatting.clampNonNegative(raw.cacheRead)
        let writeClamp = TokenBarNumberFormatting.clampNonNegative(raw.cacheWrite)
        let outputClamp = TokenBarNumberFormatting.clampNonNegative(raw.output)
        let reasoningClamp = TokenBarNumberFormatting.clampNonNegative(raw.reasoning)
        let hadNegativeValue = inputClamp.wasNegative
            || readClamp.wasNegative
            || writeClamp.wasNegative
            || outputClamp.wasNegative
            || reasoningClamp.wasNegative

        let rawInput = inputClamp.value
        // Codex reports cache read/write as input classifications. Constrain
        // malformed classifications to the reported input so normalization is
        // both mutually exclusive and safe from Int subtraction overflow.
        let cacheRead = min(readClamp.value, rawInput)
        let inputAfterRead = rawInput - cacheRead
        let cacheWrite = min(writeClamp.value, inputAfterRead)
        let rawOutput = outputClamp.value
        let reasoning = reasoningClamp.value
        let isSynthetic = rawInput == 0
            && cacheRead == 0
            && cacheWrite == 0
            && rawOutput == 0
            && (raw.total ?? 0) > 0
        let output = reportedTotalIncludesSeparateReasoning(
            total: raw.total,
            input: rawInput,
            output: rawOutput,
            reasoning: reasoning
        ) ? rawOutput + reasoning : rawOutput

        return (
            NormalizedUsage(
                input: inputAfterRead - cacheWrite,
                cacheRead: cacheRead,
                cacheWrite: cacheWrite,
                output: output,
                reasoning: reasoning,
            ),
            parsedTotal,
            hadNegativeValue,
            isSynthetic
        )
    }

    private static func isDuplicate(
        usage: UsageDedupKey,
        cumulativeTotal: RawUsage?,
        lineNumber: Int,
        prior: UsageDedupState?
    ) -> Bool {
        guard let prior, prior.usage == usage else { return false }
        if let cumulativeTotal, let priorTotal = prior.cumulativeTotal {
            return cumulativeTotal == priorTotal
        }
        guard cumulativeTotal == nil, prior.cumulativeTotal == nil else {
            return false
        }
        // Legacy records may omit total_token_usage. Limit the fallback
        // heuristic to the observed duplicate-render window so a later,
        // legitimately identical completion is not dropped.
        return lineNumber > prior.lineNumber && lineNumber - prior.lineNumber <= 12
    }

    static func replayPreflight(fileURL: URL) throws -> ReplayPreflight {
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        return replayPreflight(lineTexts: text.split(whereSeparator: \.isNewline))
    }

    private static func replayPreflight(in lines: [JSONLLineRecord]) -> ReplayPreflight {
        replayPreflight(lineTexts: lines.lazy.map(\.text))
    }

    private static func replayPreflight<Lines: Sequence>(
        lineTexts: Lines
    ) -> ReplayPreflight where Lines.Element: StringProtocol {
        var strictOwner: Bool?
        for lineText in lineTexts {
            if strictOwner == nil {
                guard lineText.contains("session_meta"),
                      let data = String(lineText).data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      object["type"] as? String == "session_meta" else {
                    continue
                }
                let payload = object["payload"] as? [String: Any] ?? [:]
                strictOwner = isStrictSubagentOwner(payload)
                if strictOwner == false {
                    return ReplayPreflight(isStrictOwner: false, hasUnlockMarker: false)
                }
                continue
            }

            guard lineText.contains("inter_agent_communication_metadata"),
                  let data = String(lineText).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] as? String == "inter_agent_communication_metadata",
                  let payload = object["payload"] as? [String: Any],
                  payload["trigger_turn"] as? Bool == true else {
                continue
            }
            return ReplayPreflight(isStrictOwner: true, hasUnlockMarker: true)
        }
        return ReplayPreflight(
            isStrictOwner: strictOwner == true,
            hasUnlockMarker: false
        )
    }

    private static func isStrictSubagentOwner(_ payload: [String: Any]) -> Bool {
        guard payload["thread_source"] as? String == "subagent",
              let source = payload["source"] as? [String: Any],
              let subagent = source["subagent"] as? [String: Any],
              subagent["thread_spawn"] is [String: Any],
              let parentSessionID = payload["forked_from_id"] as? String else {
            return false
        }
        return !parentSessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func parseRawUsage(_ usage: [String: Any]) -> RawUsage? {
        guard let input = usage["input_tokens"] as? Int,
              let cacheRead = usage["cached_input_tokens"] as? Int,
              let output = usage["output_tokens"] as? Int else {
            return nil
        }
        return RawUsage(
            input: input,
            cacheRead: cacheRead,
            cacheWrite: usage["cache_write_input_tokens"] as? Int ?? 0,
            output: output,
            reasoning: usage["reasoning_output_tokens"] as? Int ?? 0,
            total: usage["total_tokens"] as? Int
        )
    }

    private static func didReset(current: RawUsage, previous: RawUsage) -> Bool {
        // Subtracting a negative cumulative counter from a large positive
        // counter can overflow Int. A negative counter is malformed anyway,
        // so treat that boundary as a reset and let the normal clamp path
        // sanitize the current record.
        if current.hasNegativeComponent || previous.hasNegativeComponent {
            return true
        }
        if let currentTotal = current.total, let previousTotal = previous.total {
            return currentTotal < previousTotal
        }
        return current.input < previous.input
            || current.cacheRead < previous.cacheRead
            || current.cacheWrite < previous.cacheWrite
            || current.output < previous.output
            || current.reasoning < previous.reasoning
    }

    private static func reportedTotalIncludesSeparateReasoning(
        total: Int?,
        input: Int,
        output: Int,
        reasoning: Int
    ) -> Bool {
        guard reasoning > 0, let total else { return false }
        let (inputAndOutput, overflowed) = input.addingReportingOverflow(output)
        guard !overflowed else { return false }
        let (legacyTotal, reasoningOverflowed) = inputAndOutput.addingReportingOverflow(reasoning)
        return !reasoningOverflowed && total == legacyTotal
    }

    public static func sessionContext(fileURL: URL) -> (sessionID: String?, projectPath: String?) {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return (nil, nil)
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 64 * 1024),
              let text = String(data: data, encoding: .utf8) else {
            return (nil, nil)
        }
        for line in text.split(separator: "\n", maxSplits: 40, omittingEmptySubsequences: false).prefix(40) {
            guard let data = String(line).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = object["type"] as? String,
                  type == "session_meta" else {
                continue
            }
            let payload = object["payload"] as? [String: Any]
            return (payload?["id"] as? String, payload?["cwd"] as? String)
        }
        return (nil, nil)
    }

    public static func extractUserPrompts(fileURL: URL) throws -> [PromptRecord] {
        try parse(fileURL: fileURL).prompts
    }

    private static func extractUserPrompt(
        object: [String: Any],
        sourcePath: String,
        identityPath: String,
        lineNumber: Int,
        fileURL: URL,
        sessionID: String?,
        projectPath: String?
    ) -> PromptRecord? {
        guard let type = object["type"] as? String, type == "response_item" else {
            return nil
        }
        guard let payload = object["payload"] as? [String: Any],
              let payloadType = payload["type"] as? String,
              payloadType == "message",
              let role = payload["role"] as? String,
              role == "user" else {
            return nil
        }

        let content = PromptExtraction.strings(fromContent: payload["content"])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !PromptExtraction.isSystemReminder($0) }
            .joined(separator: "\n\n")

        guard !content.isEmpty else {
            return nil
        }

        let normalizedProjectName = projectPath
            .map { URL(fileURLWithPath: $0).lastPathComponent }
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? "unknown"
        let timestamp = parseTimestamp(object["timestamp"] as? String) ?? .distantPast
        let contentHash = PromptExtraction.hash(content)

        return PromptRecord(
            id: "\(identityPath)#prompt#\(lineNumber)#\(contentHash)",
            eventId: nil,
            agent: .codex,
            projectName: normalizedProjectName,
            sessionId: sessionID ?? fileURL.deletingPathExtension().lastPathComponent,
            timestamp: timestamp,
            content: content,
            contentHash: contentHash,
            sourcePath: sourcePath
        )
    }

    private static func stableIdentityPath(
        for fileURL: URL,
        canonicalActiveRootPath: String?
    ) -> String {
        let archiveURL = fileURL.deletingLastPathComponent()
        guard canonicalActiveRootPath != nil || archiveURL.lastPathComponent == "archived_sessions" else {
            return fileURL.path
        }

        let filename = fileURL.lastPathComponent
        let dateStart = filename.index(filename.startIndex, offsetBy: "rollout-".count, limitedBy: filename.endIndex)
        guard filename.hasPrefix("rollout-"),
              let dateStart,
              let dateEnd = filename.index(dateStart, offsetBy: 10, limitedBy: filename.endIndex) else {
            return fileURL.path
        }
        let parts = filename[dateStart..<dateEnd].split(separator: "-")
        guard parts.count == 3,
              parts[0].count == 4,
              parts[1].count == 2,
              parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) else {
            return fileURL.path
        }

        let activeRootURL = canonicalActiveRootPath.map {
            URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL
        } ?? archiveURL
            .deletingLastPathComponent()
            .appendingPathComponent("sessions", isDirectory: true)

        return activeRootURL
            .appendingPathComponent(String(parts[0]), isDirectory: true)
            .appendingPathComponent(String(parts[1]), isDirectory: true)
            .appendingPathComponent(String(parts[2]), isDirectory: true)
            .appendingPathComponent(filename)
            .path
    }

    /// `token_count` may be logged AFTER the response's tool results. Those
    /// results dispatch the NEXT response; they must not replace the completed
    /// response's start. New rollouts record usage at response completion, while
    /// older rollouts can be bounded by emitted tool calls before tool return.
    private struct GenerationTimingState {
        private var startMs: Int64?
        private var needsModelOutput = false
        private var lastModelOutputMs: Int64?
        private var lastToolCallMs: Int64?
        private var completed: (start: Int64?, end: Int64, usage: RawUsage?)?

        mutating func observe(_ object: [String: Any]) {
            guard let type = object["type"] as? String,
                  let payload = object["payload"] as? [String: Any],
                  let timestamp = parseTimestamp(object["timestamp"] as? String) else { return }
            let ms = timestamp.tokenBarMillisecondsSince1970
            let itemType = payload["type"] as? String
            if type == "token_usage_record" {
                if completed == nil {
                    completed = (
                        needsModelOutput && lastModelOutputMs == nil ? nil : startMs,
                        ms,
                        (payload["usage"] as? [String: Any]).flatMap(parseRawUsage)
                    )
                    startMs = nil
                    lastModelOutputMs = nil
                    lastToolCallMs = nil
                }
            } else if (type == "response_item" && itemType == "message" && payload["role"] as? String == "user")
                || (type == "event_msg" && ["task_started", "turn_started", "user_message"].contains(itemType ?? "")) {
                startMs = ms
                needsModelOutput = false
                lastModelOutputMs = nil
                lastToolCallMs = nil
                completed = nil
            } else if type == "response_item", let itemType {
                if itemType.hasSuffix("_output") {
                    if completed == nil, let end = lastToolCallMs {
                        completed = (startMs, end, nil)
                    }
                    startMs = ms
                    needsModelOutput = true
                    lastModelOutputMs = nil
                    lastToolCallMs = nil
                } else if itemType == "reasoning" || itemType.hasSuffix("_call")
                    || (itemType == "message" && payload["role"] as? String == "assistant") {
                    lastModelOutputMs = ms
                    if itemType.hasSuffix("_call") { lastToolCallMs = ms }
                }
            }
        }

        mutating func consume(endMs: Int64, usage: RawUsage?) -> (start: Int64, end: Int64)? {
            if let response = completed {
                completed = nil
                if let recordedUsage = response.usage, recordedUsage != usage { return nil }
                guard let start = response.start, start < response.end else { return nil }
                return (start, response.end)
            }
            // A tool return alone cannot tell us whether a delayed count is
            // for the previous response. Require evidence of the next response.
            guard !needsModelOutput || lastModelOutputMs != nil else { return nil }
            let start = startMs
            startMs = nil
            lastModelOutputMs = nil
            lastToolCallMs = nil
            guard let start, start < endMs else { return nil }
            return (start, endMs)
        }
    }

    static func parseTimestamp(_ value: String?) -> Date? {
        timestampParser.parse(value)
    }
}
