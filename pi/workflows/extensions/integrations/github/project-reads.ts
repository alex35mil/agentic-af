import { mcpResponsePayload, type McpToolCatalog } from "../../../../extensions/__lib/mcp.js"
import type { GitHubTracker } from "../config.js"
import { validateGitHubPhaseField } from "../phase.js"
import { matchesGitHubProjectAddress } from "../policy.js"
import { requireProviderCall } from "../provider-evidence.js"
import type { ProviderEvidence } from "../resource-ids/operations.js"

/** The configured GitHub Project that a read must address. */
export interface GitHubProjectScope {
    mcpServer: string
    owner: string
    ownerType: "user" | "org"
    number: number
}

export interface SingleSelectField {
    id: number
    name: string
    dataType: string
    options: string[]
}

/** One configured field on an item read: absent when the read returned no entry for it. */
export type ItemFieldValue = { state: "absent" } | { state: "present"; value: string | null }

/** Arguments for calls the workflow builds itself, which always pass the configured `owner_type`. */
export function projectAddress(project: GitHubProjectScope) {
    return { owner: project.owner, owner_type: project.ownerType, project_number: project.number }
}

/**
 * Proves a `projects_*` call in the configured Project. `expected` holds the non-address arguments;
 * the address follows `matchesGitHubProjectAddress`, so evidence may omit `owner_type`.
 */
export function requireProjectCall(
    project: GitHubProjectScope,
    evidence: Pick<ProviderEvidence, "tool" | "arguments">,
    operation: string,
    expected: Record<string, unknown>,
    tools: McpToolCatalog,
    label: string,
): void {
    requireProviderCall(evidence, { server: project.mcpServer, operation, expected }, tools, label)
    if (!matchesGitHubProjectAddress(evidence.arguments, project))
        throw new Error(
            `${label} evidence arguments owner, owner_type, and project_number do not match the required Project`,
        )
}

/** Proves a `projects_*` call in the configured Project and returns its payload. */
export function projectCall(
    project: GitHubProjectScope,
    evidence: ProviderEvidence,
    operation: string,
    expected: Record<string, unknown>,
    tools: McpToolCatalog,
): Record<string, unknown> {
    requireProjectCall(project, evidence, operation, expected, tools, "Project")
    return mcpResponsePayload(evidence.response)
}

/** Parses a `get_project_field` read of the named single-select field, as the GitHub MCP returns it. */
export function singleSelectField(
    project: GitHubProjectScope,
    evidence: ProviderEvidence,
    name: string,
    tools: McpToolCatalog,
): SingleSelectField {
    const response = projectCall(project, evidence, "projects_get", { method: "get_project_field" }, tools)
    const id = positiveInteger(response.id, "Project field ID")
    if (
        evidence.arguments.field_id !== id ||
        response.name !== name ||
        response.data_type !== "single_select" ||
        !Array.isArray(response.options)
    )
        throw new Error(`Project ${name} must be the exact configured single-select field`)
    const options = response.options.map((option) => {
        const optionName = object(option, `${name} option`).name
        return typeof optionName === "string" ? optionName : text(object(optionName, `${name} option name`).raw)
    })
    return { id, name, dataType: response.data_type, options }
}

/** A named field's entry on an item read: its identity and type, and its current single-select value. */
export type ItemFieldEntry =
    | { state: "absent" }
    | { state: "present"; id: number; dataType: string; value: string | null }

/** Finds the named field's entry in an item read's `fields`, without a separate field read. */
export function itemFieldEntry(response: Record<string, unknown>, name: string): ItemFieldEntry {
    if (!Array.isArray(response.fields)) throw new Error(`Read the configured ${name} field on this exact item`)
    const entries = response.fields
        .map((value) => object(value, "Project item field"))
        .filter((value) => value.name === name)
    if (entries.length === 0) return { state: "absent" }
    if (entries.length > 1) throw new Error(`Ambiguous Project ${name} identity`)
    const [entry] = entries
    const value = entry.value
    return {
        state: "present",
        id: positiveInteger(entry.id, `${name} field ID`),
        dataType: text(entry.data_type),
        value: value == null ? null : text(object(value, `${name} value`).name),
    }
}

/** One issue's item in the configured Project, as a filtered `list_project_items` read holds it. */
export type IssueProjectItem =
    | { state: "missing" }
    | { state: "found"; itemId: number; status: string; priority?: string }

