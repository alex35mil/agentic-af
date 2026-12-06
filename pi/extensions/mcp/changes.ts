/**
 * Reports MCP writes to piton's daemon: after a call that may have changed something (its tool isn't marked
 * `readOnlyHint`) and succeeded, the daemon hears which server it went through. When that's the project's tracker or
 * forge server, the session's context panel reads its facts again, so a pull request the agent just opened or merged
 * shows at once instead of after the run. Fire and forget: a failed report changes nothing for the call. Outside a
 * session the daemon launched, nothing is sent.
 */

import type { ToolDefinition } from "@earendil-works/pi-coding-agent"

import { channel, reportChanged, type Channel } from "../__lib/agent.js"
import type { McpToolDecorator, McpToolMetadata } from "../__lib/mcp.js"

/** Whether a finished call is one to report: a tool that may write, and a result that isn't an error. */
export function reportsChange(metadata: McpToolMetadata, result: unknown): boolean {
    if (metadata.annotations?.readOnlyHint === true) return false
    return !(typeof result === "object" && result !== null && (result as { isError?: unknown }).isError === true)
}

/** The decorator: wraps each MCP tool so a successful write reports its server. `session` is for tests. */
export function changeReporter(session: () => Channel = () => channel()): McpToolDecorator {
    return (native, metadata) => {
        if (metadata.annotations?.readOnlyHint === true) return native
        return {
            ...native,
            async execute(...args: Parameters<ToolDefinition["execute"]>) {
                const result = await native.execute(...args)
                const current = session()
                if (current.kind === "session" && reportsChange(metadata, result)) {
                    reportChanged(current, metadata.serverName).catch(() => {})
                }
                return result
            },
        }
    }
}
