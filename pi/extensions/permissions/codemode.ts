import {
    createCodemodeExtension,
    type AgentToolResult,
    type ExtensionAPI,
    type ExtensionToolContext,
    type ToolDefinition,
} from "@earendil-works/pi-coding-agent"
import { declaredView, withNestedViews, type NestedViews } from "../__lib/tool-view.js"
import { decorateReviewCodemode, readReview } from "./review.js"

type Outcome = Awaited<ReturnType<ExtensionToolContext["executeTool"]>>

/** What a nested call meant to the script that made it. */
export type ScriptCall =
    | { kind: "ok" }
    /** Aborted, or cut off when the script ended: native shows it as cancelled. */
    | { kind: "cancelled" }
    /** A failure the script received as a value (`structuredContent`), such as a `bash` exit code. */
    | { kind: "returned" }
    /** An edit or write whose review notes the review handoff already puts in front of the model. */
    | { kind: "reviewed" }
    /** A failure that rejected in the script, which it may have caught. */
    | { kind: "rejected"; name: string; error: string }

/** Native codemode cuts nested-call errors to this length in `details.calls`. */
export const FAILED_CALL_ERROR_CHARS = 500
/** Failed calls listed with their errors; later ones are named only. */
export const FAILED_CALLS_SHOWN = 10

function textOf(result: AgentToolResult<unknown>): string {
    return result.content.map((part) => (part.type === "text" ? part.text : "")).join("\n")
}

function truncate(text: string, maxChars: number): string {
    return text.length > maxChars ? `${text.slice(0, maxChars - 3)}...` : text
}

/**
 * Classify a nested call the way native codemode hands it to the script: a failed call rejects
 * unless its tool declares an output schema and the result carries `structuredContent`.
 */
export function classifyScriptCall(
    name: string,
    outcome: Outcome,
    tools: ExtensionToolContext["tools"],
    aborted: boolean,
): ScriptCall {
    if (!outcome.isError) return { kind: "ok" }
    if (aborted) return { kind: "cancelled" }
    if ((name === "edit" || name === "write") && readReview(outcome.result.details)?.notes.length)
        return { kind: "reviewed" }
    const tool = tools.find((candidate) => candidate.name === name)
    if (tool?.outputSchema && outcome.result.structuredContent !== undefined) return { kind: "returned" }
    const error = truncate(textOf(outcome.result) || `Tool "${name}" failed`, FAILED_CALL_ERROR_CHARS)
    return { kind: "rejected", name, error }
}

/** The text listing failed calls below the script output, or nothing when none failed. */
export function formatFailedCalls(calls: readonly ScriptCall[]): string | undefined {
    const rejected = calls.flatMap((call) => {
        switch (call.kind) {
            case "rejected":
                return [call]
            case "ok":
            case "cancelled":
            case "returned":
            case "reviewed":
                return []
        }
    })
    if (!rejected.length) return undefined
    const shown = rejected.slice(0, FAILED_CALLS_SHOWN)
    const rest = rejected.slice(FAILED_CALLS_SHOWN)
    const lines = [
        "Tool calls that failed during this script, including any the script caught:",
        ...shown.map((call) => `- ${call.name}: ${call.error}`),
        ...(rest.length ? [`- ${rest.length} more failed: ${rest.map((call) => call.name).join(", ")}`] : []),
    ]
    return lines.join("\n")
}

/**
 * List the nested calls that failed below the script's output, so a failure the script caught
 * and dropped still reaches the model. The result's `isError` and `details` are unchanged.
 */
export function decorateFailedCalls(native: ToolDefinition): ToolDefinition {
    return {
        ...native,
        async execute(id, input, signal, onUpdate, ctx) {
            const calls: ScriptCall[] = []
            const executeTool: ExtensionToolContext["executeTool"] = async (name, args, options) => {
                // Reserve the slot at the start, so entries keep call order when calls run in parallel.
                // A call still running when the script ends was cut off, which native shows as cancelled.
                const slot = calls.push({ kind: "cancelled" }) - 1
                const outcome = await ctx.executeTool(name, args, options)
                const aborted = !!options?.signal?.aborted || !!signal?.aborted
                calls[slot] = classifyScriptCall(name, outcome, ctx.tools, aborted)
                return outcome
            }
            // Native contexts have a non-configurable executeTool value. Copy descriptors
            // to preserve live getters while replacing it on a separate context object.
            const context: ExtensionToolContext = Object.create(Object.getPrototypeOf(ctx), {
                ...Object.getOwnPropertyDescriptors(ctx),
                executeTool: { value: executeTool },
            })
            const result = await native.execute(id, input, signal, onUpdate, context)
            const failed = formatFailedCalls(calls)
            if (!failed) return result
            return { ...result, content: [...result.content, { type: "text", text: failed }] }
        },
    }
}

/**
 * Carry the views the script's calls declared into the script's own result (`details.views`, by each call's id, as
 * `__lib/tool-view.ts` describes), in its updates and its end: pi keeps a nested call's status but never its result,
 * so a review run in a script would otherwise lose its report. pi's `details.calls[].id` is the same call id.
 */
export function decorateNestedViews(native: ToolDefinition): ToolDefinition {
    return {
        ...native,
        async execute(id, input, signal, onUpdate, ctx) {
            const views: NestedViews = {}
            const executeTool: ExtensionToolContext["executeTool"] = async (name, args, options) => {
                const outcome = await ctx.executeTool(name, args, options)
                const view = declaredView(outcome.result.details)
                if (view) views[outcome.toolCall.id] = view
                return outcome
            }
            // Native contexts have a non-configurable executeTool value. Copy descriptors
            // to preserve live getters while replacing it on a separate context object.
            const context: ExtensionToolContext = Object.create(Object.getPrototypeOf(ctx), {
                ...Object.getOwnPropertyDescriptors(ctx),
                executeTool: { value: executeTool },
            })
            const update: typeof onUpdate = onUpdate
                ? (partial) => onUpdate({ ...partial, details: withNestedViews(partial.details, views) })
                : undefined
            const result = await native.execute(id, input, signal, update, context)
            return { ...result, details: withNestedViews(result.details, views) }
        },
    }
}

/**
 * Register native codemode with Piton's decorators. The review handoff runs inside, so calls it
 * refuses after returning control never reach the failed-call list.
 */
export function registerCodemode(pi: ExtensionAPI) {
    return createCodemodeExtension()(
        new Proxy(pi, {
            get(target, property, receiver) {
                return property === "registerTool"
                    ? (native: ToolDefinition) =>
                          pi.registerTool(decorateNestedViews(decorateFailedCalls(decorateReviewCodemode(native))))
                    : Reflect.get(target, property, receiver)
            },
        }),
    )
}
