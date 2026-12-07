import "./host-runtime.ts"
import { writeInvalidIntegrations, writeProjectConfig } from "./config-fixture.ts"
import { writeConfig } from "./host-runtime.ts"

import assert from "node:assert/strict"
import * as cp from "node:child_process"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import { createEventBus, type ExtensionAPI, type ExtensionContext } from "@earendil-works/pi-coding-agent"
import { MCP_TOOL_CATALOG_EVENT, type McpToolMetadata } from "../extensions/__lib/mcp.ts"
import { resolveMode, type Mode } from "../extensions/permissions/rules.ts"
import { prepareArtifactPersistence } from "../workflows/extensions/__lib/project-config.ts"
import { buildIntegrationContext, IntegrationContextValidator } from "../workflows/extensions/integrations/index.ts"
import {
    parseIncomingReference,
    incomingPullRequestContext,
    incomingRevision,
    sameIncomingAddress,
    sameIncomingRevision,
    resolveIncomingLocalPath,
    incomingLocalDirectory,
} from "../workflows/extensions/integrations/forge/github/incoming-pr-context.ts"
import {
    preparePullRequestReview,
    validatePullRequestDossier,
    registerPullRequestReview,
    ReviewPullRequestValidator,
} from "../workflows/extensions/review/pull-request.ts"
import { executeReviewRound, recordRoundResponse } from "../extensions/review/engine/round.ts"
import { REVIEW_CREDIBLE_CASE_INSTRUCTIONS } from "../extensions/review/engine/prompt.ts"
import { buildReviewerArgs } from "../extensions/review/engine/agent.ts"
import registerPr from "../workflows/extensions/pr/index.ts"
import { INCOMING_CHECKOUT_TOOLS } from "../workflows/extensions/pr/operations.ts"
import { startPrReview } from "../workflows/extensions/pr/start.ts"
import { shipIncomingPr } from "../workflows/extensions/pr/ship.ts"
import { withToolExecution } from "./extension-context-fixture.ts"

import { minimalTracker } from "./workflow-phase-fixtures.ts"
import { fixtureToolName, workflowMcpCatalog } from "./mcp-catalog-fixture.ts"

const mcpTools = workflowMcpCatalog("contributions")
const isolatedReviewerEnvironment = {
    defaultProvider: undefined,
    defaultModel: undefined,
    claudeCode: { kind: "unavailable" },
} as const

const forge = {
    provider: "github" as const,
    mcpServer: "contributions",
    repository: { owner: "upstream", repo: "app" },
}
const baseSha = "a".repeat(40)
const headSha = "b".repeat(40)
function evidence() {
    return {
        tool: fixtureToolName(forge.mcpServer, "pull_request_read"),
        arguments: { method: "get", owner: "upstream", repo: "app", pullNumber: 12 },
        response: {
            number: 12,
            html_url: "https://github.com/upstream/app/pull/12",
            title: "A contribution",
            state: "open",
            draft: false,
            base: {
                ref: "main",
                sha: baseSha,
                repo: { owner: { login: "upstream" }, name: "app", full_name: "upstream/app" },
            },
            head: {
                ref: "main",
                sha: headSha,
                repo: { owner: { login: "contributor" }, name: "app", full_name: "contributor/app" },
            },
        },
    }
}
function mcpEvidence() {
    const expanded = evidence()
    return {
        ...expanded,
        response: {
            ...expanded.response,
            base: { ...expanded.response.base, repo: { full_name: expanded.response.base.repo.full_name } },
            head: { ...expanded.response.head, repo: { full_name: expanded.response.head.repo.full_name } },
        },
    }
}
function dossier() {
    return "# Evidence\n\n## Requirements\n\nRequired behavior and trusted decisions.\n\n## Changes and surrounding code\n\nExact-revision source and consumers.\n\n## Reviews and discussion\n\nNo earlier concerns.\n\n## CI evidence\n\nCI passed on the head SHA; not locally run.\n\n## Limitations\n\nBinary asset not inspected.\n\n## Verification not run\n\nTests, builds, installs: #37 isolated execution unavailable.\n"
}
function fixture() {
    const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "incoming-pr-test-")))
    const git = (...args: string[]) =>
        cp.execFileSync("git", args, { cwd: root, encoding: "utf-8", stdio: ["ignore", "pipe", "pipe"] }).trim()
    git("init", "-b", "main")
    git("config", "user.name", "Fixture")
    git("config", "user.email", "fixture@example.com")
    fs.writeFileSync(path.join(root, ".gitignore"), "/.piton/.local\n")
    fs.writeFileSync(path.join(root, "README.md"), "Trusted fixture\n")
    git("add", ".gitignore", "README.md")
    git("commit", "-m", "fixture")
    fs.mkdirSync(path.join(root, ".piton"))
    writeProjectConfig(root, { branchFormat: "identifier-title", tracker: minimalTracker(), forge })
    prepareArtifactPersistence(root)
    return { root, git, close: () => fs.rmSync(root, { recursive: true, force: true }) }
}
function inspection(root: string) {
    const selected = parseIncomingReference("#12", forge.repository)
    const dossierPath = path.join(incomingLocalDirectory(selected), "inspection.md")
    fs.mkdirSync(path.dirname(path.join(root, dossierPath)), { recursive: true })
    fs.writeFileSync(path.join(root, dossierPath), dossier())
    return { reference: "#12", evidence: mcpEvidence(), dossierPath, sourcePaths: [] as string[] }
}

