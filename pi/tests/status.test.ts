import "./host-runtime.ts"
import { harness } from "./status-fixture.ts"

import assert from "node:assert/strict"
import { describe, it } from "node:test"

import type { AssistantMessageDiagnostic } from "@earendil-works/pi-ai"

import { claudeLimits, codexLimits, formatLimits, LIMITS_STATUS, RUNTIME_STATUS } from "../extensions/status/index.ts"

const H5_RESET = 1793359800
const WK_RESET = 1793588400

/** A Claude `claude-code.rate-limit` diagnostic; a window passed as undefined is absent entirely. */
function claudeDiagnostic(windows: { five_hour?: unknown; seven_day?: unknown }): AssistantMessageDiagnostic {
    return {
        type: "claude-code.rate-limit",
        timestamp: 1,
        details: { status: "allowed", unifiedWindows: windows } as never,
    }
}

function claudeWindow(utilization: unknown, resetsAt: unknown = undefined) {
    return { utilization, resetsAt }
}

function claudeBoth(fiveHour: number, sevenDay: number): AssistantMessageDiagnostic {
    return claudeDiagnostic({
        five_hour: claudeWindow(fiveHour, H5_RESET),
        seven_day: claudeWindow(sevenDay, WK_RESET),
    })
}

/** A Codex `codex.rate_limits` event; `null` models a window the provider reports as null. */
function codexEvent(primary: unknown, secondary: unknown) {
    return { type: "codex.rate_limits", rate_limits: { primary, secondary } }
}

function codexWindow(usedPercent: unknown, resetAt: unknown = undefined) {
    return { used_percent: usedPercent, reset_at: resetAt }
}

describe("status limits parsing", () => {
    it("converts Claude utilization fractions to whole percentages with resets from the latest diagnostic", () => {
        assert.deepEqual(claudeLimits([claudeBoth(0.1, 0.2), claudeBoth(0.256, 0.61)]), {
            h5: { used: 26, resetsAt: H5_RESET },
            wk: { used: 61, resetsAt: WK_RESET },
        })
    })

    it("reads Codex used_percent and reset_at values", () => {
        assert.deepEqual(codexLimits(codexEvent(codexWindow(25.6, H5_RESET), codexWindow(61, WK_RESET))), {
            h5: { used: 26, resetsAt: H5_RESET },
            wk: { used: 61, resetsAt: WK_RESET },
        })
    })

    it("omits a missing or non-numeric reset time and keeps its percentage", () => {
        assert.deepEqual(
            claudeLimits([claudeDiagnostic({ five_hour: claudeWindow(0.2), seven_day: claudeWindow(0.6, "soon") })]),
            { h5: { used: 20 }, wk: { used: 60 } },
        )
        assert.deepEqual(codexLimits(codexEvent(codexWindow(10, null), codexWindow(40, WK_RESET))), {
            h5: { used: 10 },
            wk: { used: 40, resetsAt: WK_RESET },
        })
    })

    it("drops a reset time whose window has no usable percentage", () => {
        assert.deepEqual(
            claudeLimits([
                claudeDiagnostic({ five_hour: claudeWindow(undefined, H5_RESET), seven_day: claudeWindow(0.6) }),
            ]),
            { wk: { used: 60 } },
        )
        assert.equal(codexLimits(codexEvent(codexWindow(null, H5_RESET), codexWindow("61", WK_RESET))), undefined)
    })

    it("keeps a single reported window", () => {
        assert.deepEqual(claudeLimits([claudeDiagnostic({ seven_day: claudeWindow(0.61, WK_RESET) })]), {
            wk: { used: 61, resetsAt: WK_RESET },
        })
        assert.deepEqual(codexLimits(codexEvent(codexWindow(26, H5_RESET), null)), {
            h5: { used: 26, resetsAt: H5_RESET },
        })
    })

    it("returns nothing for payloads with neither window", () => {
        assert.equal(claudeLimits(undefined), undefined)
        assert.equal(claudeLimits([{ type: "other", timestamp: 1 }]), undefined)
        assert.equal(claudeLimits([claudeDiagnostic({})]), undefined)
        assert.equal(codexLimits({ type: "response.completed" }), undefined)
        assert.equal(codexLimits(codexEvent(null, null)), undefined)
        assert.equal(codexLimits(null), undefined)
    })

    it("formats only the present fields, in order, with the provider and when it arrived", () => {
        const report = (limits: Parameters<typeof formatLimits>[0]["limits"]) =>
            formatLimits({ provider: "claude-code", limits, at: 5 })
        assert.equal(
            report({ h5: { used: 26, resetsAt: H5_RESET }, wk: { used: 61, resetsAt: WK_RESET } }),
            `{"h5":26,"h5Reset":${H5_RESET},"wk":61,"wkReset":${WK_RESET},"provider":"claude-code","at":5}`,
        )
        assert.equal(report({ h5: { used: 26 } }), '{"h5":26,"provider":"claude-code","at":5}')
    })
})

/** The published limits without their arrival time, and that time. */
function published(text: string | undefined): { windows: Record<string, unknown>; at: unknown } {
    assert.ok(text !== undefined, "limits published")
    const { at, provider: _provider, ...windows } = JSON.parse(text) as Record<string, unknown>
    return { windows, at }
}

