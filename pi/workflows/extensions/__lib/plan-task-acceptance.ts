import * as fs from "node:fs"
import * as path from "node:path"

import { type Entity, type EntityStatus, readEntity, saveEntity } from "./entity.js"
import * as Git from "../../../extensions/__lib/git.js"
import * as Branch from "./branch.js"
import { type ParentKind, type ParentPlan, parentPlan, type ParentStatus } from "./parent.js"
import {
    type AcceptedPlan,
    acceptedPlanDifference,
    type AcceptedTask,
    type BranchRelation,
    planAcceptance,
    type PlanDocument,
    parsePlanTasks,
    writeUmbrellaBranch,
} from "./plan-tasks.js"
import type { ProjectConfig } from "./project-config.js"
import { CANDIDATE_FILE, readReviewCycle, unfinishedCycleReason } from "./review-rounds.js"
import { createUmbrellaBranch, umbrellaBranchName } from "./umbrella.js"

// A parent's accepted plan (see `parent.ts`): its branch relation and Task list. Only what the user accepted, after a
// reviewer saw it, can create issues, a branch, or reach the tracker. Other plan edits need neither. A deliverable
// Task accepting its first list becomes a parent Task.

/** The parent kind an entity's Task list belongs to: its own, or, for a deliverable Task, the one it would become. */
function listingKind(status: EntityStatus): ParentKind {
    switch (status.entity) {
        case "epic":
        case "parentTask":
            return status.entity
        case "task":
            return "parentTask"
    }
}

/** Where an entity keeps its Task list. */
export function listingPlan(status: EntityStatus): ParentPlan {
    return parentPlan(listingKind(status))
}

function readAcceptance(file: string, document: PlanDocument): AcceptedPlan {
    return planAcceptance(fs.readFileSync(file, "utf-8"), document)
}

/** What accepting a plan did to the parent's umbrella branch. */
export type UmbrellaOutcome =
    /** The relation is `none`: nothing to create. A branch recorded earlier stays until it ships. */
    | { state: "none"; kept?: string }
    /** Created from the parent's base; nothing is pushed yet. */
    | { state: "created"; branch: string; base: string; next: string }
    /** The parent already had it. */
    | { state: "existing"; branch: string }

export type AcceptPlanTasksResult =
    | { state: "accepted"; relation: BranchRelation; tasks: AcceptedTask[]; umbrella: UmbrellaOutcome }
    /** A Task became a parent Task: its unused Task branch is gone; `kept` names leftovers it couldn't remove. */
    | {
          state: "becameParent"
          relation: BranchRelation
          tasks: AcceptedTask[]
          base: string
          deletedBranch: string
          kept: string[]
          umbrella: UmbrellaOutcome
      }

export interface AcceptPlanTasksOptions {
    root: string
    projectConfig: ProjectConfig
    /** Deletes the Task branch from pi's process (piton's daemon in a sandboxed session). */
    runner?: Branch.ProgramRunner
}

// Accepting an `umbrella` plan approves pushing the branch it creates: a branch only this clone has is no use to
// other checkouts, so asking again adds a gate with no decision in it.
const PUSH_NEXT =
    "The acceptance approves pushing it: call push_umbrella_branch now, without asking, and say where it lives."

/**
 * Saves the parent's plan as accepted: its branch relation and Task list. The newest plan review cycle must be
 * finished and its last valid round must have reviewed this exact relation and list, so nothing a reviewer didn't see
 * can be accepted. Under `umbrella`, the parent's branch is created from its base and recorded, in metadata and as
 * the plan's `**Umbrella branch:**` line. A deliverable Task whose plan lists subtasks becomes a parent Task here: it
 * must be standalone or an Epic's (subtasks are leaves), have no PR intent, and have no commits of its own; its
 * unused branch is deleted, and its start becomes the parent's base.
 */
