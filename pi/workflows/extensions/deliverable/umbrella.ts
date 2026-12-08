import { Type } from "typebox"

import { compile } from "../../../extensions/__lib/schema.js"
import * as project from "../../../extensions/__lib/project.js"
import { resolveEntityDirectory } from "../__lib/entity.js"
import { readParent } from "../__lib/parent.js"
import { assertArtifactPersistencePrepared } from "../__lib/project-config.js"
import { pushUmbrellaBranch, syncUmbrellaBranch, type UmbrellaPush, type UmbrellaSync } from "../__lib/umbrella.js"

// The umbrella tools take a parent and work on the umbrella branch its metadata records.

export const UmbrellaInputSchema = Type.Object(
    { parentDir: Type.String({ minLength: 1, description: "The parent's directory: an Epic or a parent Task" }) },
    { additionalProperties: false },
)
export const UmbrellaInputValidator = compile(UmbrellaInputSchema)

/** The parent's root and umbrella branch; refuses a parent that has none. */
async function umbrellaOf(parentDir: string, cwd: string): Promise<{ root: string; branch: string }> {
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    const parent = await readParent(root, resolveEntityDirectory(root, cwd, parentDir))
    const umbrella = parent.status.umbrella
    if (!umbrella)
        throw new Error(
            `${parent.directory} has no umbrella branch: its children use its base ${parent.status.base}, so there's nothing to sync or push`,
        )
    return { root, branch: umbrella.name }
}

export type UmbrellaSyncResult = UmbrellaSync & { next: string }

/** What to tell the user, or do, after a sync. */
function syncNext(sync: UmbrellaSync): string {
    switch (sync.state) {
        case "current":
            return "Report in one line that the umbrella branch matches origin."
        case "fastForwarded":
            return "Report in one line how many commits the local umbrella branch moved forward."
        case "created":
            return "Report in one line that the umbrella branch was created from origin."
        case "unpushed":
            return "The umbrella branch exists only in this clone: ask the user to push it; on yes, call push_umbrella_branch."
        case "ahead":
            return "Report that the local umbrella branch has commits origin lacks, such as the parent's own unpushed fixes, and ask before pushing them."
        case "checkedOut":
            return "Report the reason in one line; nothing moved. Starting a child from the branch is fine once it's synced."
        case "diverged":
        case "missing":
            return "Stop and report it: nothing moved, and the branch needs the user's decision."
    }
    throw new Error("unreachable: every sync state has a next step")
}

export async function runUmbrellaSync(parentDir: string, cwd: string): Promise<UmbrellaSyncResult> {
    const { root, branch } = await umbrellaOf(parentDir, cwd)
    const sync = syncUmbrellaBranch(root, branch)
    return { ...sync, next: syncNext(sync) }
}

export async function runUmbrellaPush(parentDir: string, cwd: string): Promise<UmbrellaPush> {
    const { root, branch } = await umbrellaOf(parentDir, cwd)
    return pushUmbrellaBranch(root, branch)
}
