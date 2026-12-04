/**
 * A pi session file, read into what workflow measurement needs: the model's turns, every tool call in them (Codemode
 * scripts with their inner calls and source), and the user's messages. The only code that knows pi's session format
 * (`docs/session-format.md` in pi: one JSON entry per line; `message` entries hold user, assistant, and tool-result
 * messages).
 */
import * as fs from "node:fs"

/** One tool call the model made, or one call a Codemode script made inside it. */
export type ToolCall = {
    name: string
    /**
     * The call's arguments as text. A Codemode script's inner calls keep only the first 200 characters, so a field
     * after a long one is missing here; `source` keeps the whole script.
     */
    args: string
    outcome: CallOutcome
    /** The bytes the call's result added to the context; for an inner call, its script's whole result. */
    resultBytes: number
}

/** How a call ended; a failure carries its error, the first meaningful line of the result. */
export type CallOutcome = { kind: "ok" } | { kind: "failed"; error: string }

/** A tool call the model made directly. A Codemode call carries its script and the calls the script made. */
export type ModelCall =
    | { kind: "direct"; call: ToolCall }
    | { kind: "codemode"; source: string; resultBytes: number; inner: ToolCall[] }

export type Turn = {
    at: number
    /** Context the model saw: input plus cache reads and writes, in tokens. */
    context: number
    calls: ModelCall[]
}

export type Session = {
    file: string
    /** When the first user message arrived; absent when the session has none. */
    startedAt?: number
    userMessages: number
    turns: Turn[]
}

type Entry = { type: string; timestamp?: string; message?: Message }
type Message =
    | { role: "user"; content: unknown }
    | { role: "assistant"; content?: Content[]; usage?: Usage }
    | {
          role: "toolResult"
          toolCallId: string
          toolName: string
          isError?: boolean
          content: unknown
          details?: { calls?: InnerCall[] }
      }
    | { role: "system" | "custom"; content?: unknown }
type Content = { type: string; id?: string; name?: string; arguments?: Record<string, unknown> }
type Usage = { input?: number; cacheRead?: number; cacheWrite?: number }
type InnerCall = { name: string; args?: string; status?: string }
type ResultMessage = Extract<Message, { role: "toolResult" }>

export function readSession(file: string): Session {
    const entries = fs
        .readFileSync(file, "utf8")
        .split("\n")
        .filter((line) => line.trim() !== "")
        .map((line) => JSON.parse(line) as Entry)
    return parseSession(file, entries)
}

export function parseSession(file: string, entries: Entry[]): Session {
    const results = new Map<string, ResultMessage>()
    for (const entry of entries)
        if (entry.type === "message" && entry.message?.role === "toolResult")
            results.set(entry.message.toolCallId, entry.message)

    let startedAt: number | undefined
    let userMessages = 0
    const turns: Turn[] = []
    for (const entry of entries) {
        if (entry.type !== "message" || !entry.message) continue
        const message = entry.message
        const at = Date.parse(entry.timestamp ?? "")
        switch (message.role) {
            case "user":
                userMessages++
                startedAt ??= at
                break
            case "assistant": {
                const usage = message.usage ?? {}
                const calls = (message.content ?? [])
                    .filter((content) => content.type === "toolCall" && content.id && content.name)
                    .map((content) => modelCall(content, results.get(content.id!)))
                turns.push({
                    at,
                    context: (usage.input ?? 0) + (usage.cacheRead ?? 0) + (usage.cacheWrite ?? 0),
                    calls,
                })
                break
            }
            case "toolResult":
            case "system":
            case "custom":
                break
        }
    }
    return { file, startedAt, userMessages, turns }
}

function modelCall(content: Content, result: ResultMessage | undefined): ModelCall {
    const output = result ? textOf(result.content) : ""
    const resultBytes = Buffer.byteLength(output)
    const outcome = (ok: boolean, name: string): CallOutcome =>
        ok ? { kind: "ok" } : { kind: "failed", error: errorLine(output, name) }
    if (content.name === "codemode") {
        const source = typeof content.arguments?.code === "string" ? content.arguments.code : ""
        const inner = (result?.details?.calls ?? []).map(
            (call): ToolCall => ({
                name: call.name,
                args: call.args ?? "",
                outcome: outcome(call.status === "ok", call.name),
                resultBytes,
            }),
        )
        return { kind: "codemode", source, resultBytes, inner }
    }
    return {
        kind: "direct",
        call: {
            name: content.name!,
            args: JSON.stringify(content.arguments ?? {}),
            outcome: outcome(result?.isError !== true, content.name!),
            resultBytes,
        },
    }
}

/** The text of a message's content: a string, or the text of its text blocks. */
function textOf(content: unknown): string {
    if (typeof content === "string") return content
    if (!Array.isArray(content)) return ""
    return content.map((block) => (typeof block?.text === "string" ? block.text : "")).join("")
}

/** The line that says why a call failed: the first one naming it with an error, else the first error line. */
function errorLine(output: string, name: string): string {
    const lines = output.split("\n").map((line) => line.trim())
    const isError = (line: string) => /error|refus|invalid|failed|must|missing|unknown field/i.test(line)
    const line =
        lines.find((line) => line.includes(name) && isError(line) && !line.startsWith("- " + name + ":")) ??
        lines.find((line) => isError(line) && !/^Tool calls (made|that failed)/.test(line)) ??
        ""
    return line.slice(0, 300)
}

/** The calls a model call made: the direct call, or a Codemode script's inner calls in order. */
export function toolCalls(call: ModelCall): ToolCall[] {
    switch (call.kind) {
        case "direct":
            return [call.call]
        case "codemode":
            return call.inner
    }
}
