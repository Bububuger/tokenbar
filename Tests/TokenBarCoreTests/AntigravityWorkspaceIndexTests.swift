import Foundation
import GRDB
import Testing
@testable import TokenBarCore

struct AntigravityWorkspaceIndexTests {
    @Test
    func joinsOnlySameRootAndDecodesFileURIsOnce() async throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let main = base.appendingPathComponent("antigravity")
        let cli = base.appendingPathComponent("antigravity-cli")
        let mainFile = try transcript(root: main, session: "same-id")
        let cliFile = try transcript(root: cli, session: "same-id")
        let unmatched = try transcript(root: main, session: "cli-only")
        try summaries(root: main, entries: [("same-id", "[\"file:///projects/a%20space%252Fname\"]")])
        try summaries(root: cli, entries: [
            ("same-id", "[\"file:///projects/cli\"]"),
            ("cli-only", "[\"file:///projects/not-main\"]"),
        ])

        let source = AntigravityUsageEventSource(roots: [main.path, cli.path])
        let result = try await source.loadEvents(since: [:], referenceDate: Date(), calendar: .current)
        let events = Dictionary(uniqueKeysWithValues: result.events.map { ($0.sourcePath, $0) })
        #expect(events[mainFile.path]?.projectPath == "/projects/a space%2Fname")
        #expect(events[mainFile.path]?.projectName == "a space%2Fname")
        #expect(events[cliFile.path]?.projectPath == "/projects/cli")
        #expect(events[unmatched.path]?.projectPath == nil)
        #expect(events[unmatched.path]?.projectName == "antigravity")
    }

    @Test
    func ambiguousMissingOrNonlocalWorkspacesRemainUnknown() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let entries: [(String, String)] = [
            ("multi", "[\"file:///projects/a\",\"file:///projects/b\"]"),
            ("empty", ""),
            ("bad-json", "not-json"),
            ("remote", "[\"file://other-host/projects/a\"]"),
            ("relative", "[\"projects/a\"]"),
            ("partial", "[\"file:///projects/a\",\"https://example.test/a\"]"),
            ("relative-file", "[\"file:projects/a\"]"),
            ("encoded-relative", "[\"file:%2Fprojects/a\"]"),
            ("malformed-percent", "[\"file:///projects/bad%zz\"]"),
            ("truncated-percent", "[\"file:///projects/bad%\"]"),
            ("nul", "[\"file:///projects/a%00b\"]"),
            ("query", "[\"file:///projects/a?workspace=b\"]"),
            ("fragment", "[\"file:///projects/a#b\"]"),
            ("credentials", "[\"file://user@localhost/projects/a\"]"),
            ("duplicates", "[\"file:///projects/a\",\"file:///projects/a/./\"]"),
        ]
        let files = try entries.map { try transcript(root: base, session: $0.0) }
        try summaries(root: base, entries: entries)
        let index = AntigravityWorkspaceIndex(files: files)
        for file in files.dropLast() { #expect(index.workspacePath(for: file) == nil) }
        #expect(index.workspacePath(for: files.last!) == "/projects/a")
        #expect(index.warnings.isEmpty)
    }

    @Test
    func decodesEncodedSeparatorsOnceAndRejectsAmbiguousDuplicateRows() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let files = try ["encoded", "double-encoded", "conflicting", "invalid-duplicate"].map {
            try transcript(root: base, session: $0)
        }
        try summaries(root: base, entries: [
            ("encoded", "[\"file:///projects/a%2Fb\"]"),
            ("double-encoded", "[\"file:///projects/a%252Fb\"]"),
            ("conflicting", "[\"file:///projects/a\"]"),
            ("conflicting", "[\"file:///projects/b\"]"),
            ("invalid-duplicate", ""),
            ("invalid-duplicate", "[\"file:///projects/a\"]"),
        ])
        let index = AntigravityWorkspaceIndex(files: files)
        #expect(index.workspacePath(for: files[0]) == "/projects/a/b")
        #expect(index.workspacePath(for: files[1]) == "/projects/a%2Fb")
        #expect(index.workspacePath(for: files[2]) == nil)
        #expect(index.workspacePath(for: files[3]) == nil)
    }

    @Test
    func explicitRowWorkspaceWinsAndScopedReplayPreservesUsage() async throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("antigravity")
        let file = try transcript(root: root, session: "session")
        let source = AntigravityUsageEventSource(roots: [root.path])
        let now = Date()
        let first = try await source.loadEvents(since: [:], referenceDate: now, calendar: .current)
        let original = try #require(first.events.first)
        let seeded = UsageEvent(
            id: original.id, agent: original.agent, projectPath: nil, projectName: original.projectName,
            sessionId: original.sessionId, timestamp: original.timestamp, inputTokens: original.inputTokens,
            outputTokens: original.outputTokens, cacheReadTokens: original.cacheReadTokens,
            cacheCreationTokens: original.cacheCreationTokens, reasoningTokens: nil, actualCostUSD: 0.125,
            sourcePath: original.sourcePath, parser: original.parser, confidence: 1,
            generationStartMs: 1000, generationEndMs: 2000
        )
        let db = try UsageDatabase(url: base.appendingPathComponent("usage.sqlite"))
        let repository = UsageRepository(database: db)
        let store = UsageStore(repository: repository)
        _ = await store.applyCheckpoint(
            trigger: "first", startedAt: now, endedAt: now, events: [seeded], prompts: [],
            nextWatermarks: first.nextWatermarks, warnings: [], referenceDate: now, calendar: .current,
            lastRebuildError: nil
        )
        let before = try repository.allEvents()
        try summaries(root: root, entries: [("session", "[\"file:///projects/from-summary\"]")])
        let incremental = try await source.loadEvents(
            since: await store.watermarks(), referenceDate: now, calendar: .current
        )
        #expect(incremental.events.isEmpty)
        try await store.reparseSource(file.path)
        let replay = try await source.loadEvents(
            since: await store.watermarks(), referenceDate: now, calendar: .current
        )
        _ = await store.applyCheckpoint(
            trigger: "reparse-antigravity", startedAt: now, endedAt: now, events: replay.events, prompts: [],
            nextWatermarks: replay.nextWatermarks, warnings: [], referenceDate: now, calendar: .current,
            lastRebuildError: nil
        )
        let after = try repository.allEvents()
        #expect(after.map(\.id) == before.map(\.id))
        #expect(after.map(\.timestamp) == before.map(\.timestamp))
        #expect(after.map(\.inputTokens) == before.map(\.inputTokens))
        #expect(after.map(\.outputTokens) == before.map(\.outputTokens))
        #expect(after.map(\.cacheReadTokens) == before.map(\.cacheReadTokens))
        #expect(after.map(\.cacheCreationTokens) == before.map(\.cacheCreationTokens))
        #expect(after.map(\.actualCostUSD) == before.map(\.actualCostUSD))
        #expect(after.map(\.generationStartMs) == before.map(\.generationStartMs))
        #expect(after.map(\.generationEndMs) == before.map(\.generationEndMs))
        #expect(after.first?.projectPath == "/projects/from-summary")
        #expect(after.first?.projectName == "from-summary")
        try FileManager.default.removeItem(at: root.appendingPathComponent("conversation_summaries.db"))
        let missingMetadata = try await source.loadEvents(since: [:], referenceDate: now, calendar: .current)
        _ = await store.applyCheckpoint(
            trigger: "metadata-missing", startedAt: now, endedAt: now, events: missingMetadata.events, prompts: [],
            warnings: [], referenceDate: now, calendar: .current, lastRebuildError: nil
        )
        #expect(try repository.allEvents() == after)

        let row = JSONLLineRecord(text: #"{"id":"row","input_tokens":3,"cwd":"/projects/explicit/./"}"#,
                                  lineNumber: 1, startOffset: 0, endOffset: 0)
        let parsed = AntigravityUsageParser.parse(lines: [row], fileURL: file, workspacePath: "/projects/summary")
        #expect(parsed.events.first?.projectPath == "/projects/explicit")
    }

    @Test
    func unreadableMetadataWarnsWithoutDroppingUsage() async throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        _ = try transcript(root: base, session: "session")
        try Data("not a database".utf8).write(to: base.appendingPathComponent("conversation_summaries.db"))
        let result = try await AntigravityUsageEventSource(roots: [base.path])
            .loadEvents(since: [:], referenceDate: Date(), calendar: .current)
        #expect(result.events.first?.inputTokens == 11)
        #expect(result.events.first?.projectPath == nil)
        #expect(result.warnings.contains { $0.message.hasPrefix("workspace metadata unavailable:") && $0.sourceName == "Antigravity" })
    }

    @Test(arguments: ["directory", "encoding", "json"])
    func unreadableHistoryFailsClosedWithoutDroppingUsage(failure: String) async throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        _ = try transcript(root: base, session: "session")
        try summaries(root: base, entries: [("session", "[\"file:///projects/unproven\"]")])
        let history = base.appendingPathComponent("history.jsonl")
        switch failure {
        case "encoding":
            try Data([0xff]).write(to: history)
        case "json":
            try Data("{invalid".utf8).write(to: history)
        default:
            try FileManager.default.createDirectory(at: history, withIntermediateDirectories: false)
        }
        let result = try await AntigravityUsageEventSource(roots: [base.path])
            .loadEvents(since: [:], referenceDate: Date(), calendar: .current)
        #expect(result.events.first?.projectPath == nil)
        #expect(result.events.first?.inputTokens == 11)
        #expect(result.warnings.contains { $0.message.hasPrefix("workspace metadata unavailable:") })
    }

    @Test
    func historicalWorkspaceConflictsRemainUnknownWithoutGuessingSwitchTimes() async throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let files = try ["changed", "history-disagrees", "stable"].map { try transcript(root: base, session: $0) }
        try summaries(root: base, entries: [
            ("changed", "[\"file:///projects/current\"]"),
            ("history-disagrees", "[\"file:///projects/current\"]"),
            ("stable", "[\"file:///projects/stable\"]"),
        ])
        let history = """
        {"timestamp":1000,"conversationId":"changed","workspace":"/projects/current"}
        {"timestamp":2000,"conversationId":"changed","workspace":"/projects/previous"}
        {"timestamp":2000,"conversationId":"history-disagrees","workspace":"/projects/previous"}
        {"timestamp":3000,"conversationId":"stable","workspace":"/projects/stable"}
        {"timestamp":4000,"workspace":"/projects/unjoined"}
        """
        try history.write(to: base.appendingPathComponent("history.jsonl"), atomically: true, encoding: .utf8)
        let index = AntigravityWorkspaceIndex(files: files)
        #expect(index.workspacePath(for: files[0]) == nil)
        #expect(index.workspacePath(for: files[1]) == nil)
        #expect(index.workspacePath(for: files[2]) == "/projects/stable")
        #expect(index.warnings.first?.message.contains("2 conversations") == true)
    }

    @Test
    func duplicateIDCannotOverwriteAnotherAgentsMetadata() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let repository = try UsageRepository(databaseURL: base.appendingPathComponent("usage.sqlite"))
        let original = UsageEvent(
            id: "collision", agent: .codex, projectPath: "/projects/original", projectName: "original",
            sessionId: "codex-session", timestamp: Date(timeIntervalSince1970: 100), inputTokens: 7,
            outputTokens: 3, cacheReadTokens: 0, cacheCreationTokens: 0, reasoningTokens: nil,
            actualCostUSD: 0.25, sourcePath: "/codex", parser: .codex, confidence: 1
        )
        let conflicting = UsageEvent(
            id: original.id, agent: .antigravity, projectPath: "/projects/wrong", projectName: "wrong",
            sessionId: "antigravity-session", timestamp: Date(), inputTokens: 99,
            outputTokens: 99, cacheReadTokens: 0, cacheCreationTokens: 0, reasoningTokens: nil,
            modelName: "wrong-model", sourcePath: "/antigravity", parser: .antigravity, confidence: 1
        )
        let now = Date()
        _ = try repository.insertCheckpoint(
            trigger: "seed", startedAt: now, endedAt: now, events: [original], prompts: [],
            nextWatermarks: [], warnings: [], error: nil
        )
        _ = try repository.insertCheckpoint(
            trigger: "replay", startedAt: now, endedAt: now, events: [conflicting], prompts: [],
            nextWatermarks: [], warnings: [], error: nil
        )
        #expect(try repository.allEvents() == [original])
    }

    @Test
    func codexReplayCannotEnrichAnAntigravityIDCollision() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let repository = try UsageRepository(databaseURL: base.appendingPathComponent("usage.sqlite"))
        let original = UsageEvent(
            id: "collision", agent: .antigravity, projectPath: "/projects/original", projectName: "original",
            sessionId: "session", timestamp: Date(timeIntervalSince1970: 100), inputTokens: 7,
            outputTokens: 3, cacheReadTokens: 0, cacheCreationTokens: 0, reasoningTokens: nil,
            actualCostUSD: 0.25, sourcePath: "/antigravity", parser: .antigravity, confidence: 1
        )
        let replay = UsageEvent(
            id: original.id, agent: .codex, projectPath: "/projects/wrong", projectName: "wrong",
            sessionId: "wrong", timestamp: Date(), inputTokens: 99, outputTokens: 3,
            cacheReadTokens: 0, cacheCreationTokens: 0, reasoningTokens: nil,
            modelName: "wrong-model", sourcePath: "/codex", parser: .codex, confidence: 1,
            generationStartMs: 1000, generationEndMs: 2000
        )
        let now = Date()
        for event in [original, replay] {
            _ = try repository.insertCheckpoint(
                trigger: "replay", startedAt: now, endedAt: now, events: [event], prompts: [],
                nextWatermarks: [], warnings: [], error: nil
            )
        }
        #expect(try repository.allEvents() == [original])
    }

    @Test
    func scopedAttributionReplayChangesOnlyProjectMetadata() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let repository = try UsageRepository(databaseURL: base.appendingPathComponent("usage.sqlite"))
        let date = Date(timeIntervalSince1970: 100)
        func event(path: String?, model: String?, start: Int64?, end: Int64?) -> UsageEvent {
            UsageEvent(
                id: "stable", agent: .antigravity, projectPath: path, projectName: path == nil ? "antigravity" : "resolved",
                sessionId: "session", timestamp: date, inputTokens: 7, outputTokens: 3,
                cacheReadTokens: 2, cacheCreationTokens: 1, reasoningTokens: nil,
                modelName: model, actualCostUSD: 0.25, sourcePath: "/antigravity", parser: .antigravity,
                confidence: 1, generationStartMs: start, generationEndMs: end
            )
        }
        let original = event(path: nil, model: nil, start: nil, end: nil)
        let replay = event(path: "/projects/resolved", model: "new-model", start: 1000, end: 2000)
        for item in [original, replay] {
            let checkpoint = try repository.insertCheckpoint(
                trigger: "attribution", startedAt: date, endedAt: date, events: [item], prompts: [],
                nextWatermarks: [], warnings: [], error: nil
            )
            #expect(checkpoint.eventsAdded == (item.projectPath == nil ? 1 : 0))
        }
        #expect(try repository.allEvents() == [event(path: "/projects/resolved", model: nil, start: nil, end: nil)])
    }

    @Test(arguments: ["relative/workspace", "~/workspace", "/projects/a\u{0}b"])
    func invalidHistoryPathsFailClosed(path: String) async throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        _ = try transcript(root: base, session: "session")
        try summaries(root: base, entries: [("session", "[\"file:///projects/unproven\"]")])
        let data = try JSONSerialization.data(withJSONObject: ["conversationId": "session", "workspace": path])
        try data.write(to: base.appendingPathComponent("history.jsonl"))
        let result = try await AntigravityUsageEventSource(roots: [base.path])
            .loadEvents(since: [:], referenceDate: Date(), calendar: .current)
        #expect(result.events.first?.projectPath == nil)
        #expect(result.events.first?.inputTokens == 11)
        #expect(result.warnings.contains { $0.message.hasPrefix("workspace metadata unavailable:") })
    }

    @Test
    func readsCheckpointedWALWithoutCreatingSourceSidecars() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let file = try transcript(root: base, session: "session")
        let databaseURL = base.appendingPathComponent("conversation_summaries.db")
        let writerURL = base.appendingPathComponent("writer.db")
        let queue = try DatabaseQueue(path: writerURL.path)
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA journal_mode=WAL")
            try db.execute(sql: "CREATE TABLE conversation_summaries (conversation_id TEXT, workspace_uris TEXT)")
            try db.execute(sql: "INSERT INTO conversation_summaries VALUES (?, ?)",
                           arguments: ["session", "[\"file:///projects/checkpointed\"]"])
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
        try queue.close()
        try FileManager.default.copyItem(at: writerURL, to: databaseURL)
        let original = try Data(contentsOf: databaseURL)
        #expect(Array(original[18...19]) == [2, 2])
        for suffix in ["-wal", "-shm", "-journal"] {
            #expect(!FileManager.default.fileExists(atPath: databaseURL.path + suffix))
        }

        let index = AntigravityWorkspaceIndex(files: [file])

        #expect(index.workspacePath(for: file) == "/projects/checkpointed")
        #expect(index.warnings.isEmpty)
        #expect(try Data(contentsOf: databaseURL) == original)
        for suffix in ["-wal", "-shm", "-journal"] {
            #expect(!FileManager.default.fileExists(atPath: databaseURL.path + suffix))
        }
    }

    @Test
    func readsCommittedWALMetadataAndCanonicalizesWorkspaceSymlinks() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let file = try transcript(root: base, session: "session")
        let workspace = base.appendingPathComponent("workspace")
        let alias = base.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: workspace)
        let queue = try DatabaseQueue(path: base.appendingPathComponent("conversation_summaries.db").path)
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0")
            try db.execute(sql: "CREATE TABLE conversation_summaries (conversation_id TEXT, workspace_uris TEXT)")
            let uris = String(decoding: try JSONEncoder().encode([alias.absoluteString, workspace.absoluteString]), as: UTF8.self)
            try db.execute(sql: "INSERT INTO conversation_summaries VALUES (?, ?)", arguments: ["session", uris])
        }
        let databaseURL = base.appendingPathComponent("conversation_summaries.db")
        let original = try ["", "-wal", "-shm"].map { try Data(contentsOf: URL(fileURLWithPath: databaseURL.path + $0)) }
        let index = AntigravityWorkspaceIndex(files: [file])
        #expect(index.workspacePath(for: file) == workspace.resolvingSymlinksInPath().path)
        #expect(index.warnings.isEmpty)
        for (offset, suffix) in ["", "-wal", "-shm"].enumerated() {
            #expect(try Data(contentsOf: URL(fileURLWithPath: databaseURL.path + suffix)) == original[offset])
        }
        withExtendedLifetime(queue) {}
    }

    @Test
    func readsCommittedWALWithoutSHMAndIgnoresUncommittedWorkspace() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let file = try transcript(root: base, session: "session")
        let writerURL = base.appendingPathComponent("writer.db")
        let databaseURL = base.appendingPathComponent("conversation_summaries.db")
        let queue = try DatabaseQueue(path: writerURL.path)
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0")
            try db.execute(sql: "CREATE TABLE conversation_summaries (conversation_id TEXT, workspace_uris TEXT)")
            try db.execute(sql: "INSERT INTO conversation_summaries VALUES (?, ?)",
                           arguments: ["session", "[\"file:///projects/checkpointed\"]"])
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            try db.execute(sql: "UPDATE conversation_summaries SET workspace_uris = ?",
                           arguments: ["[\"file:///projects/committed\"]"])
            try db.execute(sql: "BEGIN IMMEDIATE")
            defer { try? db.execute(sql: "ROLLBACK") }
            try db.execute(sql: "UPDATE conversation_summaries SET workspace_uris = ?",
                           arguments: ["[\"file:///projects/uncommitted\"]"])
            for suffix in ["", "-wal"] {
                try FileManager.default.copyItem(atPath: writerURL.path + suffix, toPath: databaseURL.path + suffix)
            }
            let original = try ["", "-wal"].map { try Data(contentsOf: URL(fileURLWithPath: databaseURL.path + $0)) }

            let index = AntigravityWorkspaceIndex(files: [file])

            #expect(index.workspacePath(for: file) == "/projects/committed")
            #expect(index.warnings.isEmpty)
            for (offset, suffix) in ["", "-wal"].enumerated() {
                #expect(try Data(contentsOf: URL(fileURLWithPath: databaseURL.path + suffix)) == original[offset])
            }
            #expect(!FileManager.default.fileExists(atPath: databaseURL.path + "-shm"))
        }
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("antigravity-workspaces-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func transcript(root: URL, session: String) throws -> URL {
        let file = root.appendingPathComponent("brain/\(session)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((#"{"id":"turn","created_at":"2026-12-11T10:00:00Z","input_tokens":11,"output_tokens":7,"cache_read_tokens":5,"cache_write_tokens":2}"# + "\n").utf8).write(to: file)
        return file
    }

    private func summaries(root: URL, entries: [(String, String)]) throws {
        let queue = try DatabaseQueue(path: root.appendingPathComponent("conversation_summaries.db").path)
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE conversation_summaries (conversation_id TEXT, workspace_uris TEXT)")
            for (id, uris) in entries {
                try db.execute(sql: "INSERT INTO conversation_summaries VALUES (?, ?)", arguments: [id, uris])
            }
        }
    }
}
