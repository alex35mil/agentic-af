/**
 * Permission rules: their syntax (`tool(arg)`, `mcp(server, selector)`), how a rule matches a call, and the decision
 * for one call from the resolved settings and the session's mode. Nothing here reads files or registers anything.
 */

import { type McpToolMetadata, validateMcpName } from "../__lib/mcp.js"
import { analyzeBash, type BashAnalyzer } from "./bash.js"

const BUILT_IN_ALLOW_RULES = ["bash(true)", "bash(false)"]

export type Mode = "allow" | "ask" | "deny"

export interface PermissionSettings {
    defaultMode?: Mode
    /** Whether loaded skills' `allowed-tools` become allow rules. Off unless set. */
    skillGrants?: boolean
    allow?: string[]
    deny?: string[]
    ask?: string[]
}

export interface ParsedRule {
    toolPattern: string
    argPattern?: string
}

type PermissionList = "allow" | "ask" | "deny"

type McpSelector = { type: "tool"; value: string } | { type: "hint"; value: "readOnly" }

export interface ParsedMcpRule {
    server: string
    selector: McpSelector
}

export const STATUS_REJECTED = "[rejected]"

export function parseRule(rule: string): ParsedRule {
    const match = rule.match(/^([^(]+)\((.+)\)$/)
    if (match) {
        return { toolPattern: match[1], argPattern: match[2] }
    }
    return { toolPattern: rule }
}

function validateMcpSelector(kind: "server" | "tool", value: string): void {
    if (value !== "*") validateMcpName(kind, value)
}

export function parseMcpRule(rule: string): ParsedMcpRule | undefined {
    const trimmedRule = rule.trim()
    if (!/^mcp\s*\(/.test(trimmedRule)) return undefined
    if (rule !== trimmedRule) throw new Error("MCP rules cannot have leading or trailing whitespace")
    if (!rule.startsWith("mcp(") || !rule.endsWith(")")) throw new Error("malformed MCP rule")

    const parts = rule.slice(4, -1).split(",")
    if (parts.length !== 2) throw new Error("expected mcp(server, selector)")

    const server = parts[0].trim()
    const selector = parts[1].trim()
    validateMcpSelector("server", server)

    if (selector.startsWith("hint:")) {
        const hint = selector.slice(5).trim()
        if (hint !== "readOnly") throw new Error(`unknown MCP hint ${JSON.stringify(hint)}`)
        return { server, selector: { type: "hint", value: hint } }
    }

    validateMcpSelector("tool", selector)
    return { server, selector: { type: "tool", value: selector } }
}

export function validatePermissionSettings(settings: PermissionSettings): PermissionSettings {
    for (const list of ["deny", "ask", "allow"] as const satisfies readonly PermissionList[]) {
        const rules: unknown = settings[list]
        if (rules === undefined) continue
        if (!Array.isArray(rules)) throw new Error(`Invalid permission setting ${list}: expected an array`)

        for (const rule of rules) {
            if (typeof rule !== "string") throw new Error(`Invalid permission rule in ${list}: expected a string`)

            try {
                parseMcpRule(rule)
                if (parseRule(rule.trim()).toolPattern.startsWith("mcp__")) {
                    throw new Error("legacy mcp__ rules are not supported; use mcp(server, selector)")
                }
            } catch (error) {
                const message = error instanceof Error ? error.message : String(error)
                throw new Error(`Invalid permission rule in ${list}: ${JSON.stringify(rule)} (${message})`)
            }
        }
    }

    return settings
}

/** The glob of permission rules: `*` is any text, and a trailing ` *` also matches the bare command. */
export function matchPattern(pattern: string, value: string): boolean {
    const escaped = pattern.replace(/[.+^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*")
    // Make trailing " .*" optional so "cmd *" also matches bare "cmd"
    const adjusted = escaped.replace(/ \.\*$/, "( .*)?")
    return new RegExp(`^${adjusted}$`, "s").test(value)
}

export function matchesMcpRule(rule: ParsedMcpRule, tool: McpToolMetadata): boolean {
    if (rule.server !== "*" && rule.server !== tool.serverName) return false
    if (rule.selector.type === "hint") return tool.annotations?.readOnlyHint === true
    return rule.selector.value === "*" || rule.selector.value === tool.serverToolName
}

/** The first rule in `rules` that matches the call, if any. */
function matchingRule(
    rules: string[],
    toolName: string,
    argValue: string,
    mcpTool?: McpToolMetadata,
): string | undefined {
    return rules.find((rule) => {
        if (mcpTool) {
            if (rule === "*") return true
            const parsedMcpRule = parseMcpRule(rule)
            return parsedMcpRule ? matchesMcpRule(parsedMcpRule, mcpTool) : false
        }

        if (parseMcpRule(rule)) return false
        const parsed = parseRule(rule)
        if (!matchPattern(parsed.toolPattern, toolName)) return false
        if (parsed.argPattern) return matchPattern(parsed.argPattern, argValue)
        return true
    })
}

export function matchesAnyRule(
    rules: string[],
    toolName: string,
    argValue: string,
    mcpTool?: McpToolMetadata,
): boolean {
    return matchingRule(rules, toolName, argValue, mcpTool) !== undefined
}

export function getMatchValue(tool: string, input: Record<string, unknown>): string | undefined {
    switch (tool) {
        case "bash":
            return input.command as string | undefined
        case "edit":
        case "write":
        case "read":
            return input.path as string | undefined
        case "fetch":
            return input.url as string | undefined
        case "grep":
        case "find":
        case "ls":
            return (input.path as string | undefined) ?? ""
        default:
            return undefined
    }
}

/** Why a call was denied. Bash variants name the command node that caused it. */
export type DenyCause =
    | { kind: "rule"; rule: string }
    | { kind: "bashRule"; rule: string; command: string }
    | { kind: "session" }
    | { kind: "default" }
    | { kind: "bashDefault"; command: string }
    | { kind: "unparsedBash" }
    | { kind: "mcpMetadata" }

export type Decision = { mode: "allow" } | { mode: "ask" } | { mode: "deny"; cause: DenyCause }

const ALLOW = { mode: "allow" } as const
const ASK = { mode: "ask" } as const
const deny = (cause: DenyCause): Decision => ({ mode: "deny", cause })

/** The reason returned to the model when a call is denied. */
export function denyReason(toolName: string, cause: DenyCause): string {
    switch (cause.kind) {
        case "rule":
            return `${STATUS_REJECTED} Denied by permission rule \`${cause.rule}\``
        case "bashRule":
            return `${STATUS_REJECTED} Denied by permission rule \`${cause.rule}\` for command \`${cause.command}\``
        case "session":
            return `${STATUS_REJECTED} Denied by session permission mode for \`${toolName}\``
        case "default":
            return `${STATUS_REJECTED} Denied by default_mode \`deny\` (no allow rule matched)`
        case "bashDefault":
            return `${STATUS_REJECTED} Denied by default_mode \`deny\`: no allow rule matched command \`${cause.command}\``
        case "unparsedBash":
            return `${STATUS_REJECTED} Denied: the shell command could not be parsed`
        case "mcpMetadata":
            return `${STATUS_REJECTED} Denied: no live MCP metadata for \`${toolName}\`, so permission rules can't be checked`
    }
}

// An explicit deny or ask rule matching the call; a deny carries its rule.
type Restriction = { mode: "deny"; rule: string } | { mode: "ask" } | undefined

function explicitRestriction(
    settings: PermissionSettings,
    toolName: string,
    argValue: string,
    mcpTool?: McpToolMetadata,
): Restriction {
    const denied = matchingRule(settings.deny ?? [], toolName, argValue, mcpTool)
    if (denied !== undefined) return { mode: "deny", rule: denied }
    if (matchesAnyRule(settings.ask ?? [], toolName, argValue, mcpTool)) return { mode: "ask" }
    return undefined
}

function restrictionRules(settings: PermissionSettings): string[] {
    return [...(settings.deny ?? []), ...(settings.ask ?? [])]
}

/** Whether any deny/ask rule could match an MCP tool, whatever its metadata. */
function mayRestrictMcp(settings: PermissionSettings): boolean {
    return restrictionRules(settings).some((rule) => rule === "*" || parseMcpRule(rule) !== undefined)
}

/** Whether any deny/ask rule could match some command of a non-MCP tool. */
function mayRestrictTool(settings: PermissionSettings, toolName: string): boolean {
    return restrictionRules(settings).some(
        (rule) => !parseMcpRule(rule) && matchPattern(parseRule(rule).toolPattern, toolName),
    )
}

// A non-deny session mode combined with an explicit restriction; the restriction can only tighten it.
function withSession(session: "allow" | "ask", restriction: Restriction, deniedBy: (rule: string) => DenyCause) {
    if (restriction?.mode === "deny") return deny(deniedBy(restriction.rule))
    if (restriction?.mode === "ask" || session === "ask") return ASK
    return ALLOW
}

// One call or Bash node without a session mode. `default` marks a defaultMode deny.
type SingleDecision = { mode: "allow" } | { mode: "ask" } | { mode: "deny"; rule: string } | { mode: "default" }

function resolveSingle(
    settings: PermissionSettings,
    toolName: string,
    argValue: string,
    mcpTool?: McpToolMetadata,
): SingleDecision {
    const restriction = explicitRestriction(settings, toolName, argValue, mcpTool)
    if (restriction) return restriction
    if (matchesAnyRule(BUILT_IN_ALLOW_RULES, toolName, argValue, mcpTool)) return ALLOW
    if (matchesAnyRule(settings.allow ?? [], toolName, argValue, mcpTool)) return ALLOW

    const fallback = settings.defaultMode ?? "ask"
    switch (fallback) {
        case "allow":
            return ALLOW
        case "ask":
            return ASK
        case "deny":
            return { mode: "default" }
    }
}

export function resolveSingleMode(
    settings: PermissionSettings,
    toolName: string,
    argValue: string,
    mcpTool?: McpToolMetadata,
): Mode {
    const decision = resolveSingle(settings, toolName, argValue, mcpTool)
    return decision.mode === "default" ? "deny" : decision.mode
}

function wholeCallDecision(decision: SingleDecision): Decision {
    switch (decision.mode) {
        case "allow":
        case "ask":
            return decision
        case "deny":
            return deny({ kind: "rule", rule: decision.rule })
        case "default":
            return deny({ kind: "default" })
    }
}

// Starting Bash decision from writable redirects. The check stops narrow allow rules
// from writing files, so it adds nothing when the effective defaultMode is `allow`.
function redirectDecision(settings: PermissionSettings, writesFile: boolean): Decision {
    const fallback = settings.defaultMode ?? "ask"
    switch (fallback) {
        case "allow":
            return ALLOW
        case "ask":
        case "deny":
            return writesFile ? ASK : ALLOW
    }
}

/**
 * Resolve the permission decision for a tool call.
 * Bash commands are extracted from their syntax tree and evaluated separately.
 * The strictest mode wins: deny > ask > allow. A deny carries its cause.
 * A session mode is combined with explicit deny/ask rules and can never weaken them.
 */
export async function resolveMode(
    settings: PermissionSettings,
    toolName: string,
    argValue: string,
    cwd: string | undefined,
    sessionOverrides: ReadonlyMap<string, Mode>,
    bashAnalyzer: BashAnalyzer = analyzeBash,
    mcpTool?: McpToolMetadata,
): Promise<Decision> {
    const session = sessionOverrides.get(toolName)
    if (session === "deny") return deny({ kind: "session" })
    const wholeRule = (rule: string): DenyCause => ({ kind: "rule", rule })

    if (toolName.startsWith("mcp__") && !mcpTool) {
        // Rules can't be matched without metadata: fail closed unless no rule could apply.
        if (session && !mayRestrictMcp(settings)) return { mode: session }
        return deny({ kind: "mcpMetadata" })
    }

    if (toolName !== "bash" || !argValue) {
        return session
            ? withSession(session, explicitRestriction(settings, toolName, argValue, mcpTool), wholeRule)
            : wholeCallDecision(resolveSingle(settings, toolName, argValue, mcpTool))
    }

    if (session && !mayRestrictTool(settings, toolName)) return { mode: session }

    let analysis
    try {
        analysis = await bashAnalyzer(argValue, cwd)
    } catch {
        return deny({ kind: "unparsedBash" })
    }

    if (session) {
        let asked = false
        for (const command of analysis.commands) {
            const restriction = explicitRestriction(settings, toolName, command)
            if (restriction?.mode === "deny") return deny({ kind: "bashRule", rule: restriction.rule, command })
            if (restriction?.mode === "ask") asked = true
        }
        return withSession(session, asked ? { mode: "ask" } : undefined, wholeRule)
    }

    let worst = redirectDecision(settings, analysis.writesFile)
    for (const command of analysis.commands) {
        const decision = resolveSingle(settings, toolName, command)
        switch (decision.mode) {
            case "deny":
                return deny({ kind: "bashRule", rule: decision.rule, command })
            case "default":
                return deny({ kind: "bashDefault", command })
            case "ask":
                worst = ASK
                break
            case "allow":
                break
        }
    }

    return worst
}
