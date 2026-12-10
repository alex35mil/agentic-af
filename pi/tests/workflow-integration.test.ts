import { resetGlobalSettings, TEST_CONFIG_HOME, writeConfig } from "./host-runtime.ts"
import { writeInvalidIntegrations, writeProjectConfig } from "./config-fixture.ts"
import { clearSettingsCache } from "../extensions/__lib/settings.ts"

import assert from "node:assert/strict"
import * as cp from "node:child_process"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it, type TestContext } from "node:test"

import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent"
import {
    githubPhaseReads,
    kindLabelNames,
    kindLabels,
    linearKindGroup,
    linearPhases,
    phaseValues,
} from "./workflow-phase-fixtures.ts"
import { withToolExecution } from "./extension-context-fixture.ts"

import {
    assertConfiguredPriority,
    loadIntegrationRoles,
    requireTracker,
    RoleUnavailableError,
    trackerAddress,
    type TrackerConfig,
} from "../workflows/extensions/integrations/config.ts"
import { prepareArtifactPersistence, setInstallationForTests } from "../workflows/extensions/__lib/project-config.ts"
import registerIntegrations, {
    buildIntegrationContext,
    IntegrationContextValidator,
} from "../workflows/extensions/integrations/index.ts"
import { renderEntityProviderBody as renderBody } from "../workflows/extensions/integrations/publication/provider-body.ts"

/** The PR or plan body for a session's working directory, as `render_provider_body` renders it. */
const renderEntityProviderBody = (ctx: { cwd: string }, input: Parameters<typeof renderBody>[1]) =>
    renderBody(ctx.cwd, input)

import { verifyMarkdownProjection } from "../workflows/extensions/integrations/publication/projection.ts"
import { initializeEntity, initializeLocalTask } from "../workflows/extensions/init/entity.ts"
import { relations } from "../extensions/__lib/agent.ts"
import { type EntityStatus, readEntityStatus, startEntity } from "../workflows/extensions/__lib/entity.ts"
import { fakeDaemon, writeEntityStatus } from "./fake-daemon.ts"
import { linearPriorityNumber } from "../workflows/extensions/integrations/records.ts"

import { fixtureToolName, workflowMcpCatalog } from "./mcp-catalog-fixture.ts"
import { githubReads } from "./workflow-issue-reads-fixture.ts"

const mcpTools = workflowMcpCatalog("github", "linear", "workflow-github", "workflow-linear")

/** The configured tracker, for validation tests: it must be on. */
function loadTracker(cwd: string) {
    return requireTracker(loadIntegrationRoles(cwd), "test")
}

const statuses = {
    backlog: "Backlog",
    todo: "Todo",
    inProgress: "In Progress",
    inReview: "In Review",
    done: "Done",
    canceled: "Canceled",
}

function config(scope: "project" | "issue" = "project", withKindLabels = true) {
    return {
        provider: "github" as const,
        mcpServer: "github",
        repository: { owner: "alex", repo: "example" },
        project: {
            owner: "alex",
            ownerType: scope === "project" ? ("user" as const) : ("org" as const),
            number: 3,
        },
        ...(withKindLabels ? { labels: kindLabels() } : {}),
        fields: {
            status: { field: "Status", values: { ...statuses } },
            phase: { field: "Phase", values: { ...phaseValues } },
            priority: {
                scope,
                field: "Priority",
                values: ["Urgent", "High", "Medium", "Low"],
            },
        },
    }
}

function linearConfig() {
    return {
        provider: "linear" as const,
        mcpServer: "linear",
        team: "Engineering",
        phase: linearPhases(),
        statuses: {
            issues: { ...statuses },
            projects: { ...statuses },
        },
    }
}

function forgeConfig() {
    return {
        provider: "github" as const,
        mcpServer: "github",
        repository: { owner: "alex", repo: "example" },
    }
}

const queueSelection = {
    operation: "queueIntake" as const,
    target: "current" as const,
    entity: "task" as const,
    priority: "High",
    kind: "refactor" as const,
}

function temporaryProject(): string {
    return fs.mkdtempSync(path.join(os.tmpdir(), "workflow-integration-"))
}

function prepareWorkflowProject(root: string, tracker: unknown = config()): void {
    cp.execFileSync("git", ["init", "-b", "main"], { cwd: root })
    cp.execFileSync("git", ["config", "user.email", "test@example.com"], {
        cwd: root,
    })
    cp.execFileSync("git", ["config", "user.name", "Test"], { cwd: root })
    fs.writeFileSync(path.join(root, "README.md"), "test\n")
    fs.writeFileSync(path.join(root, ".gitignore"), "/.piton/.local\n")
    cp.execFileSync("git", ["add", "README.md", ".gitignore"], { cwd: root })
    cp.execFileSync("git", ["commit", "-m", "initial"], { cwd: root })
    writeProjectConfig(root, { branchFormat: "identifier-title", tracker, forge: forgeConfig() })
}

async function writeEntity(
    cwd: string,
    entity: "epic" | "task",
    name: string,
    tracker: unknown,
    slug: string,
): Promise<string> {
    const directory = path.join(".piton", ".local", entity === "epic" ? "epics" : "tasks", name)
    fs.mkdirSync(path.join(cwd, directory), { recursive: true })
    const metadata = {
        slug,
        title: slug,
        entity,
        ...(entity === "epic"
            ? { base: "main" }
            : {
                  kind: "feature",
                  parent: { kind: "none" },
                  branch: {
                      state: "ready",
                      name: name.toLowerCase(),
                      start: "main",
                      target: "main",
                      source: "generated",
                  },
              }),
        tracker,
    }
    await startEntity(path.join(cwd, directory), metadata as EntityStatus)
    return directory
}

function writeGitHubTaskEntity(cwd: string): Promise<string> {
    return writeEntity(
        cwd,
        "task",
        "42-github-provider",
        {
            provider: "github",
            repository: { owner: "alex", repo: "example" },
            external: { issueNumber: 42 },
            planComment: { state: "unpublished" },
        },
        "github-provider",
    )
}

function writeLinearTaskEntity(cwd: string): Promise<string> {
    return writeEntity(
        cwd,
        "task",
        "ENG-123-mixed-provider",
        {
            provider: "linear",
            resource: "issue",
            external: { issueId: "linear-uuid", identifier: "ENG-123" },
            planDocument: { state: "unpublished" },
        },
        "mixed-provider",
    )
}

function workflowFixture(t: TestContext) {
    const root = fs.realpathSync(temporaryProject())
    const source = path.join(root, "source")
    const consumer = path.join(root, "consumer")
    const agent = path.join(root, "agent")
    for (const directory of [source, consumer, agent]) fs.mkdirSync(directory)
    const previous = process.env.PI_CODING_AGENT_DIR
    process.env.PI_CODING_AGENT_DIR = agent
    t.after(() => {
        if (previous === undefined) delete process.env.PI_CODING_AGENT_DIR
        else process.env.PI_CODING_AGENT_DIR = previous
        setInstallationForTests(undefined)
        resetGlobalSettings()
        fs.rmSync(root, { recursive: true, force: true })
    })
    // A development install: the pi package runs from the source checkout, which takes workflow reports.
    setInstallationForTests({ kind: "development", checkout: source })
    return {
        root,
        source,
        consumer,
        ctx: { cwd: consumer } as ExtensionContext,
    }
}

function fileSnapshot(root: string): [string, string][] {
    return fs
        .readdirSync(root, { withFileTypes: true })
        .sort((a, b) => a.name.localeCompare(b.name))
        .flatMap((entry) => {
            const file = path.join(root, entry.name)
            return entry.isDirectory() ? fileSnapshot(file) : [[file, fs.readFileSync(file).toString("hex")]]
        })
}