export async function acceptPlanTasks(
    directory: string,
    options: AcceptPlanTasksOptions,
): Promise<AcceptPlanTasksResult> {
    const entity = await readEntity(directory)
    const status = entity.status
    const plan = listingPlan(status)
    const cycle = readReviewCycle(directory, "plan")
    switch (cycle.state) {
        case "none":
        case "awaitingVerification":
            throw new Error(
                `accepting the Task list requires a finished plan review: ${unfinishedCycleReason(cycle, "plan")}`,
            )
        case "finished":
            break
    }
    const source = path.join(directory, plan.file)
    if (!fs.existsSync(source)) throw new Error(`accepting the Task list requires ${plan.file}`)
    const current = readAcceptance(source, plan.document)
    let reviewed: AcceptedPlan
    try {
        reviewed = readAcceptance(path.join(cycle.last.directory, CANDIDATE_FILE), plan.document)
    } catch (error) {
        // The current plan parses but the reviewed copy doesn't: it was fixed after its review.
        const reason = error instanceof Error ? error.message : String(error)
        throw new Error(
            `the plan changed after ${cycle.last.entry} reviewed it (the reviewed copy doesn't parse: ${reason}); run ${plan.review} with newReview naming the change, then accept`,
        )
    }
    const difference = acceptedPlanDifference(reviewed, current)
    if (difference)
        throw new Error(
            `the plan changed after ${cycle.last.entry} reviewed it; run ${plan.review} with newReview naming the change, then accept:\n${difference}`,
        )
    switch (status.entity) {
        case "epic":
        case "parentTask": {
            const umbrella = ensureUmbrella(directory, source, plan, status, current.relation, options)
            await saveEntity(entity, { ...status, ...umbrella.record, accepted: current })
            return { state: "accepted", relation: current.relation, tasks: current.tasks, umbrella: umbrella.outcome }
        }
        case "task":
            return becomeParent({ ...entity, status }, source, plan, current, options)
    }
}

/**
 * The umbrella branch an accepted relation needs: created from the base under `umbrella` when the parent has none,
 * and written into the plan. Under `none`, nothing changes, and a branch recorded earlier stays.
 */
function ensureUmbrella(
    directory: string,
    planPath: string,
    plan: ParentPlan,
    parent: Pick<ParentStatus, "base" | "umbrella">,
    relation: BranchRelation,
    options: AcceptPlanTasksOptions,
): { record: Pick<ParentStatus, "umbrella">; outcome: UmbrellaOutcome } {
    switch (relation) {
        case "none":
            return {
                record: parent.umbrella ? { umbrella: parent.umbrella } : {},
                outcome: parent.umbrella ? { state: "none", kept: parent.umbrella.name } : { state: "none" },
            }
        case "umbrella":
            break
    }
    if (parent.umbrella) {
        writeUmbrellaBranch(planPath, plan.document, parent.umbrella.name)
        return { record: { umbrella: parent.umbrella }, outcome: { state: "existing", branch: parent.umbrella.name } }
    }
    const name = umbrellaBranchName(options.projectConfig, path.basename(directory))
    const created = createUmbrellaBranch(options.root, name, parent.base)
    try {
        writeUmbrellaBranch(planPath, plan.document, name)
    } catch (error) {
        // The plan names another umbrella branch than the one just created: leave nothing behind.
        Git.tryRun(options.root, ["update-ref", "-d", `refs/heads/${name}`, created.commit])
        throw error
    }
    return {
        record: { umbrella: { name } },
        outcome: { state: "created", branch: name, base: parent.base, next: PUSH_NEXT },
    }
}

type DeliverableTask = Extract<EntityStatus, { entity: "task" }>

