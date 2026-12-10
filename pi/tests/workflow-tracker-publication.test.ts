import "./host-runtime.ts"
import { writeProjectConfig } from "./config-fixture.ts"

import assert from "node:assert/strict"
import * as cp from "node:child_process"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import type { ExtensionContext } from "@earendil-works/pi-coding-agent"
import { initializeEntity } from "../workflows/extensions/init/entity.ts"
import { relations } from "../extensions/__lib/agent.ts"
import { type EntityStatus, readEntityStatus } from "../workflows/extensions/__lib/entity.ts"
import { fakeDaemon, writeEntityStatus } from "./fake-daemon.ts"
import { prepareArtifactPersistence } from "../workflows/extensions/__lib/project-config.ts"
import { buildIntegrationContext } from "../workflows/extensions/integrations/index.ts"
import { planFingerprint } from "../workflows/extensions/integrations/publication/plan-announcement.ts"
import { PlanCommentValidator } from "../workflows/extensions/integrations/publication/plan-comment.ts"
import { planPublicationMarker } from "../workflows/extensions/integrations/publication/plan-publication.ts"
import { signPublication } from "../workflows/extensions/integrations/publication/signature.ts"
import { verifyMarkdownProjection } from "../workflows/extensions/integrations/publication/projection.ts"
import {
    trackerPublication,
    type TrackerPublicationInput,
} from "../workflows/extensions/integrations/publication/tracker-publication.ts"
import type { ProviderEvidence } from "../workflows/extensions/integrations/resource-ids/operations.ts"
import { workflowMcpCatalog } from "./mcp-catalog-fixture.ts"
import { githubReads } from "./workflow-issue-reads-fixture.ts"
import { acceptTaskList, kindLabels, umbrellaEpic } from "./workflow-phase-fixtures.ts"

const tools = workflowMcpCatalog("github")
const repository = { owner: "example", repo: "project" }
const request = "Keep the original request."
const source =
    "# Plan\n\n## Overview\n\nKeep the request and show the plan.\n\n### Plan highlights\n\n- One comment.\n\n## Implementation\n\nUpdate the plan.\n"
const token = "ab345678-1234-4567-8901-123456789abc"

