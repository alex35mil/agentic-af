import "./host-runtime.ts"
import { writeProjectConfig } from "./config-fixture.ts"

import assert from "node:assert/strict"
import * as cp from "node:child_process"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"

import { acceptTaskList, phaseValues, umbrellaEpic } from "./workflow-phase-fixtures.ts"
import type { Program, RunOptions } from "../extensions/__lib/run.ts"
import * as Branch from "../workflows/extensions/__lib/branch.ts"
import type { ProgramRunner } from "../workflows/extensions/__lib/branch.ts"
import { runDeliveryCleanup } from "../workflows/extensions/deliverable/cleanup.ts"
import registerDeliverable, { githubMergeProof } from "../workflows/extensions/deliverable/index.ts"
import {
    prepareMergeResolutionComment,
    renderMergeResolutionComment,
} from "../workflows/extensions/deliverable/merge-resolution.ts"
import { beginUserReview, endUserReview } from "../workflows/extensions/deliverable/user-review.ts"
import { setTaskKind } from "../workflows/extensions/deliverable/kind.ts"
import {
    discardPart,
    markTaskInParts,
    recordClosedPart,
    startNextPart,
} from "../workflows/extensions/deliverable/parts.ts"
import { pullRequestState } from "../workflows/extensions/integrations/resource-ids/operations.ts"
import { recordResourceIds } from "../workflows/extensions/integrations/resource-ids/resource-ids.ts"
import { readEntity, saveEntity } from "../workflows/extensions/__lib/entity.ts"
import { fixtureToolName, workflowMcpCatalog } from "./mcp-catalog-fixture.ts"
import { prepareArtifactPersistence } from "../workflows/extensions/__lib/project-config.ts"
import { initializeEntity, initializeLocalTask } from "../workflows/extensions/init/entity.ts"
import { githubReads } from "./workflow-issue-reads-fixture.ts"

const issueTools = workflowMcpCatalog("github")

const repo = { owner: "example", repo: "project" }
const statuses = {
    backlog: "Backlog",
    todo: "Todo",
    inProgress: "In Progress",
    inReview: "In Review",
    done: "Done",
    canceled: "Canceled",
}

function git(cwd: string, args: string[]): string {
    return cp.execFileSync("git", args, { cwd, encoding: "utf-8" }).trim()
}

function repository(withOrigin = true) {
    const parent = fs.mkdtempSync(path.join(os.tmpdir(), "workflow-cleanup-"))
    const root = path.join(parent, "work")
    const origin = path.join(parent, "origin.git")
    fs.mkdirSync(root)
    if (withOrigin) git(parent, ["init", "--bare", origin])
    git(root, ["init", "-b", "main"])
    git(root, ["config", "user.email", "test@example.com"])
    git(root, ["config", "user.name", "Test"])
    fs.writeFileSync(path.join(root, "README.md"), "base\n")
    fs.writeFileSync(path.join(root, ".gitignore"), "/.piton/.local\n")
    git(root, ["add", "README.md", ".gitignore"])
    git(root, ["commit", "-m", "initial"])
    if (withOrigin) {
        git(root, ["remote", "add", "origin", origin])
        git(root, ["push", "-u", "origin", "main"])
    }
    fs.mkdirSync(path.join(root, ".piton"), { recursive: true })
    writeProjectConfig(root, {
        branchFormat: "identifier-title",
        tracker: {
            provider: "github",
            mcpServer: "github",
            repository: repo,
            project: { owner: "example", ownerType: "user", number: 3 },
            fields: {
                status: { field: "Status", values: statuses },
                phase: { field: "Phase", values: phaseValues },
                priority: { scope: "project", field: "Priority", values: ["High"] },
            },
        },
        forge: { provider: "github", mcpServer: "github", repository: repo },
    })
    prepareArtifactPersistence(root)
    return { parent, root, origin }
}

function issue(number: number) {
    return {
        issueNumber: number,
        issueUrl: `https://github.com/example/project/issues/${number}`,
    }
}

// Records PR intent and the created PR #7 the way submission does.
async function recordPullRequest(root: string, directory: string) {
    const absolute = path.join(root, directory)
    const entity = await readEntity(absolute)
    const status = entity.status
    if (status.entity !== "task") throw new Error("a Task submits")
    const branch = status.branch
    await saveEntity(entity, {
        ...status,
        forge: { provider: "github", repository: repo, head: branch.name, target: branch.target },
    })
    await recordResourceIds(absolute, [
        {
            scope: {
                entity: path.basename(directory),
                kind: "github-pull-request",
                mcpServer: "github",
                repository: repo,
                head: branch.name,
                target: branch.target,
            },
            value: { number: 7, url: "https://github.com/example/project/pull/7" },
        },
    ])
    return { directory, branch: branch.name, target: branch.target }
}

async function submittedTask(root: string, withPullRequest = true) {
    const work = await initializeEntity(
        {
            entity: "task",
            title: "Cleanup",
            slug: "cleanup",
            request: "Clean the merged branch",
            kind: "chore",
            reads: githubReads({ number: 5 }),
        },
        { cwd: root, tools: issueTools },
    )
    if (withPullRequest) return recordPullRequest(root, work.directory)
    return { directory: work.directory, branch: work.status.branch.name, target: work.status.branch.target }
}

function commitBranch(root: string, branch: string, push = true) {
    git(root, ["switch", branch])
    fs.writeFileSync(path.join(root, "result.txt"), "reviewed result\n")
    git(root, ["add", "result.txt"])
    git(root, ["commit", "-m", "reviewed result"])
    if (push) git(root, ["push", "-u", "origin", branch])
}

