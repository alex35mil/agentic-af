/** The reviewer's prompt pieces only workflow reviews add: Project Policy authority, code layout, and Task lists. */

import { REVIEW_AUTHORITY_INSTRUCTION } from "../../../extensions/review/engine/prompt.js"
import type { ParentPlan } from "../__lib/parent.js"
import { PROJECT_POLICY_PRECEDENCE } from "../__lib/project-config.js"

/** A workflow reviewer's authority: the shared permissions, and Project Policies' place among the instructions. */
export const REVIEW_AUTHORITY_INSTRUCTIONS = [REVIEW_AUTHORITY_INSTRUCTION, PROJECT_POLICY_PRECEDENCE] as const

/** The base rule whose code layout checks a Task's plan and final reviews add while it's active. */
export const CODE_STRUCTURE_RULE = "code-structure"

// The reviewer's copy of the code layout owned by references/planning.md#code-layout and the code-structure base rule.
const CODE_LAYOUT_WARNING_SIGNS =
    "one concept under several names or across unrelated modules; an optional argument whose default picks a variant; text or code that aliases one name to mean another; near-identical functions or types per variant; shared code still named after one variant"

export const PLAN_CODE_LAYOUT_CHECKS = [
    "Code layout (the code-structure rule is active): a plan that adds a concept, reshapes one, or extends one to a new case must have a ## Code layout section giving the area's pattern (or a proposed one), the module that owns the concept with its public surface, the existing names that change, and every new file with its path, owner, and purpose.",
    `Blocking: such a plan without that section; a layout that names no owner for the concept, extends it with per-variant parameters, aliases, or copies instead of a shared model, or keeps one variant's name on shared code; or a layout that contradicts the area's recorded pattern without saying so. Check the area's actual module tree and rules, not only the plan's description of them. Warning signs: ${CODE_LAYOUT_WARNING_SIGNS}.`,
].join(" ")

/**
 * A plan that splits its work into commit steps commits each one alone, after its checks pass
 * (references/deliverable.md), so each step must build without the later ones.
 */
export const PLAN_COMMIT_STEP_CHECKS =
    "Commit steps: when the plan splits the work into commit steps, check that each step builds and passes its own checks without the later steps. Blocking: a step that uses a type, function, file, or test fixture a later step adds; the step order or contents must change, or the steps merge."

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
