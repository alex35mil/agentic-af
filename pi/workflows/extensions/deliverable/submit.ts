import * as fs from "node:fs"
import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile, parse } from "../../../extensions/__lib/schema.js"
import * as Git from "../../../extensions/__lib/git.js"
import { getMcpToolName, mcpResponseValue, requireMcpTool, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import * as project from "../../../extensions/__lib/project.js"
import {
    type Delivery,
    type EntityStatus,
    readEntityStatus,
    requireDelivery,
    resolveEntityDirectory,
} from "../__lib/entity.js"
import { assertWorkerArtifactsLinked } from "../__lib/project-config.js"
import type { ReadRequired, Ready, Step, Stop } from "../__lib/steps.js"
import { activityWrites } from "../integrations/activity.js"
import { loadIntegrationRoles } from "../integrations/config.js"
import { beginPullRequestCreation, pendingPullRequestCreation } from "../integrations/creation.js"
import { pullRequestListing } from "../integrations/forge/github/find-pull-request.js"
import { renderEntityProviderBody } from "../integrations/publication/provider-body.js"
import { isResourceIdsKind, readCachedResourceIds } from "../integrations/resource-ids/resource-ids.js"
import { EvidenceSchema } from "../integrations/resource-ids/tool.js"
import { resolveResourceIdsContext, type ProviderEvidence } from "../integrations/resource-ids/operations.js"

// `submit_task`: open the delivery's PR in one step. It saves the PR intent (after the checks the separate tools run:
// a finished final review, no intent already, the forge), renders the body from the completion artifact, and returns
// the push, the create with its record, and In Review with Phase cleared. Committing stays with the agent and the
// commit skill, before this call. Called again with the intent saved and no PR recorded, it asks for the PRs on the
// intent's head and target and returns the same create (none), the found PR's record (one that matches), or a stop.

export const SubmitTaskSchema = Type.Object(
    {
        entityDir: Type.String({ minLength: 1 }),
        reads: Type.Optional(Type.Unknown({ description: "Each read readRequired asks for, under its `as`" })),
        partTitle: Type.Optional(
            Type.String({
                minLength: 1,
                pattern: "^[^\\r\\n]+$",
                description: "A part's PR title: what this part does",
            }),
        ),
        labels: Type.Optional(Type.Unknown({ description: "Linear: { catalog, applied }, the issue's label facts" })),
    },
    { additionalProperties: false },
)
export const SubmitTaskValidator = compile(SubmitTaskSchema)
const ReadsValidator = compile(
    Type.Object(
        {
            issue: Type.Optional(EvidenceSchema),
            pullRequests: Type.Optional(Type.Array(EvidenceSchema, { minItems: 1 })),
        },
        { additionalProperties: false },
    ),
)

/** `issue` titles a new PR; `pullRequests` holds every page of the PRs on a saved intent's head and target. */
export type SubmitTask = ReadRequired<"issue" | "pullRequests"> | Stop | Ready

/** The page size of the PR list a repeat call reads: a shorter page is the last. */
const PULL_REQUEST_PAGE = 100

/** GitHub's answer to a PR create for a branch it hasn't registered yet, right after the push. */
const UNREGISTERED_HEAD = "PullRequest.head (invalid)"

export async function submitTask(
    cwd: string,
    input: Static<typeof SubmitTaskSchema>,
    tools: McpToolCatalog,
): Promise<SubmitTask> {
    const root = project.resolveRootDir(cwd)
    // The PR intent and its IDs must land in the source checkout's artifacts, never a worker's own copy.
    assertWorkerArtifactsLinked(root)
    const directory = resolveEntityDirectory(root, cwd, input.entityDir)
    const status = await readEntityStatus(directory)
    const delivery = requireDelivery(status, "Submission")
    const roles = loadIntegrationRoles(root)
    if (roles.forge.state !== "on")
        return { state: "stop", reason: "the forge is off: the work stays in local commits, and there's no PR to open" }
    if (delivery.forge) return repeatSubmission(cwd, input, directory, delivery, tools)

    // The PR title comes from a fresh read of the tracker issue, so a retitle since the start is kept. A part takes its
    // own title, and a local Task or a tracker that's off has no issue to read.
    const titled = delivery.kind === "part" || status.tracker.provider === "local" || roles.tracker.state !== "on"
    if (delivery.kind === "part" && !input.partTitle)
        return {
            state: "readRequired",
            reads: [],
            also: ["partTitle: the part's PR title, saying what this part does"],
        }
    if (!titled && input.reads === undefined) return { state: "readRequired", reads: [issueRead(status, roles, tools)] }
    const reads = input.reads === undefined ? undefined : parse(ReadsValidator, input.reads)

    // The board writes first, so a missing Linear label read is asked for before any intent is saved.
    const board = await activityWrites(cwd, input.entityDir, "inReview", null, input.labels, tools)
    switch (board.state) {
        case "ready":
            break
        case "readRequired":
        case "stop":
            return board
    }

    const body = await pullRequestBody(cwd, input.entityDir, directory)
    if (body === undefined)
        return { state: "stop", reason: "the completion artifact (result.md or report.md) is missing" }

    let begun
    try {
        begun = await beginPullRequestCreation(
            cwd,
            input.entityDir,
            {
                ...(reads ? { evidence: reads.issue as ProviderEvidence } : {}),
                ...(input.partTitle ? { partTitle: input.partTitle } : {}),
            },
            tools,
        )
    } catch (error) {
        return { state: "stop", reason: error instanceof Error ? error.message : String(error) }
    }

    return {
        state: "ready",
        next: [pushStep(input.entityDir, delivery), createStep(input.entityDir, begun.mutation, body), ...board.next],
        then: `Report the PR in one line with its URL${begun.title.state === "updated" ? ", and that its title follows the issue's new title" : ""}. Stop there: shipping needs "ship it".`,
    }
}

/**
 * A call with the PR intent already saved: a repeat before the create ran, or after its outcome was lost. Complete
 * pages of the PRs on the intent's head and target decide: none proves the create never ran, so the same create
 * follows; one open PR that matches every rule is recorded; anything else stops for the user.
 */
async function repeatSubmission(
    cwd: string,
    input: Static<typeof SubmitTaskSchema>,
    directory: string,
    delivery: Delivery,
    tools: McpToolCatalog,
): Promise<SubmitTask> {
    const context = await resolveResourceIdsContext(cwd, input.entityDir, "github-pull-request")
    if (context.scope.kind !== "github-pull-request") throw new Error("unreachable: the PR intent is saved")
    const scope = context.scope
    const recorded = await readCachedResourceIds(context.directory, scope)
    if (recorded && isResourceIdsKind(recorded, "github-pull-request"))
        return { state: "stop", reason: `the PR is already open and recorded: ${recorded.value.url}` }

    const pages = (input.reads === undefined ? undefined : parse(ReadsValidator, input.reads).pullRequests) ?? []
    const listed = pages.flatMap((page, index) => {
        // Each page is the list this step asks for: the intent's head and target, every state, in order.
        requireMcpTool(page.tool, scope.mcpServer, "list_pull_requests", tools, "PR list evidence")
        const args = page.arguments
        if (
            args.owner !== scope.repository.owner ||
            args.repo !== scope.repository.repo ||
            args.head !== `${scope.repository.owner}:${scope.head}` ||
            args.base !== scope.target ||
            args.state !== "all" ||
            args.perPage !== PULL_REQUEST_PAGE ||
            args.page !== index + 1
        )
            throw new Error("a PR list page isn't the read submit_task asked for: pass the reads exactly as returned")
        const value = mcpResponseValue(page.response)
        if (!Array.isArray(value)) throw new Error("a list_pull_requests page must be a list")
        return value as Record<string, unknown>[]
    })
    const lastFull =
        pages.length > 0 && (mcpResponseValue(pages.at(-1)!.response) as unknown[]).length === PULL_REQUEST_PAGE
    if (pages.length === 0 || lastFull)
        return {
            state: "readRequired",
            reads: [
                {
                    tool: getMcpToolName(scope.mcpServer, "list_pull_requests", tools),
                    arguments: {
                        ...scope.repository,
                        head: `${scope.repository.owner}:${scope.head}`,
                        base: scope.target,
                        state: "all",
                        perPage: PULL_REQUEST_PAGE,
                        page: pages.length + 1,
                    },
                    as: "pullRequests",
                    list: true,
                },
            ],
        }

    const board = await activityWrites(cwd, input.entityDir, "inReview", null, input.labels, tools)
    switch (board.state) {
        case "ready":
            break
        case "readRequired":
        case "stop":
            return board
    }
    const listing = pullRequestListing(scope, listed, Git.run(cwd, ["rev-parse", `refs/heads/${scope.head}`]))
    switch (listing.state) {
        case "absent": {
            const body = await pullRequestBody(cwd, input.entityDir, directory)
            if (body === undefined)
                return { state: "stop", reason: "the completion artifact (result.md or report.md) is missing" }
            const create = await pendingPullRequestCreation(cwd, input.entityDir, tools)
            return {
                state: "ready",
                next: [pushStep(input.entityDir, delivery), createStep(input.entityDir, create, body), ...board.next],
                then: 'No PR was opened yet, so this is the same create. Report the PR in one line with its URL. Stop there: shipping needs "ship it".',
            }
        }
        case "found":
            return {
                state: "ready",
                next: [
                    {
                        tool: getMcpToolName(scope.mcpServer, "pull_request_read", tools),
                        arguments: { method: "get", ...scope.repository, pullNumber: listing.pullRequest.number },
                        record: { tool: "record_resource_ids", arguments: { entityDir: input.entityDir } },
                    },
                    ...board.next,
                ],
                then: `The PR was already open: report it in one line, ${listing.pullRequest.url}. Stop there: shipping needs "ship it".`,
            }
        case "conflict":
            return {
                state: "stop",
                reason: `the branch already has PRs that aren't this one's open PR, so creating again could duplicate it. Ask the user which to use: ${listing.pullRequests
                    .map(
                        (found) =>
                            `${found.url} (${found.state}${found.mismatches.length ? `; differs in ${found.mismatches.join(", ")}` : ""})`,
                    )
                    .join("; ")}`,
            }
    }
}

/** The PR body, rendered from the completion artifact; undefined when there's none yet. */
async function pullRequestBody(cwd: string, entityDir: string, directory: string): Promise<string | undefined> {
    const artifact = ["result.md", "report.md"]
        .map((name) => path.join(directory, name))
        .find((file) => fs.existsSync(file))
    if (!artifact) return undefined
    return renderEntityProviderBody(cwd, {
        entityDir,
        destination: "pullRequest",
        source: fs.readFileSync(artifact, "utf8"),
    })
}

function pushStep(entityDir: string, delivery: Delivery): Step {
    return delivery.kind === "umbrella"
        ? { tool: "push_umbrella_branch", arguments: { parentDir: entityDir } }
        : { tool: "bash", arguments: { command: `git push origin ${delivery.branch}` } }
}

function createStep(
    entityDir: string,
    mutation: { tool: string; arguments: Record<string, unknown> },
    body: string,
): Step {
    return {
        tool: mutation.tool,
        arguments: { ...mutation.arguments, body },
        record: { tool: "record_resource_creation", arguments: { entityDir } },
        retry: { when: UNREGISTERED_HEAD, attempts: 3 },
    }
}

function issueRead(status: EntityStatus, roles: ReturnType<typeof loadIntegrationRoles>, tools: McpToolCatalog) {
    const record = status.tracker
    if (roles.tracker.state !== "on") throw new Error("unreachable: the tracker is on")
    const server = roles.tracker.config.mcpServer
    const resolve = (operation: string) => {
        for (const [name, metadata] of tools)
            if (metadata.serverName === server && metadata.serverToolName === operation) return name
        throw new Error(`${server}/${operation} isn't connected; run /mcp reconnect ${server}`)
    }
    switch (record.provider) {
        case "github":
            return {
                tool: resolve("issue_read"),
                arguments: { method: "get", ...record.repository, issue_number: record.external.issueNumber },
                as: "issue" as const,
            }
        case "linear":
            switch (record.resource) {
                case "issue":
                    return {
                        tool: resolve("get_issue"),
                        arguments: { id: record.external.issueId },
                        as: "issue" as const,
                    }
                case "project":
                    return {
                        tool: resolve("get_project"),
                        arguments: { query: record.external.projectId },
                        as: "issue" as const,
                    }
            }
            break
        case "local":
            break
    }
    throw new Error("unreachable: a local Task has no issue to read")
}