function mergeProof(work: { branch: string; target: string }, headCommitSha: string) {
    return {
        kind: "github-pr" as const,
        source: "pull_request_read:get" as const,
        repository: repo,
        pullRequestNumber: 7,
        merged: true as const,
        mergedAt: "2026-01-02T04:00:00Z",
        head: work.branch,
        headCommitSha,
        base: work.target,
    }
}

function squashMerge(root: string, work: { branch: string; target: string }): string {
    const headCommitSha = git(root, ["rev-parse", work.branch])
    git(root, ["switch", work.target])
    git(root, ["merge", "--squash", work.branch])
    git(root, ["commit", "--allow-empty", "-m", "squash reviewed result"])
    git(root, ["push", "origin", work.target])
    git(root, ["switch", work.branch])
    return headCommitSha
}

// Saves a part's PR intent and its created PR #number the way begin_resource_creation and record_resource_creation do.
async function recordPartPullRequest(root: string, directory: string, number: number, title: string) {
    const absolute = path.join(root, directory)
    const entity = await readEntity(absolute)
    const status = entity.status
    if (status.entity !== "task" || !status.parts || status.parts.current.state !== "working")
        throw new Error("a Task working on a part records its PR")
    const branch = status.parts.current.branch
    await saveEntity(entity, {
        ...status,
        parts: {
            ...status.parts,
            current: {
                ...status.parts.current,
                forge: { provider: "github", repository: repo, head: branch, target: "main", title },
            },
        },
    })
    const scope = {
        entity: path.basename(directory),
        kind: "github-pull-request",
        mcpServer: "github",
        repository: repo,
        head: branch,
        target: "main",
    }
    await recordResourceIds(absolute, [
        { scope, value: { number, url: `https://github.com/example/project/pull/${number}` } },
    ])
    return branch
}

// An exact pull_request_read get of a part's PR.
function partRead(number: number, branch: string, sha: string, state: "open" | "merged" | "closed") {
    return {
        tool: fixtureToolName("github", "pull_request_read"),
        arguments: { method: "get", owner: "example", repo: "project", pullNumber: number },
        response: {
            number,
            html_url: `https://github.com/example/project/pull/${number}`,
            state: state === "open" ? "open" : "closed",
            draft: false,
            merged: state === "merged",
            ...(state === "merged" ? { merged_at: "2026-11-30T10:00:00Z" } : {}),
            base: { ref: "main", repo: { full_name: "example/project" } },
            head: { ref: branch, sha, repo: { full_name: "example/project" } },
        },
    }
}

function branchSettings(root: string, branch: string): string[] {
    const keys = cp.spawnSync("git", ["config", "--local", "--name-only", "--get-regexp", "^branch\\."], {
        cwd: root,
        encoding: "utf-8",
    }).stdout
    return keys
        .split("\n")
        .filter((key) => key.startsWith(`branch.${branch}.`) && !key.slice(`branch.${branch}.`.length).includes("."))
}

function cloneBranchExists(root: string, branch: string): boolean {
    return cp.spawnSync("git", ["show-ref", "--verify", `refs/heads/${branch}`], { cwd: root }).status === 0
}