describe("status extension", () => {
    // In a session, the session's runtime: tests/sockets/status.test.ts.
    it("publishes the host runtime on session start, and clears it when the daemon can't be asked", async () => {
        const host = harness("claude-code")
        await host.start()
        assert.equal(host.statuses.get(RUNTIME_STATUS), "host", "outside a session")
        assert.ok(host.statuses.has(LIMITS_STATUS))
        assert.equal(host.statuses.get(LIMITS_STATUS), undefined)

        const previous = { socket: process.env.PITON_AGENT_SOCKET, token: process.env.PITON_AGENT_TOKEN }
        process.env.PITON_AGENT_SOCKET = "/nowhere/agent.sock"
        process.env.PITON_AGENT_TOKEN = "t"
        try {
            const unreachable = harness("claude-code")
            await unreachable.start()
            assert.ok(unreachable.statuses.has(RUNTIME_STATUS))
            assert.equal(unreachable.statuses.get(RUNTIME_STATUS), undefined)
        } finally {
            delete process.env.PITON_AGENT_SOCKET
            delete process.env.PITON_AGENT_TOKEN
            if (previous.socket !== undefined) process.env.PITON_AGENT_SOCKET = previous.socket
            if (previous.token !== undefined) process.env.PITON_AGENT_TOKEN = previous.token
        }
    })

    it("publishes Claude limits with reset times from message_end", () => {
        const h = harness("claude-code")
        h.claudeMessage([claudeBoth(0.22, 0.6)])
        assert.deepEqual(published(h.statuses.get(LIMITS_STATUS)).windows, {
            h5: 22,
            h5Reset: H5_RESET,
            wk: 60,
            wkReset: WK_RESET,
        })
        assert.equal(JSON.parse(h.statuses.get(LIMITS_STATUS) ?? "{}").provider, "claude-code")
        h.claudeMessage([claudeDiagnostic({ seven_day: claudeWindow(0.61, WK_RESET) })])
        assert.deepEqual(published(h.statuses.get(LIMITS_STATUS)).windows, { wk: 61, wkReset: WK_RESET })
    })

    it("stamps a report with when it arrived and keeps that stamp when it's published again", () => {
        const h = harness("claude-code")
        h.clock.now = 2000
        h.claudeMessage([claudeBoth(0.22, 0.6)])
        assert.equal(published(h.statuses.get(LIMITS_STATUS)).at, 2000)
        // An hour later, a session start or model switch re-publishes the same report: its time stays.
        h.clock.now = 3_602_000
        h.selectModel("openai-codex")
        h.selectModel("claude-code")
        assert.equal(published(h.statuses.get(LIMITS_STATUS)).at, 2000)
        h.claudeMessage([claudeBoth(0.3, 0.6)])
        assert.equal(published(h.statuses.get(LIMITS_STATUS)).at, 3_602_000, "a new report, a new time")
    })

    it("publishes Codex limits while Codex is current and ignores unrelated events", () => {
        const h = harness("openai-codex")
        h.codexEvent(codexEvent(codexWindow(26, H5_RESET), codexWindow(61, WK_RESET)))
        const both = { h5: 26, h5Reset: H5_RESET, wk: 61, wkReset: WK_RESET }
        assert.deepEqual(published(h.statuses.get(LIMITS_STATUS)).windows, both)
        h.codexEvent({ type: "response.output_text.delta" })
        assert.deepEqual(published(h.statuses.get(LIMITS_STATUS)).windows, both)
        h.codexEvent(codexEvent(codexWindow(30, H5_RESET), null))
        assert.deepEqual(published(h.statuses.get(LIMITS_STATUS)).windows, { h5: 30, h5Reset: H5_RESET })
    })

    it("leaves the status unchanged when a payload has neither window", () => {
        const h = harness("openai-codex")
        h.codexEvent(codexEvent(codexWindow(26), codexWindow(61)))
        h.codexEvent(codexEvent(null, null))
        assert.deepEqual(published(h.statuses.get(LIMITS_STATUS)).windows, { h5: 26, wk: 61 })
    })

    it("replaces stored values with a one-window update, so the unreported window and its reset disappear", () => {
        const h = harness("claude-code")
        h.claudeMessage([claudeBoth(0.22, 0.6)])
        h.claudeMessage([claudeDiagnostic({ seven_day: claudeWindow(0.65) })])
        assert.deepEqual(published(h.statuses.get(LIMITS_STATUS)).windows, { wk: 65 })

        h.selectModel("openai-codex")
        h.selectModel("claude-code")
        assert.deepEqual(published(h.statuses.get(LIMITS_STATUS)).windows, { wk: 65 })
    })

    it("keeps each provider's values and shows the current provider's on model_select", () => {
        const h = harness("claude-code")
        h.claudeMessage([claudeDiagnostic({ five_hour: claudeWindow(0.22), seven_day: claudeWindow(0.6) })])
        h.codexEvent(codexEvent(codexWindow(10), codexWindow(40)))
        assert.deepEqual(published(h.statuses.get(LIMITS_STATUS)).windows, { h5: 22, wk: 60 })

        h.selectModel("openai-codex")
        assert.deepEqual(published(h.statuses.get(LIMITS_STATUS)).windows, { h5: 10, wk: 40 })
        assert.equal(JSON.parse(h.statuses.get(LIMITS_STATUS) ?? "{}").provider, "openai-codex")

        h.selectModel("anthropic")
        assert.ok(h.statuses.has(LIMITS_STATUS))
        assert.equal(h.statuses.get(LIMITS_STATUS), undefined)

        h.selectModel("claude-code")
        assert.deepEqual(published(h.statuses.get(LIMITS_STATUS)).windows, { h5: 22, wk: 60 })
    })
})
