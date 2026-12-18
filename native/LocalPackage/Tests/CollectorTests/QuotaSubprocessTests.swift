import Foundation
import Testing

@testable import Collector

// Ports of the subprocess-guard tests in agent_usage.rs (:2342-2405),
// including the two defects fixed in commit a804dd5: the reap shares the
// read's deadline, and a timeout is never folded into "ran and said no".

@Suite struct QuotaSubprocessTests {
    @Test func returnsStdoutWhenTheChildExitsCleanly() async {
        let out = await outputWithTimeout("/bin/echo", ["hello"], timeout: 5)
        guard case .success(.ok(let data)) = out else {
            Issue.record("expected ok, got \(out)")
            return
        }
        #expect(data == Data("hello\n".utf8))
    }

    @Test func separatesANonzeroExitFromATimeout() async {
        // Distinct from timedOut on purpose: the Keychain caller turns one
        // into "not configured" and the other into a surfaced error.
        let out = await outputWithTimeout("/usr/bin/false", [], timeout: 5)
        guard case .success(.failed) = out else {
            Issue.record("expected failed, got \(out)")
            return
        }
    }

    @Test func killsAChildThatOverruns() async {
        let started = Date()
        let out = await outputWithTimeout("/bin/sleep", ["30"], timeout: 0.2)
        guard case .success(.timedOut) = out else {
            Issue.record("expected timedOut, got \(out)")
            return
        }
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func doesNotWaitOutAChildThatClosesStdoutAndLingers() async {
        // The failure this guards: the read returns as soon as the pipe
        // closes, so an unbounded wait would block here for the child's full
        // lifetime and report success as if nothing were wrong.
        let started = Date()
        let out = await outputWithTimeout(
            "/bin/sh", ["-c", "echo hi; exec 1>&-; sleep 30"], timeout: 0.3)
        guard case .success(.timedOut) = out else {
            Issue.record("expected timedOut, got \(out)")
            return
        }
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func readsStdoutLargerThanThePipeBuffer() async {
        // Why stdout must be drained concurrently: past ~64KB the child blocks
        // writing until someone drains the pipe.
        let out = await outputWithTimeout(
            "/bin/sh", ["-c", "yes tokcat | head -c 200000"], timeout: 10)
        guard case .success(.ok(let data)) = out else {
            Issue.record("expected full stdout, got \(out)")
            return
        }
        #expect(data.count == 200_000)
    }

    @Test func errorsWhenTheBinaryIsMissing() async {
        let out = await outputWithTimeout("/nonexistent/tokcat-test-binary", [], timeout: 5)
        guard case .failure = out else {
            Issue.record("expected spawn failure, got \(out)")
            return
        }
    }

    @Test func cancellingTaskTerminatesSubprocessPromptly() async {
        let started = Date()
        let task = Task {
            await outputWithTimeout("/bin/sleep", ["30"], timeout: 30)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let out = await task.value
        guard case .success(.timedOut) = out else {
            Issue.record("expected timedOut on task cancel, got \(out)")
            return
        }
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test func runsConcurrentlyWithoutBlockingCooperativePool() async {
        let started = Date()
        let results = await withTaskGroup(of: Result<SubprocessOutcome, QuotaError>.self) { group in
            for i in 0..<4 {
                group.addTask {
                    await outputWithTimeout("/bin/sh", ["-c", "sleep 0.2; echo \(i)"], timeout: 5)
                }
            }
            var collected: [Result<SubprocessOutcome, QuotaError>] = []
            for await r in group { collected.append(r) }
            return collected
        }
        #expect(results.count == 4)
        for out in results {
            guard case .success(.ok) = out else {
                Issue.record("expected ok, got \(out)")
                continue
            }
        }
        // Four 0.2s sleeps run in parallel should finish well under 0.7s.
        #expect(Date().timeIntervalSince(started) < 0.75)
    }
}
