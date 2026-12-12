import Foundation
import GRDB
import Testing
@testable import TokenBarCore

struct WarpOpenGateTests {
    private enum OpenError: Error, Equatable { case original }

    @Test
    func fastOpenReturnsUsableDatabaseAndPreservesOriginalError() throws {
        let gate = WarpOpenGate(timeout: 1) { _, _ in
            let queue = try DatabaseQueue()
            try queue.write { db in try db.execute(sql: "CREATE TABLE sample (value INTEGER); INSERT INTO sample VALUES (42)") }
            return queue
        }
        let queue = try #require(try gate.openWithDeadline(path: "/fast", configuration: Configuration()))
        #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT value FROM sample") } == 42)
        let failing = WarpOpenGate(timeout: 1) { _, _ in throw OpenError.original }
        #expect(throws: OpenError.original) {
            _ = try failing.openWithDeadline(path: "/error", configuration: Configuration())
        }
        #expect(throws: OpenError.original) {
            _ = try failing.openWithDeadline(path: "/error", configuration: Configuration())
        }
    }

    @Test
    func timedOutConcurrentAndRepeatedCallersShareOnePendingOpen() throws {
        let probe = Probe()
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let gate = WarpOpenGate(timeout: 0.03) { _, _ in
            probe.recordOpen()
            release.wait()
            defer { finished.signal() }
            return try DatabaseQueue()
        }
        defer {
            release.signal()
            _ = finished.wait(timeout: .now() + 2)
        }
        let callers = DispatchGroup()
        for _ in 0..<8 {
            callers.enter()
            DispatchQueue(label: "WarpOpenGateTests.timeout-caller").async {
                defer { callers.leave() }
                do {
                    if try gate.openWithDeadline(path: "/pending", configuration: Configuration()) != nil {
                        probe.recordUnexpectedResult()
                    }
                } catch {
                    probe.recordUnexpectedResult()
                }
            }
        }
        #expect(callers.wait(timeout: .now() + 2) == .success)
        #expect(try gate.openWithDeadline(path: "/pending/../pending", configuration: Configuration()) == nil)
        #expect(probe.openCount == 1)
        #expect(probe.unexpectedResults == 0)
    }

    @Test
    func timeoutDoesNotPoisonOtherPathsAndLateCompletionAllowsRetry() throws {
        let probe = Probe()
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let gate = WarpOpenGate(timeout: 0.05) { path, _ in
            let count = probe.recordOpen()
            if path == "/slow", count == 1 {
                release.wait()
                defer { finished.signal() }
                return try DatabaseQueue()
            }
            return try DatabaseQueue()
        }
        #expect(try gate.openWithDeadline(path: "/slow", configuration: Configuration()) == nil)
        #expect(try gate.openWithDeadline(path: "/independent", configuration: Configuration()) != nil)
        #expect(probe.openCount == 2)
        release.signal()
        #expect(finished.wait(timeout: .now() + 2) == .success)
        // This caller either consumes the just-completed attempt or starts a
        // fresh one. Once it returns, the next caller must start another open.
        #expect(try gate.openWithDeadline(path: "/slow", configuration: Configuration()) != nil)
        let beforeRetry = probe.openCount
        #expect(try gate.openWithDeadline(path: "/slow", configuration: Configuration()) != nil)
        #expect(probe.openCount == beforeRetry + 1)
    }

    @Test
    func lateFailureIsDeliveredBeforeAnotherAttemptCanSucceed() throws {
        let probe = Probe()
        let release = DispatchSemaphore(value: 0)
        let gate = WarpOpenGate(timeout: 0.1) { _, _ in
            if probe.recordOpen() == 1 {
                release.wait()
                throw OpenError.original
            }
            return try DatabaseQueue()
        }
        #expect(try gate.openWithDeadline(path: "/late-error", configuration: Configuration()) == nil)
        release.signal()
        #expect(throws: OpenError.original) {
            _ = try gate.openWithDeadline(path: "/late-error", configuration: Configuration())
        }
        #expect(try gate.openWithDeadline(path: "/late-error", configuration: Configuration()) != nil)
        #expect(probe.openCount == 2)
    }

    @Test
    func concurrentWaitersAllReceiveTheSameOriginalError() throws {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let probe = Probe()
        let gate = WarpOpenGate(timeout: 1) { _, _ in
            probe.recordOpen()
            started.signal()
            release.wait()
            throw OpenError.original
        }
        let callers = DispatchGroup()
        for _ in 0..<4 {
            callers.enter()
            DispatchQueue(label: "WarpOpenGateTests.error-caller").async {
                defer { callers.leave() }
                do {
                    _ = try gate.openWithDeadline(path: "/shared-error", configuration: Configuration())
                    probe.recordUnexpectedResult()
                } catch OpenError.original {
                    // Expected: the original error is not converted to timeout.
                } catch {
                    probe.recordUnexpectedResult()
                }
            }
        }
        #expect(started.wait(timeout: .now() + 1) == .success)
        // Supply a release for every possible scheduling order. Callers that
        // arrive after completion may legitimately start a new single flight.
        for _ in 0..<4 { release.signal() }
        #expect(callers.wait(timeout: .now() + 2) == .success)
        #expect(probe.unexpectedResults == 0)
    }

    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var opens = 0
        private var unexpected = 0

        @discardableResult
        func recordOpen() -> Int {
            lock.lock(); defer { lock.unlock() }
            opens += 1
            return opens
        }

        func recordUnexpectedResult() {
            lock.lock(); defer { lock.unlock() }
            unexpected += 1
        }

        var openCount: Int {
            lock.lock(); defer { lock.unlock() }
            return opens
        }

        var unexpectedResults: Int {
            lock.lock(); defer { lock.unlock() }
            return unexpected
        }
    }
}