// `standalone` is a Task with no parent Epic.
async function fixture(kind: "epic" | "task" | "standalone" = "standalone", adopted = false) {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), "tracker-publication-"))
    const git = (...args: string[]) => cp.execFileSync("git", args, { cwd: root, stdio: "pipe" })
    git("init", "-b", "main")
    git("config", "user.email", "test@example.com")
    git("config", "user.name", "Test")
    fs.writeFileSync(path.join(root, ".gitignore"), "/.piton/.local\n")
    git("add", ".gitignore")
    git("commit", "-m", "initial")
    writeProjectConfig(root, {
        branchFormat: "identifier-title",
        tracker: {
            provider: "github",
            mcpServer: "github",
            repository,
            project: { owner: "example", ownerType: "user", number: 1 },
            labels: kindLabels(),
            fields: {
                status: {
                    field: "Status",
                    values: {
                        backlog: "Backlog",
                        todo: "Todo",
                        inProgress: "In Progress",
                        inReview: "In Review",
                        done: "Done",
                        canceled: "Canceled",
                    },
                },
                phase: {
                    field: "Phase",
                    values: { planning: "Planning", execution: "Execution", selfReview: "Self-Review" },
                },
                priority: { scope: "project", field: "Priority", values: ["High"] },
            },
        },
        forge: { provider: "github", mcpServer: "github", repository },
    })
    prepareArtifactPersistence(root)
    // The registered GitHub server's token reaches the direct pin call.
    fs.writeFileSync(
        path.join(root, ".piton/mcp.json"),
        JSON.stringify({
            mcpServers: {
                github: {
                    url: "https://api.githubcopilot.com/mcp/",
                    headers: { Authorization: "Bearer ${PIN_TOKEN}" },
                },
            },
        }),
    )
    // A fake GitHub API: records each request and answers with `github.respond`.
    const github = {
        requests: [] as Array<{ method: string; url: string; authorization: string }>,
        respond: (): Response => Response.json({ id: 123, pin: { pinned_at: "2026-01-01T00:00:00Z" } }),
        env: { PIN_TOKEN: "secret" } as NodeJS.ProcessEnv,
    }
    const options = {
        projectTrusted: true,
        env: github.env,
        fetch: (async (url: string, init: RequestInit) => {
            const authorization = (init.headers as Record<string, string>).Authorization
            github.requests.push({ method: String(init.method), url, authorization })
            return github.respond()
        }) as unknown as typeof fetch,
    }
    const publish = (input: TrackerPublicationInput, catalog = tools) =>
        trackerPublication(root, input, catalog, options)
    // A new and an adopted issue initialize the same way; only the selected object differs.
    const object = (issueNumber: number) => ({
        issueNumber,
        issueUrl: `https://github.com/example/project/issues/${issueNumber}`,
        ...(adopted ? { projectItemId: 200 } : {}),
    })
    const common = { title: "Work", slug: "work", request, object: object(42) }
    const { object: _object, ...taskCommon } = common
    const parent =
        kind === "task"
            ? await initializeEntity(
                  { ...common, entity: "epic", title: "Parent", slug: "parent", object: object(41) },
                  { cwd: root },
              )
            : undefined
    if (parent) {
        const epicDirectory = path.join(root, parent.directory)
        const lines = await umbrellaEpic(root, epicDirectory)
        const plan = `# Parent\n\n## Overview\n\nParent.\n\n## Tasks\n\n${lines}\n### [#42] Work\n\n**Kind:** \`feature\`\n**Summary:** Work.\n`
        fs.writeFileSync(path.join(epicDirectory, "epic.md"), plan)
        await acceptTaskList(epicDirectory, plan)
    }
    const input =
        kind === "epic"
            ? { ...common, entity: kind }
            : kind === "standalone"
              ? { ...taskCommon, entity: "task" as const, kind: "feature" as const, reads: githubReads({ number: 42 }) }
              : {
                    ...taskCommon,
                    entity: kind,
                    kind: "feature" as const,
                    reads: githubReads({ number: 42, parent: 41 }),
                }
    const initialized = await initializeEntity(input, { cwd: root, tools })
    const directory = initialized.directory
    // Every Epic here publishes `source`, whose accepted Task list is empty.
    for (const epic of [kind === "epic" ? directory : parent?.directory])
        if (epic) await acceptTaskList(path.join(root, epic), source)
    const absolute = path.join(root, directory)
    // The entity as piton's daemon keeps it, composed as every tool reads it.
    const read = () => readEntityStatus(absolute)
    // Untyped, as tests poke at its tracker record's fields.
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    const saved = async (): Promise<any> => structuredClone(await read())
    const original = await saved()
    assert.deepEqual(original.tracker.planComment, { state: "unpublished" })
    /** Replaces the entity's status, as a tool's write would. */
    const write = async (status: EntityStatus) => writeEntityStatus(absolute, status)
    const prepare = (content = source, catalog = tools) =>
        publish({ action: "prepare", entityDir: directory, source: content }, catalog)
    const record = (evidence: ProviderEvidence) => publish({ action: "record", entityDir: directory, evidence })
    const recover = (pages: ProviderEvidence[]) => publish({ action: "recover", entityDir: directory, source, pages })
    const remote = (body: string, id = 123) => ({
        id,
        url: `https://api.github.com/repos/example/project/issues/comments/${id}`,
        html_url: `https://github.com/example/project/issues/42#issuecomment-${id}`,
        body,
    })
    const page = (response: unknown, page = 1, perPage = 100): ProviderEvidence => ({
        tool: "mcp__github__issue_read",
        arguments: { method: "get_comments", ...repository, issue_number: 42, page, perPage },
        response,
    })
    return {
        root,
        directory,
        absolute,
        write,
        original,
        parentDirectory: parent?.directory,
        read,
        saved,
        github,
        publish,
        prepare,
        record,
        recover,
        remote,
        page,
        dispose: () => fs.rmSync(root, { recursive: true, force: true }),
    }
}

function envelope(value: unknown, mode: "raw" | "text" | "structured") {
    return mode === "raw"
        ? value
        : mode === "text"
          ? { content: [{ type: "text", text: JSON.stringify(value) }] }
          : { content: [], structuredContent: value }
}

