import { type Static, Type } from "typebox"

import { compile, parse } from "../../../extensions/__lib/schema.js"
import { getMcpToolName, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import * as Git from "../../../extensions/__lib/git.js"
import * as project from "../../../extensions/__lib/project.js"
import { prDelivery, readEntityStatus, requireDelivery, resolveEntityDirectory } from "../__lib/entity.js"
import { assertArtifactPersistencePrepared, assertWorkerArtifactsLinked } from "../__lib/project-config.js"
import type { ReadRequired, Ready, Step, Stop } from "../__lib/steps.js"
import { activityWrites } from "../integrations/activity.js"
import { reportPullState } from "../integrations/kept-state.js"
import { entityWorkItem } from "../integrations/blockers/index.js"
import { loadIntegrationRoles } from "../integrations/config.js"
import { isResourceIdsKind, readCachedResourceIds } from "../integrations/resource-ids/resource-ids.js"
import {
    type ProviderEvidence,
    resolveResourceIdsContext,
    shippingReadDecision,
} from "../integrations/resource-ids/operations.js"
import { EvidenceSchema } from "../integrations/resource-ids/tool.js"

// `ship_task`: merge the delivery's PR and finish, in one step. It needs only the PR read, so a finish-only "ship it"
// on submitted work needs no resume reading list (#71). Every check stays: the merge decision checks the recorded PR,
// head, base, and the local branch's commit; Done follows only a read showing the PR merged; cleanup takes that read.

export const ShipTaskSchema = Type.Object(
    {
        entityDir: Type.String({ minLength: 1 }),
        reads: Type.Optional(
            Type.Unknown({ description: "{ pullRequest: <the read readRequired asks for, with its response> }" }),
        ),
        commitTitle: Type.Optional(
            Type.String({ minLength: 1, description: "The squash commit title, by the commit skill's message rules" }),
        ),
        labels: Type.Optional(Type.Unknown({ description: "Linear: { catalog, applied }, the issue's label facts" })),
    },
    { additionalProperties: false },
)
export const ShipTaskValidator = compile(ShipTaskSchema)
const ReadsValidator = compile(Type.Object({ pullRequest: EvidenceSchema }, { additionalProperties: false }))

export type ShipTask = ReadRequired<"pullRequest"> | Stop | Ready

export async function shipTask(
    cwd: string,
    input: Static<typeof ShipTaskSchema>,
    tools: McpToolCatalog,
): Promise<ShipTask> {
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    // Part records and cleanup write the source checkout's artifacts, never a worker's own copy.
    assertWorkerArtifactsLinked(root)
    const directory = resolveEntityDirectory(root, cwd, input.entityDir)
    const status = await readEntityStatus(directory)
    const delivery = requireDelivery(status, "Shipping")
    const roles = loadIntegrationRoles(root)
    if (roles.forge.state !== "on") return { state: "stop", reason: "the forge is off: there's no PR to merge" }
    const context = await resolveResourceIdsContext(cwd, input.entityDir, "github-pull-request")
    if (context.scope.kind !== "github-pull-request")
        return { state: "stop", reason: "shipping needs a PR: submit first" }
    const saved = await readCachedResourceIds(context.directory, context.scope)
    if (!saved || !isResourceIdsKind(saved, "github-pull-request"))
        return {
            state: "stop",
            reason: "the PR isn't recorded here: find it with find_pull_request, or submit first",
        }
    const number = saved.value.number
    const read = {
        tool: getMcpToolName(context.scope.mcpServer, "pull_request_read", tools),
        arguments: { method: "get", ...context.scope.repository, pullNumber: number },
    }
    if (input.reads === undefined) return { state: "readRequired", reads: [{ ...read, as: "pullRequest" }] }

    const evidence = parse(ReadsValidator, input.reads).pullRequest as ProviderEvidence
    const decision = shippingReadDecision(
        context.scope,
        evidence,
        Git.run(cwd, ["rev-parse", `refs/heads/${delivery.branch}`]),
        number,
        tools,
    )
    switch (decision.state) {
        case "blocked":
            return { state: "stop", reason: decision.reason }
        case "merge-needed": {
            if (!input.commitTitle)
                return {
                    state: "readRequired",
                    reads: [],
                    also: [
                        `commitTitle: the squash commit title, by the commit skill's message rules, summarizing ${delivery.kind === "part" ? "the part's PR title" : "the Task's title"} (#${number})`,
                    ],
                }
            const merge: Step = {
                tool: getMcpToolName(context.scope.mcpServer, "merge_pull_request", tools),
                arguments: { ...decision.arguments, commit_title: input.commitTitle },
            }
            return {
                state: "ready",
                next: [merge, read],
                then: "Call ship_task again with the PR read taken after the merge, to finish. When the merge fails for failed checks or conflicts, stop and report it.",
            }
        }
        case "merged":
            break
    }

    // The read shows the merge: the daemon keeps the PR merged at once.
    await reportPullState(directory, context.scope.repository, number, "merged")
    // Merged: Done and Phase cleared, the unblocked report, cleanup, session analysis. A part records itself instead.
    const steps: Step[] = []
    switch (prDelivery(status)) {
        case "part": {
            steps.push({ tool: "record_task_part", arguments: { entityDir: input.entityDir, evidence } })
            const board = await activityWrites(cwd, input.entityDir, "inProgress", "execution", input.labels, tools)
            switch (board.state) {
                case "ready":
                    steps.push(...board.next)
                    break
                case "readRequired":
                case "stop":
                    return board
            }
            return {
                state: "ready",
                next: steps,
                then: "Post the part's partComment and republish the plan when record_task_part says so. Then ask the user: another part, or is the Task done? 'Ship it and finish' already answered done.",
            }
        }
        case "whole":
            break
    }
    const board = await activityWrites(cwd, input.entityDir, "done", null, input.labels, tools)
    switch (board.state) {
        case "ready":
            steps.push(...board.next)
            break
        case "readRequired":
        case "stop":
            return board
    }
    const item = roles.tracker.state === "on" ? entityWorkItem(status.tracker) : undefined
    if (item) steps.push({ tool: "read_blocked_items", arguments: { item } })
    steps.push(
        { tool: "cleanup_delivery_branch", arguments: { entityDir: input.entityDir, evidence } },
        { tool: "inspect_session_analysis", arguments: {} },
    )
    return {
        state: "ready",
        next: steps,
        then: "Report what shipped in one line, list the unblocked items, and when inspect_session_analysis returns enabled, read session analysis. A failed read_blocked_items is reported in one line and the calls after it still run. A failed cleanup keeps the merge and Done: report it and retry cleanup alone.",
    }
}
