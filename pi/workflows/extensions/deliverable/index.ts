import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"
import { Type } from "typebox"

import { compile, parse } from "../../../extensions/__lib/schema.js"
import { observeMcpTools, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import * as project from "../../../extensions/__lib/project.js"
import * as Git from "../__lib/git.js"
import { workflowTools } from "../__lib/tools.js"
import { shippingReadDecision, resolveResourceIdsContext } from "../integrations/resource-id-operations.js"
import { isResourceIdsKind, readCachedResourceIds } from "../integrations/resource-ids.js"
import { DeliveryCleanupInputSchema, DeliveryCleanupInputValidator, runDeliveryCleanup } from "./cleanup.js"
import {
    MergeResolutionCommentInputSchema,
    parseMergeResolutionCommentInput,
    prepareMergeResolutionComment,
} from "./merge-resolution.js"
import { runUmbrellaPush, runUmbrellaSync, UmbrellaInputSchema, UmbrellaInputValidator } from "./umbrella.js"
import { beginUserReview, endUserReview } from "./user-review.js"

const UserReviewInputSchema = Type.Object(
    { entityDir: Type.String({ minLength: 1, description: "Task directory" }) },
    { additionalProperties: false },
)
const UserReviewInputValidator = compile(UserReviewInputSchema)

export default function (pi: ExtensionAPI): void {
    const tools = workflowTools(pi, "delivery")
    const catalog = observeMcpTools(pi)
    tools.registerTool({
        name: "cleanup_delivery_branch",
        label: "cleanup_delivery_branch",
        description:
            "Execute an explicitly approved post-merge Task branch cleanup in the current clone from the exact configured pull_request_read get evidence for the recorded PR. Validates current state and never deletes a remote branch.",
        parameters: DeliveryCleanupInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input = parse(DeliveryCleanupInputValidator, params)
            const merge = githubMergeProof(ctx.cwd, input, catalog)
            const result = await runDeliveryCleanup({ entityDir: input.entityDir, merge }, { cwd: ctx.cwd })
            return {
                content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }],
                details: result,
            }
        },
    })
    tools.registerTool({
        name: "prepare_merge_resolution_comment",
        label: "prepare_merge_resolution_comment",
        description:
            "After an approved push of a Task merge-conflict resolution, render the PR comment that records it: the push-approved summary and the merge commit's git show --remerge-diff, folded in <details>. Validates that the stored branch ends in a pushed merge of the stored target that resolved conflicts. Returns the native comment call to run unchanged; never calls providers.",
        parameters: MergeResolutionCommentInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const result = prepareMergeResolutionComment(ctx.cwd, parseMergeResolutionCommentInput(params), catalog)
            return {
                content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }],
                details: result,
            }
        },
    })
    tools.registerTool({
        name: "sync_umbrella_branch",
        label: "sync_umbrella_branch",
        description:
            "Bring a parent's umbrella branch up to date with origin, before a child starts from it and when the parent resumes. Fetches it, then: fast-forwards the local branch (`fastForwarded`), creates it from origin when this clone lacks it, with its upstream (`created`; the .git/config write asks the user once), or reports `current`, `unpushed` (origin lacks it), `ahead` (local commits origin lacks), `checkedOut` (behind but checked out with uncommitted changes or in another worktree: nothing moved), `diverged`, or `missing`. Never merges, rebases, or pushes. `next` says what to report or ask.",
        parameters: UmbrellaInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input = parse(UmbrellaInputValidator, params)
            const result = await runUmbrellaSync(input.parentDir, { cwd: ctx.cwd })
            return { content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }], details: result }
        },
    })
    tools.registerTool({
        name: "push_umbrella_branch",
        label: "push_umbrella_branch",
        description:
            "After the user approves, push a parent's umbrella branch to origin without force and record origin as its upstream (the .git/config write asks the user once). Returns the remote URL, so you can say where it lives, and whether the upstream was recorded.",
        parameters: UmbrellaInputSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input = parse(UmbrellaInputValidator, params)
            const result = await runUmbrellaPush(input.parentDir, { cwd: ctx.cwd })
            return { content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }], details: result }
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
            const result = beginUserReview(ctx.cwd, input.entityDir)
            return { content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }], details: result }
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
            const result = endUserReview(ctx.cwd, input.entityDir)
            return { content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }], details: result }
        },
    })
}

// Extracts merged-state proof from PR-get evidence with the same validation as prepare_integration_merge.
export function githubMergeProof(
    cwd: string,
    input: { entityDir: string; evidence: { tool: string; arguments: Record<string, unknown>; response: unknown } },
    catalog: McpToolCatalog,
) {
    const context = resolveResourceIdsContext(cwd, input.entityDir, "github-pull-request")
    if (context.scope.kind !== "github-pull-request") throw new Error("cleanup requires PR addressing")
    const saved = readCachedResourceIds(context.directory, context.scope)
    if (!saved || !isResourceIdsKind(saved, "github-pull-request"))
        throw new Error("cleanup requires locally recorded PR resource IDs; investigate and record the exact PR first")
    const root = project.resolveRootDir(cwd)
    const headSha = Git.run(root, ["rev-parse", `refs/heads/${context.scope.head}`])
    const decision = shippingReadDecision(context.scope, input.evidence, headSha, saved.value.number, catalog)
    if (decision.state === "blocked") throw new Error(`merge evidence rejected: ${decision.reason}`)
    if (decision.state !== "merged") throw new Error("merge evidence does not show a merged PR; branch was preserved")
    return decision.merge
}
