import { Type } from "typebox"

import { compile } from "../../../extensions/__lib/schema.js"
import * as project from "../../../extensions/__lib/project.js"
import { resolveEntityDirectory } from "../__lib/entity.js"
import type * as Git from "../__lib/git.js"
import { readParent } from "../__lib/parent.js"
import { assertArtifactPersistencePrepared } from "../__lib/project-config.js"
import { pushUmbrellaBranch, syncUmbrellaBranch, type UmbrellaPush, type UmbrellaSync } from "../__lib/umbrella.js"

// The umbrella tools take a parent and work on the umbrella branch its metadata records.

export const UmbrellaInputSchema = Type.Object(
    { parentDir: Type.String({ minLength: 1, description: "The parent's directory: an Epic or a parent Task" }) },
    { additionalProperties: false },
)
export const UmbrellaInputValidator = compile(UmbrellaInputSchema)

interface UmbrellaToolOptions {
    cwd: string
    runner?: Git.ProgramRunner
}

/** The parent's root and umbrella branch; refuses a parent that has none. */
function umbrellaOf(parentDir: string, cwd: string): { root: string; branch: string } {
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    const parent = readParent(root, resolveEntityDirectory(root, cwd, parentDir))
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
            switch (sync.upstream.state) {
                case "set":
                    return "Report in one line that the umbrella branch was created from origin with its upstream."
                case "notSet":
                    return "Report in one line that the umbrella branch was created from origin, and that its upstream wasn't recorded and why."
            }
            break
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

export async function runUmbrellaSync(parentDir: string, options: UmbrellaToolOptions): Promise<UmbrellaSyncResult> {
    const { root, branch } = umbrellaOf(parentDir, options.cwd)
    const sync = await syncUmbrellaBranch(root, branch, { runner: options.runner })
    return { ...sync, next: syncNext(sync) }
}

export async function runUmbrellaPush(parentDir: string, options: UmbrellaToolOptions): Promise<UmbrellaPush> {
    const { root, branch } = umbrellaOf(parentDir, options.cwd)
    return pushUmbrellaBranch(root, branch, { runner: options.runner })
}