describe("managed GitHub plan comments", () => {
    it("defines strict comment publication states", async () => {
        for (const state of [
            { state: "unpublished" },
            { state: "pending", token },
            { state: "published", token, id: 1, url: "https://github.com/example/project/issues/42#issuecomment-1" },
        ])
            assert.equal(PlanCommentValidator.check(state), true)
        for (const state of [
            {},
            { state: "pending" },
            { state: "pending", token: "internal-id" },
            { state: "published", token, id: 1 },
            { state: "unpublished", token },
        ])
            assert.equal(PlanCommentValidator.check(state), false)
    })

    for (const mode of ["raw", "text", "structured"] as const)
        for (const shape of ["minimal", "full"] as const)
            it(`records ${shape} comment creation and updates the same comment (${mode})`, async () => {
                const f = await fixture()
                try {
                    const prepared = await f.prepare()
                    assert.ok(prepared.state === "mutation-needed")
                    assert.ok(typeof prepared.mutation.arguments.body === "string")
                    const full = f.remote(prepared.mutation.arguments.body)
                    const response = shape === "minimal" ? { id: "123", url: full.html_url } : full
                    await f.record({ ...prepared.mutation, response: envelope(response, mode) })
                    assert.deepEqual((await f.saved()).tracker.planComment, {
                        state: "published",
                        token: (await f.saved()).tracker.planComment.token,
                        id: 123,
                        url: full.html_url,
                    })
                    f.read()
                    const revised = source.replace("Update the plan.", "Updated scope.")
                    assert.equal((await f.prepare(revised)).state, "reads-required")
                    const updated = await f.publish({
                        action: "prepareUpdate",
                        entityDir: f.directory,
                        source: revised,
                        reads: [f.page([full])],
                        announcement: { summary: "Scope changed." },
                    })
                    assert.ok(updated.state === "mutation-needed")
                    assert.equal(updated.mutation.tool, "mcp__github__update_issue_comment")
                    assert.equal(updated.mutation.arguments.comment_id, 123)
                } finally {
                    f.dispose()
                }
            })

    it("preserves pending publication for invalid minimal and full creation evidence", async () => {
        const f = await fixture()
        try {
            const prepared = await f.prepare()
            assert.ok(prepared.state === "mutation-needed")
            const before = await f.saved()
            const url = "https://github.com/example/project/issues/42#issuecomment-123"
            const minimal = { id: "123", url }
            for (const response of [
                ...[
                    undefined,
                    null,
                    0,
                    -1,
                    1.5,
                    "",
                    " 123",
                    "1e2",
                    "123.5",
                    Number.MAX_SAFE_INTEGER + 1,
                    "9007199254740993",
                ].map((id) => ({ ...minimal, id })),
                { id: "123" },
                { ...minimal, url: "https://github.com/example/project/issues/43#issuecomment-123" },
                { ...minimal, url: "https://github.com/example/project/issues/42#issuecomment-124" },
                { ...minimal, url: "https://github.com/other/project/issues/42#issuecomment-123" },
                { ...minimal, url: "https://api.github.com/repos/example/project/issues/comments/123" },
                { ...minimal, html_url: null },
                { ...minimal, html_url: "https://github.com/example/project/issues/43#issuecomment-123" },
                { isError: true, content: [], structuredContent: minimal },
            ]) {
                await assert.rejects(f.record({ ...prepared.mutation, response }))
                assert.deepEqual(await f.saved(), before)
            }
            for (const invalid of [
                { ...prepared.mutation, tool: "mcp__other__add_issue_comment" },
                ...Object.entries({ owner: "other", repo: "other", issue_number: 43, body: "No marker" }).map(
                    ([key, value]) => ({
                        ...prepared.mutation,
                        arguments: { ...prepared.mutation.arguments, [key]: value },
                    }),
                ),
            ]) {
                await assert.rejects(f.record({ ...invalid, response: minimal }))
                assert.deepEqual(await f.saved(), before)
            }
            assert.equal((await f.prepare()).state, "recovery-required")
        } finally {
            f.dispose()
        }
    })

    it("re-issues the same create when a complete read finds the pending comment was never posted", async () => {
        const f = await fixture()
        try {
            const prepared = await f.prepare()
            assert.ok(prepared.state === "mutation-needed")
            const pending = (await f.saved()).tracker.planComment
            assert.equal(pending.state, "pending")
            // A repeated prepare is the designed safeguard: it says so and returns the exact reads.
            const repeated = await f.prepare()
            assert.ok(repeated.state === "recovery-required")
            assert.match(repeated.safeguard, /Intended safeguard/)
            assert.deepEqual(repeated.lookups[0].arguments, f.page([], 1).arguments)
            // A read made differently points at those reads.
            const unpaged = f.page([], 1)
            delete (unpaged.arguments as { perPage?: number }).perPage
            await assert.rejects(f.recover([unpaged]), /run the returned lookups as given/)
            // GitHub serves page 1 when `page` is left out, so only a later page must name its number.
            const first = f.page([f.remote("Discussion", 1)], 1, 1)
            delete (first.arguments as { page?: number }).page
            const later = f.page([], 2, 1)
            delete (later.arguments as { page?: number }).page
            await assert.rejects(f.recover([first, later]), /argument page must be 2, got nothing/)
            const defaulted = await f.recover([first, f.page([], 2, 1)])
            assert.ok(defaulted.state === "mutation-needed")
            assert.deepEqual(defaulted.mutation, prepared.mutation)

            const reissued = await f.recover([f.page([f.remote("Discussion", 1)], 1, 1), f.page([], 2, 1)])
            assert.ok(reissued.state === "mutation-needed")
            assert.deepEqual(reissued.mutation, prepared.mutation)
            assert.deepEqual((await f.saved()).tracker.planComment, pending)

            const body = reissued.mutation.arguments.body as string
            assert.equal((await f.record({ ...reissued.mutation, response: f.remote(body) })).state, "published")
            assert.deepEqual((await f.saved()).tracker.planComment, {
                state: "published",
                token: pending.token,
                id: 123,
                url: "https://github.com/example/project/issues/42#issuecomment-123",
            })
        } finally {
            f.dispose()
        }
    })

    it("pins the plan comment on its first publication only, with the registered token", async () => {
        const f = await fixture()
        try {
            const prepared = await f.prepare()
            assert.ok(prepared.state === "mutation-needed" && typeof prepared.mutation.arguments.body === "string")
            assert.deepEqual(f.github.requests, [])
            const body = prepared.mutation.arguments.body
            const recorded = await f.record({ ...prepared.mutation, response: f.remote(body) })
            assert.deepEqual(recorded, {
                state: "published",
                id: 123,
                url: "https://github.com/example/project/issues/42#issuecomment-123",
                pin: { state: "pinned" },
            })
            assert.deepEqual(f.github.requests, [
                {
                    method: "PUT",
                    url: "https://api.github.com/repos/example/project/issues/comments/123/pin",
                    authorization: "Bearer secret",
                },
            ])
            // Updates, their notes, and recovery of the published plan keep the pin without calling GitHub.
            const revised = source.replace("Update the plan.", "Revised.")
            const updated = await f.publish({
                action: "prepareUpdate",
                entityDir: f.directory,
                source: revised,
                reads: [f.page([f.remote(body)])],
                announcement: { summary: "Revised." },
            })
            assert.ok(updated.state === "mutation-needed" && typeof updated.mutation.arguments.body === "string")
            const note = await f.record({ ...updated.mutation, response: f.remote(updated.mutation.arguments.body) })
            assert.ok(note.state === "mutation-needed" && typeof note.mutation.arguments.body === "string")
            assert.equal("pin" in note, false)
            const announced = await f.record({
                ...note.mutation,
                response: f.remote(note.mutation.arguments.body, 124),
            })
            assert.deepEqual(announced, { state: "announced" })
            const found = await f.recover([f.page([f.remote(updated.mutation.arguments.body)])])
            assert.equal(found.state, "identified")
            assert.equal("pin" in found, false)
            assert.equal(f.github.requests.length, 1)
        } finally {
            f.dispose()
        }
    })

    it("pins a pending plan comment that recovery identifies", async () => {
        const f = await fixture()
        try {
            const prepared = await f.prepare()
            assert.ok(prepared.state === "mutation-needed" && typeof prepared.mutation.arguments.body === "string")
            const found = await f.recover([f.page([f.remote(prepared.mutation.arguments.body, 77)])])
            assert.ok(found.state === "identified")
            assert.equal(found.id, 77)
            assert.deepEqual("pin" in found && found.pin, { state: "pinned" })
            assert.deepEqual(
                f.github.requests.map((request) => request.url),
                ["https://api.github.com/repos/example/project/issues/comments/77/pin"],
            )
        } finally {
            f.dispose()
        }
    })

    for (const [name, failure, reason] of [
        [
            "a missing token",
            (f: Awaited<ReturnType<typeof fixture>>) => delete f.github.env.PIN_TOKEN,
            /PIN_TOKEN is not set/,
        ],
        [
            "a network error",
            (f: Awaited<ReturnType<typeof fixture>>) => {
                f.github.respond = () => {
                    throw new TypeError("fetch failed")
                }
            },
            /^network request failed \(TypeError\)$/,
        ],
        [
            "a GitHub refusal",
            (f: Awaited<ReturnType<typeof fixture>>) => {
                f.github.respond = () => Response.json({ message: "Must have admin rights" }, { status: 403 })
            },
            /^HTTP 403: Must have admin rights$/,
        ],
    ] as const)
        it(`keeps the publication and reports a failed pin on ${name}`, async () => {
            const f = await fixture()
            try {
                failure(f)
                const prepared = await f.prepare()
                assert.ok(prepared.state === "mutation-needed" && typeof prepared.mutation.arguments.body === "string")
                const recorded = await f.record({
                    ...prepared.mutation,
                    response: f.remote(prepared.mutation.arguments.body),
                })
                assert.ok(recorded.state === "published" && "pin" in recorded)
                assert.equal(recorded.pin.state, "failed")
                assert.match(recorded.pin.state === "failed" ? recorded.pin.reason : "", reason)
                assert.doesNotMatch(JSON.stringify(recorded), /secret/)
                assert.equal((await f.saved()).tracker.planComment.state, "published")
            } finally {
                f.dispose()
            }
        })

    for (const kind of ["epic", "task", "standalone"] as const)
        for (const adopted of [false, true])
            it(`uses one comment for ${kind}/${adopted ? "adopted" : "new"}`, async () => {
                const f = await fixture(kind, adopted)
                try {
                    const brief = fs.readFileSync(path.join(f.root, f.directory, "brief.md"), "utf8")
                    const prepared = await f.prepare()
                    assert.ok(prepared.state === "mutation-needed")
                    assert.ok(typeof prepared.mutation.arguments.body === "string")
                    assert.equal(prepared.mutation.tool, "mcp__github__add_issue_comment")
                    assert.ok("issue_number" in prepared.mutation.arguments)
                    assert.equal(prepared.mutation.arguments.issue_number, 42)
                    const pending = (await f.saved()).tracker.planComment
                    assert.equal(pending.state, "pending")
                    assert.ok(prepared.mutation.arguments.body.endsWith(planPublicationMarker(pending.token)))
                    assert.doesNotMatch(prepared.mutation.arguments.body, /(?:TASK|EPIC)-|\.piton\//)
                    assert.match(
                        prepared.mutation.arguments.body,
                        /^# Plan\n\nKeep the request and show the plan\.\n\n## Highlights\n\n- One comment\.\n\n<details>\n<summary>Full plan<\/summary>/,
                    )
                    assert.equal("title" in prepared.mutation.arguments, false)
                    await f.record({
                        tool: prepared.mutation.tool,
                        arguments: prepared.mutation.arguments,
                        response: f.remote(prepared.mutation.arguments.body),
                    })
                    const identity = (await f.saved()).tracker.planComment
                    assert.equal(identity.state, "published")
                    const revised = source.replace("Update the plan.", "Updated scope.")
                    // Every published plan reads its current version first, to announce the change.
                    assert.equal((await f.prepare(revised)).state, "reads-required")
                    const updated = await f.publish({
                        action: "prepareUpdate",
                        entityDir: f.directory,
                        source: revised,
                        reads: [f.page([f.remote(prepared.mutation.arguments.body)])],
                        announcement: { summary: "Scope changed." },
                    })
                    assert.ok(updated.state === "mutation-needed" && "announcement" in updated)
                    assert.match(updated.announcement as string, /^\*\*Plan updated\*\*\n\nScope changed\./)
                    assert.ok(typeof updated.mutation.arguments.body === "string")
                    assert.equal(updated.mutation.tool, "mcp__github__update_issue_comment")
                    assert.ok("comment_id" in updated.mutation.arguments)
                    assert.equal(updated.mutation.arguments.comment_id, 123)
                    assert.match(updated.mutation.arguments.body, /^# Plan\n[\s\S]*\n## Highlights\n/)
                    assert.match(updated.mutation.arguments.body, /Updated scope/)
                    assert.ok(updated.mutation.arguments.body.endsWith(planPublicationMarker(identity.token)))
                    assert.deepEqual((await f.saved()).tracker.planComment, identity)
                    assert.equal(fs.readFileSync(path.join(f.root, f.directory, "brief.md"), "utf8"), brief)
                    const context = await buildIntegrationContext(
                        { cwd: f.root } as ExtensionContext,
                        { operation: "artifactProjection", entityDir: f.directory },
                        tools,
                    )
                    assert.equal(context.state, "enabled")
                    assert.ok("planComment" in context.publication)
                    // The reply links the published plan, never the token code matches on.
                    assert.deepEqual(context.publication.planComment, { state: "published", url: identity.url })
                    // The daemon keeps the published plan's page.
                    assert.equal(fakeDaemon.source(f.root).entity(f.absolute)?.plan, identity.url)
                    await f.read()
                } finally {
                    f.dispose()
                }
            })

    it("publishes a synchronized parent Epic update and announces it from the Task", async () => {
        const f = await fixture("task")
        try {
            assert.ok(f.parentDirectory)
            const epicDir = f.parentDirectory
            // eslint-disable-next-line @typescript-eslint/no-explicit-any
            const parentSaved = async (): Promise<any> => readEntityStatus(path.join(f.root, epicDir))
            assert.equal((await parentSaved()).tracker.external.issueNumber, 41)
            const childBefore = await f.saved()
            const run = (input: Record<string, unknown>) =>
                f.publish({ entityDir: epicDir, ...input } as TrackerPublicationInput)
            const prepared = await run({ action: "prepare", source })
            assert.ok(prepared.state === "mutation-needed")
            assert.ok(typeof prepared.mutation.arguments.body === "string")
            assert.equal(prepared.mutation.arguments.issue_number, 41)
            const planUrl = "https://github.com/example/project/issues/41#issuecomment-555"
            await run({
                action: "record",
                evidence: { ...prepared.mutation, response: { id: 555, html_url: planUrl } },
            })
            const comments = (bodies: Record<string, unknown>[]): ProviderEvidence => ({
                tool: "mcp__github__issue_read",
                arguments: { method: "get_comments", ...repository, issue_number: 41, page: 1, perPage: 100 },
                response: bodies,
            })
            const planComment = { id: 555, html_url: planUrl, body: prepared.mutation.arguments.body }
            const revised = source.replace("Update the plan.", "Update the plan per workspace.")

            const reads = await run({ action: "prepare", source: revised })
            assert.ok(reads.state === "reads-required")
            assert.equal(reads.lookups[0].arguments.issue_number, 41)
            await assert.rejects(
                run({ action: "prepareUpdate", source: revised, reads: [comments([planComment])] }),
                /announcement/,
            )
            const announcement = {
                origin: { kind: "task", entityDir: f.directory },
                summary: "- Limits per workspace.",
            }
            const updated = await run({
                action: "prepareUpdate",
                source: revised,
                reads: [comments([planComment])],
                announcement,
            })
            assert.ok(updated.state === "mutation-needed" && "announcement" in updated)
            assert.equal(updated.mutation.tool, "mcp__github__update_issue_comment")
            assert.equal(updated.mutation.arguments.comment_id, 555)
            const body = updated.announcement as string
            assert.match(body, /from Task #42/)
            assert.match(body, /- Limits per workspace\./)
            assert.ok(body.includes("[View the updated plan](#issuecomment-555)"))
            assert.ok(!body.includes(planUrl))
            assert.match(body, /<details>\n<summary>Plan diff<\/summary>\n\n```diff\n@@ /)
            assert.match(body, /\n-Update the plan\.\n\+Update the plan per workspace\.\n/)
            assert.doesNotMatch(body, /^[-+]# /m)
            assert.equal((await parentSaved()).tracker.planAnnouncement.state, "plan-update")

            // A Task outside this Epic can't be the origin.
            await assert.rejects(
                run({
                    action: "prepareUpdate",
                    source: revised,
                    reads: [comments([planComment])],
                    announcement: { ...announcement, origin: { kind: "task", entityDir: epicDir } },
                }),
                /one of this Epic's Tasks/,
            )

            const announce = await run({
                action: "record",
                evidence: { ...updated.mutation, response: { id: 555, html_url: planUrl } },
            })
            assert.ok(announce.state === "mutation-needed")
            assert.equal(announce.mutation.tool, "mcp__github__add_issue_comment")
            assert.deepEqual(announce.mutation.arguments, { ...repository, issue_number: 41, body })
            assert.equal((await parentSaved()).tracker.planAnnouncement.state, "announcing")

            // Nothing else publishes until the announcement is confirmed.
            const blocked = await run({ action: "prepare", source: revised })
            assert.equal(blocked.state, "recovery-required")
            const absent = await run({ action: "recover", source: revised, pages: [comments([planComment])] })
            assert.ok(absent.state === "mutation-needed")
            assert.deepEqual(absent.mutation, announce.mutation)
            const posted = { id: 777, html_url: "https://github.com/example/project/issues/41#issuecomment-777", body }
            assert.equal(
                (await run({ action: "recover", source: revised, pages: [comments([planComment, posted])] })).state,
                "announced",
            )
            assert.equal("planAnnouncement" in (await parentSaved()).tracker, false)
            assert.deepEqual(await f.saved(), childBefore)
        } finally {
            f.dispose()
        }
    })

    it("rejects a standalone Task plan update without an announcement or with a Task origin", async () => {
        const f = await fixture("standalone")
        try {
            const prepared = await f.prepare()
            assert.ok(prepared.state === "mutation-needed" && typeof prepared.mutation.arguments.body === "string")
            await f.record({ ...prepared.mutation, response: f.remote(prepared.mutation.arguments.body) })
            const revised = source.replace("Update the plan.", "Revised.")
            const update = (announcement?: Record<string, unknown>) =>
                f.publish({
                    action: "prepareUpdate",
                    entityDir: f.directory,
                    source: revised,
                    reads: [f.page([f.remote(prepared.mutation.arguments.body as string)])],
                    ...(announcement ? { announcement } : {}),
                } as TrackerPublicationInput)
            await assert.rejects(update(), /source changed: pass announcement\.summary/)
            await assert.rejects(
                update({ origin: { kind: "task", entityDir: f.directory }, summary: "Revised." }),
                /Task plan update has no Task origin/,
            )
            assert.equal("planAnnouncement" in (await f.saved()).tracker, false)
        } finally {
            f.dispose()
        }
    })

    it("shows a Task's finished parts in its plan, updating them without a note", async () => {
        const f = await fixture("standalone")
        try {
            const prepared = await f.prepare()
            assert.ok(prepared.state === "mutation-needed" && typeof prepared.mutation.arguments.body === "string")
            await f.record({ ...prepared.mutation, response: f.remote(prepared.mutation.arguments.body) })
            let published = prepared.mutation.arguments.body
            assert.doesNotMatch(published, /## Parts/)
            // A finished part, as recording it leaves the Task: its PR is the Task's part 1.
            const metadata = await f.saved()
            await f.write({
                ...metadata,
                parts: { shipped: [], current: { state: "working", branch: metadata.branch.name } },
            })
            const pull = { number: 7, url: "https://github.com/example/project/pull/7" }
            await relations(f.root).pullRequestRecorded({
                directory: f.absolute,
                repository: "example/project",
                ...pull,
                head: metadata.branch.name,
                target: metadata.branch.target,
                part: { title: "First part" },
            })
            await f.write({
                ...(await f.saved()),
                parts: {
                    shipped: [
                        { branch: metadata.branch.name, title: "First part", pullRequest: pull, outcome: "merged" },
                    ],
                    current: { state: "between" },
                },
            })
            const update = (body: string, content = source, announcement?: { summary: string }) =>
                f.publish({
                    action: "prepareUpdate",
                    entityDir: f.directory,
                    source: content,
                    reads: [f.page([f.remote(body)])],
                    ...(announcement ? { announcement } : {}),
                })

            // Only the parts changed: the update needs no note and records nothing.
            const parts = await update(published)
            assert.equal(parts.state, "parts-update")
            assert.ok(parts.state === "parts-update")
            published = String(parts.mutation.arguments.body)
            assert.match(
                published,
                /## Parts\n\n- \[#7\]\(https:\/\/github\.com\/example\/project\/pull\/7\) merged: First part\n\n<details>/,
            )
            assert.equal("planAnnouncement" in (await f.saved()).tracker, false)
            assert.equal((await update(published)).state, "unchanged")

            // A plan change keeps the parts and announces a diff without them.
            const revised = await update(published, source.replace("Update the plan.", "Revised."), {
                summary: "Revised.",
            })
            assert.ok(revised.state === "mutation-needed" && "announcement" in revised)
            assert.match(String(revised.mutation.arguments.body), /## Parts\n\n- \[#7\]/)
            assert.match(String(revised.announcement), /\+Revised\./)
            assert.doesNotMatch(String(revised.announcement), /First part/)
        } finally {
            f.dispose()
        }
    })

    it("refuses to publish an Epic plan whose Task list isn't the accepted one", async () => {
        const f = await fixture("epic")
        try {
            const withTask = `${source}\n## Tasks\n\n### Parser\n\n**Kind:** \`feature\`\n**Summary:** Parse.\n\nParse it.\n`
            await assert.rejects(f.prepare(withTask), /differs from the accepted one[\s\S]*Task 1: added "Parser"/)
            assert.deepEqual((await f.saved()).tracker.planComment, { state: "unpublished" })
            await acceptTaskList(path.join(f.root, f.directory), withTask)
            assert.equal((await f.prepare(withTask)).state, "mutation-needed")
        } finally {
            f.dispose()
        }
    })

    it("rejects a saved presented or accepted summary in the tracker record", async () => {
        const f = await fixture("standalone")
        try {
            for (const state of ["presented", "accepted"]) {
                const planAnnouncement = { state, summary: "Early.", after: planFingerprint(source) }
                const saved = await f.saved()
                await assert.rejects(
                    () => f.write({ ...saved, tracker: { ...saved.tracker, planAnnouncement } }),
                    /invalid entity/,
                )
            }
        } finally {
            f.dispose()
        }
    })

    for (const kind of ["epic", "standalone"] as const)
        it(`finishes a ${kind} announcement when the plan update landed without being recorded`, async () => {
            const f = await fixture(kind)
            try {
                const run = (input: Record<string, unknown>) =>
                    f.publish({ entityDir: f.directory, ...input } as TrackerPublicationInput)
                const prepared = await f.prepare()
                assert.ok(prepared.state === "mutation-needed" && typeof prepared.mutation.arguments.body === "string")
                await f.record({ ...prepared.mutation, response: f.remote(prepared.mutation.arguments.body) })
                const revised = source.replace("Update the plan.", "Revised.")
                const announcement = { summary: "Revised." }
                const updated = await run({
                    action: "prepareUpdate",
                    source: revised,
                    reads: [f.page([f.remote(prepared.mutation.arguments.body)])],
                    announcement,
                })
                assert.ok(updated.state === "mutation-needed" && typeof updated.mutation.arguments.body === "string")
                assert.match(updated.announcement as string, /^\*\*Plan updated\*\*\n\nRevised\./)
                // The update's outcome was uncertain; the published plan shows it landed.
                const resumed = await run({
                    action: "prepareUpdate",
                    source: revised,
                    reads: [f.page([f.remote(updated.mutation.arguments.body)])],
                    announcement,
                })
                assert.ok(resumed.state === "mutation-needed")
                assert.equal(resumed.mutation.tool, "mcp__github__add_issue_comment")
                assert.equal(resumed.mutation.arguments.body, updated.announcement)
                await assert.rejects(
                    f.record({
                        ...resumed.mutation,
                        arguments: { ...resumed.mutation.arguments, body: "other" },
                        response: { id: 900 },
                    }),
                    /marker/,
                )
                const done = await f.record({
                    ...resumed.mutation,
                    response: { id: "900", url: "https://github.com/example/project/issues/42#issuecomment-900" },
                })
                assert.equal(done.state, "announced")
                assert.equal("planAnnouncement" in (await f.saved()).tracker, false)
            } finally {
                f.dispose()
            }
        })

    it("resolves availability and validates source before saving a creation attempt", async () => {
        const f = await fixture()
        try {
            await assert.rejects(f.prepare(source, new Map()), /unavailable/)
            await assert.rejects(f.prepare("No overview"), /Overview/)
            assert.deepEqual((await f.saved()).tracker.planComment, { state: "unpublished" })
            // Two prepares at once: one saves the pending creation, the other's write is refused, never a second create.
            const results = await Promise.allSettled([f.prepare(), f.prepare()])
            const created = results.filter((r) => r.status === "fulfilled" && r.value.state === "mutation-needed")
            const refused = results.filter((r) => r.status === "rejected" && /stale_state/.test(String(r.reason)))
            assert.equal(created.length, 1)
            assert.equal(refused.length, 1)
            // Asked again, the pending creation asks for recovery.
            assert.equal((await f.prepare()).state, "recovery-required")
        } finally {
            f.dispose()
        }
    })

    for (const mode of ["raw", "text", "structured"] as const)
        it(`recovers interrupted creation on later pages (${mode}) and reads uncertain updates`, async () => {
            const f = await fixture()
            try {
                const prepared = await f.prepare()
                assert.ok(prepared.state === "mutation-needed")
                assert.ok(typeof prepared.mutation.arguments.body === "string")
                const signed = signPublication(prepared.mutation.arguments.body, "github", {
                    harness: "Pi",
                    provider: "test",
                    modelId: "model",
                })
                assert.equal((await f.prepare()).state, "recovery-required")
                const pages = [
                    f.page(envelope([f.remote("Discussion", 1)], mode), 1, 1),
                    f.page(envelope([f.remote(signed)], mode), 2, 1),
                    f.page(envelope([], mode), 3, 1),
                ]
                assert.equal((await f.recover(pages)).state, "identified")
                const identity = (await f.saved()).tracker.planComment
                assert.equal(identity.id, 123)
                const readback = await f.recover(pages)
                assert.ok("body" in readback)
                assert.equal(verifyMarkdownProjection(signed, readback.body as string).verified, true)
                assert.deepEqual((await f.saved()).tracker.planComment, identity)
                const absent = await f.recover([f.page([])])
                assert.equal(absent.state, "blocked")
                const conflict = await f.recover([f.page([f.remote(signed, 456)])])
                assert.equal(conflict.state, "blocked")
                assert.deepEqual((await f.saved()).tracker.planComment, identity)
            } finally {
                f.dispose()
            }
        })

    it("preserves pending state for duplicate, incomplete, errored and wrong-scope evidence", async () => {
        const f = await fixture()
        try {
            const prepared = await f.prepare()
            assert.ok(prepared.state === "mutation-needed")
            assert.ok(typeof prepared.mutation.arguments.body === "string")
            const body = prepared.mutation.arguments.body
            const before = await f.saved()
            assert.equal((await f.recover([f.page([f.remote(body), f.remote(body, 124)])])).state, "blocked")
            for (const pages of [
                [f.page([f.remote(body)], 1, 1)],
                [f.page([], 2)],
                [{ ...f.page([]), tool: "mcp__other__issue_read" }],
                [{ ...f.page([]), arguments: { ...f.page([]).arguments, issue_number: 43 } }],
                [{ ...f.page([]), arguments: { ...f.page([]).arguments, repo: "other" } }],
                [f.page({ isError: true, content: [], structuredContent: [f.remote(body)] })],
                [f.page({ content: [{ type: "text", text: "Access denied" }] })],
                [f.page([f.remote(body)], 1), f.page([], 2)],
            ])
                await assert.rejects(f.recover(pages))
            const evidence = {
                tool: prepared.mutation.tool,
                arguments: prepared.mutation.arguments,
                response: f.remote(body),
            }
            for (const invalid of [
                { ...evidence, tool: "mcp__other__add_issue_comment" },
                { ...evidence, arguments: { ...evidence.arguments, body: "Not the pending plan" } },
                { ...evidence, arguments: { ...evidence.arguments, owner: "other" } },
                {
                    ...evidence,
                    response: { id: 123, html_url: "https://github.com/example/project/issues/43#issuecomment-123" },
                },
                {
                    ...evidence,
                    response: { id: 123, html_url: "https://github.com/example/project/issues/42#issuecomment-124" },
                },
            ])
                await assert.rejects(f.record(invalid))
            assert.deepEqual(await f.saved(), before)
            assert.equal((await f.prepare()).state, "recovery-required")
        } finally {
            f.dispose()
        }
    })
})
