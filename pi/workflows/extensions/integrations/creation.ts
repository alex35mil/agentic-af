import * as path from "node:path"

import {
    getMcpToolName,
    mcpResponsePayload,
    requireMcpTool,
    type McpToolCatalog,
} from "../../../extensions/__lib/mcp.js"
import * as project from "../../../extensions/__lib/project.js"
import {
    type Delivery,
    deliveryTitle,
    type EntityStatus,
    readEntity,
    readEntityStatus,
    requireDelivery,
    resolveEntityDirectory,
    saveEntity,
    withForgeIntent,
} from "../__lib/entity.js"
import { assertArtifactPersistencePrepared } from "../__lib/project-config.js"
import { readReviewCycle, unfinishedCycleReason } from "../__lib/review-rounds.js"
import { type IntegrationRoles, loadIntegrationRoles, requireForge } from "./config.js"
import { trackerItemTitle } from "./issue-read.js"
import { assertEntityTracker } from "./policy.js"
import { reportPullState } from "./kept-state.js"
import {
    gitHubResourceNumber,
    isResourceIdsKind,
    parseResourceIds,
    recordResourceIds,
} from "./resource-ids/resource-ids.js"
import { resolveResourceIdsContext, type ProviderEvidence } from "./resource-ids/operations.js"

const CREATE_OPERATION = "create_pull_request"

// The create call's required arguments; the returned call and the evidence check share them.
function pullRequestCreateArguments(
    repository: { owner: string; repo: string },
    head: string,
    target: string,
    title: string,
) {
    return { owner: repository.owner, repo: repository.repo, head, base: target, title }
}

/** Whether PR creation changed the stored title to the tracker issue's current one. */
export type PullRequestTitleSync = { state: "unchanged" } | { state: "updated"; from: string; to: string }

// The PR title: the tracker item's current title from a fresh read, since it may have been retitled after
// initialization. That's the Task's or parent's issue, or a Linear Epic's Project. Without an item to read (a local
// Task, or the tracker role off), the stored title stands and evidence is refused.
function currentTitle(
    status: EntityStatus,
    roles: IntegrationRoles,
    evidence: ProviderEvidence | undefined,
    tools: McpToolCatalog,
): string {
    const stored = () => {
        if (evidence) throw new Error("PR creation takes no tracker issue read: this entity has no issue to read")
        return status.title
    }
    const record = status.tracker
    switch (record.provider) {
        case "local":
            return stored()
        case "github":
        case "linear":
            break
    }
    switch (roles.tracker.state) {
        case "off":
            return stored()
        case "on":
            break
    }
    const tracker = roles.tracker.config
    assertEntityTracker(status, tracker)
    if (!evidence) throw new Error("PR creation needs a fresh read of the tracker item, for its current title")
    return trackerItemTitle(record, tracker, evidence, tools, "tracker item")
}

/** What the PR title comes from: the tracker item (a whole Task, an umbrella branch), or the part's own title. */
export interface PullRequestTitleInput {
    /** A fresh read of the tracker item, for a whole Task's or umbrella's title. */
    evidence?: ProviderEvidence
    /** A part's PR title: what this part does. */
    partTitle?: string
}

// The title a delivery's PR gets, and whether a whole Task's stored title changed with it. A part names itself and
// takes no tracker read; a whole Task and an umbrella follow the tracker item and take no part title.
function deliveryPullRequestTitle(
    delivery: Delivery,
    roles: IntegrationRoles,
    input: PullRequestTitleInput,
    tools: McpToolCatalog,
): { title: string; sync: PullRequestTitleSync } {
    switch (delivery.kind) {
        case "part": {
            if (input.evidence)
                throw new Error("a part's PR is titled for what it does: pass partTitle, not a tracker issue read")
            const title = input.partTitle?.trim()
            if (!title || /[\r\n]/.test(title))
                throw new Error("a part's PR needs partTitle: one line saying what this part does")
            return { title, sync: { state: "unchanged" } }
        }
        case "task":
        case "umbrella": {
            if (input.partTitle !== undefined)
                throw new Error(
                    "partTitle is for a Task that ships in parts; this PR takes its title from the tracker item",
                )
            const status = delivery.status
            const title = currentTitle(status, roles, input.evidence, tools)
            return {
                title,
                sync:
                    title === status.title
                        ? { state: "unchanged" }
                        : { state: "updated", from: status.title, to: title },
            }
        }
    }
}

