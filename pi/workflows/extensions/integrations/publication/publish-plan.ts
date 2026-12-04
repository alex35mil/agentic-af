import * as fs from "node:fs"
import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile, parse } from "../../../../extensions/__lib/schema.js"
import type { McpToolCatalog } from "../../../../extensions/__lib/mcp.js"
import * as project from "../../../../extensions/__lib/project.js"
import { readEntityStatus, resolveEntityDirectory } from "../../__lib/entity.js"
import type { ReadRequired, Ready, Step, Stop } from "../../__lib/steps.js"
import type { GitHubApiOptions } from "../github/api.js"
import { EvidenceSchema } from "../resource-ids/tool.js"
import { trackerPublication } from "./tracker-publication.js"

// `publish_plan`: publish the entity's current plan in one step. It reads the plan file itself, and returns the
// create or update with the record call that must follow it, so a prepared publication is never left unposted (#411).
// Pending state, tokens, notes, and recovery stay with the publication operation it wraps.

export const PublishPlanSchema = Type.Object(
    {
        entityDir: Type.String({ minLength: 1 }),
        summary: Type.Optional(
            Type.String({
                minLength: 1,
                description: "For a published plan that changed: the one-line plan-update note",
            }),
        ),
        reads: Type.Optional(
            Type.Unknown({ description: "{ published: [every read readRequired returned, with its response] }" }),
        ),
    },
    { additionalProperties: false },
)
export const PublishPlanValidator = compile(PublishPlanSchema)
const ReadsValidator = compile(
    Type.Object({ published: Type.Array(EvidenceSchema, { minItems: 1 }) }, { additionalProperties: false }),
)

/** Every read of the published plan (comment pages, or the Linear document and its parent) goes under `published`. */
export type PublishPlan = ReadRequired<"published"> | Stop | Ready

const RECORD = "record_tracker_publication"

export async function publishPlan(
    cwd: string,
    input: Static<typeof PublishPlanSchema>,
    tools: McpToolCatalog,
    github: GitHubApiOptions,
): Promise<PublishPlan> {
    const root = project.resolveRootDir(cwd)
    const directory = resolveEntityDirectory(root, cwd, input.entityDir)
    const status = readEntityStatus(directory)
    const file = path.join(directory, status.entity === "epic" ? "epic.md" : "plan.md")
    if (!fs.existsSync(file))
        return { state: "stop", reason: `${path.basename(file)} doesn't exist yet: write the plan first` }
    const source = fs.readFileSync(file, "utf8")
    const entityDir = input.entityDir
    const record = (): Step["record"] => ({ tool: RECORD, arguments: { entityDir } })

    const reads = input.reads === undefined ? undefined : parse(ReadsValidator, input.reads).published
    const result = reads
        ? await trackerPublication(
              cwd,
              {
                  entityDir,
                  action: "prepareUpdate",
                  source,
                  reads,
                  ...(input.summary ? { announcement: { summary: input.summary } } : {}),
              },
              tools,
              github,
          )
        : await trackerPublication(cwd, { entityDir, action: "prepare", source }, tools, github)

    switch (result.state) {
        case "mutation-needed":
            // A first publication, an update, or a note left pending: the record returns the next call when there is
            // one (the plan-update note after an update), which the agent runs and records the same way.
            return {
                state: "ready",
                next: [{ ...result.mutation, record: record() }],
                then: "Report the publication in one line, with its URL. When the record reports a failed pin, say so in that line and never retry it; the maintainer can pin the comment by hand.",
            }
        case "reads-required":
            return {
                state: "readRequired",
                reads: result.lookups.map((lookup) => ({ ...lookup, as: "published" as const })),
                also: ["summary: a one-line plan-update note saying what changed and why"],
            }
        case "parts-update":
            return {
                state: "ready",
                next: [result.mutation],
                then: "Nothing to record: only the Parts section changed.",
            }
        case "unchanged":
            return { state: "ready", next: [], then: "The published plan is current." }
        case "recovery-required":
            return {
                state: "stop",
                reason: `${result.reason}. Run its reads (${JSON.stringify(result.lookups.map((lookup) => lookup.arguments))}) and pass them to recover_tracker_publication with the source; ${result.safeguard}`,
            }
        // Record, recovery, and announcement results come from the record and recover tools, never from prepare.
        case "published":
        case "announced":
        case "identified":
        case "recovery-read-required":
        case "blocked":
            return { state: "stop", reason: `unexpected publication state ${result.state} from prepare` }
    }
}
