import * as fs from "node:fs"
import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile, parse } from "../../../extensions/__lib/schema.js"
import type { McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import * as project from "../../../extensions/__lib/project.js"
import { readEntityStatus, requireDelivery, resolveEntityDirectory } from "../__lib/entity.js"
import { assertWorkerArtifactsLinked } from "../__lib/project-config.js"
import type { ReadRequired, Ready, Step, Stop } from "../__lib/steps.js"
import { activityWrites } from "../integrations/activity.js"
import { loadIntegrationRoles } from "../integrations/config.js"
import { beginPullRequestCreation } from "../integrations/creation.js"
import { renderEntityProviderBody } from "../integrations/publication/provider-body.js"
import { EvidenceSchema } from "../integrations/resource-ids/tool.js"
import type { ProviderEvidence } from "../integrations/resource-ids/operations.js"

// `submit_task`: open the delivery's PR in one step. It saves the PR intent (after the checks the separate tools run:
// a finished final review, no intent already, the forge), renders the body from the completion artifact, and returns
// the push, the create with its record, and In Review with Phase cleared. Committing stays with the agent and the
// commit skill, before this call.

export const SubmitTaskSchema = Type.Object(
    {
        entityDir: Type.String({ minLength: 1 }),
        reads: Type.Optional(
            Type.Unknown({ description: "{ issue: <the read readRequired asks for, with its response> }" }),
        ),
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
const ReadsValidator = compile(Type.Object({ issue: EvidenceSchema }, { additionalProperties: false }))

export type SubmitTask = ReadRequired<"issue"> | Stop | Ready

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
    const status = readEntityStatus(directory)
    const delivery = requireDelivery(status, "Submission")
    const roles = loadIntegrationRoles(root)
    if (roles.forge.state !== "on")
        return { state: "stop", reason: "the forge is off: the work stays in local commits, and there's no PR to open" }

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
    const board = activityWrites(cwd, input.entityDir, "inReview", null, input.labels, tools)
    switch (board.state) {
        case "ready":
            break
        case "readRequired":
        case "stop":
            return board
    }

    const artifact = ["result.md", "report.md"]
        .map((name) => path.join(directory, name))
        .find((file) => fs.existsSync(file))
    if (!artifact) return { state: "stop", reason: "the completion artifact (result.md or report.md) is missing" }
    const body = renderEntityProviderBody(cwd, {
        entityDir: input.entityDir,
        destination: "pullRequest",
        source: fs.readFileSync(artifact, "utf8"),
    })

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

    const push: Step =
        delivery.kind === "umbrella"
            ? { tool: "push_umbrella_branch", arguments: { parentDir: input.entityDir } }
            : { tool: "bash", arguments: { command: `git push origin ${delivery.branch}` } }
    const create: Step = {
        tool: begun.mutation.tool,
        arguments: { ...begun.mutation.arguments, body },
        record: { tool: "record_resource_creation", arguments: { entityDir: input.entityDir } },
        retry: { when: UNREGISTERED_HEAD, attempts: 3 },
    }
    return {
        state: "ready",
        next: [push, create, ...board.next],
        then: `Report the PR in one line with its URL${begun.title.state === "updated" ? ", and that its title follows the issue's new title" : ""}. Stop there: shipping needs "ship it".`,
    }
}

function issueRead(
    status: ReturnType<typeof readEntityStatus>,
    roles: ReturnType<typeof loadIntegrationRoles>,
    tools: McpToolCatalog,
) {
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