describe("workflow-source queue context", () => {
    it("requires an explicit target only on project inspection and queue intake", async () => {
        for (const target of ["current", "workflow"]) {
            assert.equal(IntegrationContextValidator.check({ operation: "inspect", target }), true)
            assert.equal(IntegrationContextValidator.check({ ...queueSelection, target }), true)
            assert.equal(
                IntegrationContextValidator.check({
                    operation: "resume",
                    entityDir: "task",
                    target,
                }),
                false,
            )
            assert.equal(
                IntegrationContextValidator.check({
                    operation: "adopt",
                    entity: "task",
                    target,
                }),
                false,
            )
        }
        assert.equal(IntegrationContextValidator.check({ operation: "inspect" }), false)
        const { target, ...withoutTarget } = queueSelection
        assert.equal(IntegrationContextValidator.check(withoutTarget), false)
        assert.equal(
            IntegrationContextValidator.check({
                ...queueSelection,
                target: "other",
            }),
            false,
        )
        assert.equal(
            IntegrationContextValidator.check({
                ...queueSelection,
                kind: "review",
            }),
            false,
        )
        // A queued Task is standalone; accepted Epic plans create every Epic Task issue.
        assert.equal(IntegrationContextValidator.check({ ...queueSelection, entity: "gig" }), false)
        assert.equal(IntegrationContextValidator.check({ ...queueSelection, entity: "epic" }), true)
    })

    for (const provider of ["github", "linear"] as const) {
        for (const consumingSetup of ["missing", "different", "malformed"] as const) {
            it(`uses ${provider} source configuration with ${consumingSetup} consuming setup`, async (t) => {
                const f = workflowFixture(t)
                const tracker =
                    provider === "github"
                        ? {
                              ...config(),
                              mcpServer: "workflow-github",
                              repository: { owner: "maintainer", repo: "workflows" },
                          }
                        : {
                              ...linearConfig(),
                              mcpServer: "workflow-linear",
                              team: "Workflow Team",
                          }
                prepareWorkflowProject(f.source, tracker)
                prepareArtifactPersistence(f.source)
                if (consumingSetup !== "missing") {
                    prepareWorkflowProject(f.consumer)
                    if (consumingSetup === "malformed")
                        fs.writeFileSync(path.join(f.consumer, ".piton/config.toml"), "[broken")
                }
                const before = fileSnapshot(f.root)
                const inspected = await buildIntegrationContext(
                    f.ctx,
                    { operation: "inspect", target: "workflow" },
                    mcpTools,
                )
                const intake = await buildIntegrationContext(f.ctx, { ...queueSelection, target: "workflow" }, mcpTools)
                for (const context of [inspected, intake]) {
                    assert.equal(context.target, "workflow")
                    assert.equal(context.projectRoot, f.source)
                }
                assert.deepEqual(inspected.roles.tracker, { state: "enabled", provider, config: tracker })
                assert.deepEqual(intake.tracker, trackerAddress(tracker as TrackerConfig))
                assert.deepEqual(fileSnapshot(f.root), before, "context must not modify either project or settings")
                if (consumingSetup === "different") {
                    prepareArtifactPersistence(f.consumer)
                    const current = await buildIntegrationContext(
                        f.ctx,
                        { ...queueSelection, target: "current" },
                        mcpTools,
                    )
                    assert.deepEqual(current.tracker, trackerAddress(config() as TrackerConfig))
                }
                const updated =
                    provider === "github"
                        ? {
                              ...tracker,
                              repository: { owner: "maintainer", repo: "new-inbox" },
                          }
                        : { ...tracker, team: "New Workflow Team" }
                writeProjectConfig(f.source, { tracker: updated })
                const reread = await buildIntegrationContext(f.ctx, { ...queueSelection, target: "workflow" }, mcpTools)
                assert.deepEqual(reread.tracker, trackerAddress(updated as TrackerConfig))
            })
        }
    }

    it("refuses the workflow source in an app install without requiring it for current intake", async (t) => {
        const f = workflowFixture(t)
        prepareWorkflowProject(f.consumer)
        prepareArtifactPersistence(f.consumer)
        setInstallationForTests({ kind: "app" })
        const before = fileSnapshot(f.root)
        await assert.rejects(
            () => buildIntegrationContext(f.ctx, { operation: "inspect", target: "workflow" }, mcpTools),
            /development install[\s\S]*issues\/new/,
        )
        assert.equal((await buildIntegrationContext(f.ctx, queueSelection, mcpTools)).state, "enabled")
        assert.deepEqual(fileSnapshot(f.root), before)
    })

    it("inspects and queues from a worker without guarding artifact-free operations", async (t) => {
        const f = workflowFixture(t)
        // The consuming project's source checkout owns a real .piton/.local; its worker links to it.
        prepareWorkflowProject(f.source)
        prepareArtifactPersistence(f.source)
        prepareWorkflowProject(f.consumer)
        prepareArtifactPersistence(f.consumer)
        const worker = path.join(`${f.consumer}.workers`, "w")
        fs.mkdirSync(path.dirname(worker))
        cp.execFileSync("git", ["clone", "-q", f.consumer, worker])
        cp.execFileSync("git", ["config", "--local", "agent.source", f.consumer], { cwd: worker })
        // Piton reads .piton/ from the source; the worker's clone has only the link.
        fs.mkdirSync(path.join(worker, ".piton"), { recursive: true })
        fs.symlinkSync(path.join(f.consumer, ".piton/.local"), path.join(worker, ".piton/.local"))
        clearSettingsCache()
        const ctx = { cwd: worker } as ExtensionContext

        const before = fileSnapshot(f.source)
        for (const input of [
            { operation: "inspect" as const, target: "workflow" as const },
            { ...queueSelection, target: "workflow" as const },
        ]) {
            const context = await buildIntegrationContext(ctx, input, mcpTools)
            assert.equal(context.projectRoot, f.source)
            assert.equal("roles" in context ? context.roles.tracker.provider : context.tracker.provider, "github")
        }
        assert.deepEqual(fileSnapshot(f.source), before)
        assert.equal(
            (await buildIntegrationContext(ctx, { operation: "adopt", entity: "task" }, mcpTools)).state,
            "enabled",
        )

        // The source checkout keeps its real folder and addresses entities.
        assert.equal(
            (await buildIntegrationContext(f.ctx, { operation: "adopt", entity: "task" }, mcpTools)).state,
            "enabled",
        )

        // An unlinked worker still inspects and queues, but can't address an entity.
        fs.rmSync(path.join(worker, ".piton/.local"))
        fs.mkdirSync(path.join(worker, ".piton/.local"))
        for (const input of [{ operation: "inspect" as const, target: "current" as const }, queueSelection])
            assert.equal((await buildIntegrationContext(ctx, input, mcpTools)).state, "enabled")
        for (const input of [
            { operation: "adopt" as const, entity: "task" as const },
            { operation: "resume" as const, entityDir: ".piton/.local/tasks/1-work" },
        ])
            await assert.rejects(
                () => buildIntegrationContext(ctx, input, mcpTools),
                /isn't linked to its source checkout/,
            )
    })

    it("names source config errors without falling back or preparing artifacts", async (t) => {
        const f = workflowFixture(t)
        prepareWorkflowProject(f.source)
        const file = path.join(f.source, ".piton/config.toml")
        writeProjectConfig(f.source, { tracker: config(), forge: forgeConfig() })
        fs.appendFileSync(file, "[tracker\n")
        const broken = fileSnapshot(f.root)
        await assert.rejects(
            () => buildIntegrationContext(f.ctx, { operation: "inspect", target: "workflow" }, mcpTools),
            (error: Error) => error.message.includes(f.source) && error.message.includes("config.toml"),
        )
        assert.deepEqual(fileSnapshot(f.root), broken)
        // A missing role isn't an error: inspection reports it off, and a step that needs it refuses.
        fs.writeFileSync(file, "")
        writeProjectConfig(f.source, { branchFormat: "identifier-title", forge: forgeConfig() })
        prepareArtifactPersistence(f.source)
        const inspected = await buildIntegrationContext(f.ctx, { operation: "inspect", target: "workflow" }, mcpTools)
        assert.equal(inspected.roles.tracker?.state, "disabled")
        assert.equal(inspected.roles.forge?.state, "enabled")
        await assert.rejects(
            () => buildIntegrationContext(f.ctx, { ...queueSelection, target: "workflow" }, mcpTools),
            (error: Error) => error.message.includes(f.source) && /needs the tracker/.test(error.message),
        )
        fs.writeFileSync(file, "")
        writeProjectConfig(f.source, {
            branchFormat: "identifier-title",
            tracker: config(),
            forge: forgeConfig(),
            username: "alex",
        })
        const unprepared = fileSnapshot(f.root)
        await assert.rejects(
            () => buildIntegrationContext(f.ctx, { ...queueSelection, target: "workflow" }, mcpTools),
            /not prepared/,
        )
        assert.deepEqual(fileSnapshot(f.root), unprepared)
        prepareArtifactPersistence(f.source)
        fs.appendFileSync(file, "[branches.oops\n")
        clearSettingsCache()
        await assert.rejects(
            () => buildIntegrationContext(f.ctx, { operation: "inspect", target: "workflow" }, mcpTools),
            (error: Error) => error.message.includes(f.source) && error.message.includes("config.toml"),
        )
        fs.writeFileSync(file, "")
        writeProjectConfig(f.source, { tracker: config(), forge: forgeConfig() })
        await assert.rejects(
            () => buildIntegrationContext(f.ctx, { operation: "inspect", target: "workflow" }, mcpTools),
            /missing branches\.format/,
        )
    })

    it("exposes source selection through the existing registered context tool without remote calls", async (t) => {
        const f = workflowFixture(t)
        prepareWorkflowProject(f.source)
        prepareArtifactPersistence(f.source)
        type Tool = Parameters<ExtensionAPI["registerTool"]>[0]
        const tools = new Map<string, Tool>()
        registerIntegrations({
            events: { on: () => () => {} },
            on: () => {},
            registerCommand: () => {},
            registerTool: (tool: Tool) => tools.set(tool.name, tool),
        } as unknown as ExtensionAPI)
        const before = fileSnapshot(f.root)
        const result = await tools
            .get("inspect_integrations")!
            .execute("inspect", { target: "workflow" }, undefined, undefined, withToolExecution(f.ctx))
        assert.equal((result.details as { projectRoot: string }).projectRoot, f.source)
        assert.deepEqual(fileSnapshot(f.root), before)
    })

    it("reports session analysis: on in a development install unless turned off, off in an app install", async (t) => {
        const f = workflowFixture(t)
        type Tool = Parameters<ExtensionAPI["registerTool"]>[0]
        const tools = new Map<string, Tool>()
        registerIntegrations({
            events: { on: () => () => {} },
            on: () => {},
            registerCommand: () => {},
            registerTool: (tool: Tool) => tools.set(tool.name, tool),
        } as unknown as ExtensionAPI)
        const inspect = async () =>
            (
                await tools
                    .get("inspect_session_analysis")!
                    .execute("inspect", {}, undefined, undefined, withToolExecution(f.ctx))
            ).details
        const before = fileSnapshot(f.root)
        assert.deepEqual(await inspect(), { sessionAnalysis: "enabled" })
        assert.deepEqual(fileSnapshot(f.root), before)
        writeConfig("host", { "debugging.session_analysis": false })
        assert.deepEqual(await inspect(), { sessionAnalysis: "disabled" })
        setInstallationForTests({ kind: "app" })
        writeConfig("host", { "debugging.session_analysis": true })
        assert.deepEqual(await inspect(), { sessionAnalysis: "disabled" })
        // A broken setting is reported, not read as off.
        setInstallationForTests({ kind: "development", checkout: f.source })
        fs.writeFileSync(path.join(TEST_CONFIG_HOME, "config.host.toml"), "[debugging]\nsession_analysis = 1\n")
        clearSettingsCache()
        await assert.rejects(inspect, /session_analysis/)
    })
})

