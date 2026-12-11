import Foundation
import Testing
@testable import TokenBarCore

/// Regression tests for `RecursiveFSEventsWatcher`'s debounced `onChange`.
///
/// The debounce used to restart its timer on every FSEvents callback, so any
/// watched root with sustained sub-debounce write cadence (an IDE flushing
/// cache/log files every second, for example) starved `onChange` forever and
/// silently froze all event-driven refreshes. The debounce must fire even
/// while events keep arriving.
@MainActor
struct FileWatcherDebounceTests {
    final class HitCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var hits = 0
        var count: Int {
            lock.lock(); defer { lock.unlock() }
            return hits
        }
        func increment() {
            lock.lock(); hits += 1; lock.unlock()
        }
    }

    /// Writes a file more often than the debounce window and expects
    /// `onChange` to still fire repeatedly.
    @Test
    func sustainedSubDebounceEventsStillFireOnChange() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("watcher-debounce-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("session.jsonl")
        try Data("seed\n".utf8).write(to: file)

        let counter = HitCounter()
        let watcher = RecursiveFSEventsWatcher(
            paths: [dir.path],
            debounceNanoseconds: 250_000_000,
            streamLatency: 0.05,
            missingRootPollNanoseconds: 10_000_000_000,
            changePollNanoseconds: 60_000_000_000
        ) {
            counter.increment()
        }
        try await watcher.start()
        defer { Task { await watcher.stop() } }

        // 10 writes at 150ms cadence: every write lands inside the 250ms
        // debounce window, the exact cadence that starved the old debounce.
        for i in 0..<10 {
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("line \(i)\n".utf8))
            try handle.close()
            try await Task.sleep(for: .milliseconds(150))
        }

        // Give the final debounce window time to fire, bounded so the test
        // can never hang: the old code stays at 0 here and fails.
        let deadline = Date().addingTimeInterval(5)
        while counter.count < 2 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(counter.count >= 2, "onChange fired \(counter.count)× under sustained sub-debounce writes; debounce starved")
    }
}
