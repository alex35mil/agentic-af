/**
 * Publishes Pi status entries for editor integrations such as pi.nvim:
 *
 * - `status:runtime`: where Pi runs, `host` or `sandbox`.
 * - `status:limits`: the current model provider's latest rate-limit usage as JSON with the windows it reported
 *   and their reset times, the provider, and when the report arrived, such as
 *   `{"h5":26,"h5Reset":1793359800,"wk":61,"wkReset":1793588400,"provider":"claude-code","at":1793350000000}`,
 *   cleared while that provider has reported nothing.
 */

import type { AssistantMessageDiagnostic } from "@earendil-works/pi-ai"
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent"

import { currentRuntime } from "../__lib/runtime.ts"

export const RUNTIME_STATUS = "status:runtime"
export const LIMITS_STATUS = "status:limits"

const CLAUDE_PROVIDER = "claude-code"
const CLAUDE_RATE_LIMIT_DIAGNOSTIC = "claude-code.rate-limit"
const CODEX_PROVIDER = "openai-codex"
const CODEX_RATE_LIMITS_EVENT = "codex.rate_limits"

/** One rate-limit window: usage in whole percent, and the provider's reset timestamp when it reported one. */
export type LimitWindow = { used: number; resetsAt?: number }

/**
 * Rate-limit usage: `h5` for the 5-hour window, `wk` for the weekly window.
 * A window is absent when the provider didn't report its usage; parsers never produce a value with neither.
 */
export type Limits = { h5?: LimitWindow; wk?: LimitWindow }

/** One provider's report: its windows, and when it arrived (Unix ms), kept when the report is re-published. */
export type LimitsReport = { provider: string; limits: Limits; at: number }

type StatusContext = Pick<ExtensionContext, "model" | "ui">

export default function (pi: ExtensionAPI, now: () => number = Date.now) {
    const reports = new Map<string, LimitsReport>()

    const publishLimits = (ctx: StatusContext, provider: string | undefined): void => {
        const report = provider === undefined ? undefined : reports.get(provider)
        ctx.ui.setStatus(LIMITS_STATUS, report === undefined ? undefined : formatLimits(report))
    }

    // The latest payload replaces the stored one, so a window or reset time the provider stopped reporting
    // disappears instead of showing an old value that looks current. A payload with neither window changes nothing.
    // `at` is when the payload arrived, and stays with it when it's published again (a session start, a model
    // switch): readers that merge reports from several sessions keep the newest by it, not by when they saw it.
    const recordLimits = (ctx: StatusContext, provider: string, limits: Limits | undefined): void => {
        if (limits === undefined) return
        reports.set(provider, { provider, limits, at: now() })
        publishLimits(ctx, ctx.model?.provider)
    }

    pi.on("session_start", async (_event, ctx) => {
        publishLimits(ctx, ctx.model?.provider)
        // The session's runtime, asked of the daemon; when it can't be asked, the entry stays clear.
        const runtime = await currentRuntime().catch(() => undefined)
        ctx.ui.setStatus(RUNTIME_STATUS, runtime)
    })

    pi.on("model_select", (event, ctx) => {
        publishLimits(ctx, event.model.provider)
    })

    pi.on("message_end", (event, ctx) => {
        const message = event.message
        if (message.role !== "assistant" || message.provider !== CLAUDE_PROVIDER) return
        recordLimits(ctx, CLAUDE_PROVIDER, claudeLimits(message.diagnostics))
    })

    pi.on("provider_stream_event", (event, ctx) => {
        if (event.provider !== CODEX_PROVIDER) return
        recordLimits(ctx, CODEX_PROVIDER, codexLimits(event.data))
    })
}

/**
 * Limits from the latest `claude-code.rate-limit` diagnostic. Utilizations are fractions from 0 to 1;
 * `resetsAt` is passed through as reported (Unix seconds in observed diagnostics).
 */
export function claudeLimits(diagnostics: readonly AssistantMessageDiagnostic[] | undefined): Limits | undefined {
    const diagnostic = diagnostics?.filter((entry) => entry.type === CLAUDE_RATE_LIMIT_DIAGNOSTIC).at(-1)
    const windows = field(diagnostic?.details, "unifiedWindows")
    const claudeWindow = (name: string): LimitWindow | undefined => {
        const window = field(windows, name)
        const utilization = field(window, "utilization")
        return limitWindow(isFiniteNumber(utilization) ? utilization * 100 : undefined, field(window, "resetsAt"))
    }
    return limitsFrom(claudeWindow("five_hour"), claudeWindow("seven_day"))
}

/**
 * Limits from a Codex `codex.rate_limits` stream event. `used_percent` values are already percentages;
 * `reset_at` is passed through as reported.
 */
export function codexLimits(data: unknown): Limits | undefined {
    if (field(data, "type") !== CODEX_RATE_LIMITS_EVENT) return undefined
    const rateLimits = field(data, "rate_limits")
    const codexWindow = (name: string): LimitWindow | undefined => {
        const window = field(rateLimits, name)
        const used = field(window, "used_percent")
        return limitWindow(isFiniteNumber(used) ? used : undefined, field(window, "reset_at"))
    }
    return limitsFrom(codexWindow("primary"), codexWindow("secondary"))
}

/** Flat status text with only the present fields, in `h5`, `h5Reset`, `wk`, `wkReset`, `provider`, `at` order. */
export function formatLimits(report: LimitsReport): string {
    const { limits } = report
    // JSON.stringify drops undefined fields, so absent windows and reset times are left out.
    return JSON.stringify({
        h5: limits.h5?.used,
        h5Reset: limits.h5?.resetsAt,
        wk: limits.wk?.used,
        wkReset: limits.wk?.resetsAt,
        provider: report.provider,
        at: report.at,
    })
}

/** A window from its usage percentage and raw reset value; no usage means no window, whatever the reset says. */
function limitWindow(usedPercent: number | undefined, resetsAt: unknown): LimitWindow | undefined {
    if (usedPercent === undefined) return undefined
    return {
        used: Math.round(usedPercent),
        ...(isFiniteNumber(resetsAt) ? { resetsAt } : {}),
    }
}

/** Limits from the present windows, or nothing when neither window is present. */
function limitsFrom(fiveHour: LimitWindow | undefined, weekly: LimitWindow | undefined): Limits | undefined {
    if (fiveHour === undefined && weekly === undefined) return undefined
    return {
        ...(fiveHour === undefined ? {} : { h5: fiveHour }),
        ...(weekly === undefined ? {} : { wk: weekly }),
    }
}

function field(value: unknown, key: string): unknown {
    if (typeof value !== "object" || value === null || Array.isArray(value)) return undefined
    return (value as Record<string, unknown>)[key]
}

function isFiniteNumber(value: unknown): value is number {
    return typeof value === "number" && Number.isFinite(value)
}
