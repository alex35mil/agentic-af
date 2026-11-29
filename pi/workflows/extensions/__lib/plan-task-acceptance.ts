import * as fs from "node:fs"
import * as path from "node:path"

import { type EntityStatus, readEntityStatus, writeEntityStatus } from "./entity.js"
import * as Git from "./git.js"
import { type AcceptedTask, epicTaskList, type PlanDocument, parseEpicTasks, taskListDifference } from "./plan-tasks.js"
import { CANDIDATE_FILE, readReviewCycle, unfinishedCycleReason } from "./review-rounds.js"

// A parent's accepted Task list: an Epic's in epic.md, a parent Task's in plan.md. Only a list the user accepted,
// after a reviewer saw it, can create issues or reach the tracker. Other plan edits need neither.

/** Where a parent's Task list lives, and the review tool that reviews it. */
export interface ParentPlan {
    document: PlanDocument
    file: "epic.md" | "plan.md"
    review: "review_epic" | "review_task"
}

/** The plan that holds an entity's Task list. A deliverable Task's plan holds one once it lists subtasks. */
export function parentPlan(status: EntityStatus): ParentPlan {
    switch (status.entity) {
        case "epic":
            return { document: "epic", file: "epic.md", review: "review_epic" }
        case "task":
        case "parentTask":
            return { document: "task", file: "plan.md", review: "review_task" }
    }
}

function readTaskList(file: string, document: PlanDocument): AcceptedTask[] {
    return epicTaskList(parseEpicTasks(fs.readFileSync(file, "utf-8"), document))
}

export type AcceptPlanTasksResult =
    | { state: "accepted"; tasks: AcceptedTask[] }
    /** A Task became a parent Task: its unused branch is gone; `kept` names leftovers it couldn't remove. */
    | { state: "becameParent"; tasks: AcceptedTask[]; base: string; deletedBranch: string; kept: string[] }

export interface AcceptPlanTasksOptions {
    root: string
    /** Deletes the Task branch from pi's process (piton's daemon in a sandboxed session). */
    runner?: Git.ProgramRunner
}

/**
 * Saves the parent's Task list as accepted. The newest plan review cycle must be finished and its last valid round
 * must have reviewed this exact list, so a list no reviewer saw can't be accepted. A deliverable Task whose plan lists
 * subtasks becomes a parent Task here: it must be standalone or an Epic's (subtasks are leaves), have no PR intent,
 * and have no commits of its own; its unused branch is deleted, and its start becomes the subtasks' base.
 */
export async function acceptPlanTasks(
    directory: string,
    options: AcceptPlanTasksOptions,
): Promise<AcceptPlanTasksResult> {
    const status = readEntityStatus(directory)
    const plan = parentPlan(status)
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
    const current = readTaskList(source, plan.document)
    const reviewed = readTaskList(path.join(cycle.last.directory, CANDIDATE_FILE), plan.document)
    const difference = taskListDifference(reviewed, current)
    if (difference)
        throw new Error(
            `the Task list changed after ${cycle.last.entry} reviewed it; run ${plan.review} with newReview naming the change, then accept:\n${difference}`,
        )
    switch (status.entity) {
        case "epic":
        case "parentTask":
            writeEntityStatus(directory, { ...status, acceptedTasks: current })
            return { state: "accepted", tasks: current }
        case "task":
            return becomeParent(directory, status, current, options)
    }
}

type DeliverableTask = Extract<EntityStatus, { entity: "task" }>

async function becomeParent(
    directory: string,
    status: DeliverableTask,
    tasks: AcceptedTask[],
    options: AcceptPlanTasksOptions,
): Promise<AcceptPlanTasksResult> {
    if (tasks.length === 0)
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
    const { root } = options
    const { name, start } = status.branch
    const commit = Git.tryRun(root, ["rev-parse", "--verify", "--quiet", `refs/heads/${name}`])
    if (commit) {
        const own = Git.run(root, ["rev-list", "--count", `${start}..${name}`])
        if (own !== "0")
            throw new Error(
                `the Task branch ${name} has ${own} commit(s) of its own; a parent Task has no branch, so move that work into a subtask or ship it first`,
            )
        // The branch points at its start's history with nothing of its own, so switching keeps the working tree.
        if (Git.tryRun(root, ["symbolic-ref", "--quiet", "--short", "HEAD"]) === name) Git.run(root, ["switch", start])
    }
    // Metadata first: once it's a parent Task nothing reads the branch, so a branch left behind is only a leftover.
    const { branch: _branch, forge: _forge, tracker: _tracker, ...rest } = status
    writeEntityStatus(directory, { ...rest, entity: "parentTask", tracker, parent, base: start, acceptedTasks: tasks })
    const kept: string[] = []
    if (commit) {
        try {
            const settings = await Git.deleteBranch(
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
    return { state: "becameParent", tasks, base: start, deletedBranch: name, kept }
}

/** Refuses a parent's Task list, from its plan file or a plan source, that differs from the accepted one. */
export function assertAcceptedTaskList(status: EntityStatus, source: string): void {
    const plan = parentPlan(status)
    const accepted = (() => {
        switch (status.entity) {
            case "epic":
                return status.acceptedTasks
            case "parentTask":
                return status.acceptedTasks
            case "task":
                // A deliverable Task's plan has no accepted list until it lists subtasks.
                return parseEpicTasks(source, plan.document).length === 0 ? [] : undefined
        }
    })()
    if (!accepted)
        throw new Error(
            `the ${plan.file} Task list isn't accepted yet; get the user's acceptance, then call accept_plan_tasks`,
        )
    const difference = taskListDifference(accepted, epicTaskList(parseEpicTasks(source, plan.document)))
    if (difference)
        throw new Error(
            `the ${plan.file} Task list differs from the accepted one; review it with ${plan.review} (newReview), get the user's acceptance, and call accept_plan_tasks:\n${difference}`,
        )
}
