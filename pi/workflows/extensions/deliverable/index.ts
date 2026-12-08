import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"
import { Type } from "typebox"

import { compile, parse } from "../../../extensions/__lib/schema.js"
import { observeMcpTools, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import * as project from "../../../extensions/__lib/project.js"
import * as Git from "../../../extensions/__lib/git.js"
import { workflowTools } from "../__lib/tools.js"
import {
    pullRequestState,
    shippingReadDecision,
    resolveResourceIdsContext,
} from "../integrations/resource-ids/operations.js"
import { isResourceIdsKind, readCachedResourceIds } from "../integrations/resource-ids/resource-ids.js"
import { DeliveryCleanupInputSchema, DeliveryCleanupInputValidator, runDeliveryCleanup } from "./cleanup.js"
import {
    MergeResolutionCommentInputSchema,
    parseMergeResolutionCommentInput,
    prepareMergeResolutionComment,
} from "./merge-resolution.js"
import {
    discardPart,
    markTaskInParts,
    NextPartInputSchema,
    NextPartInputValidator,
    PartEvidenceInputSchema,
    PartEvidenceInputValidator,
    PartTaskInputSchema,
    PartTaskInputValidator,
    recordClosedPart,
    startNextPart,
} from "./parts.js"
import { setTaskKind, TaskKindInputSchema, TaskKindInputValidator } from "./kind.js"
import { runUmbrellaPush, runUmbrellaSync, UmbrellaInputSchema, UmbrellaInputValidator } from "./umbrella.js"
import { beginUserReview, endUserReview } from "./user-review.js"
import { submitTask, SubmitTaskSchema, SubmitTaskValidator } from "./submit.js"
import { shipTask, ShipTaskSchema, ShipTaskValidator } from "./ship.js"

const UserReviewInputSchema = Type.Object(
    { entityDir: Type.String({ minLength: 1, description: "Task directory" }) },
    { additionalProperties: false },
)
const UserReviewInputValidator = compile(UserReviewInputSchema)

export default function (pi: ExtensionAPI): void {
    const tools = workflowTools(pi, "delivery")
    const catalog = observeMcpTools(pi)
    const text = (result: unknown) => ({
        content: [{ type: "text" as const, text: JSON.stringify(result) }],
        details: result,
    })
    const readPart = (
        scope: Parameters<typeof pullRequestState>[0],
        evidence: Parameters<typeof pullRequestState>[1],
        number: number,
    ) => pullRequestState(scope, evidence, number, catalog)

    // Step tools, listed in the codemode description: each returns the calls to run in one script.
    tools.registerTool(
        {
            name: "submit_task",
            label: "submit_task",
            description: "Open the delivery's PR after its commits: next is the push, the PR create, and In Review.",
            parameters: SubmitTaskSchema,
            async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
                return text(await submitTask(ctx.cwd, parse(SubmitTaskValidator, params), catalog))
            },
        },
        { listed: true },
    )
    tools.registerTool(
        {
            name: "ship_task",
            label: "ship_task",
            description:
                "Merge the delivery's PR, then finish: Done, the unblocked report, cleanup, and session analysis.",
            parameters: ShipTaskSchema,
            async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
                return text(await shipTask(ctx.cwd, parse(ShipTaskValidator, params), catalog))
            },
        },
        { listed: true },
    )

    tools.registerTool({
        name: "set_task_kind",
        label: "set_task_kind",
        description:
            "Change a Task's Kind after the user requested or approved it. Changes only the Kind the workflow tools keep; the item's kind label is a separate prepare_label_mutation.",
        parameters: TaskKindInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input = parse(TaskKindInputValidator, params)
            return text(await setTaskKind(ctx.cwd, input.entityDir, input.kind))
        },
    })
    tools.registerTool({
        name: "mark_task_in_parts",
        label: "mark_task_in_parts",
        description:
            "Mark a Task as shipping in parts (several PRs from one issue, one after another), before its first PR intent exists: when the plan says so or the user asks. Its first part works on the Task's branch; each part's PR is titled for what it does and says Part of the issue, never Closes. Refuses a Task with PR intent for its whole work.",
        parameters: PartTaskInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input = parse(PartTaskInputValidator, params)
            return text(await markTaskInParts(ctx.cwd, input.entityDir))
        },
    })
    tools.registerTool({
        name: "record_task_part",
        label: "record_task_part",
        description:
            "After a part's PR merged, in place of cleanup_delivery_branch: from the exact configured pull_request_read get of the current part's recorded PR, record the part as merged, archive its result and its final, interim, and conflict review rounds under parts/, return to the Task's base fast-forwarded from origin, and delete the local part branch. The Task is then between parts. Never deletes a remote branch. Returns partComment, the comment to post on the Task's issue for the merged part, and plan, whether to republish the published plan so its Parts section lists the part.",
        parameters: PartEvidenceInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input = parse(PartEvidenceInputValidator, params)
            return text(await recordClosedPart(ctx.cwd, { ...input, outcome: "merged" }, readPart, catalog))
        },
    })
    tools.registerTool({
        name: "drop_task_part",
        label: "drop_task_part",
        description:
            "After the user approved closing an unmerged part's PR and it was closed: from the exact configured pull_request_read get of that PR, record the part as dropped, archive its result and review rounds, return to the updated base, and delete the local part branch. The Task is then between parts. Refuses an open or merged PR. Returns plan, whether to republish the published plan so its Parts section lists the dropped part.",
        parameters: PartEvidenceInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input = parse(PartEvidenceInputValidator, params)
            return text(await recordClosedPart(ctx.cwd, { ...input, outcome: "dropped" }, readPart, catalog))
        },
    })
    tools.registerTool({
        name: "discard_task_part",
        label: "discard_task_part",
        description:
            "After the user approves, discard the current part's branch when it has no PR (a part the Task no longer needs), returning to the updated base. Reports any commits it drops. The Task is then between parts. Refuses a part with PR intent: drop that by closing its PR.",
        parameters: PartTaskInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input = parse(PartTaskInputValidator, params)
            return text(await discardPart(ctx.cwd, input.entityDir))
        },
    })
    tools.registerTool({
        name: "start_next_task_part",
        label: "start_next_task_part",
        description:
            "When the user wants another part of a Task between parts: create and check out the branch <Task prefix><slug> from the Task's base, freshly fetched from origin. Refuses while a part is unfinished and a slug an earlier part used.",
        parameters: NextPartInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input = parse(NextPartInputValidator, params)
            return text(await startNextPart(ctx.cwd, input))
        },
    })
    tools.registerTool({
        name: "cleanup_delivery_branch",
        label: "cleanup_delivery_branch",
        description:
            "Execute an explicitly approved post-merge Task branch cleanup in the current clone from the exact configured pull_request_read get evidence for the recorded PR. Validates current state and never deletes a remote branch.",
        parameters: DeliveryCleanupInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input = parse(DeliveryCleanupInputValidator, params)
            const merge = await githubMergeProof(ctx.cwd, input, catalog)
            const result = await runDeliveryCleanup({ entityDir: input.entityDir, merge }, { cwd: ctx.cwd })
            return {
                content: [{ type: "text" as const, text: JSON.stringify(result) }],
                details: result,
            }
        },
    })
    tools.registerTool({
        name: "prepare_merge_resolution_comment",
        label: "prepare_merge_resolution_comment",
        description:
            "After an approved push of a Task merge-conflict resolution, render the PR comment that records it: the push-approved summary and the merge commit's git show --remerge-diff, folded in <details>. Validates that the pushed branch holds a merge of the stored target that resolved conflicts: the newest one, so a follow-up commit after it is fine. Returns the native comment call to run unchanged; never calls providers.",
        parameters: MergeResolutionCommentInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const result = await prepareMergeResolutionComment(
                ctx.cwd,
                parseMergeResolutionCommentInput(params),
                catalog,
            )
            return {
                content: [{ type: "text" as const, text: JSON.stringify(result) }],
                details: result,
            }
        },
    })
    tools.registerTool({
        name: "sync_umbrella_branch",
        label: "sync_umbrella_branch",
        description:
            "Bring a parent's umbrella branch up to date with origin, before a child starts from it and when the parent resumes. Fetches it, then: fast-forwards the local branch (`fastForwarded`), creates it from origin, without tracking, when this clone lacks it (`created`), or reports `current`, `unpushed` (origin lacks it), `ahead` (local commits origin lacks), `checkedOut` (behind but checked out with uncommitted changes or in another worktree: nothing moved), `diverged`, or `missing`. Never merges, rebases, or pushes. `next` says what to report or ask.",
        parameters: UmbrellaInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input = parse(UmbrellaInputValidator, params)
            const result = await runUmbrellaSync(input.parentDir, ctx.cwd)
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })
    tools.registerTool({
        name: "push_umbrella_branch",
        label: "push_umbrella_branch",
        description:
            "Push a parent's umbrella branch to origin by name, without force, and record no upstream. Right after accept_plan_tasks creates it, the acceptance approves the push; any later push needs the user's approval. Returns the remote URL, so you can say where it lives.",
        parameters: UmbrellaInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input = parse(UmbrellaInputValidator, params)
            const result = await runUmbrellaPush(input.parentDir, ctx.cwd)
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })
    tools.registerTool({
        name: "begin_user_review",
        label: "begin_user_review",
        description:
            "Put a Task branch's diff in the current checkout for the user's review ('show me the diff'): HEAD detaches at the merge base with the target, so committed work shows as staged. Only HEAD moves; uncommitted work stays as it was. With no commits ahead, returns `uncommitted` and changes nothing. End with end_user_review before committing, submitting, or applying a fix.",
        parameters: UserReviewInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input = parse(UserReviewInputValidator, params)
            const result = await beginUserReview(ctx.cwd, input.entityDir)
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })
    tools.registerTool({
        name: "end_user_review",
        label: "end_user_review",
        description:
            "End a Task user review in the current checkout: reattach HEAD to the branch. Only HEAD moves; edits made during the review stay as uncommitted changes on the branch. Refuses, changing nothing, when HEAD is no longer at the review base, such as after a commit during the review.",
        parameters: UserReviewInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input = parse(UserReviewInputValidator, params)
            const result = await endUserReview(ctx.cwd, input.entityDir)
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })
}

// Extracts merged-state proof from PR-get evidence with the same validation as prepare_integration_merge.
export async function githubMergeProof(
    cwd: string,
    input: { entityDir: string; evidence: { tool: string; arguments: Record<string, unknown>; response: unknown } },
    catalog: McpToolCatalog,
) {
    const context = await resolveResourceIdsContext(cwd, input.entityDir, "github-pull-request")
    if (context.scope.kind !== "github-pull-request") throw new Error("cleanup requires PR addressing")
    const saved = await readCachedResourceIds(context.directory, context.scope)
    if (!saved || !isResourceIdsKind(saved, "github-pull-request"))
        throw new Error("cleanup requires locally recorded PR resource IDs; investigate and record the exact PR first")
    const root = project.resolveRootDir(cwd)
    const headSha = Git.run(root, ["rev-parse", `refs/heads/${context.scope.head}`])
    const decision = shippingReadDecision(context.scope, input.evidence, headSha, saved.value.number, catalog)
    if (decision.state === "blocked") throw new Error(`merge evidence rejected: ${decision.reason}`)
    if (decision.state !== "merged") throw new Error("merge evidence does not show a merged PR; branch was preserved")
    return decision.merge
}
