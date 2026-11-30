import * as fs from "node:fs"

import type { ParentPlan } from "../__lib/parent.js"
import { PROJECT_POLICY_PRECEDENCE } from "../__lib/project-config.js"

export const MAX_EMBEDDED_FILE_BYTES = 80 * 1024
export const REVIEW_AUTHORITY_INSTRUCTIONS = [
    "The shared permission extension enforces the same project and global permission settings as the parent agent.",
    PROJECT_POLICY_PRECEDENCE,
] as const

// Entity reviewers launch with the read-only `git_read` tool (see `git-read.ts`).
export const REVIEW_GIT_INSTRUCTIONS =
    "Use the git_read tool for history, diffs, blame, and merges in the repository; it runs read-only Git subcommands without a shell."

export const REVIEW_DOCUMENT_INSTRUCTIONS =
    "For plan, result, and report documents, a statement of behavior or verification that the supporting sections, the diff, or the evidence don't support is a blocking finding, and so is an ## Overview that hides a material limitation. Wording, style, and consistency between sections of one document are out of scope: do not report them, even as notes."

// The reviewer's copy of the credible-case bar owned by references/planning.md#credible-cases.
export const REVIEW_CREDIBLE_CASE_INSTRUCTIONS = [
    "Edge cases, races, and failure modes: handling is justified only by a credible case. State it in one line: the real trigger in supported use, the harm, its likelihood, and why handling costs less than that harm. Base each part on the code path or documented behavior; async code is not proof of a race, and overlapping operations are not proof of harmful ordering.",
    "A finding that asks for new handling without that line is invalid: omit it, and let it not affect signoff.",
    "Handling in the change or plan that has no credible case, or costs more than the harm it prevents, is a blocking finding; its fix is removing the handling.",
    "Security, data loss, and corrupted persisted data need only a reachable trigger; low likelihood does not dismiss them, including a case listed under ## Unhandled cases.",
].join(" ")

/** The base rule whose code layout checks a Task's plan and final reviews add while it's active. */
export const CODE_STRUCTURE_RULE = "code-structure"

// The reviewer's copy of the code layout owned by references/planning.md#code-layout and the code-structure base rule.
const CODE_LAYOUT_WARNING_SIGNS =
    "one concept under several names or across unrelated modules; an optional argument whose default picks a variant; text or code that aliases one name to mean another; near-identical functions or types per variant; shared code still named after one variant"

export const PLAN_CODE_LAYOUT_CHECKS = [
    "Code layout (the code-structure rule is active): a plan that adds a concept, reshapes one, or extends one to a new case must have a ## Code layout section giving the area's pattern (or a proposed one), the module that owns the concept with its public surface, the existing names that change, and every new file with its path, owner, and purpose.",
    `Blocking: such a plan without that section; a layout that names no owner for the concept, extends it with per-variant parameters, aliases, or copies instead of a shared model, or keeps one variant's name on shared code; or a layout that contradicts the area's recorded pattern without saying so. Check the area's actual module tree and rules, not only the plan's description of them. Warning signs: ${CODE_LAYOUT_WARNING_SIGNS}.`,
].join(" ")

export const FINAL_CODE_LAYOUT_CHECKS = [
    "Code layout (the code-structure rule is active): check the code against the plan's ## Code layout, or, without one, against the area's existing pattern.",
    `Blocking: a file, module, or name that departs from the accepted layout without a plan change; or code that shows a warning sign: ${CODE_LAYOUT_WARNING_SIGNS}.`,
].join(" ")

/**
 * The checks every reviewer of a parent's Task list applies: an Epic's `## Tasks` in epic.md, or a parent Task's
 * `## Subtasks` in plan.md. Accepting the list creates one issue per Task.
 */
export function parentTaskListChecks(plan: ParentPlan): string[] {
    return [
        `- major gaps, overlap, or bad ordering among the Task sections under \`${plan.heading}\``,
        "- a `**Blocked by:**` line that misses a real prerequisite, or names a sibling the Task doesn't need, so Tasks that could run in parallel wait",
        "- Task sections that do not identify their owned outcome, or whose `**Kind:**` line doesn't fit the work",
        "- Task sections that are too broad, too granular, or implementation-level",
        "- removal or alteration of any existing Task marker ([#N] or [ENG-N]); Task identity must survive title or ordering changes",
        "- a tagged Task deleted instead of kept with ``**Status:** `canceled` ``",
        `- a \`\`**Branch relation:** \`none|umbrella\` \`\` line at the top of \`${plan.heading}\` (absent means \`none\`) that disagrees with the plan's rationale or highlights: \`umbrella\` when children must integrate before reaching the base, \`none\` when each ships on its own`,
        `- a hand-written or edited \`\`**Umbrella branch:**\`\` line; only accepting the plan writes it, and it must survive later edits`,
    ]
}

export async function readOptional(filePath: string): Promise<string> {
    try {
        return await fs.promises.readFile(filePath, "utf-8")
    } catch {
        return ""
    }
}

export function fence(text: string, language: string): string {
    return `\`\`\`${language}\n${text.replace(/```/g, "`\u200b``")}\n\`\`\``
}

export function truncate(text: string, maxBytes: number): string {
    if (Buffer.byteLength(text, "utf-8") <= maxBytes) return text
    let out = text.slice(0, maxBytes)
    while (Buffer.byteLength(out, "utf-8") > maxBytes) out = out.slice(0, -1)
    return `${out}\n\n[truncated]`
}