// PR creation: save the immutable repository, head, and target intent and return the exact
// create call, then record the created PR's number and URL. Tracker objects are created
// before the entity exists. A new PR needs the newest final review cycle finished; an existing
// PR needs no local review state, so a fresh clone can still update and merge it. The title
// is saved with the intent, so recording and shipping use it too: a whole Task's and an umbrella's follows the
// tracker item, a part's is its own. The delivery is a Task's branch into its target, the current part's branch
// into the Task's base, or a parent's umbrella branch into its base.
export async function beginPullRequestCreation(
    cwd: string,
    entityDir: string,
    input: PullRequestTitleInput,
    tools: McpToolCatalog,
) {
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    const roles = loadIntegrationRoles(root)
    const forge = requireForge(roles, "PR creation")
    const directory = resolveEntityDirectory(root, cwd, entityDir)
    {
        // The intent is saved over the revision read, so two sessions can't both save one: the second is refused.
        const entity = await readEntity(directory)
        const delivery = requireDelivery(entity.status, "PR creation")
        if (delivery.forge) throw new Error("PR intent already exists; reconcile it instead of creating a replacement")
        const cycle = readReviewCycle(directory, "final")
        switch (cycle.state) {
            case "none":
            case "awaitingVerification":
                throw new Error(`a new PR requires a finished final review: ${unfinishedCycleReason(cycle, "final")}`)
            case "finished":
                break
        }
        const tool = getMcpToolName(forge.mcpServer, CREATE_OPERATION, tools)
        const { title, sync: titleSync } = deliveryPullRequestTitle(delivery, roles, input, tools)
        const intent = withForgeIntent(
            delivery,
            { provider: "github", repository: { ...forge.repository }, head: delivery.branch, target: delivery.target },
            title,
        )
        await saveEntity(entity, intent)
        return {
            entity: path.basename(directory),
            state: "intent" as const,
            mutation: {
                tool,
                arguments: pullRequestCreateArguments(forge.repository, delivery.branch, delivery.target, title),
            },
            title: titleSync,
            authorization:
                "checkpoint only; add the rendered body as arguments.body and run mutation unchanged under the existing submission approval and permissions",
        }
    }
}

/**
 * The saved PR intent's create call, for a create that complete reads show never landed: the same repository, head,
 * target, and saved title the first call returned. Changes nothing.
 */
export async function pendingPullRequestCreation(cwd: string, entityDir: string, tools: McpToolCatalog) {
    const root = project.resolveRootDir(cwd)
    const forge = requireForge(loadIntegrationRoles(root), "PR creation")
    const delivery = requireDelivery(
        await readEntityStatus(resolveEntityDirectory(root, cwd, entityDir)),
        "PR creation",
    )
    const intent = delivery.forge
    if (!intent) throw new Error("no PR intent is saved: there's no pending create")
    return {
        tool: getMcpToolName(forge.mcpServer, CREATE_OPERATION, tools),
        arguments: pullRequestCreateArguments(intent.repository, intent.head, intent.target, deliveryTitle(delivery)),
    }
}

export async function recordPullRequestCreation(
    cwd: string,
    entityDir: string,
    evidence: ProviderEvidence,
    tools: McpToolCatalog,
) {
    const { status, scope, directory } = await resolveResourceIdsContext(cwd, entityDir, "github-pull-request")
    if (scope.kind !== "github-pull-request") throw new Error("PR recording requires prepared forge intent")
    const response = mcpResponsePayload(evidence.response)
    requireMcpTool(evidence.tool, scope.mcpServer, CREATE_OPERATION, tools, "PR creation evidence")
    const title = deliveryTitle(requireDelivery(status, "PR recording"))
    const expected = pullRequestCreateArguments(scope.repository, scope.head, scope.target, title)
    for (const [key, value] of Object.entries(expected))
        if (JSON.stringify(evidence.arguments[key]) !== JSON.stringify(value))
            throw new Error(`creation evidence ${key} does not match the intended request`)
    if (typeof response.url !== "string" || !response.url)
        throw new Error("creation response omits required identity; preserve the intent and reconcile")
    const url = response.url
    const ids = parseResourceIds({ scope, value: { number: gitHubResourceNumber(url, scope.repository, "pull"), url } })
    await recordResourceIds(directory, [ids])
    const reported = isResourceIdsKind(ids, "github-pull-request")
        ? await reportPullState(directory, scope.repository, ids.value.number, "open")
        : {}
    return { entity: path.basename(directory), resourceIds: [ids], ...reported }
}
