import DataSource
import Foundation
import Testing

@testable import Model

// Refresh state machine of QuotaStore: which calls are allowed to be dropped
// while a fetch is in flight, and which are not.
//
// The distinction matters because an in-flight fetch reads its credentials
// before it finishes. A user who hits Refresh after fixing an expired Claude
// token (#55) would otherwise be answered by a fetch that had already read the
// broken credential, stranding the error until the 30-minute tick.

/// Sequences provider calls without sleeping: each `runProviders` invocation
/// records itself and hands control back through a payload the test supplies,
/// so the drain loop is exercised deterministically.
@MainActor
private final class ProviderProbe {
    private(set) var calls = 0
    private(set) var includeCursorArgs: [Bool] = []
    /// Runs on the Nth provider call, before it returns — the seam used to
    /// simulate a button press or toggle landing mid-fetch.
    var onCall: ((Int) -> Void)?
    /// Optional agent snapshots returned on the Nth call.
    var agentsForCall: ((Int, Bool) -> [AgentUsageSnapshot])?

    func payload(includeCursor: Bool) -> AgentUsagePayload {
        calls += 1
        includeCursorArgs.append(includeCursor)
        onCall?(calls)
        let agents = agentsForCall?(calls, includeCursor) ?? []
        return AgentUsagePayload(
            generatedAt: "2026-01-01T00:00:0\(min(calls, 9)).000Z", agents: agents)
    }
}

/// Pumps the main-actor run loop until `condition` holds, without wall-clock
/// waits. Bounded so a regression fails the test instead of hanging CI.
@MainActor
private func settle(
    until condition: () -> Bool, _ label: String,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    for _ in 0..<10_000 {
        if condition() { return }
        await Task.yield()
    }
    Issue.record("timed out waiting for \(label)", sourceLocation: sourceLocation)
}

@Suite @MainActor struct QuotaStoreRefreshTests {
    /// The pre-existing contract: automatic callers must not stack fetches.
    @Test func refreshIsDroppedWhileAFetchIsInFlight() async {
        let probe = ProviderProbe()
        let store = QuotaStore()
        store.runProviders = { includeCursor in
            await probe.payload(includeCursor: includeCursor)
        }

        probe.onCall = { call in
            // A second automatic refresh arriving mid-fetch is discarded.
            if call == 1 { store.refresh() }
        }
        store.refresh()

        await settle(until: { !store.isRefreshing }, "refresh to finish")
        #expect(probe.calls == 1)
        #expect(probe.includeCursorArgs == [false])
        #expect(store.pendingUserRefresh == false)
    }

    /// The fix: an explicit press mid-fetch is queued, not dropped, and the
    /// store runs the providers a second time to answer it.
    @Test func refreshNowMidFetchRunsTheProvidersAgain() async {
        let probe = ProviderProbe()
        let store = QuotaStore()
        store.runProviders = { includeCursor in
            await probe.payload(includeCursor: includeCursor)
        }

        probe.onCall = { call in
            if call == 1 {
                store.refreshNow()
                #expect(store.pendingUserRefresh)
            }
        }
        store.refresh()

        await settle(until: { !store.isRefreshing }, "queued refresh to finish")
        #expect(probe.calls == 2)
        #expect(store.pendingUserRefresh == false)
    }

    /// Repeated presses during one fetch collapse into a single extra pass —
    /// the queue is a flag, not a backlog.
    @Test func repeatedPressesCoalesceIntoOneExtraPass() async {
        let probe = ProviderProbe()
        let store = QuotaStore()
        store.runProviders = { includeCursor in
            await probe.payload(includeCursor: includeCursor)
        }

        probe.onCall = { call in
            if call == 1 {
                store.refreshNow()
                store.refreshNow()
                store.refreshNow()
            }
        }
        store.refresh()

        await settle(until: { !store.isRefreshing }, "coalesced refresh to finish")
        #expect(probe.calls == 2)
    }

    /// isRefreshing must stay true across the hand-off, otherwise the header
    /// spinner blinks between the two passes.
    @Test func spinnerStaysUpAcrossTheHandOff() async {
        let probe = ProviderProbe()
        let store = QuotaStore()
        store.runProviders = { includeCursor in
            await probe.payload(includeCursor: includeCursor)
        }

        probe.onCall = { call in
            if call == 1 { store.refreshNow() }
            // True on both passes, including the moment the first one ends
            // and the queued one takes over.
            #expect(store.isRefreshing)
        }
        store.refresh()

        await settle(until: { !store.isRefreshing }, "hand-off to finish")
        #expect(probe.calls == 2)
    }

    /// When nothing is running, refreshNow just starts a fetch.
    @Test func refreshNowWhenIdleStartsAFetch() async {
        let probe = ProviderProbe()
        let store = QuotaStore()
        store.runProviders = { includeCursor in
            await probe.payload(includeCursor: includeCursor)
        }

        store.refreshNow()
        #expect(store.isRefreshing)
        #expect(store.pendingUserRefresh == false)

        await settle(until: { !store.isRefreshing }, "idle refreshNow to finish")
        #expect(probe.calls == 1)
    }

    /// Cursor quota polling is gated behind the cursorUsage opt-in: off by
    /// default, enabling after start triggers a fresh pass with Cursor enabled,
    /// and disabling immediately removes Cursor from the published payload and
    /// strips any racing in-flight Cursor snapshot.
    @Test func cursorQuotaOptInGatesPollingAndStripsStaleSnapshots() async {
        let probe = ProviderProbe()
        let store = QuotaStore()
        let cursorSnapshot = AgentUsageSnapshot(
            clientId: "cursor", source: "oauth", updatedAt: "2026-01-01T00:00:01.000Z",
            windows: [UsageWindow(label: "Monthly", usedPercent: 40, remainingPercent: 60)])
        let claudeSnapshot = AgentUsageSnapshot(
            clientId: "claude", source: "oauth", updatedAt: "2026-01-01T00:00:01.000Z",
            windows: [UsageWindow(label: "Session", usedPercent: 20, remainingPercent: 80)])

        probe.agentsForCall = { _, includeCursor in
            includeCursor ? [claudeSnapshot, cursorSnapshot] : [claudeSnapshot]
        }
        store.runProviders = { includeCursor in
            await probe.payload(includeCursor: includeCursor)
        }

        // Default is opted out: initial start skips Cursor.
        #expect(store.cursorQuotaEnabled == false)
        store.start()
        await settle(until: { !store.isRefreshing }, "initial start refresh")
        #expect(probe.includeCursorArgs == [false])
        #expect(store.payload?.agents.map(\.clientId) == ["claude"])

        // Enabling after start kicks a refresh with includeCursor == true.
        store.setCursorQuotaEnabled(true)
        await settle(until: { !store.isRefreshing }, "opt-in cursor refresh")
        #expect(probe.includeCursorArgs == [false, true])
        #expect(store.payload?.agents.map(\.clientId) == ["claude", "cursor"])
        #expect(store.planSnapshots["cursor"] != nil)

        // Disabling mid-flight while a cursor-enabled fetch is running must
        // drop Cursor immediately and prevent the racing response from putting
        // Cursor back into payload.
        probe.onCall = { call in
            if call == 3 {
                store.setCursorQuotaEnabled(false)
            }
        }
        store.refreshNow()
        await settle(until: { !store.isRefreshing }, "racing disable refresh")
        #expect(probe.includeCursorArgs == [false, true, true])
        #expect(store.payload?.agents.map(\.clientId) == ["claude"])
        #expect(store.planSnapshots["cursor"] == nil)
    }
}
