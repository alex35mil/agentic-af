import "./host-runtime.ts"

import assert from "node:assert/strict"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import { childBase, readParent } from "../workflows/extensions/__lib/parent.ts"
import { readEntityStatus } from "../workflows/extensions/__lib/entity.ts"

// The records piton's core reads to find a worker's base (`cli/src/project/work.rs`), which runs the same fixture's
// cases. Every record must be metadata the pi package accepts, so a schema change breaks this test, not workers.
const fixture = JSON.parse(fs.readFileSync(new URL("./fixtures/worker-bases.json", import.meta.url), "utf-8")) as {
    entities: Record<string, unknown>
    cases: { item: string; base: { kind: string; branch: string } | null }[]
}

function project(): string {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), "worker-bases-"))
    for (const [directory, metadata] of Object.entries(fixture.entities)) {
        const absolute = path.join(root, ".piton/.local", directory)
        fs.mkdirSync(absolute, { recursive: true })
        fs.writeFileSync(path.join(absolute, "metadata.json"), JSON.stringify(metadata))
    }
    return root
}

describe("worker base records", () => {
    it("are metadata the workflow writes and reads", () => {
        const root = project()
        try {
            for (const directory of Object.keys(fixture.entities))
                assert.doesNotThrow(() => readEntityStatus(path.join(root, ".piton/.local", directory)), directory)
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("give a planned Task the parent's child base, as the core does", () => {
        const root = project()
        try {
            // The Epic's Tasks and the parent Task's subtasks: the core's planned-Task answer is `childBase`.
            for (const [directory, item] of [
                ["epics/10-rollout", "github:acme/app#11"],
                ["epics/10-rollout/tasks/13-docs", "github:acme/app#14"],
                ["epics/20261001-launch", "linear:issue:eng-4-uuid"],
            ]) {
                const base = childBase(readParent(root, path.join(root, ".piton/.local", directory)))
                const expected = fixture.cases.find((c) => c.item === item)?.base
                assert.equal(base.kind === "umbrellaMissing" ? undefined : base.branch, expected?.branch, item)
            }
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })
})
