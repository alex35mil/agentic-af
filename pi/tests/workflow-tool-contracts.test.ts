import "./host-runtime.ts"
import { writePermissions, writeProjectConfig } from "./config-fixture.ts"

import assert from "node:assert/strict"
import * as cp from "node:child_process"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"
import { createInitialSystemMessage, getCurrentTools, type Model, type TranscriptContext } from "@earendil-works/pi-ai"
import { stream as streamCompletions } from "@earendil-works/pi-ai/api/openai-completions"
import { Type } from "typebox"
import { createInMemoryTransportPair } from "@earendil-works/pi-mcp/testing"
import { registerNativeMcp } from "../extensions/mcp/index.ts"
import generalReview from "../extensions/review/index.ts"

import { EntityInitializationSchema } from "../workflows/extensions/init/entity.ts"
import { IntegrationContextSchema } from "../workflows/extensions/integrations/index.ts"
import { ReviewRequestSchema } from "../workflows/extensions/review/index.ts"
import { LinearPhaseInputValidator, linearPhaseFacts } from "../workflows/extensions/integrations/phase.ts"
import { GitHubPhaseInputValidator } from "../workflows/extensions/integrations/tracker/github/phase-evidence.ts"
import { claudeCodeSchema } from "./claude-code-schema-fixture.ts"
import { githubPhaseReads } from "./workflow-phase-fixtures.ts"
import { githubReads } from "./workflow-issue-reads-fixture.ts"
import {
    codingFactories,
    expectedWorkflowTools,
    registeredWorkflowTools,
    workflowFactories,
} from "./workflow-tools-fixture.ts"
import { answer, call, nativeSessionFixture } from "./native-session-fixture.ts"

const json = (value: unknown) => JSON.parse(JSON.stringify(value))
// An in-memory MCP server offering read-only tools that answer every call with "<server>-ok".
function memoryMcp(name: string, tools: string[]) {
    return (pi: Parameters<typeof registerNativeMcp>[0]) =>
        registerNativeMcp(pi, {
            createTransport() {
                const { client, server } = createInMemoryTransportPair()
                server.onMessage((message) => {
                    if (!("id" in message) || !("method" in message)) return
                    const result =
                        message.method === "initialize"
                            ? {
                                  protocolVersion: "2025-11-25",
                                  capabilities: { tools: {} },
                                  serverInfo: { name, version: "1" },
                              }
                            : message.method === "tools/list"
                              ? {
                                    tools: tools.map((tool) => ({
                                        name: tool,
                                        inputSchema: { type: "object", properties: {} },
                                        annotations: { readOnlyHint: true },
                                    })),
                                }
                              : { content: [{ type: "text", text: `${name}-ok` }] }
                    void server.send({ jsonrpc: "2.0", id: message.id, result })
                })
                void server.start()
                return client
            },
        })
}
/**
 * The most a session's default tool declarations may take, in estimated tokens (characters / 4). Raised from 2500 for
 * the listed workflow step tools (start_task, publish_plan, set_activity, submit_task, ship_task): declaring them in the
 * codemode description saves the schema lookup each would otherwise cost on every Task (about 15 per Task measured).
 * Raised from 3000 to 3300 for review_task (about 300 tokens after trimming its descriptions): every Task runs two to
 * four review rounds, and real Tasks still looked it up each time (#605).
 */
const DEFAULT_DECLARATIONS_TOKENS = 3300