describe("Deliverable branch cleanup", () => {
    it("registers the submit, ship, Kind, part, cleanup, merge-resolution, umbrella, and user-review tools under the Deliverable extension", async () => {
        const tools: string[] = []
        registerDeliverable({
            on() {},
            events: { on: () => () => {} },
            registerTool: (tool: { name: string }) => tools.push(tool.name),
        } as unknown as ExtensionAPI)
        assert.deepEqual(tools, [
            "submit_task",
            "ship_task",
            "set_task_kind",
            "mark_task_in_parts",
            "record_task_part",
            "drop_task_part",
            "discard_task_part",
            "start_next_task_part",
            "cleanup_delivery_branch",
            "prepare_merge_resolution_comment",
            "sync_umbrella_branch",
            "push_umbrella_branch",
            "begin_user_review",
            "end_user_review",
        ])
    })

    it("cleans a squash-merged branch in the current clone from verified PR evidence", async () => {
        const { parent, root } = repository()
        try {
            const work = await submittedTask(root)
            commitBranch(root, work.branch)
            const headCommitSha = squashMerge(root, work)
            fs.writeFileSync(path.join(root, "outside-git-notes.txt"), "keep me\n")
            fs.appendFileSync(path.join(root, "README.md"), "working-tree note\n")

            const input = { entityDir: work.directory, merge: mergeProof(work, headCommitSha) }
            const wrong: Array<[Record<string, unknown>, RegExp]> = [
                [{ headCommitSha: "0".repeat(40) }, /head commit does not match/],
                [{ repository: { owner: "other", repo: "project" } }, /repository does not match/],
                [{ base: "other" }, /head\/base does not match/],
                [{ head: "other" }, /head\/base does not match/],
                [{ pullRequestNumber: 8 }, /locally recorded PR/],
            ]
            for (const [overrides, error] of wrong)
                await assert.rejects(
                    () =>
                        runDeliveryCleanup(
                            { ...input, merge: { ...input.merge, ...overrides } as never },
                            { cwd: root },
                        ),
                    error,
                )
            assert.equal(cloneBranchExists(root, work.branch), true)
            const applied = await runDeliveryCleanup(input, { cwd: root })

            assert.equal(applied.entity, "5-cleanup")
            assert.equal(applied.targetCommit, git(root, ["rev-parse", "FETCH_HEAD"]))
            assert.equal(applied.deletedBranch, work.branch)
            assert.equal(git(root, ["branch", "--show-current"]), work.target)
            assert.equal(cloneBranchExists(root, work.branch), false)
            assert.equal(git(root, ["ls-remote", "--heads", "origin", work.branch]).includes(work.branch), true)
            // The PR stays the Task's.
            assert.deepEqual(
                (await readEntity(path.join(root, work.directory))).pullRequests.map((pull) => pull.number),
                [7],
            )
            assert.equal(fs.readFileSync(path.join(root, "outside-git-notes.txt"), "utf-8"), "keep me\n")
            assert.match(fs.readFileSync(path.join(root, "README.md"), "utf-8"), /working-tree note/)
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("cleans a Deliverable whose only commit is empty after its squash merge", async () => {
        const { parent, root } = repository()
        try {
            const work = await submittedTask(root)
            git(root, ["switch", work.branch])
            git(root, ["commit", "--allow-empty", "-m", "report-only delivery"])
            git(root, ["push", "-u", "origin", work.branch])
            const headCommitSha = squashMerge(root, work)
            const applied = await runDeliveryCleanup(
                { entityDir: work.directory, merge: mergeProof(work, headCommitSha) },
                { cwd: root },
            )
            assert.equal(applied.deletedBranch, work.branch)
            assert.equal(cloneBranchExists(root, work.branch), false)
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("deletes a branch with no settings without asking", async () => {
        const { parent, root } = repository()
        try {
            const work = await submittedTask(root)
            commitBranch(root, work.branch, false)
            const merge = mergeProof(work, squashMerge(root, work))
            const asking: ProgramRunner = async () => assert.fail("asked to widen")
            const applied = await runDeliveryCleanup(
                { entityDir: work.directory, merge },
                { cwd: root, runner: asking },
            )
            assert.deepEqual(applied.branchSettings, { kind: "none" })
            assert.equal(cloneBranchExists(root, work.branch), false)
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("removes a branch's settings through the program runner, widened by Git's control files, and keeps them when that fails", async () => {
        const { parent, root } = repository()
        try {
            const work = await submittedTask(root)
            commitBranch(root, work.branch)
            const merge = mergeProof(work, squashMerge(root, work))
            const asked: Array<[Program, RunOptions]> = []
            const refusing: ProgramRunner = async (program, options) => {
                asked.push([program, options])
                return { kind: "notRun", reason: "the user declined" }
            }
            const applied = await runDeliveryCleanup(
                { entityDir: work.directory, merge },
                { cwd: root, runner: refusing },
            )
            assert.deepEqual(applied.branchSettings, { kind: "kept", reason: "not run: the user declined" })
            assert.equal(cloneBranchExists(root, work.branch), false, "the branch is deleted anyway")
            assert.equal(branchSettings(root, work.branch).length > 0, true, "settings kept")
            const [[program, options]] = asked as [[Program, RunOptions]]
            assert.deepEqual(program, {
                kind: "exec",
                argv: ["git", "config", "--local", "--remove-section", `branch.${work.branch}`],
            })
            assert.deepEqual(options.where, { kind: "widened", grants: { allow_git_control_files: true } })
            assert.equal(fs.realpathSync(options.cwd), fs.realpathSync(root))
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("deletes only a branch still at the verified commit and checked out nowhere", async () => {
        const { parent, root } = repository()
        try {
            const at = git(root, ["rev-parse", "main"])
            git(root, ["branch", "moved", at])
            git(root, ["config", "branch.moved.remote", "origin"])
            git(root, ["config", "branch.moved.x.remote", "origin"])
            git(root, ["commit", "--allow-empty", "-m", "later"])
            const later = git(root, ["rev-parse", "main"])
            git(root, ["branch", "-f", "moved", later])
            await assert.rejects(Branch.deleteBranch(root, "moved", at, "r"), /is at .* but expected/)
            assert.equal(cloneBranchExists(root, "moved"), true)
            await assert.rejects(Branch.deleteBranch(root, "main", later, "r"), /checked out/)
            assert.equal(cloneBranchExists(root, "main"), true)

            // Outside a session the default runner removes the settings here, and only that branch's.
            assert.deepEqual(await Branch.deleteBranch(root, "moved", later, "r"), { kind: "removed" })
            assert.equal(cloneBranchExists(root, "moved"), false)
            assert.deepEqual(branchSettings(root, "moved"), [])
            assert.deepEqual(branchSettings(root, "moved.x"), ["branch.moved.x.remote"])
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("requires recorded PR intent and IDs before cleanup", async () => {
        const { parent, root } = repository()
        try {
            const work = await submittedTask(root, false)
            commitBranch(root, work.branch)
            const sha = git(root, ["rev-parse", work.branch])
            await assert.rejects(
                () => runDeliveryCleanup({ entityDir: work.directory, merge: mergeProof(work, sha) }, { cwd: root }),
                /stored PR intent/,
            )
            assert.equal(cloneBranchExists(root, work.branch), true)
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("ships a Task in parts: one part at a time, archived on merge, Done only between parts", async () => {
        const { parent, root } = repository()
        try {
            const work = await submittedTask(root, false)
            const directory = path.join(root, work.directory)
            const read = async () => {
                const status = (await readEntity(directory)).status
                if (status.entity !== "task") throw new Error("not a Task")
                return status
            }
            const tools = workflowMcpCatalog("github")
            const reader: Parameters<typeof recordClosedPart>[2] = (scope, evidence, number) =>
                pullRequestState(scope, evidence, number, tools)
            const settings: string[][] = []
            const runner: ProgramRunner = async (program: Program, options: RunOptions) => {
                settings.push(program.kind === "exec" ? program.argv : [])
                assert.deepEqual(options.where, { kind: "widened", grants: { allow_git_control_files: true } })
                return { kind: "exited", code: 0, output: "" }
            }

            const marked = await markTaskInParts(root, work.directory)
            assert.equal(marked.state, "marked")
            assert.equal(marked.state === "marked" && marked.prefix, "5-")
            assert.deepEqual((await markTaskInParts(root, work.directory)).state, "unchanged")

            // Part 1 on the Task's branch: implemented, reviewed, submitted, and merged.
            commitBranch(root, work.branch)
            fs.writeFileSync(
                path.join(directory, "result.md"),
                "# Result\n\n## Overview\n\n- Part one.\n\n## Verification\n\n- Tests pass.\n",
            )
            for (const round of ["plan-001", "final-001", "interim-001"])
                fs.mkdirSync(path.join(directory, "reviews", round), { recursive: true })
            const first = await recordPartPullRequest(root, work.directory, 7, "Low-risk changes")
            const sha = squashMerge(root, work)
            await assert.rejects(
                recordClosedPart(
                    root,
                    { entityDir: work.directory, evidence: partRead(7, first, sha, "open"), outcome: "merged" },
                    reader,
                    tools,
                ),
                /isn't merged/,
            )
            await assert.rejects(
                runDeliveryCleanup({ entityDir: work.directory, merge: mergeProof(work, sha) }, { cwd: root }),
                /record_task_part/,
            )
            const recorded = await recordClosedPart(
                root,
                { entityDir: work.directory, evidence: partRead(7, first, sha, "merged"), outcome: "merged" },
                reader,
                tools,
                runner,
            )
            assert.equal(recorded.state, "between")
            // The merged part's comment goes on the Task's issue, with what the part's result says it delivered.
            assert.equal(recorded.partComment.state, "post")
            const comment = recorded.partComment.state === "post" ? recorded.partComment.mutation : undefined
            assert.equal(comment?.tool, fixtureToolName("github", "add_issue_comment"))
            assert.deepEqual({ ...comment?.arguments, body: undefined }, { ...repo, issue_number: 5, body: undefined })
            assert.match(String(comment?.arguments.body), /^\*\*Part 1 merged:\*\* \[#7\]\(.+\/pull\/7\) Low-risk/)
            assert.match(String(comment?.arguments.body), /\n\n- Part one\.\n\n/)
            assert.doesNotMatch(String(comment?.arguments.body), /Tests pass/)
            // This Task's plan was never published, so there's nothing to republish.
            assert.equal(recorded.plan.state, "none")
            assert.equal(recorded.deletedBranch, first)
            assert.equal(recorded.recorded.archive, path.join("parts", "01-cleanup"))
            assert.equal(cloneBranchExists(root, first), false)
            assert.equal(git(root, ["symbolic-ref", "--short", "HEAD"]), "main")
            // The part's result and its own rounds moved; the Task's plan rounds stay.
            assert.deepEqual(fs.readdirSync(path.join(directory, "parts", "01-cleanup")).sort(), [
                "result.md",
                "reviews",
            ])
            assert.deepEqual(fs.readdirSync(path.join(directory, "parts", "01-cleanup", "reviews")).sort(), [
                "final-001",
                "interim-001",
            ])
            assert.deepEqual(fs.readdirSync(path.join(directory, "reviews")), ["plan-001"])
            assert.equal(fs.existsSync(path.join(directory, "result.md")), false)
            assert.deepEqual((await read()).parts, {
                shipped: [
                    {
                        branch: first,
                        title: "Low-risk changes",
                        pullRequest: { number: 7, url: "https://github.com/example/project/pull/7" },
                        outcome: "merged",
                    },
                ],
                current: { state: "between" },
            })
            // The part's PR stays the Task's as part 1, kept merged.
            assert.deepEqual(
                (await readEntity(directory)).pullRequests.map((pull) => [
                    pull.number,
                    pull.part?.order,
                    pull.state?.value,
                ]),
                [[7, 1, "merged"]],
            )

            // Part 2 starts from the updated base, which another merge moved meanwhile.
            fs.writeFileSync(path.join(root, "other.txt"), "other\n")
            git(root, ["add", "other.txt"])
            git(root, ["commit", "-m", "another PR"])
            git(root, ["push", "origin", "main"])
            git(root, ["reset", "--hard", "HEAD~1"])
            await assert.rejects(startNextPart(root, { entityDir: work.directory, slug: "cleanup" }), /already used/)
            const next = await startNextPart(root, { entityDir: work.directory, slug: "Risky change" })
            assert.equal(next.branch, "5-risky-change")
            assert.equal(git(root, ["symbolic-ref", "--short", "HEAD"]), "5-risky-change")
            assert.equal(next.start, git(root, ["rev-parse", "origin/main"]))
            await assert.rejects(startNextPart(root, { entityDir: work.directory, slug: "third" }), /isn't finished/)

            // The user no longer wants it: the empty branch is discarded, and the Task is between parts again.
            const discarded = await discardPart(root, work.directory, runner)
            assert.deepEqual(discarded.droppedCommits, [])
            assert.equal(cloneBranchExists(root, "5-risky-change"), false)
            assert.deepEqual((await read()).parts?.current, { state: "between" })

            // A part with a PR is dropped by closing the PR, never discarded.
            await startNextPart(root, { entityDir: work.directory, slug: "risky-change" })
            fs.writeFileSync(path.join(root, "risky.txt"), "risky\n")
            git(root, ["add", "risky.txt"])
            git(root, ["commit", "-m", "risky change"])
            git(root, ["push", "-u", "origin", "5-risky-change"])
            const dropped = await recordPartPullRequest(root, work.directory, 8, "Risky change")
            await assert.rejects(discardPart(root, work.directory, runner), /drop it by closing the PR/)
            const head = git(root, ["rev-parse", dropped])
            await assert.rejects(
                recordClosedPart(
                    root,
                    { entityDir: work.directory, evidence: partRead(8, dropped, head, "open"), outcome: "dropped" },
                    reader,
                    tools,
                ),
                /close it unmerged first/,
            )
            // Once the plan is published, a change to the parts republishes it; a dropped part posts no comment.
            const before = await readEntity(directory)
            const status = before.status
            if (status.tracker.provider !== "github") throw new Error("a GitHub Task")
            await saveEntity(before, {
                ...status,
                tracker: {
                    ...status.tracker,
                    planComment: {
                        state: "published",
                        token: "00000000-0000-4000-8000-000000000000",
                        id: 99,
                        url: "https://github.com/example/project/issues/5#issuecomment-99",
                    },
                },
            })
            const droppedPart = await recordClosedPart(
                root,
                { entityDir: work.directory, evidence: partRead(8, dropped, head, "closed"), outcome: "dropped" },
                reader,
                tools,
                runner,
            )
            assert.equal(droppedPart.partComment.state, "none")
            assert.equal(droppedPart.plan.state, "republish")
            assert.deepEqual(
                (await read()).parts?.shipped.map((part) => [part.branch, part.outcome]),
                [
                    [first, "merged"],
                    ["5-risky-change", "dropped"],
                ],
            )
            // A dropped part's PR is kept closed.
            assert.deepEqual(
                (await readEntity(directory)).pullRequests.map((pull) => [pull.number, pull.state?.value]),
                [
                    [7, "merged"],
                    [8, "closed"],
                ],
            )
            assert.ok(fs.existsSync(path.join(directory, "parts", "02-risky-change")))
            // Only pushed part branches had settings to remove, each with the user's grant.
            assert.ok(settings.every((argv) => argv.slice(0, 4).join(" ") === "git config --local --remove-section"))
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("changes only a Task's Kind", async () => {
        const { parent, root } = repository()
        try {
            const local = await initializeLocalTask(
                { title: "Local", slug: "local", request: "Local work.", kind: "chore" },
                { cwd: root, now: new Date("2026-11-30T00:00:00Z") },
            )
            const directory = path.join(root, local.directory)
            const before = (await readEntity(directory)).status
            assert.deepEqual(await setTaskKind(root, local.directory, "bugfix"), {
                state: "changed",
                from: "chore",
                kind: "bugfix",
            })
            assert.deepEqual((await readEntity(directory)).status, { ...before, kind: "bugfix" })
            assert.equal((await setTaskKind(root, local.directory, "bugfix")).state, "unchanged")
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("marks a Task in parts only with the forge on, a local Task included", async () => {
        const { parent, root } = repository()
        try {
            const local = await initializeLocalTask(
                { title: "Local", slug: "local", request: "Local work.", kind: "chore" },
                { cwd: root, now: new Date("2026-11-30T00:00:00Z") },
            )
            const forge = { provider: "github", mcpServer: "github", repository: repo }
            writeProjectConfig(root, {
                branchFormat: "identifier-title",
                tracker: { provider: "none" },
                forge: { provider: "none" },
            })
            await assert.rejects(markTaskInParts(root, local.directory), /forge/)
            const metadata = async () => (await readEntity(path.join(root, local.directory))).status
            assert.equal("parts" in (await metadata()), false)
            writeProjectConfig(root, { branchFormat: "identifier-title", tracker: { provider: "none" }, forge })
            const marked = await markTaskInParts(root, local.directory)
            assert.equal(marked.state === "marked" && marked.prefix, "20261130-")
            const marked2 = await metadata()
            assert.deepEqual(marked2.entity === "task" && marked2.parts, {
                shipped: [],
                current: { state: "working", branch: "20261130-local" },
            })
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("derives cleanup proof from exact PR-get evidence for the recorded PR", async () => {
        const { parent, root } = repository()
        try {
            const work = await submittedTask(root)
            commitBranch(root, work.branch)
            const sha = git(root, ["rev-parse", work.branch])
            const catalog = workflowMcpCatalog("github")
            const args = { method: "get", owner: "example", repo: "project", pullNumber: 7 }
            const pr = {
                number: 7,
                html_url: "https://github.com/example/project/pull/7",
                state: "closed",
                draft: false,
                merged: true,
                merged_at: "2026-01-02T04:00:00Z",
                base: { ref: work.target, repo: { full_name: "example/project" } },
                head: { ref: work.branch, sha, repo: { full_name: "example/project" } },
            }
            const evidence = (response: unknown, overrides: Record<string, unknown> = {}) => ({
                entityDir: work.directory,
                evidence: {
                    tool: fixtureToolName("github", "pull_request_read"),
                    arguments: { ...args, ...overrides },
                    response,
                },
            })
            assert.deepEqual(await githubMergeProof(root, evidence(pr), catalog), mergeProof(work, sha))
            await assert.rejects(
                () => githubMergeProof(root, evidence({ ...pr, merged: false, state: "open" }), catalog),
                /does not show a merged PR/,
            )
            await assert.rejects(
                () =>
                    githubMergeProof(
                        root,
                        evidence(
                            { ...pr, number: 8, html_url: "https://github.com/example/project/pull/8" },
                            { pullNumber: 8 },
                        ),
                        catalog,
                    ),
                /locally recorded PR/,
            )
            await assert.rejects(
                () => githubMergeProof(root, evidence({ ...pr, head: { ...pr.head, sha: "0".repeat(40) } }), catalog),
                /expected head/,
            )
            await assert.rejects(
                () =>
                    githubMergeProof(
                        root,
                        {
                            ...evidence(pr),
                            evidence: { ...evidence(pr).evidence, tool: "mcp__other__pull_request_read" },
                        },
                        catalog,
                    ),
                /merge evidence rejected/,
            )
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("preserves a merged branch when origin is unavailable", async () => {
        const { parent, root } = repository(false)
        try {
            const work = await submittedTask(root)
            commitBranch(root, work.branch, false)
            const sha = git(root, ["rev-parse", work.branch])
            await assert.rejects(
                () => runDeliveryCleanup({ entityDir: work.directory, merge: mergeProof(work, sha) }, { cwd: root }),
                /origin/,
            )
            assert.equal(git(root, ["branch", "--show-current"]), work.branch)
            assert.equal(cloneBranchExists(root, work.branch), true)
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("refuses an Epic without an umbrella branch, and cleans up a shipped umbrella branch to the base", async () => {
        const { parent, root } = repository()
        try {
            const epic = await initializeEntity(
                {
                    entity: "epic",
                    title: "Rollout",
                    slug: "rollout",
                    request: "Roll out",
                    object: issue(9),
                },
                { cwd: root },
            )
            const work = { branch: "9-rollout", target: "main" }
            await assert.rejects(
                () =>
                    runDeliveryCleanup(
                        { entityDir: epic.directory, merge: mergeProof(work, "0".repeat(40)) },
                        { cwd: root },
                    ),
                /this Epic has no umbrella branch/,
            )

            // An umbrella branch with its PR recorded, as the parent's submission leaves it.
            const epicDir = path.join(root, epic.directory)
            await umbrellaEpic(root, epicDir, work.branch)
            const umbrellaRecord = await readEntity(epicDir)
            if (umbrellaRecord.status.entity !== "epic") throw new Error("an Epic")
            const forge = { provider: "github" as const, repository: repo, head: work.branch, target: work.target }
            await saveEntity(umbrellaRecord, { ...umbrellaRecord.status, umbrella: { name: work.branch, forge } })
            await recordResourceIds(epicDir, [
                {
                    scope: {
                        entity: path.basename(epic.directory),
                        kind: "github-pull-request",
                        mcpServer: "github",
                        repository: repo,
                        head: work.branch,
                        target: work.target,
                    },
                    value: { number: 7, url: "https://github.com/example/project/pull/7" },
                },
            ])
            commitBranch(root, work.branch)
            const headCommitSha = squashMerge(root, work)
            const applied = await runDeliveryCleanup(
                { entityDir: epic.directory, merge: mergeProof(work, headCommitSha) },
                { cwd: root },
            )
            assert.equal(applied.deletedBranch, work.branch)
            assert.equal(git(root, ["branch", "--show-current"]), "main")
            assert.equal(cloneBranchExists(root, work.branch), false)
            assert.equal(git(root, ["ls-remote", "--heads", "origin", work.branch]).includes(work.branch), true)
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("preserves the branch when the local target is ahead or diverged", async () => {
        for (const diverged of [false, true]) {
            const { parent, root } = repository()
            try {
                const work = await submittedTask(root)
                commitBranch(root, work.branch)
                const sha = squashMerge(root, work)
                git(root, ["switch", work.target])
                fs.writeFileSync(path.join(root, "unpublished.txt"), "local work\n")
                git(root, ["add", "unpublished.txt"])
                git(root, ["commit", "-m", "unpublished target work"])
                const localTarget = git(root, ["rev-parse", work.target])
                if (diverged) {
                    const other = path.join(parent, "other")
                    git(parent, ["clone", "-b", "main", path.join(parent, "origin.git"), other])
                    git(other, ["config", "user.name", "Other"])
                    git(other, ["config", "user.email", "other@example.com"])
                    git(other, ["commit", "--allow-empty", "-m", "another actor advanced origin"])
                    git(other, ["push", "origin", "main"])
                }
                git(root, ["switch", work.branch])
                await assert.rejects(
                    () =>
                        runDeliveryCleanup({ entityDir: work.directory, merge: mergeProof(work, sha) }, { cwd: root }),
                    diverged ? /git merge.*failed/ : /does not match freshly fetched origin/,
                )
                assert.equal(cloneBranchExists(root, work.branch), true)
                assert.equal(git(root, ["rev-parse", work.target]), localTarget)
            } finally {
                fs.rmSync(parent, { recursive: true, force: true })
            }
        }
    })

    it("cleans up an umbrella Epic's Task on the synchronized umbrella branch and leaves main untouched", async () => {
        const { parent, root } = repository()
        try {
            const mainCommit = git(root, ["rev-parse", "main"])
            const epic = await initializeEntity(
                { entity: "epic", title: "Umbrella", slug: "umbrella", request: "Deliver Tasks", object: issue(10) },
                { cwd: root },
            )
            const epicDirectory = path.join(root, epic.directory)
            const epicBranch = path.basename(epic.directory)
            const plan = `# Epic\n\n## Tasks\n\n${await umbrellaEpic(root, epicDirectory, epicBranch)}\n### [#11] Child\n\n**Kind:** \`feature\`\n**Summary:** Implement it.\n`
            fs.writeFileSync(path.join(epicDirectory, "epic.md"), plan)
            await acceptTaskList(epicDirectory, plan)
            git(root, ["push", "origin", epicBranch])
            const task = await initializeEntity(
                {
                    entity: "task",
                    title: "Child",
                    slug: "child",
                    request: "Deliver the child",
                    kind: "feature",
                    reads: githubReads({ number: 11, parent: 10 }),
                },
                { cwd: root, tools: issueTools },
            )
            const recorded = await recordPullRequest(root, task.directory)
            commitBranch(root, recorded.branch)
            const sha = squashMerge(root, recorded)
            const result = await runDeliveryCleanup(
                { entityDir: task.directory, merge: mergeProof(recorded, sha) },
                { cwd: root },
            )
            assert.equal(result.target, epicBranch)
            assert.equal(git(root, ["branch", "--show-current"]), epicBranch)
            assert.equal(git(root, ["rev-parse", "main"]), mainCommit)
            assert.equal(cloneBranchExists(root, epicBranch), true)
            assert.equal(cloneBranchExists(root, recorded.branch), false)
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("accepts rebase delivery evidence without requiring source-commit ancestry", async () => {
        const { parent, root } = repository()
        try {
            const work = await submittedTask(root)
            commitBranch(root, work.branch)
            const headCommitSha = git(root, ["rev-parse", work.branch])
            git(root, ["switch", work.target])
            git(root, ["commit", "--allow-empty", "-m", "advance target before rebase"])
            git(root, ["cherry-pick", headCommitSha])
            assert.notEqual(git(root, ["rev-parse", "HEAD"]), headCommitSha)
            git(root, ["push", "origin", work.target])
            git(root, ["switch", work.branch])
            const input = { entityDir: work.directory, merge: mergeProof(work, headCommitSha) }
            for (const missingFacts of [
                { merged: false },
                { merged: undefined },
                { mergedAt: "" },
                { mergedAt: undefined },
            ]) {
                await assert.rejects(() =>
                    runDeliveryCleanup(
                        { ...input, merge: { ...input.merge, ...missingFacts } as never },
                        { cwd: root },
                    ),
                )
                assert.equal(cloneBranchExists(root, work.branch), true)
            }
            await runDeliveryCleanup(input, { cwd: root })
            assert.equal(cloneBranchExists(root, work.branch), false)
            assert.equal(git(root, ["branch", "--show-current"]), work.target)
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("preserves the branch and an outside-Git file when switching would overwrite it", async () => {
        const { parent, root } = repository()
        try {
            const work = await submittedTask(root)
            commitBranch(root, work.branch)
            const sha = squashMerge(root, work)
            git(root, ["switch", work.target])
            fs.writeFileSync(path.join(root, "target-only.txt"), "remote target\n")
            git(root, ["add", "target-only.txt"])
            git(root, ["commit", "-m", "target update"])
            git(root, ["push", "origin", work.target])
            git(root, ["reset", "--hard", "HEAD~1"])
            git(root, ["switch", work.branch])
            fs.writeFileSync(path.join(root, "target-only.txt"), "outside Git\n")
            await assert.rejects(
                () => runDeliveryCleanup({ entityDir: work.directory, merge: mergeProof(work, sha) }, { cwd: root }),
                /git (switch|merge)/,
            )
            assert.equal(cloneBranchExists(root, work.branch), true)
            assert.equal(fs.readFileSync(path.join(root, "target-only.txt"), "utf-8"), "outside Git\n")
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })
})

describe("Deliverable merge-resolution comment", () => {
    const catalog = workflowMcpCatalog("github")
    const summary = "`README.md` conflicted; kept both lines, branch first."

    // A submitted Task whose branch and target both changed the same README line.
    async function conflicted() {
        const fixture = repository()
        const { root } = fixture
        const work = await submittedTask(root)
        git(root, ["switch", work.branch])
        fs.writeFileSync(path.join(root, "README.md"), "branch\n")
        git(root, ["commit", "-am", "branch change"])
        git(root, ["push", "-u", "origin", work.branch])
        git(root, ["switch", work.target])
        fs.writeFileSync(path.join(root, "README.md"), "target\n")
        git(root, ["commit", "-am", "target change"])
        git(root, ["push", "origin", work.target])
        git(root, ["switch", work.branch])
        git(root, ["fetch", "origin"])
        return { ...fixture, work }
    }

    function resolve(root: string, content: string) {
        cp.spawnSync("git", ["merge", "--no-ff", "--no-commit", "origin/main"], { cwd: root })
        fs.writeFileSync(path.join(root, "README.md"), content)
        git(root, ["add", "README.md"])
        git(root, ["commit", "--no-edit"])
        return git(root, ["rev-parse", "HEAD"])
    }

    it("renders the pushed resolution with the summary, folded remerge-diff, and marker", async () => {
        const { parent, root, work } = await conflicted()
        try {
            const prepare = () => prepareMergeResolutionComment(root, { entityDir: work.directory, summary }, catalog)
            await assert.rejects(prepare, /no merge of origin\/main/)
            const merge = resolve(root, "branch\ntarget\n")
            await assert.rejects(prepare, /push it before recording/)
            git(root, ["push", "origin", work.branch])
            const prepared = await prepare()
            assert.equal(prepared.merge, merge)
            assert.equal(prepared.mutation.tool, fixtureToolName("github", "add_issue_comment"))
            const { body, ...address } = prepared.mutation.arguments
            assert.deepEqual(address, { ...repo, issue_number: 7 })
            assert.ok(body.startsWith("**Merge conflict resolved**"))
            assert.ok(body.includes(summary))
            assert.ok(body.includes(`\`${merge.slice(0, 12)}\``))
            assert.match(body, /<details>\n<summary>Conflict resolution<\/summary>\n\n```diff\n[\s\S]*^-<<<<<<< /m)
            assert.match(body, /^->>>>>>> /m)
            assert.ok(body.endsWith(`<!-- merge-resolution:${merge} -->`))
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("records the merge under a follow-up commit pushed after it", async () => {
        const { parent, root, work } = await conflicted()
        try {
            const merge = resolve(root, "branch\ntarget\n")
            // A reviewer's suggestion outside the resolution, committed on top of the merge.
            fs.writeFileSync(path.join(root, "notes.txt"), "follow-up\n")
            git(root, ["add", "notes.txt"])
            git(root, ["commit", "-m", "follow-up"])
            git(root, ["push", "origin", work.branch])
            const prepared = await prepareMergeResolutionComment(root, { entityDir: work.directory, summary }, catalog)
            assert.equal(prepared.merge, merge)
            assert.ok(prepared.mutation.arguments.body.endsWith(`<!-- merge-resolution:${merge} -->`))
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("refuses a merge without conflicts, a merge of another branch, and a missing PR record", async () => {
        const { parent, root, work } = await conflicted()
        try {
            const prepare = (directory = work.directory) =>
                prepareMergeResolutionComment(root, { entityDir: directory, summary }, catalog)
            // Git's own resolution leaves nothing to record.
            git(root, ["switch", "-c", "side", "origin/main~1"])
            fs.writeFileSync(path.join(root, "side.txt"), "side\n")
            git(root, ["add", "side.txt"])
            git(root, ["commit", "-m", "side"])
            git(root, ["switch", work.branch])
            git(root, ["merge", "--no-ff", "--no-edit", "side"])
            git(root, ["push", "origin", work.branch])
            await assert.rejects(prepare, /no merge of origin\/main/)
            git(root, ["push", "origin", "side:main", "--force"])
            git(root, ["fetch", "origin"])
            await assert.rejects(prepare, /resolved no conflicts/)

            const unsubmitted = await submittedTaskWithoutPr(root)
            await assert.rejects(() => prepare(unsubmitted), /forge intent|recorded PR/)
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })

    it("leaves out an oversized diff and names the local command instead", async () => {
        const merge = "a".repeat(40)
        const body = renderMergeResolutionComment({
            summary,
            target: "main",
            targetSha: "b".repeat(40),
            merge,
            remergeDiff: "+x".repeat(40_000),
        })
        assert.doesNotMatch(body, /```diff/)
        assert.ok(body.includes(`git show --remerge-diff ${merge}`))
        assert.ok(body.endsWith(`<!-- merge-resolution:${merge} -->`))
        assert.match(
            renderMergeResolutionComment({ summary, target: "main", targetSha: merge, merge, remergeDiff: "+```" }),
            /````diff/,
        )
    })
})

// A second Task in the same repository with no PR intent recorded.
async function submittedTaskWithoutPr(root: string): Promise<string> {
    const work = await initializeEntity(
        {
            entity: "task",
            title: "Other",
            slug: "other",
            request: "Other work",
            kind: "chore",
            reads: githubReads({ number: 6 }),
        },
        { cwd: root, tools: issueTools },
    )
    return work.directory
}

describe("Deliverable user review", () => {
    // A Task branch one commit ahead of main, which moved on after the branch started.
    async function reviewing() {
        const { parent, root } = repository()
        const work = await submittedTask(root, false)
        const base = git(root, ["rev-parse", "main"])
        git(root, ["switch", work.branch])
        fs.writeFileSync(path.join(root, "step.txt"), "step\n")
        git(root, ["add", "step.txt"])
        git(root, ["commit", "-m", "step"])
        const head = git(root, ["rev-parse", "HEAD"])
        git(root, ["switch", "main"])
        fs.writeFileSync(path.join(root, "upstream.txt"), "upstream\n")
        git(root, ["add", "upstream.txt"])
        git(root, ["commit", "-m", "upstream"])
        git(root, ["push", "origin", "main"])
        git(root, ["switch", work.branch])
        return { root, work, base, head, close: () => fs.rmSync(parent, { recursive: true, force: true }) }
    }
    const attached = (root: string) =>
        cp.spawnSync("git", ["symbolic-ref", "-q", "HEAD"], { cwd: root }).stdout.toString().trim()

    it("stages the branch diff over the merge base, keeps edits, and returns to the branch", async () => {
        const f = await reviewing()
        try {
            fs.appendFileSync(path.join(f.root, "README.md"), "uncommitted\n")
            assert.equal((await beginUserReview(f.root, f.work.directory)).state, "ready")
            assert.equal(git(f.root, ["rev-parse", "HEAD"]), f.base)
            assert.equal(attached(f.root), "")
            assert.equal(git(f.root, ["diff", "--cached", "--name-only"]), "step.txt")
            assert.equal(fs.existsSync(path.join(f.root, "upstream.txt")), false)
            assert.equal((await beginUserReview(f.root, f.work.directory)).state, "ready", "Repeated begin is a no-op")
            fs.appendFileSync(path.join(f.root, "step.txt"), "review edit\n")

            assert.equal((await endUserReview(f.root, f.work.directory)).state, "ended")
            assert.equal(attached(f.root), `refs/heads/${f.work.branch}`)
            assert.equal(git(f.root, ["rev-parse", "HEAD"]), f.head)
            assert.equal(git(f.root, ["diff", "--name-only"]), "README.md\nstep.txt")
            assert.equal(git(f.root, ["diff", "--cached", "--name-only"]), "")
            assert.deepEqual(await endUserReview(f.root, f.work.directory), { state: "notInReview" })
        } finally {
            f.close()
        }
    })

    it("refuses to end after a commit during the review, changing nothing", async () => {
        const f = await reviewing()
        try {
            await beginUserReview(f.root, f.work.directory)
            git(f.root, ["commit", "-qm", "commit during review"])
            const moved = git(f.root, ["rev-parse", "HEAD"])
            await assert.rejects(() => endUserReview(f.root, f.work.directory), /review base/)
            assert.equal(git(f.root, ["rev-parse", "HEAD"]), moved)
        } finally {
            f.close()
        }
    })

    it("refuses to begin off the branch or during a Git operation", async () => {
        const f = await reviewing()
        try {
            git(f.root, ["switch", "main"])
            await assert.rejects(() => beginUserReview(f.root, f.work.directory), /starts on the branch/)
            git(f.root, ["switch", f.work.branch])
            fs.writeFileSync(path.join(f.root, ".git", "MERGE_HEAD"), `${f.base}\n`)
            await assert.rejects(() => beginUserReview(f.root, f.work.directory), /MERGE_HEAD/)
            assert.equal(git(f.root, ["rev-parse", "HEAD"]), f.head)
        } finally {
            f.close()
        }
    })

    it("changes nothing when the branch has no commits ahead", async () => {
        const { parent, root } = repository()
        try {
            const work = await submittedTask(root, false)
            git(root, ["switch", work.branch])
            const head = git(root, ["rev-parse", "HEAD"])
            assert.equal((await beginUserReview(root, work.directory)).state, "uncommitted")
            assert.equal(attached(root), `refs/heads/${work.branch}`)
            assert.equal(git(root, ["rev-parse", "HEAD"]), head)
        } finally {
            fs.rmSync(parent, { recursive: true, force: true })
        }
    })
})
