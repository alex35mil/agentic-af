/**
 * Setup's view of a Linear workspace: its teams and statuses, and a proposed status for each lifecycle key, read with
 * the shared client (`../../linear/client.ts`).
 */

import { type Static, Type } from "typebox"
import { compile, parse } from "../../../../../extensions/__lib/schema.js"
import {
    type LinearClientOptions,
    linearClientFor,
    type LinearProjectStatus,
    type LinearStatus,
    type LinearStatusDefinition,
    type LinearTeam,
    type LinearViewer,
    type LinearWorkspace,
    sortProjectStatuses,
    sortStatuses,
    statusWithoutTeam,
} from "../../linear/client.js"

const EnvironmentNameSchema = Type.String({ pattern: "^[A-Za-z_][A-Za-z0-9_]*$" })

export const LinearWorkspaceInspectionToolSchema = Type.Object(
    { credentialEnv: EnvironmentNameSchema },
    { additionalProperties: false },
)
export const LinearWorkspaceInspectionToolValidator = compile(LinearWorkspaceInspectionToolSchema)

export type LinearWorkspaceInspectionInput = Static<typeof LinearWorkspaceInspectionToolSchema>

/** Native categories Linear accepts for a new issue status (Duplicate and Triage are system-managed). */
export const LINEAR_ISSUE_STATUS_TYPES = ["backlog", "unstarted", "started", "completed", "canceled"] as const
/** Native categories Linear accepts for a new Project status. */
export const LINEAR_PROJECT_STATUS_TYPES = ["backlog", "planned", "started", "paused", "completed", "canceled"] as const

const STATUS_DESCRIPTIONS = {
    backlog: "Potential work we may do later but have not committed to doing.",
    todo: "Queued work we have committed to doing and can pick up next.",
    inProgress: "Work being planned, executed, or reviewed locally.",
    inReview: "Submitted work waiting for external human review.",
    done: "Approved work confirmed delivered.",
    canceled: "Canceled work.",
} as const

/**
 * The definition for each lifecycle key: the status to create when none matches, and, by its name and
 * native type, what `proposeStatuses` matches existing statuses against.
 */
export const LINEAR_STATUS_DEFAULTS = {
    issues: {
        backlog: { name: "Backlog", type: "backlog", color: "#BEC2C8", description: STATUS_DESCRIPTIONS.backlog },
        todo: { name: "Todo", type: "unstarted", color: "#E2E2E2", description: STATUS_DESCRIPTIONS.todo },
        inProgress: {
            name: "In Progress",
            type: "started",
            color: "#F2C94C",
            description: STATUS_DESCRIPTIONS.inProgress,
        },
        inReview: { name: "In Review", type: "started", color: "#8250DF", description: STATUS_DESCRIPTIONS.inReview },
        done: { name: "Done", type: "completed", color: "#5E6AD2", description: STATUS_DESCRIPTIONS.done },
        canceled: { name: "Canceled", type: "canceled", color: "#95A2B3", description: STATUS_DESCRIPTIONS.canceled },
    },
    projects: {
        backlog: { name: "Backlog", type: "backlog", color: "#F2994A", description: STATUS_DESCRIPTIONS.backlog },
        todo: { name: "Todo", type: "planned", color: "#D7D8DB", description: STATUS_DESCRIPTIONS.todo },
        inProgress: {
            name: "In Progress",
            type: "started",
            color: "#F2C94C",
            description: STATUS_DESCRIPTIONS.inProgress,
        },
        inReview: { name: "In Review", type: "started", color: "#8250DF", description: STATUS_DESCRIPTIONS.inReview },
        done: { name: "Completed", type: "completed", color: "#5E6AD2", description: STATUS_DESCRIPTIONS.done },
        canceled: { name: "Canceled", type: "canceled", color: "#8A8F98", description: STATUS_DESCRIPTIONS.canceled },
    },
} as const satisfies Record<"issues" | "projects", Record<keyof typeof STATUS_DESCRIPTIONS, LinearStatusDefinition>>

export interface LinearWorkspaceInspection {
    workspace: LinearWorkspace
    viewer: LinearViewer
    teams: Array<LinearTeam & { issueStatuses: LinearStatus[]; statusProposal: StatusProposal }>
    projectStatuses: LinearProjectStatus[]
    statusDefaults: typeof LINEAR_STATUS_DEFAULTS
}

type StatusScope = keyof typeof LINEAR_STATUS_DEFAULTS
type StatusKey = keyof typeof STATUS_DESCRIPTIONS