function measurement(context: TranscriptContext) {
    const tools = getCurrentTools(context.messages)
    const serialized = JSON.stringify(
        tools.map(({ name, description, parameters }) => ({ name, description, parameters })),
    )
    return {
        count: tools.length,
        bytes: Buffer.byteLength(serialized),
        tokens: Math.ceil(serialized.length / 4),
        tools,
    }
}
function git(root: string, ...args: string[]) {
    return cp.execFileSync("git", args, { cwd: root, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim()
}

describe("workflow model-facing contracts", () => {
    it("registers exactly the reviewed operation inventory, with native object contracts, deferred but for start_task", () => {
        const tools = registeredWorkflowTools()
        assert.deepEqual(tools.map((t) => t.name).sort(), [...expectedWorkflowTools].sort())
        assert.equal(new Set(tools.map((t) => t.name)).size, tools.length)
        for (const tool of tools) {
            assert.match(tool.name, /^[A-Za-z0-9_-]{1,50}$/)
            assert.ok(Type.IsObject(tool.parameters), tool.name)
            assert.ok(!("anyOf" in tool.parameters), tool.name)
            assert.ok(!("oneOf" in tool.parameters), tool.name)
            assert.ok(!("allOf" in tool.parameters), tool.name)
            const checkChoices = (value: unknown, location: string): void => {
                if (!value || typeof value !== "object") return
                assert.notEqual(
                    typeof (value as Record<string, unknown>).const,
                    "string",
                    `${location} must use a string enum`,
                )
                for (const [key, child] of Object.entries(value)) checkChoices(child, `${location}.${key}`)
            }
            checkChoices(json(tool.parameters), tool.name)
            // The step tools are listed in the codemode description; every other operation stays deferred.
            const listed = [
                "start_task",
                "start_epic",
                "process_plan_tasks",
                "start_pr_review",
                "publish_plan",
                "set_activity",
                "review_task",
                "submit_task",
                "ship_task",
            ]
            assert.equal(tool.exposure, listed.includes(tool.name) ? "codemode" : "deferred", tool.name)
            assert.match(tool.namespace!.name, /^workflows_/)
            assert.deepEqual(
                claudeCodeSchema(json(tool.parameters)),
                json(tool.parameters),
                `${tool.name} must retain all schema information`,
            )
        }
    })

    it("keeps the discovery guide and skill grants aligned with the exact public inventory", () => {
        const names = new Set<string>(expectedWorkflowTools)
        const guide = fs.readFileSync("workflows/references/tools.md", "utf8")
        for (const name of names) assert.ok(guide.includes(`\`${name}\``), `discovery guide must name ${name}`)
        for (const skill of ["epic", "task", "pr", "project-setup", "backlog", "todo"]) {
            const source = fs.readFileSync(`workflows/skills/${skill}/SKILL.md`, "utf8")
            const frontmatter = source.split("---")[1]
            for (const [, name] of frontmatter.matchAll(/^ +-[ ]+"([^"]+)"$/gm)) {
                if (/^(read|write|edit)\(/.test(name)) continue
                assert.ok(names.has(name), `${skill} grants unknown workflow tool ${name}`)
            }
        }
    })

    it("reproduces the old empty-root failure without preserving a public dispatch alias", () => {
        for (const schema of [EntityInitializationSchema, IntegrationContextSchema, ReviewRequestSchema])
            assert.deepEqual(claudeCodeSchema(json(schema)), { type: "object", properties: {} })
        for (const old of [
            "init",
            "integration_context",
            "resource_ids",
            "tracker_publication",
            "set_workflow_phase",
            "confirm_tracker_initialization",
            "provision_github_project",
            "incoming_pull_request_checkout",
            "prepare_plan_presentation",
            "prepare_gig_plan_presentation",
            "prepare_gig_completion_presentation",
        ])
            assert.ok(!registeredWorkflowTools().some((t) => t.name === old), old)
        // `review` is the general review extension's entity-free tool, outside the workflow namespace: no entity selector.
        assert.ok(!registeredWorkflowTools().some((t) => t.name === "review"))
        const tools: { name: string; parameters: unknown; exposure?: string; namespace?: unknown }[] = []
        generalReview({ registerTool: (t: (typeof tools)[number]) => tools.push(t) } as never)
        const [review] = tools
        assert.equal(review.name, "review")
        assert.equal(review.exposure, undefined)
        assert.equal(review.namespace, undefined)
        assert.ok(Type.IsObject(review.parameters))
        assert.deepEqual(Object.keys(review.parameters.properties).sort(), [
            "context",
            "instructions",
            "model",
            "target",
        ])
    })

    it("retains nested configuration alternatives instead of multiplying configuration tools", () => {
        const tools = registeredWorkflowTools()
        const setup = tools.find((t) => t.name === "preview_github_project_setup")!.parameters
        assert.ok(Type.IsObject(setup))
        const specification = setup.properties.specification
        assert.ok(Type.IsObject(specification))
        assert.ok("anyOf" in specification.properties.project)
        assert.deepEqual(claudeCodeSchema(json(setup)), json(setup))
        const selection = tools.find((t) => t.name === "select_pull_request_resource")!.parameters
        assert.ok(Type.IsObject(selection))
        assert.deepEqual(Object.keys(selection.properties).sort(), ["entityDir", "evidence"])
        // The resource kind comes from the evidence; GitHub Phase lifecycle comes from the item read.
        const inputs = (name: string) => {
            const parameters = tools.find((t) => t.name === name)!.parameters
            assert.ok(Type.IsObject(parameters))
            return Object.keys(parameters.properties).sort()
        }
        for (const name of ["record_resource_ids", "invalidate_resource_ids"])
            assert.deepEqual(inputs(name), ["entityDir", "evidence"], name)
        assert.deepEqual(inputs("resolve_resource_ids"), ["entityDir", "resource"])
        assert.deepEqual(inputs("prepare_github_phase_mutation"), ["entityDir", "native", "phase"])
        assert.deepEqual(inputs("prepare_linear_phase_mutation"), ["entityDir", "lifecycle", "native", "phase"])
        const mcp = tools.find((t) => t.name === "configure_mcp")!.parameters
        assert.ok(Type.IsObject(mcp))
        assert.ok("anyOf" in json(mcp).properties.registrations.items)
    })

    it("rejects an input a publication tool doesn't take at that tool, naming only its own inputs", async () => {
        const tools = registeredWorkflowTools()
        const record = tools.find((t) => t.name === "record_tracker_publication")!
        await assert.rejects(
            record.execute(
                "id",
                { entityDir: "x", source: "plan.md", evidence: { tool: "t", arguments: {}, response: {} } },
                undefined,
                undefined,
                { cwd: os.tmpdir(), isProjectTrusted: () => false } as never,
            ),
            (error: Error) => error.message.includes("(accepted: entityDir, evidence)"),
        )
    })

    it("takes GitHub Phase reads as evidence and maps only genuine Linear empty leaves to domain nulls", () => {
        const github = githubPhaseReads({
            server: "github",
            project: { owner: "o", ownerType: "user", number: 1 },
            repository: { owner: "o", repo: "r" },
            issueNumber: 1,
        })
        assert.ok(GitHubPhaseInputValidator.check(github))
        // The Phase field read is no longer part of the input.
        assert.equal(GitHubPhaseInputValidator.check({ ...github, field: github.item }), false)
        assert.equal(GitHubPhaseInputValidator.check({}), false)
        assert.equal(
            GitHubPhaseInputValidator.check({
                field: { name: "Phase", dataType: "SINGLE_SELECT", options: ["Planning"] },
                current: "Planning",
            }),
            false,
        )
        const linear = { catalog: [{ id: "group", name: "Phase", isGroup: true }], applied: [] }
        assert.ok(LinearPhaseInputValidator.check(linear))
        assert.deepEqual(linearPhaseFacts(linear), {
            provider: "linear",
            catalog: [{ ...linear.catalog[0], team: null, parentId: null, groupType: null, retiredAt: null }],
            applied: [],
        })
        assert.equal(LinearPhaseInputValidator.check({ applied: [] }), false)
    })

    it("keeps actual native default declarations within the context and GLM-count budgets", async () => {
        const h = await nativeSessionFixture({
            extensions: [...codingFactories, ...workflowFactories],
            tools: ["+codemode"],
        })
        try {
            h.respond(answer("Measured."))
            await h.prompt("Ordinary coding, without a workflow operation.")
            const m = measurement(h.requests[0])
            assert.ok(m.count <= 10)
            assert.ok(m.count <= 128)
            assert.ok(m.tokens <= DEFAULT_DECLARATIONS_TOKENS, `default declarations take ${m.tokens} tokens`)
            assert.ok(m.bytes <= 94354 * 0.2)
            const workflowNames = new Set(expectedWorkflowTools)
            assert.ok(m.tools.every((t) => !workflowNames.has(t.name as (typeof expectedWorkflowTools)[number])))
            assert.ok(
                !m.tools.find((t) => t.name === "codemode")!.description.includes("tools.preview_github_project_setup"),
            )

            const glm: Model<"openai-completions"> = {
                id: "glm-4.7",
                name: "GLM request-conversion fixture",
                provider: "zai",
                api: "openai-completions",
                baseUrl: "https://api.z.ai/api/paas/v4",
                reasoning: false,
                input: ["text"],
                cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
                contextWindow: 65536,
                maxTokens: 4096,
            }
            let payload: any
            const stopped = await streamCompletions(glm, h.requests[0], {
                apiKey: "fixture-only",
                maxRetries: 0,
                onPayload(value) {
                    payload = value
                    throw new Error("Captured before network transport")
                },
            }).result()
            assert.equal(stopped.stopReason, "error")
            assert.match(stopped.errorMessage!, /Captured before network transport/)
            assert.equal(payload.tools.length, m.count)
            const code = payload.tools.find((t: any) => t.function?.name === "codemode")
            assert.equal(code.function.parameters.type, "object")
            assert.equal(code.function.parameters.properties.code.type, "string")
            assert.ok(payload.tools.every((t: any) => t.function?.parameters?.type === "object"))
        } finally {
            await h.cleanup()
        }
    })

    it("keeps native MCP discovery alongside deferred workflow operations without loading the workflow catalog", async () => {
        const h = await nativeSessionFixture({
            extensions: [...codingFactories, memoryMcp("memory", ["echo"]), ...workflowFactories],
            tools: ["+codemode"],
            setup(_root, global) {
                writePermissions("global", { defaultMode: "allow" })
                fs.writeFileSync(
                    path.join(global, "mcp.json"),
                    JSON.stringify({
                        mcpServers: { memory: { url: "https://memory.invalid/mcp", exposure: "codemode" } },
                    }),
                )
            },
        })
        try {
            h.respond(
                call({
                    name: "codemode",
                    arguments: {
                        code: 'text(await describeTool("init_task")); text(await tools.mcp__memory__echo({}));',
                    },
                }),
                answer("Done."),
            )
            await h.prompt("Discover a workflow operation and use the in-memory MCP fixture.")
            for (const request of h.requests) {
                const m = measurement(request)
                assert.ok(m.count <= 10)
                assert.ok(m.tokens <= DEFAULT_DECLARATIONS_TOKENS)
                assert.ok(
                    !m.tools.some((t) =>
                        expectedWorkflowTools.includes(t.name as (typeof expectedWorkflowTools)[number]),
                    ),
                )
            }
            assert.match(JSON.stringify(h.manager.buildSessionProjection().messages), /memory-ok/)
        } finally {
            await h.cleanup()
        }
    })

    it("preserves a denied nested workflow operation even when Codemode itself is allowed", async () => {
        const h = await nativeSessionFixture({
            extensions: [...codingFactories, ...workflowFactories],
            tools: ["+codemode"],
            setup() {
                writePermissions("global", { defaultMode: "deny", allow: ["codemode"], deny: ["preflight_task"] })
            },
        })
        try {
            assert.ok(h.session.getAllTools().some((t) => t.name === "preflight_task"))
            h.respond(
                call({
                    name: "codemode",
                    arguments: {
                        code: 'text(await tools.preflight_task({title:"Blocked",slug:"blocked",request:"Do not execute.",kind:"refactor"}));',
                    },
                }),
                answer("Denied."),
            )
            await h.prompt("Exercise the explicit permission denial.")
            const result = h.manager.buildSessionProjection().messages.find((m) => m.role === "toolResult")
            const outcome = json(result)
            assert.equal(outcome.isError, true)
            assert.equal(outcome.details.calls[0].name, "preflight_task")
            // A deny fails only the nested call; it doesn't cancel the turn.
            assert.equal(outcome.details.calls[0].status, "error")
            assert.ok(JSON.stringify(outcome).includes("Denied by permission rule `preflight_task`"))
            assert.equal(fs.existsSync(path.join(h.root, ".piton/.local/tasks")), false)
        } finally {
            await h.cleanup()
        }
    })

    it("does not restore Codemode through an explicit native tool allowlist", async () => {
        const h = await nativeSessionFixture({
            extensions: [...codingFactories, ...workflowFactories],
            tools: ["read"],
        })
        try {
            assert.ok(!h.session.getAllTools().some((t) => t.name === "codemode"))
            assert.ok(!h.session.getActiveToolNames().includes("codemode"))
            assert.match(JSON.stringify(h.errors), /Workflow tools require Codemode discovery/)
        } finally {
            await h.cleanup()
        }
    })

    it("preserves the CLI Codemode exclusion through reload", async () => {
        const previous = [...process.argv]
        process.argv.push("--tools", "-codemode")
        const h = await nativeSessionFixture({
            extensions: [...codingFactories, ...workflowFactories],
            tools: ["-codemode"],
        })
        try {
            assert.ok(!h.session.getActiveToolNames().includes("codemode"))
            assert.match(JSON.stringify(h.errors), /Workflow tools require Codemode discovery/)
            await h.session.reload()
            assert.ok(!h.session.getActiveToolNames().includes("codemode"))
        } finally {
            process.argv.splice(0, process.argv.length, ...previous)
            await h.cleanup()
        }
    })

    // "directory" is the source checkout itself, whose .piton/.local is a real directory in either runtime. "linked" is a
    // worker (`<repo>.workers/w` with agent.source) whose .piton/.local is a symlink to its source checkout's directory;
    // "unlinked" is a worker without it, where setup must refuse.
    for (const layout of ["directory", "linked", "unlinked"] as const)
        it(`keeps discovery, setup, real initialization and Phase transitions working through reload and resume (${layout} local root)`, async () => {
            const worker = layout === "linked" || layout === "unlinked"
            const h = await nativeSessionFixture({
                extensions: [
                    ...codingFactories,
                    memoryMcp("github", ["issue_read", "projects_get", "projects_write"]),
                    ...workflowFactories,
                ],
                tools: ["+codemode"],
                workspace: worker ? "app.workers/w" : "app",
                setup(fixture, global) {
                    const root = path.join(fixture, "app")
                    fs.mkdirSync(root)
                    fs.writeFileSync(
                        path.join(global, "mcp.json"),
                        JSON.stringify({
                            mcpServers: { github: { url: "https://github.invalid/mcp", exposure: "codemode" } },
                        }),
                    )
                    git(root, "init", "-q", "-b", "main")
                    git(root, "config", "user.name", "Fixture")
                    git(root, "config", "user.email", "fixture@example.invalid")
                    fs.writeFileSync(path.join(root, "seed.txt"), "fixture")
                    fs.writeFileSync(path.join(root, ".gitignore"), "/.piton/.local\n")
                    git(root, "add", "seed.txt", ".gitignore")
                    git(root, "commit", "-qm", "Initial fixture")
                    writePermissions("global", { defaultMode: "allow" })
                    const repository = { owner: "fixture", repo: "app" }
                    const statuses = {
                        backlog: "Backlog",
                        todo: "Todo",
                        inProgress: "In Progress",
                        inReview: "In Review",
                        done: "Done",
                        canceled: "Canceled",
                    }
                    writeProjectConfig(root, {
                        branchFormat: "identifier-title",
                        tracker: {
                            provider: "github",
                            mcpServer: "github",
                            repository,
                            project: { owner: "fixture", ownerType: "user", number: 1 },
                            fields: {
                                status: { field: "Status", values: statuses },
                                phase: {
                                    field: "Phase",
                                    values: {
                                        planning: "Planning",
                                        execution: "Execution",
                                        selfReview: "Self-Review",
                                    },
                                },
                                priority: { scope: "project", field: "Priority", values: ["High"] },
                            },
                        },
                        forge: { provider: "github", mcpServer: "github", repository },
                    })
                    if (!worker) return
                    fs.mkdirSync(path.join(root, ".piton/.local"))
                    const clone = path.join(fixture, "app.workers", "w")
                    fs.mkdirSync(path.dirname(clone))
                    git(fixture, "clone", "-q", root, clone)
                    git(clone, "config", "--local", "agent.source", root)
                    fs.mkdirSync(path.join(clone, ".piton"))
                    if (layout === "linked")
                        fs.symlinkSync(path.join(root, ".piton/.local"), path.join(clone, ".piton/.local"))
                },
            })
            const source = path.join(h.fixture, "app")
            async function invoke(code: string) {
                h.respond(call({ name: "codemode", arguments: { code } }), answer("Done."))
                await h.prompt("Continue the workflow fixture.")
            }
            try {
                if (layout === "unlinked") {
                    // Setup refuses up front instead of creating a folder the worker would lose.
                    await invoke("text(await tools.prepare_artifacts({}));")
                    assert.equal(fs.existsSync(path.join(h.root, ".piton/.local")), false)
                    assert.match(JSON.stringify(h.requests.at(-1)), /isn't linked to its source checkout/)
                    return
                }
                // Project setup runs only in the source checkout; a worker uses the source's.
                await invoke(
                    worker
                        ? 'text(await tools.prepare_artifacts({})); text(await describeTool("init_task"));'
                        : 'text(await tools.inspect_project_setup({})); text(await tools.prepare_artifacts({})); text(await describeTool("init_task"));',
                )
                await invoke(
                    `text(await tools.preflight_task({title:"Fixture work",slug:"fixture-work",request:"Do fixture work.",kind:"refactor"})); text(await tools.init_task({title:"Fixture work",slug:"fixture-work",request:"Do fixture work.",kind:"refactor",reads:${JSON.stringify(githubReads({ number: 9, repository: { owner: "fixture", repo: "app" } }))}}));`,
                )
                const directory = ".piton/.local/tasks/9-fixture-work"
                if (!worker) assert.ok(fs.lstatSync(path.join(h.root, ".piton/.local")).isDirectory())
                assert.ok(fs.existsSync(path.join(h.root, directory, "metadata.json")))
                const metadataPath = path.join(h.root, directory, "metadata.json")
                const initial = JSON.parse(fs.readFileSync(metadataPath, "utf8"))
                git(h.root, "switch", initial.branch.name)
                await invoke(`text(await tools.initialize_integration({entityDir:${JSON.stringify(directory)}}));`)
                const target = {
                    server: "github",
                    project: { owner: "fixture", ownerType: "user" as const, number: 1 },
                    repository: { owner: "fixture", repo: "app" },
                    issueNumber: 9,
                }
                for (const [phase, current] of [
                    ["execution", "Planning"],
                    ["selfReview", "Execution"],
                    ["planning", null],
                ] as const) {
                    const native = JSON.stringify(githubPhaseReads(target, current))
                    await invoke(
                        `text(await tools.prepare_github_phase_mutation({entityDir:${JSON.stringify(directory)},phase:${JSON.stringify(phase)},native:${native}}));`,
                    )
                    // Phase lives only on the tracker: preparing its write leaves metadata untouched.
                    assert.deepEqual(JSON.parse(fs.readFileSync(metadataPath, "utf8")), initial)
                }
                await h.session.reload()
                await invoke(
                    `text(await tools.resume_integration({entityDir:${JSON.stringify(directory)}})); text(await describeTool("review_task"));`,
                )
                await h.reopen()
                await invoke(
                    `text(await tools.resume_integration({entityDir:${JSON.stringify(directory)}})); text(await describeTool("record_review_response"));`,
                )
                const names = new Set(expectedWorkflowTools)
                for (const request of h.requests) {
                    const m = measurement(request)
                    assert.ok(m.count <= 10)
                    assert.ok(m.tokens <= DEFAULT_DECLARATIONS_TOKENS)
                    assert.ok(m.tools.every((t) => !names.has(t.name as (typeof expectedWorkflowTools)[number])))
                }
                assert.deepEqual(JSON.parse(fs.readFileSync(metadataPath, "utf8")).tracker, initial.tracker)
                assert.equal(fs.existsSync(path.join(h.root, directory, "status.md")), false)
                if (layout === "linked") {
                    assert.ok(fs.existsSync(path.join(source, directory, "metadata.json")))
                    assert.equal(
                        git(h.root, "status", "--porcelain", "--untracked-files=all", "--", ".piton/.local"),
                        "",
                    )
                }
            } finally {
                await h.cleanup()
            }
        })
})