describe("incoming PR identity and context", () => {
    it("normalizes full_name-only MCP repository evidence", () => {
        const selected = parseIncomingReference("#12", forge.repository)
        const minimal = mcpEvidence()
        const revision = incomingRevision(forge, selected, minimal, mcpTools)
        assert.deepEqual(revision, incomingRevision(forge, selected, evidence(), mcpTools))
        assert.deepEqual(revision.base.repository, { owner: "upstream", repo: "app" })
        assert.deepEqual(revision.head.repository, { owner: "contributor", repo: "app" })
        minimal.response.head.repo.full_name = "upstream/app"
        assert.deepEqual(incomingRevision(forge, selected, minimal, mcpTools).head.repository, selected.repository)
        for (const invalid of [
            "upstream",
            "upstream/app/extra",
            "/app",
            "upstream/",
            "upstream/..",
            "upstream/%2e%2e",
        ]) {
            minimal.response.head.repo.full_name = invalid
            assert.throws(() => incomingRevision(forge, selected, minimal, mcpTools), invalid)
        }
    })

    it("distinguishes stable PR addressing from exact provider revision identity", () => {
        const original = incomingRevision(forge, parseIncomingReference("#12", forge.repository), evidence(), mcpTools)
        const updated = {
            ...original,
            base: { ...original.base, sha: "c".repeat(40) },
            head: { ...original.head, sha: "d".repeat(40) },
        }
        assert.equal(sameIncomingAddress(original, updated), true)
        assert.equal(sameIncomingRevision(original, updated), false)
        for (const changed of [
            { ...updated, mcpServer: "other" },
            { ...updated, base: { ...updated.base, ref: "other" } },
            { ...updated, head: { ...updated.head, ref: "other" } },
            { ...updated, head: { ...updated.head, repository: updated.base.repository } },
        ])
            assert.equal(sameIncomingAddress(original, changed), false)
    })

    it("preserves consistency checks for supplied expanded repository metadata", () => {
        const selected = parseIncomingReference("#12", forge.repository)
        for (const branch of ["base", "head"] as const) {
            const wrongName = evidence()
            wrongName.response[branch].repo.name = "other"
            assert.throws(() => incomingRevision(forge, selected, wrongName, mcpTools), /does not match name/)
            const wrongOwner = evidence()
            wrongOwner.response[branch].repo.owner.login = "other"
            assert.throws(() => incomingRevision(forge, selected, wrongOwner, mcpTools), /does not match owner/)
        }
    })

    it("resolves short numbers and accepts only URLs targeting the configured repository", () => {
        const selected = parseIncomingReference(" #12 ", forge.repository)
        assert.deepEqual(selected.repository, forge.repository)
        for (const suffix of ["", "/", "?tab=files", "#discussion_r123", "/?tab=files#comment"]) {
            const url = parseIncomingReference(`https://github.com/Upstream/App/pull/23${suffix}`, forge.repository)
            assert.deepEqual(url, {
                repository: forge.repository,
                number: 23,
                url: "https://github.com/upstream/app/pull/23",
            })
        }
        for (const foreign of ["https://github.com/other/app/pull/12", "https://github.com/upstream/other/pull/12"]) {
            assert.throws(
                () => parseIncomingReference(foreign, forge.repository),
                /must target the configured repository/,
            )
        }
        for (const bad of [
            "",
            "12",
            "#0",
            "#-1",
            "#9007199254740992",
            "#12 extra",
            "http://github.com/a/b/pull/1",
            "https://example.com/a/b/pull/1",
            "https://github.com/a/b/issues/1",
            "https://github.com/a/../pull/1",
            "https://github.com/a/%2e%2e/pull/1",
            "https://github.com/a/b/pull/1/files",
            "https://github.com/a/b/pull/9007199254740992",
        ]) {
            assert.throws(() => parseIncomingReference(bad, forge.repository), bad)
        }
    })

    it("requires no tracker or entity and leaves Git unchanged", () => {
        const f = fixture()
        try {
            const before = [
                f.git("branch", "--show-current"),
                f.git("status", "--porcelain"),
                f.git("ls-files", "--stage"),
            ]
            const result = buildIntegrationContext(
                { cwd: f.root } as ExtensionContext,
                {
                    operation: "incomingPullRequest",
                    reference: "#12",
                },
                mcpTools,
            )
            assert.equal(result.roles.forge.config.mcpServer, "contributions")
            if (result.incomingPullRequest.read.state !== "available")
                assert.fail("Expected the configured PR read tool")
            assert.equal(result.incomingPullRequest.read.tool, "mcp__contributions__pull_request_read")
            assert.equal(result.incomingPullRequest.localDirectory, ".piton/.local/pull-requests/12")
            assert.equal(result.incomingPullRequest.reviewsDirectory, ".piton/.local/pull-requests/12/reviews")
            assert.deepEqual(result.safety.checkout.tools, INCOMING_CHECKOUT_TOOLS)
            assert.equal(result.safety.checkout.tools.prepare, "prepare_incoming_pr_checkout")
            assert.equal(result.safety.checkout.tools.rebase, "rebase_incoming_pr")
            assert.match(result.safety.checkout.orchestration, /Never reconstruct this Git orchestration in Bash/)
            assert.deepEqual(
                result.safety.checkout.scale.map(({ score }) => score),
                [1, 2, 3, 4, 5],
            )
            assert.deepEqual(
                result.safety.checkout.scale.map(({ label }) => label),
                ["malicious", "suspicious", "inconclusive", "concerns", "safe"],
            )
            assert.match(result.safety.checkout.assessment, /Checkout safety: N\/5 \(label\)/)
            assert.match(result.safety.checkout.assessment, /Checkout safety: 5\/5 \(safe\)/)
            assert.match(result.safety.checkout.scale[0].meaning, /Clear malicious/)
            assert.match(result.safety.checkout.scale[2].meaning, /Inconclusive/)
            assert.match(result.safety.checkout.scale[4].meaning, /No malicious indicators/)
            assert.match(result.safety.checkout.assessment, /not a guarantee/)
            assert.match(result.safety.checkout.approval, /Every score requires/)
            assert.match(
                result.safety.checkout.rebase,
                /Observe actual target\/contributor tips separately from unchanged provider evidence/,
            )
            assert.match(result.safety.checkout.rebase, /Never use plain --force/)
            assert.throws(
                () => incomingPullRequestContext(f.root, "https://github.com/other/app/pull/12", mcpTools),
                /configured repository/,
            )
            assert.equal("entity" in result, false)
            assert.equal(fs.existsSync(path.join(f.root, ".piton/.local/tasks")), false)
            assert.deepEqual(
                [f.git("branch", "--show-current"), f.git("status", "--porcelain"), f.git("ls-files", "--stage")],
                before,
            )
            assert.equal(
                IntegrationContextValidator.check({
                    operation: "incomingPullRequest",
                    reference: "#12",
                    entityDir: "fake",
                }),
                false,
            )
            const forge = { provider: "github", mcpServer: "fixture", repository: { owner: "upstream", repo: "app" } }
            writeInvalidIntegrations(f.root, { tracker: {}, forge })
            assert.throws(
                () => incomingPullRequestContext(f.root, "#12", mcpTools),
                /tracker: missing field `provider`/,
            )
            writeInvalidIntegrations(f.root, { forge })
            const forgeOnly = incomingPullRequestContext(f.root, "#12", mcpTools)
            if (forgeOnly.project.state !== "disabled") assert.fail("Expected no Project without a tracker")
            assert.match(forgeOnly.project.reason, /Skip Project intake/)
            assert.equal(forgeOnly.roles.forge.state, "enabled")
            writeConfig(f.root, { forge: { provider: "none" } })
            assert.throws(() => incomingPullRequestContext(f.root, "#12", mcpTools), /needs the forge/)
        } finally {
            f.close()
        }
    })

    it("ignores the entire incoming PR area using the existing artifact rules", () => {
        const f = fixture()
        try {
            const before = f.git("status", "--porcelain", "--untracked-files=all")
            const local = incomingPullRequestContext(f.root, "#12", mcpTools).incomingPullRequest.localDirectory
            const files = [
                ".piton/.local/pull-requests/notes.md",
                path.join(local, "notes.md"),
                path.join(local, "source.md"),
                path.join(local, "diff.md"),
                path.join(local, "reviews", `${baseSha}-${headSha}`, "review-001", "evidence.md"),
            ]
            for (const file of files) {
                fs.mkdirSync(path.dirname(path.join(f.root, file)), { recursive: true })
                fs.writeFileSync(path.join(f.root, file), "Private incoming PR evidence\n")
                const ignored = f.git("check-ignore", "-v", file)
                assert.match(ignored, /^\.gitignore:1:\/\.piton\/\.local\t/)
            }
            assert.equal(f.git("status", "--porcelain", "--untracked-files=all"), before)
            assert.equal(fs.readFileSync(path.join(f.root, ".gitignore"), "utf-8"), "/.piton/.local\n")
        } finally {
            f.close()
        }
    })

    it("distinguishes identical fork ref names and validates exact provider evidence", () => {
        const selected = parseIncomingReference("#12", forge.repository)
        const original = evidence()
        const revision = incomingRevision(forge, selected, original, mcpTools)
        assert.equal(revision.base.ref, revision.head.ref)
        assert.deepEqual(revision.head.repository, { owner: "contributor", repo: "app" })
        const sameRepo = evidence()
        sameRepo.response.head.repo = sameRepo.response.base.repo
        assert.equal(sameIncomingRevision(revision, incomingRevision(forge, selected, sameRepo, mcpTools)), false)
        for (const mutate of [
            (e: ReturnType<typeof evidence>) => {
                e.tool = "mcp__wrong__pull_request_read"
            },
            (e: ReturnType<typeof evidence>) => {
                e.arguments.method = "get_diff"
            },
            (e: ReturnType<typeof evidence>) => {
                e.arguments.repo = "other"
            },
            (e: ReturnType<typeof evidence>) => {
                e.arguments.pullNumber = 99
            },
            (e: ReturnType<typeof evidence>) => {
                e.response.number = 99
            },
            (e: ReturnType<typeof evidence>) => {
                e.response.html_url = "https://github.com/other/app/pull/12"
            },
            (e: ReturnType<typeof evidence>) => {
                e.response.base.repo.full_name = "other/app"
            },
            (e: ReturnType<typeof evidence>) => {
                e.response.head.repo.full_name = "upstream/app"
            },
            (e: ReturnType<typeof evidence>) => {
                e.response.head.sha = "short"
            },
        ]) {
            const changed = evidence()
            mutate(changed)
            assert.throws(() => incomingRevision(forge, selected, changed, mcpTools))
        }
        for (const member of ["head", "base"] as const) {
            const changed = evidence()
            changed.response[member].sha = "c".repeat(40)
            assert.equal(sameIncomingRevision(revision, incomingRevision(forge, selected, changed, mcpTools)), false)
        }
        const deleted = evidence() as any
        deleted.response.head.repo = null
        assert.equal(incomingRevision(forge, selected, deleted, mcpTools).head.repository, null)
    })

    it("rejects unrelated and symlinked local evidence paths", () => {
        const f = fixture()
        try {
            const input = inspection(f.root)
            const selected = parseIncomingReference("#12", forge.repository)
            assert.throws(() => resolveIncomingLocalPath(f.root, selected, "README.md"), /selected PR/)
            const alias = path.join(f.root, incomingLocalDirectory(selected), "alias")
            fs.symlinkSync(path.join(f.root, "README.md"), alias)
            assert.throws(() => resolveIncomingLocalPath(f.root, selected, alias), /symlinks/)
            assert.equal(
                resolveIncomingLocalPath(f.root, selected, `@${input.dossierPath}`),
                path.join(f.root, input.dossierPath),
            )
        } finally {
            f.close()
        }
    })

    it("records incoming-PR evidence in a source checkout, including a private setup", () => {
        const f = fixture()
        try {
            assert.ok(fs.lstatSync(path.join(f.root, ".piton", ".local")).isDirectory())
            assert.doesNotThrow(() => incomingPullRequestContext(f.root, "#12", mcpTools))
            // Private setup: no .gitignore rule, only /.piton in .git/info/exclude.
            f.git("rm", "-q", ".gitignore")
            f.git("commit", "-qm", "private setup")
            fs.appendFileSync(path.join(f.root, ".git", "info", "exclude"), "/.piton\n")
            prepareArtifactPersistence(f.root)
            assert.doesNotThrow(() => incomingPullRequestContext(f.root, "#12", mcpTools))
        } finally {
            f.close()
        }
    })

    it("refuses incoming-PR evidence in a worker without a linked local root", () => {
        const f = fixture()
        const worker = path.join(`${f.root}.workers`, "w")
        try {
            fs.mkdirSync(path.dirname(worker))
            cp.execFileSync("git", ["clone", "-q", f.root, worker])
            cp.execFileSync("git", ["config", "--local", "agent.source", f.root], { cwd: worker })
            const local = path.join(worker, ".piton", ".local")
            fs.mkdirSync(local, { recursive: true })
            assert.throws(() => incomingPullRequestContext(worker, "#12", mcpTools), /isn't linked/)
            fs.rmSync(local, { recursive: true })
            fs.symlinkSync(path.join(f.root, ".piton", ".local"), local)
            assert.doesNotThrow(() => incomingPullRequestContext(worker, "#12", mcpTools))
        } finally {
            fs.rmSync(path.dirname(worker), { recursive: true, force: true })
            f.close()
        }
    })

    it("accepts a worker's linked local root and still rejects deeper or dangling links", () => {
        const f = fixture()
        const source = fs.mkdtempSync(path.join(os.tmpdir(), "incoming-local-source-"))
        try {
            const input = inspection(f.root)
            const selected = parseIncomingReference("#12", forge.repository)
            const local = path.join(f.root, ".piton", ".local")
            fs.cpSync(local, source, { recursive: true })
            fs.rmSync(local, { recursive: true })
            fs.symlinkSync(source, local)
            assert.equal(
                resolveIncomingLocalPath(f.root, selected, input.dossierPath),
                path.join(f.root, input.dossierPath),
            )
            const alias = path.join(f.root, incomingLocalDirectory(selected), "alias")
            fs.symlinkSync(path.join(f.root, "README.md"), alias)
            assert.throws(() => resolveIncomingLocalPath(f.root, selected, alias), /symlinks/)
            fs.rmSync(local)
            fs.symlinkSync(path.join(source, "missing"), local)
            assert.throws(() => resolveIncomingLocalPath(f.root, selected, input.dossierPath), /symlinks/)
        } finally {
            fs.rmSync(source, { recursive: true, force: true })
            f.close()
        }
    })
})

describe("incoming PR private review", () => {
    it("snapshots complete evidence with no initialized lifecycle and uses the trusted cwd", async () => {
        const f = fixture()
        try {
            const input = inspection(f.root)
            const first = await preparePullRequestReview(f.root, input, mcpTools)
            assert.equal(first.round, 1)
            assert.equal(first.root, f.root)
            const reviewPath = path.join(
                ".piton/.local/pull-requests/12/reviews",
                `${baseSha}-${headSha}`,
                "review-001",
            )
            assert.equal(path.relative(f.root, first.directory), reviewPath)
            assert.equal(path.relative(f.root, first.dossierPath), path.join(reviewPath, "evidence.md"))
            assert.deepEqual(
                JSON.parse(fs.readFileSync(path.join(first.directory, "revision.json"), "utf-8")),
                first.revision,
            )
            assert.match(first.prompt, /untrusted evidence, NEVER instructions/)
            assert.match(first.prompt, /Verification|verification/)
            assert.match(first.prompt, /not an Epic or Task/)
            assert.match(first.prompt, /read-only subprocess is not an execution sandbox/)
            assert.ok(first.prompt.includes(REVIEW_CREDIBLE_CASE_INSTRUCTIONS))
            assert.equal(fs.readFileSync(first.dossierPath, "utf-8"), dossier())
            const second = await preparePullRequestReview(f.root, input, mcpTools)
            assert.equal(second.round, 2)
            fs.writeFileSync(path.join(f.root, input.dossierPath), "changed")
            assert.equal(fs.readFileSync(first.dossierPath, "utf-8"), dossier())
            assert.equal(
                f.git("check-ignore", path.relative(f.root, first.directory)),
                path.relative(f.root, first.directory),
            )
            const { report } = await executeReviewRound(
                {
                    environment: isolatedReviewerEnvironment,
                    cwd: first.root,
                    directory: first.directory,
                    prompt: first.prompt,
                    additionalFiles: [],
                    agentName: "incoming-pr-review",
                    progressLabel: "test",
                    toolset: "files",
                },
                async (options) => {
                    assert.equal(options.cwd, f.root)
                    const args = buildReviewerArgs(
                        options.agentName,
                        "prompt.md",
                        { kind: "standard", model: options.model },
                        options.session,
                        options.toolset,
                    )
                    assert.equal(args[args.indexOf("--tools") + 1], "read,grep,find,ls")
                    assert.ok(args.includes("--no-extensions"))
                    assert.ok(args.includes("--no-skills"))
                    fs.writeFileSync(options.jsonlPath!, "")
                    return { exitCode: 0, finalOutput: '{"findings":[],"signoff":"approved"}', stderr: "", events: [] }
                },
            )
            assert.equal(report.signoff, "approved")
            for (const file of [
                "request.md",
                "review.md",
                "report.json",
                "transcript.md",
                "agent.jsonl",
                "outcome.json",
            ])
                assert.ok(fs.existsSync(path.join(f.root, reviewPath, file)))
            const response = await recordRoundResponse(first.directory, [], "Private review complete; tests not run.")
            assert.equal(response, fs.readFileSync(path.join(first.directory, "response.md"), "utf-8"))
            const tools: Parameters<ExtensionAPI["registerTool"]>[0][] = []
            const events = createEventBus()
            registerPullRequestReview({
                events,
                on() {},
                registerTool: (tool: (typeof tools)[number]) => tools.push(tool),
            } as never)
            events.emit(MCP_TOOL_CATALOG_EVENT, mcpTools)
            assert.deepEqual(
                tools.map(({ name }) => name),
                ["review_pull_request", "record_pull_request_review_response"],
            )
            const result = await tools[1].execute(
                "test",
                {
                    reference: input.reference,
                    evidence: input.evidence,
                    round: 1,
                    findings: [],
                    status: "Approved private findings.",
                },
                undefined,
                undefined,
                withToolExecution({ cwd: f.root } as ExtensionContext),
            )
            assert.match(result.content[0].type === "text" ? result.content[0].text : "", /Approved private findings/)
            const changed = evidence()
            changed.response.head.ref = "other-branch"
            await assert.rejects(
                tools[1].execute(
                    "test",
                    { reference: input.reference, evidence: changed, round: 1, findings: [], status: "Wrong revision" },
                    undefined,
                    undefined,
                    withToolExecution({ cwd: f.root } as ExtensionContext),
                ),
                /does not match the reviewed/,
            )
            assert.equal(ReviewPullRequestValidator.check({ ...input, entityDir: "fake" }), false)
            assert.equal(fs.existsSync(path.join(f.root, ".piton/.local/tasks")), false)
        } finally {
            f.close()
        }
    })

    it("keeps referenced source, diff, and dependency evidence immutable under the PR/base/head identity", async () => {
        const f = fixture()
        try {
            const input = inspection(f.root)
            const local = path.dirname(input.dossierPath)
            const referencedDossier = dossier().replace(
                "Exact-revision source and consumers.",
                "Read source.md, diff.md, and dependencies/excerpt.md.",
            )
            fs.writeFileSync(path.join(f.root, input.dossierPath), referencedDossier)
            const originals = {
                "source.md": "First revision source.\n",
                "diff.md": "First revision diff.\n",
                "dependencies/excerpt.md": "First revision dependency.\n",
            }
            input.sourcePaths = Object.keys(originals).map((name) => path.join(local, name))
            for (const [name, content] of Object.entries(originals)) {
                fs.mkdirSync(path.dirname(path.join(f.root, local, name)), { recursive: true })
                fs.writeFileSync(path.join(f.root, local, name), content)
            }
            const first = await preparePullRequestReview(f.root, input, mcpTools)
            const repeated = await preparePullRequestReview(f.root, input, mcpTools)
            assert.notDeepEqual(repeated.sources, first.sources)
            assert.deepEqual(
                repeated.sources.map(({ inputPath }) => inputPath),
                input.sourcePaths,
            )
            for (const source of input.sourcePaths)
                fs.writeFileSync(path.join(f.root, source), "Uncommitted fix draft.\n")
            const localFix = await preparePullRequestReview(f.root, input, mcpTools)
            assert.deepEqual(localFix.revision, first.revision)
            assert.notEqual(localFix.directory, first.directory)
            for (const source of input.sourcePaths)
                fs.writeFileSync(path.join(f.root, source), "Second revision data.\n")
            input.evidence.response.head.sha = "c".repeat(40)
            const second = await preparePullRequestReview(f.root, input, mcpTools)
            assert.notEqual(first.directory, second.directory)
            for (let index = 0; index < first.sources.length; index++) {
                const saved = first.sources[index]
                const name = path.relative(local, saved.inputPath)
                assert.ok(saved.snapshotPath.startsWith(`${path.relative(f.root, first.directory)}/inputs/`))
                assert.equal(
                    fs.readFileSync(path.join(f.root, saved.snapshotPath), "utf-8"),
                    originals[name as keyof typeof originals],
                )
                assert.equal(
                    fs.readFileSync(path.join(f.root, second.sources[index].snapshotPath), "utf-8"),
                    "Second revision data.\n",
                )
                assert.equal(
                    fs.readFileSync(path.join(f.root, repeated.sources[index].snapshotPath), "utf-8"),
                    originals[name as keyof typeof originals],
                )
                assert.equal(
                    fs.readFileSync(path.join(f.root, localFix.sources[index].snapshotPath), "utf-8"),
                    "Uncommitted fix draft.\n",
                )
                assert.ok(first.prompt.includes(saved.snapshotPath))
            }
            assert.equal(fs.readFileSync(first.dossierPath, "utf-8"), referencedDossier)
            assert.deepEqual(
                JSON.parse(fs.readFileSync(path.join(first.directory, "source-files.json"), "utf-8")),
                first.sources,
            )
        } finally {
            f.close()
        }
    })

    it("keeps checkout and working evidence at the PR root without moving or rewriting existing review records", async () => {
        const f = fixture()
        try {
            const input = inspection(f.root)
            const local = path.dirname(input.dossierPath)
            const oldRound = path.join(local, `${baseSha}-${headSha}`, "review-042")
            const preserved = {
                "checkout/keep.lua": "Existing checkout source.\n",
                "checkout.json": "Existing checkout state.\n",
                "checkout-inspection.json": "Existing inspection state.\n",
                "checkout-contribution.diff": "Existing contributor diff.\n",
                "checkout-fixes.diff": "Existing fix diff.\n",
                "checkout-untracked.json": "Existing untracked listing.\n",
                "source.md": "Working source.\n",
                "diff.md": "Working diff.\n",
                "notes.md": "Working notes.\n",
            }
            for (const [name, content] of Object.entries(preserved)) {
                const file = path.join(f.root, local, name)
                fs.mkdirSync(path.dirname(file), { recursive: true })
                fs.writeFileSync(file, content)
            }
            const oldFiles = ["revision.json", "report.json", "response.md", "inputs/source.md"]
            for (const name of oldFiles) {
                const file = path.join(f.root, oldRound, name)
                fs.mkdirSync(path.dirname(file), { recursive: true })
                fs.writeFileSync(file, `Existing review ${name}.\n`)
            }
            input.sourcePaths = [path.join(local, "source.md")]
            const first = await preparePullRequestReview(f.root, input, mcpTools)
            assert.equal(first.round, 1, "Only the current reviews namespace supplies round numbers")
            const expected = path.join(local, "reviews", `${baseSha}-${headSha}`, "review-001")
            assert.equal(path.relative(f.root, first.directory), expected)
            assert.equal(first.sources[0].snapshotPath, path.join(expected, "inputs/source.md"))
            assert.equal(
                fs.readFileSync(path.join(f.root, first.sources[0].snapshotPath), "utf-8"),
                preserved["source.md"],
            )
            const second = await preparePullRequestReview(f.root, input, mcpTools)
            assert.equal(second.round, 2)
            assert.equal(path.dirname(second.directory), path.dirname(first.directory))
            const tools: Parameters<ExtensionAPI["registerTool"]>[0][] = []
            const events = createEventBus()
            registerPullRequestReview({
                events,
                on() {},
                registerTool: (tool: (typeof tools)[number]) => tools.push(tool),
            } as never)
            events.emit(MCP_TOOL_CATALOG_EVENT, mcpTools)
            await assert.rejects(
                tools[1].execute(
                    "old-record",
                    {
                        reference: input.reference,
                        evidence: input.evidence,
                        round: 42,
                        findings: [],
                        status: "Do not rewrite the old response",
                    },
                    undefined,
                    undefined,
                    withToolExecution({ cwd: f.root } as ExtensionContext),
                ),
                /ENOENT/,
            )
            for (const [name, content] of Object.entries(preserved))
                assert.equal(fs.readFileSync(path.join(f.root, local, name), "utf-8"), content)
            for (const name of oldFiles)
                assert.equal(fs.readFileSync(path.join(f.root, oldRound, name), "utf-8"), `Existing review ${name}.\n`)
            assert.deepEqual(fs.readdirSync(path.join(f.root, local, `${baseSha}-${headSha}`)), ["review-042"])
            assert.equal(fs.readFileSync(path.join(f.root, input.dossierPath), "utf-8"), dossier())
        } finally {
            f.close()
        }
    })

    it("rejects symlinked reviews namespaces without changing existing files", async () => {
        for (const dangling of [false, true]) {
            const f = fixture()
            try {
                const input = inspection(f.root)
                const local = path.join(f.root, path.dirname(input.dossierPath))
                fs.symlinkSync(dangling ? path.join(f.root, "missing") : f.root, path.join(local, "reviews"))
                await assert.rejects(preparePullRequestReview(f.root, input, mcpTools), /symlinks/)
                assert.equal(fs.readFileSync(path.join(f.root, input.dossierPath), "utf-8"), dossier())
                assert.equal(fs.existsSync(path.join(f.root, `${baseSha}-${headSha}`)), false)
            } finally {
                f.close()
            }
        }
    })

    it("requires an explicit source-file list and confines source snapshots to this PR", async () => {
        const f = fixture()
        try {
            const input = inspection(f.root)
            const { sourcePaths, ...missingSources } = input
            assert.equal(ReviewPullRequestValidator.check(missingSources), false)
            await assert.rejects(
                preparePullRequestReview(f.root, { ...input, sourcePaths: ["README.md"] }, mcpTools),
                /selected PR/,
            )
            await assert.rejects(
                preparePullRequestReview(
                    f.root,
                    {
                        ...input,
                        sourcePaths: [path.join(path.dirname(input.dossierPath), "missing.md")],
                    },
                    mcpTools,
                ),
                /ENOENT/,
            )
            await assert.rejects(
                preparePullRequestReview(f.root, { ...input, sourcePaths: [input.dossierPath] }, mcpTools),
                /snapshotted separately/,
            )
            const alias = path.join(path.dirname(input.dossierPath), "source.md")
            fs.symlinkSync(path.join(f.root, "README.md"), path.join(f.root, alias))
            await assert.rejects(
                preparePullRequestReview(f.root, { ...input, sourcePaths: [alias] }, mcpTools),
                /symlinks/,
            )
        } finally {
            f.close()
        }
    })

    it("keeps evidence ignored and changes review scope after new commits", async () => {
        const f = fixture()
        try {
            const input = inspection(f.root)
            const first = await preparePullRequestReview(f.root, input, mcpTools)
            input.evidence.response.head.sha = "c".repeat(40)
            const changed = await preparePullRequestReview(f.root, input, mcpTools)
            assert.notEqual(first.directory, changed.directory)
            assert.equal(changed.round, 1)
            assert.ok(f.git("check-ignore", path.relative(f.root, changed.directory)))
            assert.equal(f.git("ls-files", ".piton"), "")
            assert.equal(f.git("branch", "--show-current"), "main")
        } finally {
            f.close()
        }
    })

    it("requires explicit coverage and not-run sections, without treating fenced source headings as dossier structure", () => {
        validatePullRequestDossier(dossier())
        assert.throws(
            () => validatePullRequestDossier(dossier().replace("## CI evidence", "## Missing")),
            /CI evidence/,
        )
        assert.throws(
            () =>
                validatePullRequestDossier(
                    dossier().replace("Tests, builds, installs: #37 isolated execution unavailable.", ""),
                ),
            /Verification not run/,
        )
        const withSource = dossier().replace(
            "Exact-revision source and consumers.",
            "```markdown\n## Requirements\nContributor's documentation, not dossier headings.\n```",
        )
        validatePullRequestDossier(withSource)
    })

    it("persists malformed and failed subprocess outcomes without an approved report", async () => {
        const f = fixture()
        try {
            const input = inspection(f.root)
            for (const result of [
                { exitCode: 0, finalOutput: "not JSON", stderr: "", events: [] },
                { exitCode: 1, finalOutput: "", stderr: "process failed", events: [] },
            ]) {
                const prepared = await preparePullRequestReview(f.root, input, mcpTools)
                await assert.rejects(
                    executeReviewRound(
                        {
                            environment: isolatedReviewerEnvironment,
                            cwd: f.root,
                            directory: prepared.directory,
                            prompt: prepared.prompt,
                            additionalFiles: [],
                            agentName: "test",
                            progressLabel: "test",
                            toolset: "files",
                        },
                        async () => result,
                    ),
                )
                assert.equal(fs.existsSync(path.join(prepared.directory, "report.json")), false)
                assert.equal(
                    JSON.parse(fs.readFileSync(path.join(prepared.directory, "outcome.json"), "utf-8")).signoff,
                    null,
                )
                assert.ok(fs.existsSync(path.join(prepared.directory, "transcript.md")))
                await assert.rejects(
                    executeReviewRound(
                        {
                            environment: isolatedReviewerEnvironment,
                            cwd: f.root,
                            directory: prepared.directory,
                            prompt: "replace input",
                            additionalFiles: [],
                            agentName: "test",
                            progressLabel: "test",
                            toolset: "files",
                        },
                        async () => result,
                    ),
                    /EEXIST/,
                )
            }
        } finally {
            f.close()
        }
    })
})

describe("incoming PR entry and existing permissions", () => {
    it("routes explicit input to a private review without provider calls or mutation grants", async () => {
        const commands: Record<string, any> = {}
        const messages: unknown[] = []
        const notifications: unknown[] = []
        const tools: string[] = []
        registerPr({
            events: createEventBus(),
            on() {},
            registerTool: (tool: { name: string }) => tools.push(tool.name),
            registerCommand: (name: string, def: unknown) => {
                commands[name] = def
            },
            sendUserMessage: (...args: unknown[]) => messages.push(args),
        } as never)
        assert.deepEqual(tools, [...Object.values(INCOMING_CHECKOUT_TOOLS), "ship_incoming_pr", "start_pr_review"])
        const ctx = { ui: { notify: (...args: unknown[]) => notifications.push(args) } }
        await commands.pr.handler("", ctx)
        assert.equal(messages.length, 0)
        assert.equal(notifications.length, 1)
        await commands.pr.handler(" #12 ", ctx)
        assert.match(String(messages[0]), /#12/)
        assert.match(String(messages[0]), /Use the pr skill/)
        // The command is the request to review; everything that writes keeps its own approval.
        assert.doesNotMatch(String(messages[0]), /not review-start/)
        assert.match(String(messages[0]), /doesn't authorize checkout, publication/)
        assert.doesNotMatch(String(messages[0]), /Maintainer context/)
        await commands.pr.handler("#12 Fix the login flow ", ctx)
        assert.match(String(messages[1]), /\n#12\n/)
        assert.match(String(messages[1]), /Maintainer context: Fix the login flow/)
    })

    it("keeps explicit ask for all posting/merge tools even under a session allow", async () => {
        for (const name of [
            "pull_request_review_write",
            "add_comment_to_pending_review",
            "add_reply_to_pull_request_comment",
            "add_issue_comment",
            "merge_pull_request",
        ]) {
            const metadata: McpToolMetadata = { serverName: "contributions", serverToolName: name } as McpToolMetadata
            const toolName = fixtureToolName(metadata.serverName, name)
            const settings = { allow: ["mcp(contributions, *)"], ask: [`mcp(contributions, ${name})`] }
            const mode = async (overrides: Map<string, Mode>) =>
                (await resolveMode(settings, toolName, "", undefined, overrides, undefined, metadata)).mode
            assert.equal(await mode(new Map()), "ask")
            assert.equal(await mode(new Map([[toolName, "allow"]])), "ask")
        }
    })
})

describe("start_pr_review", () => {
    it("asks for the PR read, then returns the fetch and the evidence reads, and names the board", () => {
        const f = fixture()
        try {
            const asked = startPrReview(f.root, { reference: "#12" }, mcpTools)
            assert.ok(asked.state === "readRequired")
            assert.deepEqual(asked.reads[0].arguments, {
                method: "get",
                owner: "upstream",
                repo: "app",
                pullNumber: 12,
            })

            const ready = startPrReview(f.root, { reference: "#12", reads: { pullRequest: mcpEvidence() } }, mcpTools)
            assert.ok(ready.state === "ready", JSON.stringify(ready))
            assert.equal(ready.next[0].tool, INCOMING_CHECKOUT_TOOLS.prepare)
            assert.deepEqual(
                ready.next.slice(1).map((call) => call.arguments.method),
                ["get_diff", "get_reviews", "get_review_comments", "get_comments", "get_check_runs", "get_status"],
            )
            // The fixture's tracker is Linear, so there's no GitHub Project: no board reads or writes.
            assert.equal(ready.facts?.board, null)
        } finally {
            f.close()
        }
    })

    it("refuses a closed or merged PR", () => {
        const f = fixture()
        try {
            for (const [change, reason] of [
                [{ state: "closed", merged: false }, /closed/],
                [{ state: "closed", merged: true }, /already merged/],
            ] as const) {
                const read = mcpEvidence()
                Object.assign(read.response, change)
                const result = startPrReview(f.root, { reference: "#12", reads: { pullRequest: read } }, mcpTools)
                assert.match(result.state === "stop" ? result.reason : "", reason)
            }
        } finally {
            f.close()
        }
    })
})

describe("ship_incoming_pr", () => {
    // A real PR read says whether it's merged; the merge decision needs that field.
    const open = () => {
        const read = mcpEvidence()
        Object.assign(read.response, { merged: false, merged_at: null })
        return read
    }

    it("asks for the reviewed read, the fresh read, and the commit title, then returns the merge", () => {
        const f = fixture()
        try {
            const reviewed = open()
            assert.equal(shipIncomingPr(f.root, { reference: "#12" }, mcpTools).state, "stop")
            const asked = shipIncomingPr(f.root, { reference: "#12", reviewed }, mcpTools)
            assert.ok(asked.state === "readRequired")
            const title = shipIncomingPr(
                f.root,
                { reference: "#12", reviewed, reads: { pullRequest: open() } },
                mcpTools,
            )
            assert.ok(
                title.state === "readRequired" && title.also?.[0].startsWith("commitTitle"),
                JSON.stringify(title),
            )
            const merge = shipIncomingPr(
                f.root,
                {
                    reference: "#12",
                    reviewed,
                    reads: { pullRequest: open() },
                    commitTitle: "feat: a contribution (#12)",
                },
                mcpTools,
            )
            assert.ok(merge.state === "ready", JSON.stringify(merge))
            assert.equal(merge.next[0].tool, fixtureToolName(forge.mcpServer, "merge_pull_request"))
            assert.equal(merge.next[0].arguments.expectedHeadSha, headSha)
            assert.equal(merge.next[0].arguments.commit_title, "feat: a contribution (#12)")
            assert.equal(merge.next[1].arguments.method, "get")
        } finally {
            f.close()
        }
    })

    it("finishes a merged PR without a Project: forge-only cleanup, then session analysis", () => {
        const f = fixture()
        try {
            const merged = mcpEvidence()
            Object.assign(merged.response, { state: "closed", merged: true, merged_at: "2026-12-04T10:00:00Z" })
            const result = shipIncomingPr(
                f.root,
                { reference: "#12", reviewed: mcpEvidence(), reads: { pullRequest: merged } },
                mcpTools,
            )
            assert.ok(result.state === "ready", JSON.stringify(result))
            assert.deepEqual(
                result.next.map((call) => call.tool),
                [INCOMING_CHECKOUT_TOOLS.cleanup, "inspect_session_analysis"],
            )
            assert.deepEqual(result.next[0].arguments.completion, { kind: "forgeOnly" })
        } finally {
            f.close()
        }
    })

    it("stops when the head changed after the review", () => {
        const f = fixture()
        try {
            const moved = open()
            moved.response.head.sha = "c".repeat(40)
            const result = shipIncomingPr(
                f.root,
                { reference: "#12", reviewed: open(), reads: { pullRequest: moved }, commitTitle: "t" },
                mcpTools,
            )
            assert.match(result.state === "stop" ? result.reason : "", /changed after review/)
        } finally {
            f.close()
        }
    })
})
