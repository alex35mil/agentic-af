import "./host-runtime.ts"

import assert from "node:assert/strict"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import { childBase, readParent } from "../workflows/extensions/__lib/parent.ts"
import { type EntityStatus, readEntityStatus, startEntity } from "../workflows/extensions/__lib/entity.ts"

// The entities a worker's base comes from, and the base each work item gets: piton's core finds it over the relations
// (`State::work_base` in `cli/src/state/relations.rs`, with the same rules as `childBase`). Each is an entity status the
// pi package keeps: it records through the daemon and reads back unchanged, so a change to the entity's shape breaks
// this test, not workers.
const fixture = JSON.parse(fs.readFileSync(new URL("./fixtures/worker-bases.json", import.meta.url), "utf-8")) as {
    entities: Record<string, EntityStatus>
    cases: { item: string; base: { kind: string; branch: string } | null }[]
}

/** A project with every fixture entity recorded, parents first (the fixture lists them so). */
async function project(): Promise<string> {
    const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "worker-bases-")))
    for (const [directory, status] of Object.entries(fixture.entities)) {
        const absolute = path.join(root, ".piton/.local", directory)
        fs.mkdirSync(absolute, { recursive: true })
        await startEntity(absolute, status)
    }
    return root
}

describe("worker base records", () => {
    it("record through the daemon and read back unchanged", async () => {
        const root = await project()
        try {
            for (const [directory, status] of Object.entries(fixture.entities))
                assert.deepEqual(await readEntityStatus(path.join(root, ".piton/.local", directory)), status, directory)
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("give a planned Task the parent's child base, as the core does", async () => {
        const root = await project()
        try {
            // The Epic's Tasks and the parent Task's subtasks: the core's planned-Task answer is `childBase`.
            for (const [directory, item] of [
                ["epics/10-rollout", "github:acme/app#11"],
                ["epics/10-rollout/tasks/13-docs", "github:acme/app#14"],
                ["epics/20261001-launch", "linear:issue:eng-4-uuid"],
            ]) {
                const base = childBase(await readParent(root, path.join(root, ".piton/.local", directory)))
                const expected = fixture.cases.find((c) => c.item === item)?.base
                assert.equal(base.kind === "umbrellaMissing" ? undefined : base.branch, expected?.branch, item)
            }
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })
})