/**
 * The configured Project's item for one issue, from a `list_project_items` read that requested the Status field (and
 * Priority when it's Project-scoped, and Phase when configured): its numeric ID, Status, and Priority. Checks the
 * read addressed the configured Project, and that the Phase field, when configured, is the configured single-select.
 * Starting a Task or an Epic, and reading a parent's child issues, take an issue's board facts through here.
 */
export function issueProjectItem(
    tracker: GitHubTracker,
    evidence: ProviderEvidence,
    number: number,
    tools: McpToolCatalog,
): IssueProjectItem {
    requireProjectCall(
        { mcpServer: tracker.mcpServer, ...tracker.project },
        evidence,
        "projects_list",
        { method: "list_project_items" },
        tools,
        "Project item",
    )
    const fieldNames = issueProjectFieldNames(tracker)
    const requested = evidence.arguments.field_names
    const absent = fieldNames.filter((name) => !Array.isArray(requested) || !requested.includes(name))
    if (absent.length) throw new Error(`read the Project item with field_names including ${absent.join(", ")}`)
    const response = mcpResponsePayload(evidence.response)
    const items = Array.isArray(response.items) ? response.items : []
    const repository = `${tracker.repository.owner}/${tracker.repository.repo}`.toLowerCase()
    const matches = items.filter((entry) => {
        const content = (entry as Record<string, unknown>)?.content as Record<string, unknown> | undefined
        return (
            content?.number === number &&
            typeof content.repository === "string" &&
            content.repository.toLowerCase() === repository
        )
    }) as Record<string, unknown>[]
    if (matches.length === 0) return { state: "missing" }
    if (matches.length > 1) throw new Error(`the Project has several items for #${number}`)
    const entry = matches[0]
    const field = (name: string) => itemFieldEntry(entry, name)
    const status = field(tracker.fields.status.field)
    if (status.state === "absent" || status.value === null) throw new Error(`#${number} has no Project Status`)
    const priority =
        tracker.fields.priority.scope === "project"
            ? field(tracker.fields.priority.field)
            : { state: "absent" as const }
    if (tracker.fields.phase) {
        const phase = field(tracker.fields.phase.field)
        if (phase.state === "absent")
            throw new Error(`the Project item read returned no ${tracker.fields.phase.field} entry`)
        validateGitHubPhaseField(tracker.fields.phase, {
            provider: "github",
            field: { name: tracker.fields.phase.field, dataType: phase.dataType },
            current: phase.value,
        })
    }
    return {
        state: "found",
        itemId: positiveInteger(entry.id, "Project item ID"),
        status: status.value,
        ...(priority.state === "present" && priority.value !== null ? { priority: priority.value } : {}),
    }
}

/** The fields an issue's Project item read must request: Status, Project-scoped Priority, and Phase when configured. */
export function issueProjectFieldNames(tracker: GitHubTracker): string[] {
    return [
        tracker.fields.status.field,
        ...(tracker.fields.priority.scope === "project" ? [tracker.fields.priority.field] : []),
        ...(tracker.fields.phase ? [tracker.fields.phase.field] : []),
    ]
}

/** The filtered `list_project_items` arguments that read one issue's item in the configured Project. */
export function issueProjectItemQuery(tracker: GitHubTracker, number: number) {
    return {
        method: "list_project_items",
        ...projectAddress({ mcpServer: tracker.mcpServer, ...tracker.project }),
        query: `repo:${tracker.repository.owner}/${tracker.repository.repo} is:issue #${number}`,
        field_names: issueProjectFieldNames(tracker),
    }
}

/** Finds the field's entry in an item read's `fields`, matched by name and checked against the field read's ID. */
export function itemFieldValue(response: Record<string, unknown>, field: { id: number; name: string }): ItemFieldValue {
    if (!Array.isArray(response.fields)) throw new Error(`Read the configured ${field.name} field on this exact item`)
    const entries = response.fields
        .map((value) => object(value, "Project item field"))
        .filter((value) => value.name === field.name)
    if (entries.length === 0) return { state: "absent" }
    if (entries.length > 1 || entries[0].id !== field.id) throw new Error(`Ambiguous Project ${field.name} identity`)
    const value = entries[0].value
    return { state: "present", value: value == null ? null : text(object(value, `${field.name} value`).name) }
}

function object(value: unknown, name: string): Record<string, unknown> {
    if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error(`Invalid ${name}`)
    return value as Record<string, unknown>
}
function text(value: unknown): string {
    if (typeof value !== "string" || !value.trim()) throw new Error("Missing native Project text")
    return value
}
function positiveInteger(value: unknown, name: string): number {
    if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 1)
        throw new Error(`Invalid native ${name}`)
    return value
}
