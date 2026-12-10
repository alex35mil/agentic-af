import * as path from "node:path"

import { type EntityStatus, readEntityStatus, resolveEntityDirectory, taskMarker } from "../../__lib/entity.js"
import type { AnnouncementInput, PlanAnnouncement } from "./plan-announcement.js"
import type { TrackerRecord } from "../records.js"

// The tracker record with its in-flight plan announcement replaced or removed.
export function withPlanAnnouncement(record: TrackerRecord, state: PlanAnnouncement | undefined): TrackerRecord {
    const { planAnnouncement: _, ...rest } = record
    return (state ? { ...rest, planAnnouncement: state } : rest) as TrackerRecord
}

// The heading's Task marker for a parent's plan update made from one of its Tasks: an Epic's from one of its Tasks, a
// parent Task's from one of its subtasks. A deliverable Task's own plan update has no origin.
export async function resolveAnnouncementOrigin(
    root: string,
    cwd: string,
    directory: string,
    status: EntityStatus,
    origin: AnnouncementInput["origin"],
): Promise<string | undefined> {
    if (origin === undefined) return undefined
    switch (status.entity) {
        case "epic":
        case "parentTask": {
            const task = resolveEntityDirectory(root, cwd, origin.entityDir)
            if (path.dirname(task) !== path.join(directory, "tasks"))
                throw new Error(
                    `the announcing Task must be one of this ${status.entity === "epic" ? "Epic" : "parent Task"}'s Tasks`,
                )
            return taskMarker(await readEntityStatus(task))
        }
        case "task":
            throw new Error("a Task plan update has no Task origin; omit origin")
    }
}
