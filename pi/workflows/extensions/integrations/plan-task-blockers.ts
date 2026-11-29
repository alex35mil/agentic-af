import * as path from "node:path"

import { type Static, Type } from "typebox"

import { compile } from "../../../extensions/__lib/schema.js"
import type { McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import { readEpicTasks } from "../__lib/plan-tasks.js"
import { type BlockerOptions, blockerProvider, workItem } from "./blockers.js"
import { epicContext } from "./plan-task-issues.js"

export const SyncPlanTaskBlockersSchema = Type.Object(
    { entityDir: Type.String({ minLength: 1, description: "The Epic directory" }) },
    { additionalProperties: false },
)
export const SyncPlanTaskBlockersValidator = compile(SyncPlanTaskBlockersSchema)
export type SyncPlanTaskBlockersInput = Static<typeof SyncPlanTaskBlockersSchema>

/** One blocked-by relation between two of the Epic's Tasks, by marker. */
export interface TaskRelation {
    item: string
    blocker: string
}

export type EpicTaskBlockersSync =
    | { state: "unchanged" }
    | { state: "synced"; removed: TaskRelation[]; added: TaskRelation[] }

const key = (relation: TaskRelation) => `${relation.blocker}→${relation.item}`

/**
 * Makes the blocked-by relations among an Epic's Tasks equal its accepted `**Blocked by:**` graph.
 * The siblings are every tagged Task, canceled ones included; the plan gives a canceled Task no
 * relations, so any it has to a sibling are removed. Relations to anything else stay as they are.
 * Removals run before adds, so a reversed relation is replaced without a cycle or a Linear conflict.
 * It keeps no state: every provider write reads first, so a rerun finishes an interrupted one.
 */
export async function syncPlanTaskBlockers(
    cwd: string,
    input: SyncPlanTaskBlockersInput,
    tools: McpToolCatalog,
    options: BlockerOptions,
): Promise<EpicTaskBlockersSync> {
    const ctx = epicContext(cwd, input.entityDir, tools)
    const tasks = readEpicTasks(path.join(ctx.directory, "epic.md"))
    const markers = new Map<string, string>()
    for (const task of tasks) {
        switch (task.issue) {
            case "pending":
                throw new Error(
                    `Epic Task ${JSON.stringify(task.title)} has no issue yet; run reconcile_plan_task_issues until it returns \`complete\` first`,
                )
            case "tagged":
                markers.set(task.title, task.marker)
        }
    }
    const target = new Map<string, TaskRelation>()
    for (const task of tasks)
        for (const title of task.blockedBy) {
            const relation = { item: markers.get(task.title)!, blocker: markers.get(title)! }
            target.set(key(relation), relation)
        }

    const provider = blockerProvider(ctx.root, ctx.tracker, options)
    const siblings = new Set(markers.values())
    const address = (marker: string) => workItem(ctx.tracker, { issue: marker })
    const current = new Map<string, TaskRelation>()
    for (const marker of siblings)
        for (const blocker of await provider.blockers(address(marker))) {
            const blockerMarker = blocker.item && "issue" in blocker.item ? blocker.item.issue : undefined
            if (!blockerMarker || !siblings.has(blockerMarker)) continue
            const relation = { item: marker, blocker: blockerMarker }
            current.set(key(relation), relation)
        }

    const removed = [...current.entries()].filter(([id]) => !target.has(id)).map(([, relation]) => relation)
    const added = [...target.entries()].filter(([id]) => !current.has(id)).map(([, relation]) => relation)
    for (const relation of removed) await provider.remove(address(relation.item), address(relation.blocker))
    for (const relation of added) await provider.add(address(relation.item), address(relation.blocker))
    return removed.length || added.length ? { state: "synced", removed, added } : { state: "unchanged" }
}
