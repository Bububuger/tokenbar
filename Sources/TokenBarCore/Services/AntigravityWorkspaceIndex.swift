import Foundation
import GRDB

/// Conversation summaries belong to their own Antigravity root. Never join a
/// conversation against a sibling installation's database or a sidecar name.
struct AntigravityWorkspaceIndex: Sendable {
    private var pathsByRoot: [String: [String: String]] = [:]
    private(set) var warnings: [UsageSourceWarning] = []

    init(files: [URL]) {
        let roots = Set(files.compactMap { Self.conversation(for: $0)?.root })
        for root in roots {
            let databaseURL = root.appendingPathComponent("conversation_summaries.db")
            guard FileManager.default.fileExists(atPath: databaseURL.path) else { continue }
            do {
                let fingerprint = try Self.metadataFingerprint(databaseURL)
                let snapshot = FileManager.default.temporaryDirectory
                    .appendingPathComponent("antigravity-metadata-\(UUID())", isDirectory: true)
                try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: snapshot) }
                let snapshotURL = snapshot.appendingPathComponent(databaseURL.lastPathComponent)
                // Never open the upstream database with SQLite: even a read-only
                // WAL connection may need to create coordination sidecars. Copy
                // the journal/WAL too; regenerate its SHM index only in our copy.
                for suffix in ["", "-wal", "-journal"] where fingerprint[databaseURL.path + suffix] != nil {
                    let destination = snapshotURL.path + suffix
                    try FileManager.default.copyItem(atPath: databaseURL.path + suffix, toPath: destination)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination)
                }
                guard try Self.metadataFingerprint(databaseURL) == fingerprint else {
                    throw Self.metadataChanged(databaseURL)
                }
                // Only the private copy is writable, allowing SQLite to recover
                // a checkpointed WAL header or read committed frames in its WAL.
                let queue = try DatabaseQueue(path: snapshotURL.path)
                var paths = try queue.read { db in
                    var paths: [String: String] = [:]
                    var ambiguous = Set<String>()
                    for row in try Row.fetchAll(db, sql: "SELECT conversation_id, workspace_uris FROM conversation_summaries") {
                        let id: String = row["conversation_id"]
                        let raw: String? = row["workspace_uris"]
                        guard let raw, let path = Self.uniqueWorkspace(raw) else {
                            ambiguous.insert(id)
                            continue
                        }
                        if let previous = paths[id], previous != path { ambiguous.insert(id) }
                        paths[id] = path
                    }
                    for id in ambiguous { paths.removeValue(forKey: id) }
                    return paths
                }
                try queue.close()
                let historyURL = root.appendingPathComponent("history.jsonl")
                if FileManager.default.fileExists(atPath: historyURL.path) {
                    let history = try String(contentsOf: historyURL, encoding: .utf8)
                    var conflicting = Set<String>()
                    var malformedHistory = false
                    history.enumerateLines { line, _ in
                        guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                        guard let data = line.data(using: .utf8),
                              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                            malformedHistory = true
                            return
                        }
                        guard let id = object["conversationId"] as? String else { return }
                        guard let rawPath = object["workspace"] as? String,
                              let observedPath = Self.canonicalPath(rawPath) else {
                            malformedHistory = true
                            return
                        }
                        guard let summaryPath = paths[id] else { return }
                        if summaryPath != observedPath { conflicting.insert(id) }
                    }
                    guard !malformedHistory else {
                        throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: historyURL.path])
                    }
                    for id in conflicting { paths.removeValue(forKey: id) }
                    if !conflicting.isEmpty {
                        warnings.append(UsageSourceWarning(
                            sourceName: "Antigravity",
                            sourcePath: historyURL.path,
                            lineNumber: nil,
                            message: "workspace attribution unresolved: \(conflicting.count) conversations have conflicting historical workspaces"
                        ))
                    }
                }
                guard try Self.metadataFingerprint(databaseURL) == fingerprint else {
                    throw Self.metadataChanged(databaseURL)
                }
                pathsByRoot[root.path] = paths
            } catch {
                warnings.append(UsageSourceWarning(
                    sourceName: "Antigravity",
                    sourcePath: databaseURL.path,
                    lineNumber: nil,
                    message: "workspace metadata unavailable: \(error.localizedDescription)"
                ))
            }
        }
    }

    private static func metadataFingerprint(_ databaseURL: URL) throws -> [String: FileFingerprint] {
        let paths = ["", "-wal", "-shm", "-journal"].map { databaseURL.path + $0 }
            + [databaseURL.deletingLastPathComponent().appendingPathComponent("history.jsonl").path]
        var result: [String: FileFingerprint] = [:]
        for path in paths {
            do {
                result[path] = try JSONLIncrementalReader.fingerprint(at: path)
            } catch {
                let error = error as NSError
                guard path != databaseURL.path, error.domain == NSCocoaErrorDomain,
                      [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) else { throw error }
            }
        }
        return result
    }

    private static func metadataChanged(_ databaseURL: URL) -> CocoaError {
        CocoaError(.fileReadUnknown, userInfo: [
            NSFilePathErrorKey: databaseURL.path,
            NSLocalizedDescriptionKey: "workspace metadata changed during read"
        ])
    }

    func workspacePath(for fileURL: URL) -> String? {
        guard let conversation = Self.conversation(for: fileURL) else { return nil }
        return pathsByRoot[conversation.root.path]?[conversation.id]
    }

    private static func conversation(for fileURL: URL) -> (root: URL, id: String)? {
        let logs = fileURL.deletingLastPathComponent()
        let generated = logs.deletingLastPathComponent()
        let session = generated.deletingLastPathComponent()
        let brain = session.deletingLastPathComponent()
        guard fileURL.lastPathComponent.lowercased() == "transcript.jsonl",
              logs.lastPathComponent == "logs",
              generated.lastPathComponent == ".system_generated",
              brain.lastPathComponent == "brain" else { return nil }
        return (brain.deletingLastPathComponent().standardizedFileURL, session.lastPathComponent)
    }

    private static func uniqueWorkspace(_ raw: String) -> String? {
        guard let data = raw.data(using: .utf8),
              let uris = try? JSONDecoder().decode([String].self, from: data),
              !uris.isEmpty else { return nil }
        var paths = Set<String>()
        for uri in uris {
            guard let url = URL(string: uri, encodingInvalidCharacters: false), url.isFileURL,
                  url.host == nil || url.host == "" || url.host == "localhost",
                  url.user == nil, url.password == nil, url.port == nil,
                  url.query == nil, url.fragment == nil,
                  url.path(percentEncoded: true).hasPrefix("/"),
                  let path = canonicalPath(url.path(percentEncoded: false)) else { return nil }
            paths.insert(path)
        }
        return paths.count == 1 ? paths.first : nil
    }

    static func canonicalPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
}
