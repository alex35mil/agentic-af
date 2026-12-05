import { type Static, Type } from "typebox"

import { compile, parse } from "../../../extensions/__lib/schema.js"
import { mcpResponsePayload, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import type { ReadRequired, Ready, Step, Stop } from "../__lib/steps.js"
import { incomingPullRequestContext, incomingRevision } from "../integrations/forge/github/incoming-pr-context.js"
import { EvidenceSchema } from "../integrations/resource-ids/tool.js"
import { BoardReadsSchema, boardStep, type BoardReadKey } from "./board.js"
import { INCOMING_CHECKOUT_TOOLS } from "./operations.js"

// `start_pr_review`: the start of an incoming PR's private review as one step. `/pr #N` is the request to review it, so
// nothing is asked first. On a configured GitHub Project it first puts the PR on the board, when missing, and in In
// Review. Then it returns the fetch (which saves the head's changed files for the reviewer and claims no checkout) and
// the evidence reads the dossier needs, ready to run in one script. It calls no provider.

export const StartPrReviewSchema = Type.Object(
    {
        reference: Type.String({ minLength: 1, description: "#NN or the PR URL" }),
        reads: Type.Optional(Type.Unknown({ description: "Each read under its `as`" })),
    },
    { additionalProperties: false },
)
export const StartPrReviewValidator = compile(StartPrReviewSchema)
const ReadsValidator = compile(
    Type.Object({ pullRequest: EvidenceSchema, ...BoardReadsSchema.properties }, { additionalProperties: false }),
)

export type StartPrReview =
    | ReadRequired<"pullRequest" | BoardReadKey>
    | Stop
    | Ready<{ pullRequest: string; board: string | null }>

/** The `pull_request_read` methods the review's dossier draws on, beyond the PR read itself. */
const EVIDENCE_METHODS = [
    "get_diff",
    "get_reviews",
    "get_review_comments",
    "get_comments",
    "get_check_runs",
    "get_status",
]

const THEN =
    "Run next in one script. Write inspection.md from the reads and the fetch's saved sources, and call review_pull_request with sources.saved plus contributionDiff as sourcePaths; list sources.skipped as limitations. Adjudicate the findings. Then send one message: the review result, the checkout safety score for this revision, and one question: review it locally? On yes, call checkout_incoming_pr: that answer is its approval."

const ADDED =
    "Run next: it adds the PR to the Project. Then call start_pr_review again with the same reads plus the add call and its response under `added`."

export function startPrReview(
    cwd: string,
    input: Static<typeof StartPrReviewSchema>,
    tools: McpToolCatalog,
): StartPrReview {
    const context = incomingPullRequestContext(cwd, input.reference, tools)
    const selected = context.incomingPullRequest
    const read = selected.read
    if (read.state === "unavailable") return { state: "stop", reason: read.reason }
    const call = { tool: read.tool, arguments: read.arguments }
    if (input.reads === undefined) return { state: "readRequired", reads: [{ ...call, as: "pullRequest" }] }

    const { pullRequest: evidence, ...boardReads } = parse(ReadsValidator, input.reads)
    const revision = incomingRevision(context.roles.forge.config, selected, evidence, tools)
    const response = mcpResponsePayload(evidence.response)
    if (response.merged === true) return { state: "stop", reason: `${selected.url} is already merged` }
    if (response.state !== "open") return { state: "stop", reason: `${selected.url} is closed` }

    // The board comes first: a missing PR is added (then this step runs again for In Review), and In Review is set.
    const before: Step[] = []
    let board: string | null = null
    const step = boardStep(cwd, input.reference, evidence, boardReads, "review", tools)
    switch (step.state) {
        case "none":
            break
        case "readRequired":
            return step
        case "blocked":
            return { state: "stop", reason: `Project: ${step.reason}` }
        case "settled":
            board = step.status
            break
        case "write":
            if (step.next[0].arguments.method === "add_project_item")
                return { state: "ready", next: step.next, then: ADDED }
            before.push(...step.next)
            board = step.status
            break
    }

    const address = { ...selected.repository, pullNumber: selected.number }
    const next: Step[] = [
        ...before,
        { tool: INCOMING_CHECKOUT_TOOLS.prepare, arguments: { reference: input.reference, evidence } },
        ...EVIDENCE_METHODS.map((method) => ({ tool: read.tool, arguments: { method, ...address } })),
    ]
    return {
        state: "ready",
        next,
        then: THEN,
        facts: { pullRequest: `${revision.repository.owner}/${revision.repository.repo}#${revision.number}`, board },
    }
}
