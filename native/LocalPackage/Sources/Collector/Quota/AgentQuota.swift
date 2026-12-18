import DataSource
import Foundation

// Port of agent_usage::run() (:293-312).
//
// Each provider is gated by its own isConfigured check: unconfigured agents
// are omitted from the payload entirely (no tile), while configured-but-
// broken ones surface an error snapshot. Cursor is additionally gated behind
// the `cursorUsage` opt-in (`includeCursor`) so Tokcat never transmits the
// user's Cursor OAuth token to `api2.cursor.sh` while opted out. Output order
// is fixed (codex, claude, grok, cursor) to match the Rust payload.
//
// The Rust version awaits the four providers sequentially; here they run
// concurrently (per the QuotaStore contract) — the payload is identical
// because each snapshot is independent and the order is reassembled below.
public enum AgentQuota {
    public static func run(includeCursor: Bool = false) async -> AgentUsagePayload {
        await run(
            includeCursor: includeCursor,
            fetchCodex: {
                CodexQuotaProvider.isConfigured ? await CodexQuotaProvider.fetch() : nil
            },
            fetchClaude: {
                await ClaudeQuotaProvider.fetchIfConfigured()
            },
            fetchGrok: {
                GrokQuotaProvider.isConfigured ? await GrokQuotaProvider.fetch() : nil
            },
            fetchCursor: {
                CursorQuotaProvider.isConfigured ? await CursorQuotaProvider.fetch() : nil
            })
    }

    static func run(
        includeCursor: Bool,
        fetchCodex: @escaping @Sendable () async -> AgentUsageSnapshot?,
        fetchClaude: @escaping @Sendable () async -> AgentUsageSnapshot?,
        fetchGrok: @escaping @Sendable () async -> AgentUsageSnapshot?,
        fetchCursor: @escaping @Sendable () async -> AgentUsageSnapshot?
    ) async -> AgentUsagePayload {
        let generatedAt = QuotaDates.rfc3339Millis(Date())

        async let codex: AgentUsageSnapshot? = fetchCodex()
        async let claude: AgentUsageSnapshot? = fetchClaude()
        async let grok: AgentUsageSnapshot? = fetchGrok()
        async let cursor: AgentUsageSnapshot? = includeCursor ? fetchCursor() : nil

        let agents = await [codex, claude, grok, cursor].compactMap { $0 }
        return AgentUsagePayload(generatedAt: generatedAt, agents: agents)
    }
}
