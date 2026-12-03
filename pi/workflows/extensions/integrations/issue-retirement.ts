import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile, parse } from "../../../extensions/__lib/schema.js"
import { getMcpToolName, mcpResponsePayload, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import * as project from "../../../extensions/__lib/project.js"
import { assertArtifactPersistencePrepared } from "../__lib/project-config.js"
import { readEntityStatus, resolveEntityDirectory } from "../__lib/entity.js"
import { loadIntegrationRoles, requireTracker } from "./config.js"
import { LinearPhaseInputSchema, linearPhaseFacts, resolveLinearPhaseGroup } from "./phase.js"
import { requireProviderCall } from "./provider-evidence.js"
import { isResourceIdsKind, readCachedResourceIds } from "./resource-ids/resource-ids.js"
import { EvidenceSchema } from "./resource-ids/tool.js"

// A Linear Task issue whose Project replaced it, when it became an Epic: canceled, without Phase, with a comment
// that links the Project. GitHub keeps the same issue, so nothing there is retired.

export const LinearIssueRetirementSchema = Type.Object(
    {
        entityDir: Type.String({ minLength: 1, description: "The Epic the issue was converted to" }),
        issue: Type.Union([EvidenceSchema], {
            description: "A fresh get_issue read of the converted issue, by the UUID the Epic records",
        }),
        labels: Type.Union([LinearPhaseInputSchema], {
            description: "The issue label catalog and the issue's applied label IDs, as for Phase",
        }),
    },
    { additionalProperties: false },
)
export const LinearIssueRetirementValidator = compile(LinearIssueRetirementSchema)
export type LinearIssueRetirementInput = Static<typeof LinearIssueRetirementSchema>

interface ProviderCall {
    tool: string
    arguments: Record<string, unknown>
}

export interface LinearIssueRetirement {
    issue: string
    /** The calls to run, in order: the cancel when the issue isn't retired yet, then the comment. */
    calls: ProviderCall[]
}

/** The calls that retire an Epic's converted Linear issue. Validates the read against `convertedFrom`; runs nothing. */
export function prepareLinearIssueRetirement(
    cwd: string,
    input: LinearIssueRetirementInput,
    tools: McpToolCatalog,
): LinearIssueRetirement {
    parse(LinearIssueRetirementValidator, input)
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    const tracker = requireTracker(loadIntegrationRoles(root), "issue retirement")
    if (tracker.provider !== "linear") throw new Error("only a Linear Task issue is retired: GitHub keeps the issue")
    const directory = resolveEntityDirectory(root, cwd, input.entityDir)
    const status = readEntityStatus(directory)
    if (status.entity !== "epic" || !status.convertedFrom)
        throw new Error(`${input.entityDir} is no Epic converted from a Linear issue`)
    if (status.tracker.provider !== "linear" || status.tracker.resource !== "project")
        throw new Error("a converted Epic is a Linear Project")
    const { issueId, identifier } = status.convertedFrom
    requireProviderCall(
        input.issue,
        { server: tracker.mcpServer, operation: "get_issue", expected: { id: issueId } },
        tools,
        "converted issue",
    )
    const issue = mcpResponsePayload(input.issue.response)
    if (issue.uuid !== issueId) throw new Error(`the read is for another issue, not ${identifier}`)
    const team = issue.team
    const teamName = typeof team === "string" ? team : (team as { name?: unknown } | null)?.name
    if (teamName !== undefined && teamName !== tracker.team)
        throw new Error(`${identifier} isn't in the configured team ${tracker.team}`)

    const projectUrl = projectUrlOf(directory, tracker.mcpServer, tracker.team, status.tracker.external.projectId)
    const call = (operation: string, args: Record<string, unknown>): ProviderCall => ({
        tool: getMcpToolName(tracker.mcpServer, operation, tools),
        arguments: args,
    })
    // Phase shows only In Progress work, so a canceled issue drops its Phase label and keeps every other one.
    const facts = linearPhaseFacts(input.labels)
    if (facts.provider !== "linear") throw new Error("unreachable: Linear label facts")
    const phaseIds = tracker.phase
        ? new Set(resolveLinearPhaseGroup(tracker, "task", facts.catalog).childIds)
        : new Set<string>()
    const labels = facts.applied.filter((id) => !phaseIds.has(id))
    const canceled = statusName(issue) === tracker.statuses.issues.canceled
    const retired = canceled && labels.length === facts.applied.length
    return {
        issue: identifier,
        calls: [
            ...(retired ? [] : [call("save_issue", { id: issueId, state: tracker.statuses.issues.canceled, labels })]),
            call("save_comment", {
                issueId,
                body: `This Task became an Epic: [${status.title}](${projectUrl}). Its plan and discussion continue there.`,
            }),
        ],
    }
}

function statusName(issue: Record<string, unknown>): string | undefined {
    const status = issue.status ?? issue.state
    if (typeof status === "string") return status
    const name = (status as { name?: unknown } | null | undefined)?.name
    return typeof name === "string" ? name : undefined
}

function projectUrlOf(directory: string, mcpServer: string, team: string, projectId: string): string {
    const ids = readCachedResourceIds(directory, {
        entity: path.basename(directory),
        kind: "linear-project",
        mcpServer,
        team,
        projectId,
    })
    if (!ids || !isResourceIdsKind(ids, "linear-project"))
        throw new Error("the Epic's Project URL isn't recorded; record its Resource IDs from a get_project read first")
    return ids.value.url
}