describe("workflow integration configuration", () => {
    it("requires exact provider Markdown and returns a concise remediation hint", async () => {
        assert.deepEqual(verifyMarkdownProjection("same\n", "same\n"), {
            result: "exact",
            verified: true,
            requiresApproval: false,
        })

        const difference = verifyMarkdownProjection(
            "- first\r\nVisit https://example.com\r\n",
            "* first\nVisit <https://example.com>\n",
        )
        assert.equal(difference.result, "different")
        assert.equal(difference.verified, false)
        assert.equal(difference.requiresApproval, true)
        assert.equal(
            difference.guidance,
            "Review the exact diff. If this is harmless formatting and byte-for-byte comparison is annoying, consider using a Markdown parser and normalized comparison.",
        )
    })

    it("keeps Backlog and Todo command intake external-only", async () => {
        const cwd = temporaryProject()
        let sent = ""
        const notices: string[] = []
        type Command = {
            description: string
            handler: (args: string, ctx: unknown) => Promise<void>
        }
        const commands = new Map<string, Command>()
        const tools: string[] = []
        const pi = {
            events: { on: () => () => {} },
            on: () => {},
            registerCommand: (name: string, command: Command) => commands.set(name, command),
            registerTool: (tool: { name: string }) => tools.push(tool.name),
            sendUserMessage: (message: string) => {
                sent = message
            },
        } as unknown as ExtensionAPI
        try {
            registerIntegrations(pi)
            assert.ok(commands.has("backlog"))
            assert.ok(commands.has("todo"))
            for (const tool of [
                "verify_artifact_projection",
                "render_provider_body",
                "prepare_tracker_publication",
                "record_tracker_publication",
                "recover_tracker_publication",
            ])
                assert.ok(tools.includes(tool), tool)
            assert.equal(tools.includes("finalize_linear_branch"), false)
            assert.equal(
                commands.get("backlog")!.description,
                "Add potential work to the configured external Backlog without initializing workflow work",
            )
            assert.equal(
                commands.get("todo")!.description,
                "Add queued work to the configured external Todo queue without initializing workflow work",
            )
            const context = {
                cwd,
                ui: { notify: (message: string) => notices.push(message) },
            }
            await commands.get("backlog")!.handler("", context)
            await commands.get("todo")!.handler("", context)
            assert.deepEqual(notices, ["Usage: /backlog <potential work>", "Usage: /todo <queued work>"])
            await commands.get("backlog")!.handler("Capture a potential idea", context)
            assert.match(sent, /Use the backlog skill.*external Backlog intake, not Epic or Task initialization/)
            await commands.get("todo")!.handler("Queue committed work", context)
            assert.match(sent, /Use the todo skill.*external Todo intake, not Epic or Task initialization/)
            assert.equal(fs.existsSync(path.join(cwd, ".piton")), false)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("loads each integration role as on or off", async () => {
        const cwd = temporaryProject()
        try {
            assert.deepEqual(loadIntegrationRoles(cwd), {
                tracker: { state: "off", reason: "absent" },
                forge: { state: "off", reason: "absent" },
            })
            writeProjectConfig(cwd, { forge: forgeConfig() })
            const forgeOnly = loadIntegrationRoles(cwd)
            assert.deepEqual(forgeOnly.forge, { state: "on", config: forgeConfig() })
            assert.throws(
                () => requireTracker(forgeOnly, "plan publication"),
                (error: unknown) =>
                    error instanceof RoleUnavailableError &&
                    error.role === "tracker" &&
                    error.off.reason === "absent" &&
                    /plan publication/.test(error.message),
            )
            writeProjectConfig(cwd, { tracker: config(), forge: { provider: "none" } })
            const trackerOnly = loadIntegrationRoles(cwd)
            assert.deepEqual(trackerOnly.tracker, { state: "on", config: config() })
            assert.equal(trackerOnly.forge.state, "off")
            assert.ok(trackerOnly.forge.state === "off" && trackerOnly.forge.reason === "disabled")
            writeInvalidIntegrations(cwd, { tracker: { provider: "none", mcpServer: "github" }, forge: forgeConfig() })
            assert.throws(
                () => loadIntegrationRoles(cwd),
                /invalid .*\.piton\/config\.toml: line \d+, tracker\.mcp_server/,
            )
            writeInvalidIntegrations(cwd, { tracker: { provider: "jira" } })
            assert.throws(() => loadIntegrationRoles(cwd), /tracker\.provider: unknown provider "jira"/)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("rejects an entity bound to another tracker provider", async () => {
        const cwd = temporaryProject()
        try {
            prepareWorkflowProject(cwd)
            prepareArtifactPersistence(cwd)
            const entityDir = await writeLinearTaskEntity(cwd)
            await assert.rejects(
                () =>
                    buildIntegrationContext({ cwd } as ExtensionContext, { operation: "resume", entityDir }, mcpTools),
                /bound to linear, not the configured tracker/,
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("plans an item's complete label set and keeps the selection on a Kind change", async () => {
        const cwd = temporaryProject()
        try {
            const area = {
                appliesTo: ["deliverable"],
                cardinality: "zeroOrMore",
                values: { fe: { name: "Area: FE", color: "#1D76DB", description: "" } },
            }
            const perf = {
                appliesTo: ["deliverable"],
                cardinality: "zeroOrOne",
                values: { perf: { name: "Perf", color: "#1D76DB", description: "" } },
            }
            prepareWorkflowProject(cwd, { ...config(), labels: { groups: { ...kindLabels().groups, area, perf } } })
            prepareArtifactPersistence(cwd)
            const work = await initializeEntity(
                {
                    entity: "task",
                    title: "Work",
                    slug: "work",
                    request: "Work",
                    kind: "bugfix",
                    reads: githubReads({ number: 7, repository: { owner: "alex", repo: "example" } }),
                },
                { cwd, tools: mcpTools },
            )
            const ctx = { cwd } as ExtensionContext
            const plan = async (labels: unknown, names: string[]) =>
                (
                    (await buildIntegrationContext(
                        ctx,
                        {
                            operation: "labelMutation",
                            entityDir: work.directory,
                            ...(labels ? { labels } : {}),
                            current: { provider: "github", names },
                        } as Parameters<typeof buildIntegrationContext>[1],
                        mcpTools,
                    )) as { labelMutation?: unknown }
                ).labelMutation
            // A Kind change from feature to bugfix keeps Area: FE and Perf, and keeps an unrelated label.
            assert.deepEqual(await plan(undefined, ["Kind: Feature", "Area: FE", "Perf", "customer"]), {
                provider: "github",
                labels: ["customer", "Area: FE", "Perf", "Kind: Bugfix"],
                changed: true,
                unknown: ["customer"],
            })
            assert.deepEqual(await plan({ area: [], perf: ["perf"] }, ["Kind: Bugfix", "Area: FE", "Perf"]), {
                provider: "github",
                labels: ["Perf", "Kind: Bugfix"],
                changed: true,
                unknown: [],
            })
            // A correction that leaves out a group keeps that group's labels.
            assert.deepEqual(await plan({ area: [] }, ["Kind: Bugfix", "Area: FE", "Perf"]), {
                provider: "github",
                labels: ["Perf", "Kind: Bugfix"],
                changed: true,
                unknown: [],
            })
            assert.match(JSON.stringify(await plan({ nope: [] }, [])), /"state":"invalid"/)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("returns queue intake labels from the Kind and the selection, on both trackers", async () => {
        const cwd = temporaryProject()
        try {
            prepareWorkflowProject(cwd)
            prepareArtifactPersistence(cwd)
            const ctx = { cwd } as ExtensionContext
            const labels = async (input: Parameters<typeof buildIntegrationContext>[1]) =>
                ((await buildIntegrationContext(ctx, input, mcpTools)) as { labels?: unknown }).labels
            assert.deepEqual(await labels(queueSelection), ["Kind: Refactor"])
            assert.deepEqual(await labels({ ...queueSelection, entity: "epic", kind: "epic" }), ["Kind: Epic"])
            assert.deepEqual(await labels({ ...queueSelection, kind: "not set" }), [])
            const write = (tracker: unknown) => writeProjectConfig(cwd, { tracker, forge: forgeConfig() })
            const area = {
                appliesTo: ["deliverable"],
                cardinality: "oneOrMore",
                values: { fe: { name: "Area: FE", color: "#1D76DB", description: "" } },
            }
            write({ ...config("project"), labels: { groups: { ...kindLabels().groups, area } } })
            assert.deepEqual(await labels({ ...queueSelection, labels: { area: ["fe"] } }), [
                "Area: FE",
                "Kind: Refactor",
            ])
            assert.deepEqual(
                ((await labels(queueSelection)) as { error: unknown }).error,
                { kind: "cardinality", group: "area", cardinality: "oneOrMore", selected: [] },
                "a required group without a value is reported, not dropped",
            )
            assert.match(
                JSON.stringify(await labels({ ...queueSelection, labels: { kind: ["bugfix"], area: ["fe"] } })),
                /comes from the item's Kind/,
            )
            write(config("project", false))
            assert.deepEqual(await labels(queueSelection), [])
            write({
                ...linearConfig(),
                labels: { groups: { kind: linearKindGroup() } },
            })
            assert.deepEqual(await labels(queueSelection), ["Kind: Refactor"], "Linear queue intake applies labels too")
            assert.deepEqual(
                await labels({ ...queueSelection, entity: "epic", kind: "epic" }),
                [],
                "a Linear Epic is a Project and carries no Kind label",
            )
            write(linearConfig())
            assert.deepEqual(await labels(queueSelection), [])
            assert.equal(await labels({ operation: "inspect", target: "current" }), undefined)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("requires an exact configured Priority or explicit not set", async () => {
        assert.doesNotThrow(() => assertConfiguredPriority(config("project"), "High"))
        assert.doesNotThrow(() => assertConfiguredPriority(config("project"), "not set"))
        assert.throws(() => assertConfiguredPriority(config("project"), "Critical"), /not configured/)
    })

    it("requires complete, distinct Linear status mappings and native priorities", async () => {
        assert.equal(linearPriorityNumber("Urgent"), 1)
        assert.equal(linearPriorityNumber("High"), 2)
        assert.equal(linearPriorityNumber("Medium"), 3)
        assert.equal(linearPriorityNumber("Low"), 4)
        assert.equal(linearPriorityNumber("not set"), 0)
        assert.throws(() => linearPriorityNumber("Critical"), /invalid Linear priority/)
        assert.throws(() => linearPriorityNumber("toString"), /invalid Linear priority/)
        assert.doesNotThrow(() => assertConfiguredPriority(linearConfig(), "High"))
        assert.throws(() => assertConfiguredPriority(linearConfig(), "Critical"), /invalid Linear priority/)

        const cwd = temporaryProject()
        try {
            const write = (tracker: unknown) => writeInvalidIntegrations(cwd, { tracker, forge: forgeConfig() })
            write(linearConfig())
            assert.equal(loadTracker(cwd).provider, "linear")

            // piton checks the table; the loader fails with its message, which names the key and line.
            const duplicateStatuses = linearConfig()
            duplicateStatuses.statuses.issues.todo = duplicateStatuses.statuses.issues.backlog
            write(duplicateStatuses)
            assert.throws(
                () => loadTracker(cwd),
                /invalid .*\.piton\/config\.toml: line \d+, tracker\.statuses\.issues: /,
            )

            const missingProjectCanceled = linearConfig()
            delete (missingProjectCanceled.statuses.projects as Partial<typeof statuses>).canceled
            write(missingProjectCanceled)
            assert.throws(() => loadTracker(cwd), /tracker\.statuses\.projects: missing field `canceled`/)

            write({ ...linearConfig(), repository: { owner: "x", repo: "y" } })
            assert.throws(() => loadTracker(cwd), /invalid .*\.piton\/config\.toml/)

            const { phase, ...withoutPhase } = linearConfig()
            write(withoutPhase)
            const loaded = loadTracker(cwd)
            assert.equal(loaded.provider === "linear" && loaded.phase, undefined)

            write({ ...withoutPhase, phase: { issues: phase.issues } })
            assert.throws(() => loadTracker(cwd), /invalid .*\.piton\/config\.toml/)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("reads GitHub mappings with their scopes, Phase optional", async () => {
        // piton's config module checks the mappings (distinct options and fields); see its tracker tests.
        const cwd = temporaryProject()
        try {
            const writeConfig = (tracker: unknown) => writeProjectConfig(cwd, { tracker, forge: forgeConfig() })

            const separateScope = config("issue")
            separateScope.fields.priority.field = separateScope.fields.status.field
            writeConfig(separateScope)
            assert.equal(loadTracker(cwd).provider, "github")

            writeConfig(config("project", false))
            assert.equal(loadTracker(cwd).provider, "github")

            const withoutPhase = config("project")
            delete (withoutPhase.fields as { phase?: unknown }).phase
            writeConfig(withoutPhase)
            const loaded = loadTracker(cwd)
            assert.equal(loaded.provider === "github" && loaded.fields.phase, undefined)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("reads tracker and forge configuration without provider preflight", async () => {
        const cwd = temporaryProject()
        try {
            prepareWorkflowProject(cwd)
            prepareArtifactPersistence(cwd)
            const result = await buildIntegrationContext(
                { cwd } as ExtensionContext,
                { operation: "inspect", target: "current" },
                mcpTools,
            )
            assert.deepEqual(result.roles.tracker, {
                state: "enabled",
                provider: "github",
                config: config(),
            })
            assert.deepEqual(result.roles.forge, {
                state: "enabled",
                provider: "github",
                config: forgeConfig(),
            })
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("returns only what each operation uses", async () => {
        const cwd = temporaryProject()
        try {
            const tracker = {
                ...config(),
                labels: {
                    groups: {
                        ...kindLabels().groups,
                        area: {
                            appliesTo: ["epic", "deliverable"],
                            cardinality: "oneOrMore",
                            values: { cli: { name: "Area: CLI", color: "#000000", description: "The CLI." } },
                        },
                        gate: {
                            appliesTo: ["deliverable"],
                            cardinality: "zeroOrMore",
                            values: { plan: { name: "Gate: Plan", color: "#000000", description: "Waits." } },
                        },
                    },
                },
            }
            prepareWorkflowProject(cwd, tracker)
            prepareArtifactPersistence(cwd)
            const entityDir = await writeGitHubTaskEntity(cwd)
            const ctx = { cwd } as ExtensionContext
            const inputs: Parameters<typeof buildIntegrationContext>[1][] = [
                { operation: "inspect", target: "current" },
                queueSelection,
                { operation: "adopt", entity: "task" },
                { operation: "initialize", entityDir },
                { operation: "resume", entityDir },
                { operation: "artifactProjection", entityDir },
                { operation: "pullRequest", entityDir },
                { operation: "shippingRead", entityDir },
                { operation: "lifecycleMutation", entityDir, lifecycle: "inReview" },
                { operation: "priorityMutation", entityDir, priority: "High" },
                { operation: "labelMutation", entityDir, current: { provider: "github", names: [] } },
            ]
            const parts = Object.fromEntries(
                await Promise.all(
                    inputs.map(async (input) => {
                        const context = (await buildIntegrationContext(ctx, input, mcpTools)) as Record<string, unknown>
                        const rest = Object.keys(context).filter(
                            (key) => !["state", "operation", "target", "projectRoot"].includes(key),
                        )
                        return [input.operation, rest.sort()]
                    }),
                ),
            )
            assert.deepEqual(parts, {
                // Only inspection carries the full configuration, label catalog included.
                inspect: ["roles"],
                queueIntake: ["labels", "tracker"],
                adopt: ["labelGroups", "tracker"],
                initialize: ["blockers", "forge", "phase", "tracker"],
                resume: ["blockers", "entity", "forge", "phase", "tracker"],
                artifactProjection: ["publication"],
                pullRequest: ["delivery", "forge"],
                shippingRead: ["afterDone", "delivery", "forge"],
                // Field writes return only the call: a whole Task's Done report comes from shipping.
                lifecycleMutation: ["mutation"],
                priorityMutation: ["mutation"],
                labelMutation: ["labelMutation"],
            })
            const inspected = await buildIntegrationContext(ctx, { operation: "inspect", target: "current" }, mcpTools)
            assert.ok(inspected.roles.tracker.state === "enabled" && "labels" in inspected.roles.tracker.config)

            // Compact replies keep where the agent's own provider calls go, never the value maps.
            const resumed = await buildIntegrationContext(ctx, { operation: "resume", entityDir }, mcpTools)
            assert.ok(resumed.tracker.state === "enabled" && resumed.tracker.provider === "github")
            assert.deepEqual(
                [resumed.tracker.mcpServer, resumed.tracker.project, resumed.tracker.fields],
                [
                    tracker.mcpServer,
                    tracker.project,
                    {
                        status: "Status",
                        priority: { scope: tracker.fields.priority.scope, field: "Priority" },
                        phase: "Phase",
                    },
                ],
            )
            assert.deepEqual(resumed.phase, { state: "configured", provider: "github", field: "Phase" })
            const adopted = await buildIntegrationContext(ctx, { operation: "adopt", entity: "task" }, mcpTools)
            assert.ok(adopted.tracker.provider === "github")
            assert.deepEqual(
                [adopted.tracker.queue, adopted.tracker.priorities],
                [{ backlog: "Backlog", todo: "Todo" }, tracker.fields.priority.values],
            )
            const shipping = await buildIntegrationContext(ctx, { operation: "shippingRead", entityDir }, mcpTools)
            assert.deepEqual(
                [shipping.forge.state === "enabled" && shipping.forge.repository, shipping.delivery.kind],
                [forgeConfig().repository, "task"],
            )

            // The tool the agent already calls at each point names the blocker step and the item.
            const step = async (input: Parameters<typeof buildIntegrationContext>[1], key: string) =>
                ((await buildIntegrationContext(ctx, input, mcpTools)) as Record<string, unknown>)[key] as {
                    tool: string
                    item: unknown
                }
            assert.deepEqual(
                [await step({ operation: "resume", entityDir }, "blockers")].map(({ tool, item }) => [tool, item]),
                [["read_blockers", { issue: "#42" }]],
            )
            assert.deepEqual(
                [await step({ operation: "shippingRead", entityDir }, "afterDone")].map(({ tool, item }) => [
                    tool,
                    item,
                ]),
                [["read_blocked_items", { issue: "#42" }]],
            )
            // An Epic's completion is a lifecycle change, so its report rides with Done; other targets and Priority
            // carry none.
            const epicDir = await writeEntity(
                cwd,
                "epic",
                "41-rollout",
                {
                    provider: "github",
                    repository: { owner: "alex", repo: "example" },
                    external: { issueNumber: 41 },
                    planComment: { state: "unpublished" },
                },
                "rollout",
            )
            const lifecycle = { operation: "lifecycleMutation", entityDir: epicDir, lifecycle: "done" } as const
            assert.deepEqual(
                [await step(lifecycle, "afterDone")].map(({ tool, item }) => [tool, item]),
                [["read_blocked_items", { issue: "#41" }]],
            )
            assert.deepEqual(await step(lifecycle, "mutation"), {
                tool: fixtureToolName("github", "projects_write"),
                arguments: {
                    method: "update_project_item",
                    owner: "alex",
                    owner_type: "user",
                    project_number: 3,
                    item_owner: "alex",
                    item_repo: "example",
                    issue_number: 41,
                    updated_field: { name: "Status", value: statuses.done },
                },
            })
            assert.equal(await step({ ...lifecycle, lifecycle: "inProgress" }, "afterDone"), undefined)
            assert.equal(
                await step({ operation: "priorityMutation", entityDir: epicDir, priority: "Low" }, "afterDone"),
                undefined,
            )

            // A Task in parts: shipping a part leads to record_task_part, never Done; Done is a lifecycle change that
            // needs the Task between parts with a merged part, and closes the GitHub issue.
            const absolute = path.join(cwd, entityDir)
            const whole = await readEntityStatus(absolute)
            if (whole.entity !== "task") throw new Error("a Task")
            const writeParts = (parts: NonNullable<typeof whole.parts>) =>
                writeEntityStatus(absolute, { ...whole, parts })
            const merged = {
                branch: whole.branch.name,
                title: "Low-risk part",
                pullRequest: { number: 5, url: "https://github.com/alex/example/pull/5" },
                outcome: "merged" as const,
            }
            await writeParts({ shipped: [], current: { state: "working", branch: whole.branch.name } })
            const partShipping = (await buildIntegrationContext(
                ctx,
                { operation: "shippingRead", entityDir },
                mcpTools,
            )) as Record<string, unknown>
            assert.equal("afterDone" in partShipping, false)
            assert.equal((partShipping.afterMerge as { tool: string }).tool, "record_task_part")
            const taskLifecycle = { operation: "lifecycleMutation", entityDir, lifecycle: "done" } as const
            const done = async () =>
                (await buildIntegrationContext(ctx, taskLifecycle, mcpTools)) as Record<string, unknown>
            const completion = async () =>
                (await done()).partsCompletion as {
                    state: string
                    reason?: string
                    closeIssue?: { tool: string; arguments: Record<string, unknown> }
                }
            // A blocked completion has no Status write to run.
            assert.match((await completion()).reason ?? "", /isn't finished/)
            assert.equal("mutation" in (await done()), false)
            // Another target is an ordinary write while a part is in progress.
            const inReview = (await step({ ...taskLifecycle, lifecycle: "inReview" }, "mutation")) as unknown as {
                arguments: { updated_field: unknown }
            }
            assert.deepEqual(inReview.arguments.updated_field, { name: "Status", value: statuses.inReview })
            // A part PR the daemon found on the forge (shipped from another checkout) is recorded first, as part 1: the
            // finished part still pairs with the PR from its own branch.
            await relations(cwd).pullRequestRecorded({
                directory: absolute,
                repository: "alex/example",
                number: 4,
                url: "https://github.com/alex/example/pull/4",
                head: `${whole.branch.name}-elsewhere`,
                target: whole.branch.target,
                part: { title: "Shipped elsewhere" },
            })
            // The finished part's PR is the Task's part 2.
            await relations(cwd).pullRequestRecorded({
                directory: absolute,
                repository: "alex/example",
                ...merged.pullRequest,
                head: merged.branch,
                target: whole.branch.target,
                part: { title: merged.title },
            })
            await writeParts({ shipped: [{ ...merged, outcome: "dropped" }], current: { state: "between" } })
            assert.match((await completion()).reason ?? "", /no part has merged/)
            await writeParts({ shipped: [merged], current: { state: "between" } })
            const read = await readEntityStatus(absolute)
            assert.deepEqual(read.entity === "task" ? read.parts?.shipped : undefined, [merged])
            assert.equal((await completion()).state, "ready")
            assert.equal("mutation" in (await done()), true)
            assert.deepEqual((await completion()).closeIssue, {
                tool: fixtureToolName("github", "issue_write"),
                arguments: {
                    method: "update",
                    owner: "alex",
                    repo: "example",
                    issue_number: 42,
                    state: "closed",
                    state_reason: "completed",
                },
            })
            assert.deepEqual(
                [await step(taskLifecycle, "afterDone")].map(({ tool, item }) => [tool, item]),
                [["read_blocked_items", { issue: "#42" }]],
            )

            // Adoption lists each group for the item type by label name, without setup-only fields.
            const { epic: _epic, ...deliverableKinds } = kindLabelNames
            assert.deepEqual(
                (await buildIntegrationContext(ctx, { operation: "adopt", entity: "task" }, mcpTools)).labelGroups,
                {
                    kind: { cardinality: "exactlyOne", values: deliverableKinds },
                    area: { cardinality: "oneOrMore", values: { cli: "Area: CLI" } },
                    gate: { cardinality: "zeroOrMore", values: { plan: "Gate: Plan" } },
                },
            )
            assert.deepEqual(
                (await buildIntegrationContext(ctx, { operation: "adopt", entity: "epic" }, mcpTools)).labelGroups,
                {
                    kind: { cardinality: "exactlyOne", values: { epic: kindLabelNames.epic } },
                    area: { cardinality: "oneOrMore", values: { cli: "Area: CLI" } },
                },
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("renders entity provider bodies with only same-repository GitHub closing references", async () => {
        const cwd = temporaryProject()
        try {
            prepareWorkflowProject(cwd)
            prepareArtifactPersistence(cwd)
            const entityDir = await writeGitHubTaskEntity(cwd)
            const ctx = { cwd } as ExtensionContext
            const source = "# Result\n\n## Overview\n\nDelivered.\n\n## Verification\n\nTests passed.\n"
            const trackerBody =
                "# Plan\n\nDelivered.\n\n<details>\n<summary>Full plan</summary>\n\n## Verification\n\nTests passed.\n\n</details>"
            const prBody =
                "## Overview\n\nDelivered.\n\n<hr />\n\n<details>\n<summary>Verification</summary>\n\nTests passed.\n\n</details>"

            assert.equal(
                await renderEntityProviderBody(ctx, {
                    entityDir,
                    destination: "tracker",
                    source,
                }),
                trackerBody,
            )
            assert.equal(
                await renderEntityProviderBody(ctx, {
                    entityDir,
                    destination: "pullRequest",
                    source,
                }),
                `${prBody}\n\n---\n\nCloses #42`,
            )
            // A part of a Task that ships in parts refers to the issue without closing it, working or between parts.
            const absolute = path.join(cwd, entityDir)
            const whole = await readEntityStatus(absolute)
            if (whole.entity !== "task") throw new Error("a Task")
            await writeEntityStatus(absolute, {
                ...whole,
                parts: { shipped: [], current: { state: "working", branch: "42-github-provider" } },
            })
            assert.equal(
                await renderEntityProviderBody(ctx, { entityDir, destination: "pullRequest", source }),
                `${prBody}\n\n---\n\nPart of #42`,
            )
            const pullRequest = { number: 5, url: "https://github.com/alex/example/pull/5" }
            await relations(cwd).pullRequestRecorded({
                directory: absolute,
                repository: "alex/example",
                ...pullRequest,
                head: "42-github-provider",
                target: "main",
                part: { title: "Low-risk part" },
            })
            await writeEntityStatus(absolute, {
                ...whole,
                parts: {
                    shipped: [{ branch: "42-github-provider", title: "Low-risk part", pullRequest, outcome: "merged" }],
                    current: { state: "between" },
                },
            })
            assert.equal(
                await renderEntityProviderBody(ctx, { entityDir, destination: "pullRequest", source }),
                `${prBody}\n\n---\n\nPart of #42`,
            )
            await writeEntityStatus(absolute, whole)

            writeProjectConfig(cwd, {
                tracker: config("project"),
                forge: { ...forgeConfig(), repository: { owner: "alex", repo: "other" } },
            })
            assert.equal(
                await renderEntityProviderBody(ctx, {
                    entityDir,
                    destination: "pullRequest",
                    source,
                }),
                prBody,
            )
            // From another repository, a part names the issue's repository: GitHub can't close it from there anyway.
            // The Task's own record keeps its finished part; reading it back with another forge repository is a write
            // the record refuses (a Task's forge intent is its configured repository), so the part is the working one.
            await relations(cwd).pullRequestForgotten(absolute, "alex/example", 5)
            await writeEntityStatus(absolute, {
                ...whole,
                parts: { shipped: [], current: { state: "working", branch: "42-github-provider" } },
            })
            assert.equal(
                await renderEntityProviderBody(ctx, { entityDir, destination: "pullRequest", source }),
                `${prBody}\n\n---\n\nPart of alex/example#42`,
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("returns the rendered PR body as the tool's text, ready to publish unchanged", async () => {
        const cwd = temporaryProject()
        try {
            prepareWorkflowProject(cwd)
            prepareArtifactPersistence(cwd)
            const entityDir = await writeGitHubTaskEntity(cwd)
            const ctx = { cwd } as ExtensionContext
            type Tool = Parameters<ExtensionAPI["registerTool"]>[0]
            const tools = new Map<string, Tool>()
            registerIntegrations({
                events: { on: () => () => {} },
                on: () => {},
                registerCommand: () => {},
                registerTool: (tool: Tool) => tools.set(tool.name, tool),
            } as unknown as ExtensionAPI)
            const input = {
                entityDir,
                destination: "pullRequest" as const,
                source: "# Result\n\n## Overview\n\nDelivered.\n\n## Verification\n\nTests passed.\n",
            }
            const result = await tools
                .get("render_provider_body")!
                .execute("render", input, undefined, undefined, withToolExecution(ctx))
            const markdown = await renderEntityProviderBody(ctx, input)
            assert.deepEqual(result.content, [{ type: "text", text: markdown }])
            assert.deepEqual(result.details, { markdown })
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("keeps every reply on a Task's path under 1.5 KB", async () => {
        const LIMIT = 1536
        for (const provider of ["github", "linear"] as const) {
            const cwd = temporaryProject()
            try {
                const tracker =
                    provider === "github"
                        ? config()
                        : { ...linearConfig(), labels: { groups: { kind: linearKindGroup() } } }
                prepareWorkflowProject(cwd, tracker)
                prepareArtifactPersistence(cwd)
                const entityDir =
                    provider === "github" ? await writeGitHubTaskEntity(cwd) : await writeLinearTaskEntity(cwd)
                const ctx = { cwd } as ExtensionContext
                const inputs: Parameters<typeof buildIntegrationContext>[1][] = [
                    { operation: "adopt", entity: "task" },
                    { operation: "initialize", entityDir },
                    { operation: "resume", entityDir },
                    { operation: "artifactProjection", entityDir },
                    { operation: "pullRequest", entityDir },
                    { operation: "shippingRead", entityDir },
                    { operation: "lifecycleMutation", entityDir, lifecycle: "inReview" },
                    { operation: "priorityMutation", entityDir, priority: "High" },
                ]
                for (const input of inputs) {
                    // Tools send their replies as compact JSON.
                    const bytes = Buffer.byteLength(JSON.stringify(await buildIntegrationContext(ctx, input, mcpTools)))
                    assert.ok(bytes <= LIMIT, `${provider} ${input.operation} replies ${bytes} bytes`)
                }
            } finally {
                fs.rmSync(cwd, { recursive: true, force: true })
            }
        }
    })

    it("keeps Linear tracker and GitHub forge contexts independent", async () => {
        const cwd = temporaryProject()
        try {
            prepareWorkflowProject(cwd, linearConfig())
            prepareArtifactPersistence(cwd)
            const entityDir = await writeLinearTaskEntity(cwd)
            const ctx = { cwd } as ExtensionContext

            const trackerSide = await buildIntegrationContext(ctx, queueSelection, mcpTools)
            assert.equal(trackerSide.tracker.provider, "linear")
            assert.ok(!("forge" in trackerSide))
            const resumeSide = await buildIntegrationContext(ctx, { operation: "resume", entityDir }, mcpTools)
            assert.equal(resumeSide.tracker.state, "enabled")
            assert.equal(resumeSide.forge.state, "enabled")
            const forgeSide = await buildIntegrationContext(ctx, { operation: "pullRequest", entityDir }, mcpTools)
            assert.ok(!("tracker" in forgeSide))
            assert.equal(forgeSide.forge.state, "enabled")

            // A Linear Epic is a Project: adoption checks it against the Project states, not the issue Statuses.
            const linear = linearConfig()
            writeProjectConfig(cwd, {
                tracker: {
                    ...linear,
                    statuses: { ...linear.statuses, projects: { ...linear.statuses.projects, todo: "Planned" } },
                },
            })
            const queue = async (entity: "epic" | "task") => {
                const adopted = await buildIntegrationContext(ctx, { operation: "adopt", entity }, mcpTools)
                return "queue" in adopted.tracker ? adopted.tracker.queue.todo : undefined
            }
            assert.deepEqual([await queue("epic"), await queue("task")], ["Planned", "Todo"])
            assert.equal(
                await renderEntityProviderBody(ctx, {
                    entityDir,
                    destination: "pullRequest",
                    source: "# Result\n\n## Overview\n\nDelivered.\n\n## Verification\n\nTests passed.\n",
                }),
                "## Overview\n\nDelivered.\n\n<hr />\n\n<details>\n<summary>Verification</summary>\n\nTests passed.\n\n</details>",
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("runs forge steps with the tracker off, and tracker steps with the forge off", async () => {
        const cwd = temporaryProject()
        try {
            prepareWorkflowProject(cwd)
            prepareArtifactPersistence(cwd)
            const entityDir = await writeGitHubTaskEntity(cwd)
            const ctx = { cwd } as ExtensionContext
            const source = "# Result\n\n## Overview\n\nDelivered.\n\n## Verification\n\nTests passed.\n"

            writeProjectConfig(cwd, { tracker: { provider: "none" } })
            const forgeSide = await buildIntegrationContext(ctx, { operation: "pullRequest", entityDir }, mcpTools)
            assert.equal(forgeSide.forge.state, "enabled")
            const resumed = await buildIntegrationContext(ctx, { operation: "resume", entityDir }, mcpTools)
            assert.equal(resumed.tracker.state, "disabled")
            assert.match(resumed.tracker.state === "disabled" ? resumed.tracker.reason : "", /turned off/)
            await assert.rejects(
                () => buildIntegrationContext(ctx, { operation: "artifactProjection", entityDir }, mcpTools),
                /needs the tracker, which is turned off/,
            )
            // Without a tracker, the PR body has no closing reference.
            assert.doesNotMatch(
                await renderEntityProviderBody(ctx, { entityDir, destination: "pullRequest", source }),
                /Closes/,
            )
            await assert.rejects(
                () => renderEntityProviderBody(ctx, { entityDir, destination: "tracker", source }),
                /needs the tracker/,
            )
            // A PR body needs no entity: an ad-hoc PR renders the same way, without a closing reference.
            assert.equal(
                await renderEntityProviderBody(ctx, { destination: "pullRequest", source }),
                await renderEntityProviderBody(ctx, { entityDir, destination: "pullRequest", source }),
            )
            await assert.rejects(() => renderEntityProviderBody(ctx, { destination: "tracker", source }), /entityDir/)

            writeProjectConfig(cwd, { tracker: config(), forge: { provider: "none" } })
            assert.equal(
                (await buildIntegrationContext(ctx, { operation: "artifactProjection", entityDir }, mcpTools)).state,
                "enabled",
            )
            await assert.rejects(
                () => buildIntegrationContext(ctx, { operation: "pullRequest", entityDir }, mcpTools),
                /needs the forge, which is turned off/,
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("treats a local Task as tracker-off while the forge steps still run", async () => {
        const cwd = temporaryProject()
        try {
            prepareWorkflowProject(cwd)
            prepareArtifactPersistence(cwd)
            const ctx = { cwd } as ExtensionContext
            const { directory: entityDir } = await initializeLocalTask(
                { title: "Local", slug: "local", request: "Local work.", kind: "chore" },
                { cwd, now: new Date("2026-03-04T00:00:00Z") },
            )
            const resumed = await buildIntegrationContext(ctx, { operation: "resume", entityDir }, mcpTools)
            assert.deepEqual(resumed.tracker, {
                state: "disabled",
                reason: "This Task is local: it has no tracker item.",
            })
            assert.ok(!("phase" in resumed))
            assert.equal(
                (await buildIntegrationContext(ctx, { operation: "pullRequest", entityDir }, mcpTools)).forge.state,
                "enabled",
            )
            for (const input of [
                { operation: "artifactProjection", entityDir },
                { operation: "lifecycleMutation", entityDir, lifecycle: "done" },
                { operation: "priorityMutation", entityDir, priority: "High" },
            ] as const)
                await assert.rejects(() => buildIntegrationContext(ctx, input, mcpTools), /this Task is local/)
            assert.doesNotMatch(
                await renderEntityProviderBody(ctx, {
                    entityDir,
                    destination: "pullRequest",
                    source: "# Result\n\n## Overview\n\nDone.\n\n## Verification\n\nRan.\n",
                }),
                /Closes/,
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("renders Epic and Task trackers losslessly without local mutations", async () => {
        const githubEpic = {
            provider: "github",
            repository: { owner: "alex", repo: "example" },
            external: { issueNumber: 7 },
            planComment: { state: "unpublished" },
        }
        const linearEpic = {
            provider: "linear",
            resource: "project",
            external: {
                projectId: "linear-project-uuid",
                createdAt: "2026-10-01T09:00:00.000Z",
            },
            planDocument: { state: "unpublished" },
        }
        for (const provider of ["github", "linear"] as const) {
            for (const entity of ["epic", "task"] as const) {
                const cwd = temporaryProject()
                try {
                    prepareWorkflowProject(cwd, provider === "github" ? config() : linearConfig())
                    prepareArtifactPersistence(cwd)
                    const entityDir =
                        entity === "task"
                            ? provider === "github"
                                ? await writeGitHubTaskEntity(cwd)
                                : await writeLinearTaskEntity(cwd)
                            : provider === "github"
                              ? await writeEntity(cwd, "epic", "7-rollout", githubEpic, "rollout")
                              : await writeEntity(cwd, "epic", "20261001-rollout", linearEpic, "rollout")
                    const before = fileSnapshot(cwd)
                    const overview =
                        "## Overview\n\nExplain the work.\n\n### Plan highlights\n\n- Preserve the contract."
                    const details = "## Scope\n\nKeep every detail and `src/example.ts`."
                    const fold =
                        provider === "github"
                            ? `<details>\n<summary>Full plan</summary>\n\n${details}\n\n</details>`
                            : `>>> Full plan\n\n${details}\n\n>>>`
                    assert.equal(
                        await renderEntityProviderBody({ cwd } as ExtensionContext, {
                            entityDir,
                            destination: "tracker",
                            source: `# Work\n\n${overview}\n\n${details}\n`,
                        }),
                        `${provider === "github" ? "# Plan\n\nExplain the work.\n\n## Highlights\n\n- Preserve the contract." : "Explain the work.\n\n## Highlights\n\n- Preserve the contract."}\n\n${fold}`,
                    )
                    assert.deepEqual(fileSnapshot(cwd), before)
                } finally {
                    fs.rmSync(cwd, { recursive: true, force: true })
                }
            }
        }
    })

    it("returns the saved plan publication state and the call that publishes it", async () => {
        const cwd = temporaryProject()
        try {
            prepareWorkflowProject(cwd, linearConfig())
            prepareArtifactPersistence(cwd)
            const entityDir = await writeLinearTaskEntity(cwd)
            const projection = await buildIntegrationContext(
                { cwd } as ExtensionContext,
                { operation: "artifactProjection", entityDir },
                mcpTools,
            )
            assert.ok("planDocument" in projection.publication)
            assert.deepEqual(projection.publication.planDocument, { state: "unpublished" })
            assert.match(projection.publication.next, /prepare_tracker_publication/)
            assert.deepEqual(Object.keys(projection).sort(), ["operation", "publication", "state"])
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("permits a personal Project to use issue-scoped fields", async () => {
        const cwd = temporaryProject()
        try {
            writeProjectConfig(cwd, {
                tracker: { ...config("issue"), project: { owner: "alex", ownerType: "user", number: 3 } },
                forge: forgeConfig(),
            })
            assert.equal(loadTracker(cwd).provider, "github")
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("validates native Phase through runtime context", async () => {
        const cwd = temporaryProject()
        try {
            prepareWorkflowProject(cwd)
            prepareArtifactPersistence(cwd)
            const entityDir = await writeGitHubTaskEntity(cwd)
            const context = await buildIntegrationContext(
                { cwd } as ExtensionContext,
                {
                    operation: "phaseMutation",
                    entityDir,
                    phase: "execution",
                    lifecycle: "inProgress",
                    native: {
                        provider: "github",
                        current: "Planning",
                        field: { name: "Phase", dataType: "SINGLE_SELECT" },
                    },
                },
                mcpTools,
            )
            assert.partialDeepStrictEqual(context, {
                assignment: { provider: "github", field: "Phase", value: "Execution" },
                nativeChanged: true,
                mutation: { tool: "mcp__github__projects_write" },
            })
            // The Phase and Status each prepared write sets are kept as intent at once; an unchanged Phase keeps nothing.
            const kept = () => fakeDaemon.source(cwd).items.get("github:alex/example#42")
            assert.equal(kept()?.phase?.value, "execution")
            await buildIntegrationContext(
                { cwd } as ExtensionContext,
                { operation: "lifecycleMutation", entityDir, lifecycle: "inReview" },
                mcpTools,
            )
            assert.deepEqual(kept()?.status?.value, { kind: "lifecycle", lifecycle: "in_review" })
            const unchanged = await buildIntegrationContext(
                { cwd } as ExtensionContext,
                {
                    operation: "phaseMutation",
                    entityDir,
                    phase: "selfReview",
                    lifecycle: "inProgress",
                    native: {
                        provider: "github",
                        current: "Self-Review",
                        field: { name: "Phase", dataType: "SINGLE_SELECT" },
                    },
                },
                mcpTools,
            )
            assert.partialDeepStrictEqual(unchanged, { nativeChanged: false })
            assert.equal(kept()?.phase?.value, "execution")
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("prepares GitHub Phase from the Project item read as the MCP returns it", async () => {
        const cwd = temporaryProject()
        try {
            prepareWorkflowProject(cwd)
            prepareArtifactPersistence(cwd)
            const entityDir = await writeGitHubTaskEntity(cwd)
            type Tool = Parameters<ExtensionAPI["registerTool"]>[0]
            const tools = new Map<string, Tool>()
            let publish: ((data: unknown) => void) | undefined
            registerIntegrations({
                events: {
                    on: (event: string, handler: (data: unknown) => void) => {
                        if (event === "mcp:tool-catalog") publish = handler
                        return () => {}
                    },
                },
                on: () => {},
                registerCommand: () => {},
                registerTool: (tool: Tool) => tools.set(tool.name, tool),
            } as unknown as ExtensionAPI)
            publish!(mcpTools)
            const target = {
                server: "github",
                project: { owner: "ALEX", ownerType: "user" as const, number: 3 },
                repository: { owner: "alex", repo: "example" },
                issueNumber: 42,
            }
            const prepare = (native: unknown, phase = "execution") =>
                tools.get("prepare_github_phase_mutation")!.execute(
                    "phase",
                    { entityDir, phase, native },
                    undefined,
                    undefined,
                    withToolExecution({
                        cwd,
                    } as ExtensionContext),
                )
            const update = (value: string | null) => ({
                tool: "mcp__github__projects_write",
                arguments: {
                    method: "update_project_item",
                    owner: "alex",
                    owner_type: "user",
                    project_number: 3,
                    item_owner: "alex",
                    item_repo: "example",
                    issue_number: 42,
                    updated_field: { name: "Phase", value },
                },
            })
            const prepared = await prepare(githubPhaseReads(target))
            // The call is top-level `mutation`, as every prepare tool returns it (#301).
            assert.partialDeepStrictEqual(prepared.details, {
                assignment: { provider: "github", field: "Phase", value: "Execution" },
                nativeChanged: true,
                mutation: update("Execution"),
            })
            // Lifecycle comes from the item's Status.
            const cleared = await prepare(githubPhaseReads(target, null, "Done"), "none")
            assert.partialDeepStrictEqual(cleared.details, {
                assignment: { provider: "github", field: "Phase", value: null },
                nativeChanged: false,
            })
            assert.equal("mutation" in (cleared.details as object), false)
            // Phase shows only In Progress work, and In Progress work always shows one.
            await assert.rejects(prepare(githubPhaseReads(target, null, "Done")), /none/)
            await assert.rejects(prepare(githubPhaseReads(target), "none"), /In Progress/)
            const inReview = await prepare(githubPhaseReads(target, "Execution", "In Review"), "none")
            assert.partialDeepStrictEqual(inReview.details, {
                assignment: { provider: "github", field: "Phase", value: null },
                nativeChanged: true,
                mutation: update(null),
            })
            await assert.rejects(prepare(githubPhaseReads({ ...target, issueNumber: 43 })), /durable issue/)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("decides plan approval for a Task from its labels, and refuses an Epic", async () => {
        const cwd = temporaryProject()
        try {
            const gate = {
                appliesTo: ["deliverable"],
                cardinality: "zeroOrMore",
                values: { plan: { name: "Gate: Plan", color: "#1D76DB", description: "" } },
            }
            const tracker = config()
            prepareWorkflowProject(cwd, {
                ...tracker,
                labels: { groups: { ...tracker.labels!.groups, gate } },
            })
            prepareArtifactPersistence(cwd)
            const work = await writeGitHubTaskEntity(cwd)
            const epic = await writeEntity(
                cwd,
                "epic",
                "7-epic",
                {
                    provider: "github",
                    repository: { owner: "alex", repo: "example" },
                    external: { issueNumber: 7 },
                    planComment: { state: "unpublished" },
                },
                "epic",
            )
            type Tool = Parameters<ExtensionAPI["registerTool"]>[0]
            const tools = new Map<string, Tool>()
            registerIntegrations({
                events: { on: () => () => {} },
                on: () => {},
                registerCommand: () => {},
                registerTool: (tool: Tool) => tools.set(tool.name, tool),
            } as unknown as ExtensionAPI)
            const inspect = (entityDir: string, names: string[]) =>
                tools
                    .get("inspect_gate")!
                    .execute(
                        "gate",
                        { entityDir, gate: "plan", current: { provider: "github", names } },
                        undefined,
                        undefined,
                        withToolExecution({ cwd } as ExtensionContext),
                    )
            assert.deepEqual((await inspect(work, ["Kind: Feature", "Gate: Plan"])).details, {
                gate: "awaitApproval",
                label: "Gate: Plan",
            })
            assert.equal(((await inspect(work, ["Kind: Feature"])).details as { gate: string }).gate, "continue")
            await assert.rejects(inspect(epic, ["Gate: Plan"]), /Epic plan always waits/)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("calculates Linear whole-label updates through runtime context", async () => {
        const cwd = temporaryProject()
        try {
            prepareWorkflowProject(cwd, linearConfig())
            prepareArtifactPersistence(cwd)
            const entityDir = await writeLinearTaskEntity(cwd)
            const base = {
                team: null,
                parentId: null,
                isGroup: false,
                groupType: null,
                retiredAt: null,
            }
            const context = await buildIntegrationContext(
                { cwd } as ExtensionContext,
                {
                    operation: "phaseMutation",
                    entityDir,
                    phase: "execution",
                    lifecycle: "inProgress",
                    native: {
                        provider: "linear",
                        applied: ["customer", "planning"],
                        catalog: [
                            {
                                ...base,
                                id: "group",
                                name: "Phase",
                                isGroup: true,
                                groupType: "singleSelect",
                            },
                            ...Object.entries(phaseValues).map(([id, name]) => ({
                                ...base,
                                id,
                                name,
                                parentId: "group",
                            })),
                        ],
                    },
                },
                mcpTools,
            )
            assert.partialDeepStrictEqual(context, {
                assignment: { provider: "linear", labels: ["customer", "execution"] },
                nativeChanged: true,
                mutation: {
                    tool: "mcp__linear__save_issue",
                    arguments: { id: "linear-uuid", labels: ["customer", "execution"] },
                },
            })
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("fails loudly with piton's message for invalid configuration, without substituting labels", async () => {
        // piton's config module owns the tracker's rules and their tests; the loader only surfaces its errors.
        const cwd = temporaryProject()
        try {
            const valid = config("project")
            const write = (tracker: unknown) => writeInvalidIntegrations(cwd, { tracker, forge: forgeConfig() })
            const { audit, ...otherKinds } = kindLabelNames
            write({
                ...valid,
                labels: kindLabels({ ...otherKinds, review: audit } as unknown as typeof kindLabelNames),
            })
            assert.throws(() => loadTracker(cwd), /line \d+, tracker\.labels\.groups\.kind\.values: /)
            write({ ...valid, fields: { ...valid.fields, type: { scope: "project", field: "Kind" } } })
            assert.throws(() => loadTracker(cwd), /tracker\.fields\.type: unknown field/)
            // The labels' old shape is an unknown key.
            write({ ...valid, labels: { kind: { epic: "Kind: Epic" } } })
            assert.throws(() => loadTracker(cwd), /tracker\.labels\.kind: unknown field/)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })
})
