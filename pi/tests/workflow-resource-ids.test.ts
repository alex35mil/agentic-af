import "./host-runtime.ts"

import assert from "node:assert/strict"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import { readEntity, startEntity } from "../workflows/extensions/__lib/entity.ts"
import {
    gitHubResourceNumber,
    invalidateResourceIds,
    OperationResourceIdsMemo,
    parseResourceIds,
    readCachedResourceIds,
    recordResourceIds,
    resolveCachedResourceIds,
} from "../workflows/extensions/integrations/resource-ids/resource-ids.ts"
import { fakeDaemon } from "./fake-daemon.ts"

const entity = "7-example"
const common = { entity, mcpServer: "github" }
const repository = { owner: "alex", repo: "example" }
// The removed `github-issue` kind: the parser rejects it.
const staleIssue = {
    scope: { ...common, kind: "github-issue", repository, issueNumber: 23 },
    value: { issueId: 5644393424, url: "https://github.com/alex/example/issues/23" },
}
const projectItem = {
    scope: {
        ...common,
        kind: "github-project-item" as const,
        repository,
        issueNumber: 23,
        project: { owner: "alex", ownerType: "user" as const, number: 2 },
    },
    value: { itemId: 258514508 },
}
const pullRequest = {
    scope: { ...common, kind: "github-pull-request" as const, repository, head: "7-example", target: "main" },
    value: { number: 3, url: "https://github.com/alex/example/pull/3" },
}
const linearProject = {
    scope: {
        entity,
        mcpServer: "linear",
        kind: "linear-project" as const,
        team: "Engineering",
        projectId: "project-id",
    },
    value: { url: "https://linear.app/example/project/project-slug" },
}
const linearIssue = {
    scope: {
        entity,
        mcpServer: "linear",
        kind: "linear-issue" as const,
        team: "Engineering",
        issueId: "issue-id",
        relationship: { kind: "project" as const, projectId: "project-id" },
    },
    value: { identifier: "ENG-42", url: "https://linear.app/example/issue/ENG-42/work" },
}

/** A started standalone Task `7-example` with no IDs recorded. */
async function fixture() {
    const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "workflow-resourceIds-")))
    const directory = path.join(root, ".piton/.local/tasks", entity)
    fs.mkdirSync(directory, { recursive: true })
    await startEntity(directory, {
        entity: "task",
        slug: "example",
        title: "Example",
        kind: "chore",
        parent: { kind: "none" },
        branch: { state: "ready", name: "7-example", start: "main", target: "main", source: "generated" },
        tracker: {
            provider: "github",
            repository,
            external: { issueNumber: 7 },
            planComment: { state: "unpublished" },
        },
    })
    const stored = async () => (await readEntity(directory)).resourceIds
    return { root, directory, stored, cleanup: () => fs.rmSync(root, { recursive: true, force: true }) }
}