async function becomeParent(
    entity: Entity & { status: DeliverableTask },
    planPath: string,
    plan: ParentPlan,
    accepted: AcceptedPlan,
    options: AcceptPlanTasksOptions,
): Promise<AcceptPlanTasksResult> {
    const { directory, status } = entity
    if (accepted.tasks.length === 0)
        throw new Error("plan.md's `## Subtasks` lists no subtask; a parent Task needs at least one")
    const parent = status.parent
    switch (parent.kind) {
        case "task":
            throw new Error("subtasks are leaves: a subtask's plan can't list subtasks of its own")
        case "epic":
        case "none":
            break
    }
    const tracker = (() => {
        switch (status.tracker.provider) {
            case "local":
                throw new Error("a local Task can't list subtasks: its subtasks would be tracker issues")
            case "github":
            case "linear":
                return status.tracker
        }
    })()
    if (status.forge) throw new Error("the Task has a PR intent: it's submitted, so it can't become a parent")
    if (status.parts)
        throw new Error("the Task ships in parts: it delivers its own PRs, so its subtasks can't deliver for it")
    const { root } = options
    const { name, start } = status.branch
    const commit = Git.tryRun(root, ["rev-parse", "--verify", "--quiet", `refs/heads/${name}`])
    if (commit) {
        const own = Git.run(root, ["rev-list", "--count", `${start}..${name}`])
        if (own !== "0")
            throw new Error(
                `the Task branch ${name} has ${own} commit(s) of its own; a parent Task has no Task branch, so move that work into a subtask or ship it first`,
            )
        // The branch points at its start's history with nothing of its own, so switching keeps the working tree.
        if (Git.tryRun(root, ["symbolic-ref", "--quiet", "--short", "HEAD"]) === name) Git.run(root, ["switch", start])
    }
    // Metadata first: once it's a parent Task nothing reads the Task branch, so one left behind is only a leftover.
    const { branch: _branch, forge: _forge, parts: _parts, tracker: _tracker, ...rest } = status
    const became = await saveEntity(entity, { ...rest, entity: "parentTask", tracker, parent, base: start, accepted })
    const kept: string[] = []
    if (commit) {
        try {
            const settings = await Branch.deleteBranch(
                root,
                name,
                commit,
                `remove the settings of the branch ${name}, whose Task became a parent Task, from .git/config`,
                options.runner,
            )
            if (settings.kind === "kept") kept.push(`settings of the branch ${name}: ${settings.reason}`)
        } catch (error) {
            kept.push(`branch ${name}: ${error instanceof Error ? error.message : String(error)}`)
        }
    }
    // The umbrella branch takes the parent's directory name, which the Task branch had too: it's created only after
    // the Task branch is gone.
    const parentStatus = became.status
    if (parentStatus.entity !== "parentTask") throw new Error(`${directory} didn't become a parent Task`)
    const umbrella = ensureUmbrella(directory, planPath, plan, parentStatus, accepted.relation, options)
    if (umbrella.record.umbrella) await saveEntity(became, { ...parentStatus, ...umbrella.record })
    return {
        state: "becameParent",
        relation: accepted.relation,
        tasks: accepted.tasks,
        base: start,
        deletedBranch: name,
        kept,
        umbrella: umbrella.outcome,
    }
}

/** Refuses a parent's plan, from its plan file or a plan source, whose relation or Task list isn't the accepted one. */
export function assertAcceptedTaskList(status: EntityStatus, source: string): void {
    const plan = listingPlan(status)
    const accepted = (() => {
        switch (status.entity) {
            case "epic":
                return status.accepted
            case "parentTask":
                return status.accepted
            case "task":
                // A deliverable Task's plan has no accepted list until it lists subtasks.
                return parsePlanTasks(source, plan.document).length === 0
                    ? planAcceptance(source, plan.document)
                    : undefined
        }
    })()
    if (!accepted)
        throw new Error(
            `the ${plan.file} Task list isn't accepted yet; get the user's acceptance, then call accept_plan_tasks`,
        )
    const difference = acceptedPlanDifference(accepted, planAcceptance(source, plan.document))
    if (difference)
        throw new Error(
            `the ${plan.file} plan differs from the accepted one; review it with ${plan.review} (newReview), get the user's acceptance, and call accept_plan_tasks:\n${difference}`,
        )
}
