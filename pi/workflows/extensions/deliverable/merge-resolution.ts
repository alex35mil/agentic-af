import * as cp from "node:child_process"

import { type Static, Type } from "typebox"

import { compile, parse } from "../../../extensions/__lib/schema.js"
import { getMcpToolName, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import * as project from "../../../extensions/__lib/project.js"
import * as Git from "../../../extensions/__lib/git.js"
import { foldedDiff, MAX_COMMENT_BODY } from "../integrations/publication/comment-diff.js"
import { resolveResourceIdsContext } from "../integrations/resource-ids/operations.js"
import { isResourceIdsKind, readCachedResourceIds } from "../integrations/resource-ids/resource-ids.js"

// Records a pushed merge-conflict resolution on its PR: the push-approved summary plus the
// `git show --remerge-diff` of the merge commit, folded like every other generated diff.

export const MergeResolutionCommentInputSchema = Type.Object(
    {
        entityDir: Type.String({ minLength: 1, description: "Task directory" }),
        summary: Type.String({
            minLength: 1,
            description:
                "The plain-words resolution summary the user approved with the push: what conflicted and how each side was kept or combined",
        }),
    },
    { additionalProperties: false },
)
export const MergeResolutionCommentInputValidator = compile(MergeResolutionCommentInputSchema)
export type MergeResolutionCommentInput = Static<typeof MergeResolutionCommentInputSchema>

export function mergeResolutionMarker(merge: string): string {
    return `<!-- merge-resolution:${merge} -->`
}

export function renderMergeResolutionComment(input: {
    summary: string
    target: string
    targetSha: string
    merge: string
    remergeDiff: string
}): string {
    const short = (sha: string) => sha.slice(0, 12)
    const head = [
        "**Merge conflict resolved**",
        `Merged \`${input.target}\` at \`${short(input.targetSha)}\` into this branch as \`${short(input.merge)}\`.`,
        input.summary.trim(),
    ]
    const marker = mergeResolutionMarker(input.merge)
    const full = [...head, foldedDiff("github", "Conflict resolution", input.remergeDiff), marker].join("\n\n")
    if (full.length <= MAX_COMMENT_BODY) return full
    return [
        ...head,
        `The resolution diff is too large to include here. Run \`git show --remerge-diff ${input.merge}\` to see it.`,
        marker,
    ].join("\n\n")
}

// Git reads with configured external diff and text-conversion programs disabled.
function remergeDiff(root: string, merge: string): string {
    const result = cp.spawnSync(
        "git",
        [
            "--no-pager",
            "-c",
            "diff.external=",
            "-c",
            "core.fsmonitor=false",
            "show",
            "--remerge-diff",
            "--format=",
            "--no-ext-diff",
            "--no-textconv",
            "--no-color",
            merge,
        ],
        { cwd: root, encoding: "utf-8", maxBuffer: 64 * 1024 * 1024, env: { ...process.env, GIT_OPTIONAL_LOCKS: "0" } },
    )
    if (result.status !== 0) throw new Error(`git show --remerge-diff failed: ${(result.stderr || "").trim()}`)
    return result.stdout.replace(/\n+$/, "")
}

/**
 * Validates the pushed merge against local state and returns the PR comment call as `mutation`.
 * Reads only local Git and workflow state; makes no provider call.
 */
export async function prepareMergeResolutionComment(
    cwd: string,
    input: MergeResolutionCommentInput,
    catalog: McpToolCatalog,
) {
    const context = await resolveResourceIdsContext(cwd, input.entityDir, "github-pull-request")
    if (context.scope.kind !== "github-pull-request") throw new Error("merge-resolution comment requires PR addressing")
    const saved = await readCachedResourceIds(context.directory, context.scope)
    if (!saved || !isResourceIdsKind(saved, "github-pull-request"))
        throw new Error("merge-resolution comment requires the locally recorded PR; investigate and record it first")
    const root = project.resolveRootDir(cwd)
    const { head: branch, target } = context.scope
    const targetRef = `refs/remotes/origin/${target}`
    const pushed = Git.tryRun(root, ["rev-parse", "--verify", "--quiet", `refs/remotes/origin/${branch}^{commit}`])
    if (!pushed) throw new Error(`origin/${branch} doesn't exist; push the branch before recording`)
    const local = Git.run(root, ["rev-parse", `refs/heads/${branch}^{commit}`])
    if (local !== pushed) throw new Error(`origin/${branch} isn't at ${branch}; push it before recording`)
    const { merge, parents } = newestTargetMerge(root, pushed, targetRef, branch)
    const diff = remergeDiff(root, merge)
    if (!diff.trim()) throw new Error("the merge resolved no conflicts, so there is no resolution to record")
    const body = renderMergeResolutionComment({
        summary: input.summary,
        target,
        targetSha: parents[1],
        merge,
        remergeDiff: diff,
    })
    return {
        merge,
        marker: mergeResolutionMarker(merge),
        mutation: {
            tool: getMcpToolName(context.scope.mcpServer, "add_issue_comment", catalog),
            arguments: { ...context.scope.repository, issue_number: saved.value.number, body },
        },
    }
}

/**
 * The newest merge of the target on the pushed branch: walking first parents back from its head over the commits the
 * target doesn't have, the first with two parents whose second is on the target. Follow-up commits after the merge
 * (a change outside the resolution) are allowed; the comment records the merge.
 */
function newestTargetMerge(root: string, head: string, targetRef: string, branch: string) {
    const commits = Git.run(root, ["rev-list", "--first-parent", head, "--not", targetRef]).split("\n").filter(Boolean)
    for (const commit of commits) {
        const parents = Git.run(root, ["rev-parse", `${commit}^@`])
            .split("\n")
            .filter(Boolean)
        if (parents.length === 2 && Git.succeeds(root, ["merge-base", "--is-ancestor", parents[1], targetRef]))
            return { merge: commit, parents }
    }
    throw new Error(`no merge of ${targetRef.replace("refs/remotes/", "")} on origin/${branch}; nothing to record`)
}

export function parseMergeResolutionCommentInput(params: unknown): MergeResolutionCommentInput {
    return parse(MergeResolutionCommentInputValidator, params)
}