describe("recorded resource IDs", () => {
    it("starts with none, and reading writes nothing", async () => {
        const { directory, stored, cleanup } = await fixture()
        try {
            const revision = (await readEntity(directory)).revision
            assert.deepEqual(await stored(), [])
            assert.equal(await resolveCachedResourceIds(directory, projectItem.scope), undefined)
            assert.equal(await resolveCachedResourceIds(directory, pullRequest.scope), undefined)
            assert.equal((await readEntity(directory)).revision, revision)
        } finally {
            cleanup()
        }
    })

    it("records each kind under its exact scope; a PR as the entity's PR", async () => {
        const { root, directory, stored, cleanup } = await fixture()
        try {
            const resourceIds = [projectItem, pullRequest, linearProject, linearIssue]
            await recordResourceIds(directory, resourceIds)
            for (const ids of resourceIds) assert.deepEqual(await resolveCachedResourceIds(directory, ids.scope), ids)
            // The PR is the entity's, not a cached ID.
            assert.deepEqual(
                (await stored()).map((ids) => ids.scope.kind),
                ["github-project-item", "linear-project", "linear-issue"],
            )
            const pulls = fakeDaemon.source(root).pullRequests.map((pull) => [pull.repository, pull.number, pull.head])
            assert.deepEqual(pulls, [["alex/example", 3, "7-example"]])
            // What a read returns is a copy.
            const returned = await resolveCachedResourceIds(directory, projectItem.scope)
            returned!.scope.entity = "changed"
            assert.equal((await stored())[0].scope.entity, entity)
        } finally {
            cleanup()
        }
    })

    it("replaces the same kind and keeps the others", async () => {
        const { directory, cleanup } = await fixture()
        try {
            await recordResourceIds(directory, [projectItem, linearProject])
            await recordResourceIds(directory, [{ ...projectItem, value: { itemId: 42 } }])
            assert.deepEqual(await resolveCachedResourceIds(directory, linearProject.scope), linearProject)
            assert.deepEqual((await resolveCachedResourceIds(directory, projectItem.scope))!.value, { itemId: 42 })
        } finally {
            cleanup()
        }
    })

    it("drops only the mismatched kind when configuration or semantic scope changes", async () => {
        const { directory, stored, cleanup } = await fixture()
        try {
            for (const scope of [
                { ...projectItem.scope, mcpServer: "other" },
                { ...projectItem.scope, repository: { owner: "other", repo: "example" } },
                { ...projectItem.scope, issueNumber: 24 },
                { ...projectItem.scope, project: { ...projectItem.scope.project, number: 4 } },
                { ...projectItem.scope, project: { ...projectItem.scope.project, ownerType: "org" } },
            ]) {
                await recordResourceIds(directory, [linearProject, projectItem])
                assert.equal(await resolveCachedResourceIds(directory, scope), undefined)
                assert.deepEqual(await stored(), [linearProject])
            }
            await recordResourceIds(directory, [linearIssue])
            assert.equal(
                await resolveCachedResourceIds(directory, {
                    ...linearIssue.scope,
                    relationship: { kind: "projectless" },
                }),
                undefined,
            )
            // A PR on another target isn't the recorded one.
            await recordResourceIds(directory, [pullRequest])
            assert.equal(await resolveCachedResourceIds(directory, { ...pullRequest.scope, target: "epic" }), undefined)
        } finally {
            cleanup()
        }
    })

    it("refuses IDs for another entity", async () => {
        const { directory, cleanup } = await fixture()
        try {
            await assert.rejects(
                recordResourceIds(directory, [{ ...projectItem, scope: { ...projectItem.scope, entity: "8-other" } }]),
                /8-other/,
            )
            assert.equal(await readCachedResourceIds(directory, projectItem.scope), undefined)
        } finally {
            cleanup()
        }
    })

    it("invalidates only the exact confirmed stale scope; a stale PR leaves the entity", async () => {
        const { root, directory, stored, cleanup } = await fixture()
        try {
            await recordResourceIds(directory, [pullRequest, projectItem])
            await invalidateResourceIds(directory, { ...projectItem.scope, issueNumber: 24 })
            assert.equal((await stored()).length, 1)
            await invalidateResourceIds(directory, projectItem.scope)
            assert.deepEqual(await stored(), [])
            await invalidateResourceIds(directory, pullRequest.scope)
            assert.deepEqual(fakeDaemon.source(root).pullRequests, [])
            assert.equal(await resolveCachedResourceIds(directory, pullRequest.scope), undefined)
        } finally {
            cleanup()
        }
    })

    it("rejects resourceIds addressed to another repository or resource and parses PR numbers from URLs", () => {
        assert.equal(gitHubResourceNumber(pullRequest.value.url, repository, "pull"), 3)
        assert.throws(
            () => parseResourceIds({ ...pullRequest, value: { ...pullRequest.value, number: 4700971917 } }),
            /exact GitHub resource/,
        )
        assert.throws(
            () =>
                parseResourceIds({
                    ...pullRequest,
                    value: { ...pullRequest.value, url: "https://github.com/other/example/pull/3" },
                }),
            /exact GitHub resource/,
        )
        assert.throws(() => parseResourceIds(staleIssue), /invalid resource IDs/)
        assert.throws(
            () => parseResourceIds({ ...linearIssue, value: { ...linearIssue.value, url: linearProject.value.url } }),
            /wrong Linear resource/,
        )
        assert.throws(
            () => gitHubResourceNumber("https://github.com/alex/example/pull/3?other=1", repository, "pull"),
            /exact GitHub resource/,
        )
        assert.throws(
            () => parseResourceIds({ ...projectItem, value: { itemId: "PVTI_node" } }),
            /invalid resource IDs/,
        )
    })

    it("memoizes only scoped resourceIds and resets at operation boundaries", () => {
        const memo = new OperationResourceIdsMemo()
        memo.record(pullRequest)
        assert.deepEqual(memo.resolve(pullRequest.scope), pullRequest)
        assert.equal(memo.resolve({ ...pullRequest.scope, head: "other" }), undefined)
        memo.invalidate({ ...pullRequest.scope, target: "other" })
        assert.deepEqual(memo.resolve(pullRequest.scope), pullRequest)
        memo.invalidate(pullRequest.scope)
        assert.equal(memo.resolve(pullRequest.scope), undefined)
        memo.record(projectItem)
        assert.deepEqual(
            memo.resolve({ ...projectItem.scope, repository: { owner: "ALEX", repo: "EXAMPLE" } }),
            projectItem,
        )
        memo.reset()
        assert.equal(memo.resolve(projectItem.scope), undefined)
        assert.throws(
            () => memo.record({ ...pullRequest, value: { ...pullRequest.value, merged: true } }),
            /invalid resource IDs/,
        )
    })
})
