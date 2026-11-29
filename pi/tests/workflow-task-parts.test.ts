import "./host-runtime.ts"

import assert from "node:assert/strict"
import { describe, it } from "node:test"

import {
    nextParts,
    partArchiveName,
    partBranchPrefix,
    partsDoneRefusal,
    partsProblems,
    partsStarted,
    PartTransitionError,
    type PartIntent,
    type TaskParts,
} from "../workflows/extensions/__lib/parts.ts"

const repository = { owner: "alex", repo: "example" }
const intent = (head: string, title = "Split the start tool"): PartIntent => ({
    provider: "github",
    repository,
    head,
    target: "main",
    title,
})
const pullRequest = (number: number) => ({ number, url: `https://github.com/alex/example/pull/${number}` })

function refusal(run: () => unknown): string {
    try {
        run()
    } catch (error) {
        if (error instanceof PartTransitionError) return error.refusal.reason
        throw error
    }
    return assert.fail("expected a refused transition")
}

describe("Task parts", () => {
    it("moves through working and between, one part at a time", () => {
        let parts: TaskParts = partsStarted("435-start-in-fewer-turns")
        assert.deepEqual(parts, { shipped: [], current: { state: "working", branch: "435-start-in-fewer-turns" } })
        assert.equal(
            refusal(() => nextParts(parts, { kind: "closed", pullRequest: pullRequest(1), outcome: "merged" })),
            "noIntent",
        )
        assert.equal(
            refusal(() => nextParts(parts, { kind: "nextStarted", branch: "435-risky" })),
            "notBetween",
        )
        assert.equal(
            refusal(() => nextParts(parts, { kind: "intentSaved", intent: intent("other") })),
            "branchMismatch",
        )

        parts = nextParts(parts, {
            kind: "intentSaved",
            intent: intent("435-start-in-fewer-turns", "Low-risk changes"),
        })
        assert.equal(
            refusal(() => nextParts(parts, { kind: "intentSaved", intent: intent("435-start-in-fewer-turns") })),
            "intentExists",
        )
        assert.equal(
            refusal(() => nextParts(parts, { kind: "discarded" })),
            "submitted",
        )
        assert.match(partsDoneRefusal(parts) ?? "", /isn't finished/)

        parts = nextParts(parts, { kind: "closed", pullRequest: pullRequest(1), outcome: "merged" })
        assert.deepEqual(parts, {
            shipped: [
                {
                    branch: "435-start-in-fewer-turns",
                    title: "Low-risk changes",
                    pullRequest: pullRequest(1),
                    outcome: "merged",
                },
            ],
            current: { state: "between" },
        })
        assert.equal(partsDoneRefusal(parts), undefined)
        for (const event of [
            { kind: "discarded" as const },
            { kind: "closed" as const, pullRequest: pullRequest(2), outcome: "merged" as const },
            { kind: "intentSaved" as const, intent: intent("435-risky") },
        ])
            assert.equal(
                refusal(() => nextParts(parts, event)),
                "notWorking",
            )
        assert.equal(
            refusal(() => nextParts(parts, { kind: "nextStarted", branch: "435-start-in-fewer-turns" })),
            "branchUsed",
        )

        parts = nextParts(parts, { kind: "nextStarted", branch: "435-risky" })
        assert.deepEqual(parts.current, { state: "working", branch: "435-risky" })
        // The user no longer wants the next part: an empty branch is discarded, then the Task can be Done.
        const discarded = nextParts(parts, { kind: "discarded" })
        assert.equal(partsDoneRefusal(discarded), undefined)

        // A dropped part is recorded but delivered nothing.
        parts = nextParts(parts, { kind: "intentSaved", intent: intent("435-risky", "Risky change") })
        parts = nextParts(parts, { kind: "closed", pullRequest: pullRequest(2), outcome: "dropped" })
        assert.deepEqual(
            parts.shipped.map((part) => [part.branch, part.outcome]),
            [
                ["435-start-in-fewer-turns", "merged"],
                ["435-risky", "dropped"],
            ],
        )
    })

    it("refuses Done when no part merged", () => {
        let parts = nextParts(partsStarted("435-a"), { kind: "intentSaved", intent: intent("435-a") })
        parts = nextParts(parts, { kind: "closed", pullRequest: pullRequest(1), outcome: "dropped" })
        assert.match(partsDoneRefusal(parts) ?? "", /no part has merged/)
    })

    it("derives the part prefix from the Task branch under every format", () => {
        const github = { provider: "github" as const, issueNumber: 465 }
        assert.equal(partBranchPrefix("465-ship-one-task-in-several-prs", github), "465-")
        assert.equal(partBranchPrefix("alex/465-ship-one-task", github), "alex/465-")
        // Linear's own names put the lowercase identifier after the user.
        const linear = { provider: "linear" as const, identifier: "ALE-28" }
        assert.equal(partBranchPrefix("alex/ale-28-probe-465-part-of-then-push", linear), "alex/ale-28-")
        assert.equal(partBranchPrefix("ALE-28-probe", linear), "ALE-28-")
        // A local Task's dated name.
        const local = { provider: "local" as const, createdAt: "2026-11-29T10:00:00.000Z" }
        assert.equal(partBranchPrefix("alex/20261129-restore", local), "alex/20261129-")
        // The reference must start the name or follow a slash: `1465-` isn't `465-`.
        assert.throws(() => partBranchPrefix("1465-other", github), /doesn't carry its reference 465/)
        assert.equal(partBranchPrefix("x1465-a/465-b", github), "x1465-a/465-")
    })

    it("archives a part by its position and slug", () => {
        assert.equal(partArchiveName(1, "465-ship-one-task", "465-"), "01-ship-one-task")
        assert.equal(partArchiveName(12, "alex/ale-28-risky", "alex/ale-28-"), "12-risky")
        assert.throws(() => partArchiveName(1, "465-", "465-"), /doesn't start with/)
    })

    it("checks a parts record against the Task's branch contract", () => {
        const task = "465-ship"
        const problems = (parts: TaskParts) => partsProblems(parts, task, "main", "465-")
        assert.deepEqual(problems(partsStarted(task)), [])
        assert.match(problems(partsStarted("465-other")).join(), /first part works on the Task's branch/)
        const shipped = (branch: string) => ({
            branch,
            title: "T",
            pullRequest: pullRequest(1),
            outcome: "merged" as const,
        })
        assert.match(
            problems({ shipped: [shipped(task)], current: { state: "working", branch: task } }).join(),
            /distinct/,
        )
        assert.match(
            problems({ shipped: [shipped(task)], current: { state: "working", branch: "466-next" } }).join(),
            /doesn't start with the Task's prefix/,
        )
        assert.match(
            problems({
                shipped: [shipped(task)],
                current: { state: "working", branch: "465-next", forge: { ...intent("465-next"), target: "develop" } },
            }).join(),
            /PR intent must run from its branch to the Task's base/,
        )
        assert.deepEqual(problems({ shipped: [shipped(task), shipped("465-next")], current: { state: "between" } }), [])
    })
})
