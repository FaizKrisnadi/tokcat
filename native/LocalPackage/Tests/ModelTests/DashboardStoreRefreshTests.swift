import Collector
import DataSource
import Foundation
import Testing

@testable import Model

// Refresh state machine of DashboardStore: ensuring refreshes triggered while
// a collection is in flight (e.g. toggling Cursor usage right after launch)
// coalesce into a follow-up rebuild instead of being dropped, and disabling
// Cursor usage immediately clears stale Cursor history from the dashboard.

@MainActor
private func makeStore() -> (DashboardStore, UserDefaults, String) {
    let suite = "tokcat.tests.dashboard-refresh.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let store = DashboardStore(defaults: defaults)
    store.minimumRefreshDuration = 0
    store.clearCursorCache = {}
    return (store, defaults, suite)
}

private func makePayload(clients: [(String, Int64, Double)]) -> UsagePayload {
    let year = String(Formatters.calendar.component(.year, from: Date()))
    let date = "\(year)-08-05"
    let clientRows = clients.map { id, tokens, cost in
        ContributionClient(
            client: id, modelId: "m", providerId: "p",
            tokens: TokenBreakdown(input: tokens), cost: cost, messages: 1)
    }
    let totalTokens = clients.reduce(Int64(0)) { $0 + $1.1 }
    let totalCost = clients.reduce(0.0) { $0 + $1.2 }
    return UsagePayload(
        meta: UsageMeta(
            generatedAt: "", version: "test",
            dateRange: DateRange(start: date, end: date)),
        summary: UsageSummary(
            totalTokens: totalTokens, totalCost: totalCost, totalDays: 1,
            activeDays: 1, averagePerDay: totalCost, maxCostInSingleDay: totalCost,
            clients: clients.map(\.0), models: ["m"]),
        years: [],
        contributions: [
            Contribution(
                date: date,
                totals: ContributionTotals(
                    tokens: totalTokens, cost: totalCost, messages: Int64(clients.count)),
                intensity: 1,
                tokenBreakdown: TokenBreakdown(input: totalTokens),
                clients: clientRows)
        ])
}

@MainActor
private final class CollectionProbe {
    private(set) var calls = 0
    private(set) var cursorFlags: [Bool] = []
    var onCall: ((Int, Bool) -> Void)?
    var payloadForCall: ((Int, Bool) -> UsagePayload)?

    func collect(cursorEnabled: Bool) -> Result<UsagePayload, any Error> {
        calls += 1
        cursorFlags.append(cursorEnabled)
        onCall?(calls, cursorEnabled)
        let payload = payloadForCall?(calls, cursorEnabled)
            ?? makePayload(clients: cursorEnabled
                ? [("claude", 100, 1.0), ("cursor", 50, 0.5)]
                : [("claude", 100, 1.0)])
        return .success(payload)
    }
}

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

@Suite @MainActor struct DashboardStoreRefreshTests {
    @Test func refreshMidFlightQueuesFollowUpAndCoalescesRepeatedCalls() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let probe = CollectionProbe()
        store.runCollection = { cursorEnabled, _ in
            await probe.collect(cursorEnabled: cursorEnabled)
        }
        probe.onCall = { call, _ in
            // Spinner stays active across both passes without blinking.
            #expect(store.isRefreshing)
            if call == 1 {
                store.refresh()
                store.refresh()
                store.refresh()
                #expect(store.pendingRefresh)
            }
        }

        store.refresh()
        await settle(until: { !store.isRefreshing }, "coalesced refresh to finish")
        #expect(probe.calls == 2)
        #expect(store.pendingRefresh == false)
    }

    @Test func enablingCursorUsageMidFlightTriggersRebuildWithCursorEnabled() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let probe = CollectionProbe()
        store.runCollection = { cursorEnabled, _ in
            await probe.collect(cursorEnabled: cursorEnabled)
        }
        probe.onCall = { call, _ in
            if call == 1 {
                // User turns on Fetch from cursor.com while initial collection is running.
                store.settings.cursorUsage = true
                store.refresh()
            }
        }

        store.refresh()
        await settle(until: { !store.isRefreshing }, "cursor enable rebuild to finish")
        #expect(probe.cursorFlags == [false, true])
        #expect(store.presentClients == ["claude", "cursor"])
        #expect(store.allTimeClients == ["claude", "cursor"])
        #expect(store.overviewStats?.totalTokens == 150)
    }

    @Test func disablingCursorUsageRebuildDropsStaleCursorHistoryAndTab() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let probe = CollectionProbe()
        store.runCollection = { cursorEnabled, _ in
            await probe.collect(cursorEnabled: cursorEnabled)
        }

        store.settings.cursorUsage = true
        store.refresh()
        await settle(until: { !store.isRefreshing }, "initial cursor-enabled refresh")
        store.activeTab = "cursor"
        #expect(store.presentClients == ["claude", "cursor"])
        #expect(store.allTimeClients == ["claude", "cursor"])
        #expect(store.activeTab == "cursor")
        #expect(store.overviewStats?.totalTokens == 150)

        // Mirrors SettingsSheet.setCursorUsage(false): flip setting, cache is
        // cleared, and store.refresh() rebuilds without Cursor.
        store.settings.cursorUsage = false
        store.refresh()
        await settle(until: { !store.isRefreshing }, "cursor-disabled refresh")

        #expect(probe.cursorFlags == [true, false])
        #expect(store.presentClients == ["claude"])
        #expect(store.allTimeClients == ["claude"])
        #expect(store.dashboardClients == ["claude"])
        #expect(store.activeTab == DashboardStore.overviewTab)
        #expect(store.overviewStats?.totalTokens == 100)
        let barClients = store.overviewBars.flatMap { $0.segments.map(\.clientId) }
        #expect(!barClients.contains("cursor"))
    }

    @Test func disablingCursorUsageDuringInFlightCursorRefreshClearsCacheAndRebuilds() async {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        final class ClearCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func bump() {
                lock.lock()
                value += 1
                lock.unlock()
            }
            var count: Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }
        let clears = ClearCounter()
        store.clearCursorCache = {
            clears.bump()
        }

        let probe = CollectionProbe()
        store.runCollection = { cursorEnabled, _ in
            await probe.collect(cursorEnabled: cursorEnabled)
        }
        probe.onCall = { call, _ in
            if call == 1 {
                // User turns off cursorUsage while a cursor-enabled pass is in flight.
                store.settings.cursorUsage = false
            }
        }

        store.settings.cursorUsage = true
        store.refresh()
        await settle(until: { !store.isRefreshing }, "racing disable rebuild")

        #expect(probe.cursorFlags == [true, false])
        #expect(store.presentClients == ["claude"])
        #expect(store.allTimeClients == ["claude"])
        #expect(store.overviewStats?.totalTokens == 100)
        #expect(clears.count == 1)
    }
}