/** The lifecycle keys in order; the type pass gives earlier keys the first pick. */
const STATUS_KEYS = Object.keys(STATUS_DESCRIPTIONS) as StatusKey[]

/**
 * One proposed mapping entry: an existing status, the default to create, or a default whose name is
 * already taken in the scope by a status that doesn't fit, which the user must resolve.
 */
export type StatusProposalEntry =
    | { existing: string }
    | { create: LinearStatusDefinition }
    | { conflict: { name: string } }

export type StatusProposal = Record<StatusScope, Record<StatusKey, StatusProposalEntry>>

/**
 * Proposes a status for each lifecycle key in one scope. A status fits a key when its native type is the
 * default's type. First, the one status named like the default (ignoring case) that fits; then, in
 * lifecycle order, the one unclaimed status that fits; otherwise the default to create. Each status is
 * claimed once, and only statuses whose name is unique in the scope are proposed, so a proposal without
 * conflicts is a valid `preview_linear_status_setup` mapping. The user confirms it before anything is used.
 */
export function proposeStatuses(
    scope: StatusScope,
    statuses: readonly Pick<LinearStatus, "name" | "type">[],
): Record<StatusKey, StatusProposalEntry> {
    const defaults = LINEAR_STATUS_DEFAULTS[scope]
    const folded = (name: string) => name.toLowerCase()
    const nameCounts = new Map<string, number>()
    for (const status of statuses) nameCounts.set(folded(status.name), (nameCounts.get(folded(status.name)) ?? 0) + 1)
    const candidates = statuses.filter((status) => nameCounts.get(folded(status.name)) === 1)
    const claimed = new Map<StatusKey, (typeof statuses)[number]>()
    const isClaimed = (status: (typeof statuses)[number]) => [...claimed.values()].includes(status)

    for (const key of STATUS_KEYS) {
        const { name, type } = defaults[key]
        const match = candidates.find((status) => folded(status.name) === folded(name) && status.type === type)
        if (match) claimed.set(key, match)
    }
    for (const key of STATUS_KEYS) {
        if (claimed.has(key)) continue
        const fitting = candidates.filter((status) => status.type === defaults[key].type && !isClaimed(status))
        if (fitting.length === 1) claimed.set(key, fitting[0])
    }

    const proposal = {} as Record<StatusKey, StatusProposalEntry>
    for (const key of STATUS_KEYS) {
        const match = claimed.get(key)
        const definition = defaults[key]
        proposal[key] = match
            ? { existing: match.name }
            : nameCounts.has(folded(definition.name))
              ? { conflict: { name: definition.name } }
              : { create: { ...definition } }
    }
    return proposal
}

/** A Project uses workspace statuses plus any its lead team defines; other teams' statuses don't apply. */
export function projectStatusesForTeam(
    statuses: readonly LinearProjectStatus[],
    team: Pick<LinearTeam, "id">,
): LinearProjectStatus[] {
    return statuses.filter((status) => status.team === null || status.team.id === team.id)
}

export async function inspectLinearWorkspace(
    rawInput: unknown,
    options: LinearClientOptions = {},
): Promise<LinearWorkspaceInspection> {
    const input = parse(LinearWorkspaceInspectionToolValidator, rawInput)
    const client = linearClientFor(input.credentialEnv, options)
    const workspace = await client.getWorkspace()
    const [teams, issueStatuses] = await Promise.all([client.listTeams(), client.listIssueStatuses()])
    const statusesByTeam = new Map<string, LinearStatus[]>()
    for (const status of issueStatuses) {
        const statuses = statusesByTeam.get(status.team.id) ?? []
        statuses.push(statusWithoutTeam(status))
        statusesByTeam.set(status.team.id, statuses)
    }

    return {
        workspace: workspace.workspace,
        viewer: workspace.viewer,
        teams: teams.map((team) => {
            const teamIssueStatuses = sortStatuses(statusesByTeam.get(team.id) ?? [])
            const teamProjectStatuses = projectStatusesForTeam(workspace.projectStatuses, team)
            return {
                ...team,
                issueStatuses: teamIssueStatuses,
                statusProposal: {
                    issues: proposeStatuses("issues", teamIssueStatuses),
                    projects: proposeStatuses("projects", teamProjectStatuses),
                },
            }
        }),
        projectStatuses: sortProjectStatuses(workspace.projectStatuses),
        statusDefaults: LINEAR_STATUS_DEFAULTS,
    }
}
