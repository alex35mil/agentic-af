import { type Static, Type } from "typebox"

import { compile, parse } from "../../../extensions/__lib/schema.js"
import { mcpResponsePayload, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import type { ReadRequired, Ready, Step, Stop } from "../__lib/steps.js"
import { incomingPullRequestContext, incomingRevision } from "../integrations/forge/github/incoming-pr-context.js"
import { EvidenceSchema } from "../integrations/resource-ids/tool.js"
import { INCOMING_CHECKOUT_TOOLS } from "./operations.js"

// `start_pr_review`: the start of an incoming PR's private review as one step. `/pr #N` is the request to review it, so
// nothing is asked first. From the PR read it returns the fetch (which saves the head's changed files for the reviewer
// and claims no checkout) and the evidence reads the dossier needs, ready to run in one script. It calls no provider.

export const StartPrReviewSchema = Type.Object(
    {
        reference: Type.String({ minLength: 1, description: "#NN or the PR URL" }),
        reads: Type.Optional(Type.Unknown({ description: "{ pullRequest }" })),
    },
    { additionalProperties: false },
)
export const StartPrReviewValidator = compile(StartPrReviewSchema)
const ReadsValidator = compile(Type.Object({ pullRequest: EvidenceSchema }, { additionalProperties: false }))

/** What the review needs from a configured Project board before it starts, by the Project procedure. */
type ProjectFacts = { state: "disabled"; reason: string } | { state: "enabled"; procedure: string; lookup: Step }

export type StartPrReview = ReadRequired<"pullRequest"> | Stop | Ready<{ pullRequest: string; project: ProjectFacts }>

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

    const evidence = parse(ReadsValidator, input.reads).pullRequest
    const revision = incomingRevision(context.roles.forge.config, selected, evidence, tools)
    const response = mcpResponsePayload(evidence.response)
    if (response.merged === true) return { state: "stop", reason: `${selected.url} is already merged` }
    if (response.state !== "open") return { state: "stop", reason: `${selected.url} is closed` }

    const address = { ...selected.repository, pullNumber: selected.number }
    const next: Step[] = [
        {
            tool: INCOMING_CHECKOUT_TOOLS.prepare,
            arguments: { reference: input.reference, evidence },
        },
        ...EVIDENCE_METHODS.map((method) => ({ tool: read.tool, arguments: { method, ...address } })),
    ]
    const board = context.project
    let project: ProjectFacts
    switch (board.state) {
        case "disabled":
            project = { state: "disabled", reason: board.reason }
            break
        case "enabled":
            if (board.lookup.state === "unavailable") return { state: "stop", reason: board.lookup.reason }
            project = {
                state: "enabled",
                procedure:
                    "Before the review, handle the board by the Project procedure: ask Backlog or Todo only when the PR isn't on it, then set In Review with plan_incoming_pr_review.",
                lookup: { tool: board.lookup.tool, arguments: board.lookup.arguments },
            }
            break
    }
    return {
        state: "ready",
        next,
        then: THEN,
        facts: { pullRequest: `${revision.repository.owner}/${revision.repository.repo}#${revision.number}`, project },
    }
}
