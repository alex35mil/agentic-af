import "./host-runtime.ts"
import { args, fixture, note, protectedArgs, textOf } from "./permissions-files-fixture.ts"

import assert from "node:assert/strict"
import * as fs from "node:fs"
import * as path from "node:path"
import { describe, it } from "node:test"

import { Type } from "typebox"
import {
    createEditToolDefinition,
    createWriteToolDefinition,
    type ToolDefinition,
} from "@earendil-works/pi-coding-agent"
import { deniedProtected } from "../extensions/permissions/index.ts"
import { decorateReviewCodemode, isFileReviewDetails } from "../extensions/permissions/review.ts"
import registerRules from "../extensions/rules/index.ts"

describe("native file permission execution", () => {
    for (const kind of ["edit", "write"] as const) {
        for (const mode of ["allow", "ask"] as const) {
            it(`${mode} ${kind} delegates to native execution once`, async () => {
                const h = await fixture(mode)
                try {
                    const result = await h.run(kind, args(kind))
                    assert.equal(result.isError, false)
                    assert.equal(h.content(), "after")
                    assert.equal(h.writes(), 1)
                    assert.equal(h.prompts(), mode === "ask" ? 1 : 0)
                    if (kind === "edit") assert.match(JSON.stringify(result.result.details), /patch/)
                } finally {
                    await h.cleanup()
                }
            })
        }
        for (const result of ["Accepted", "AcceptModified"] as const) {
            it(`${kind} ${result} returns editor success without another write`, async () => {
                const h = await fixture()
                try {
                    const content = result === "Accepted" ? "after" : "the user's modified version"
                    h.choose(JSON.stringify({ result, content }), content)
                    const outcome = await h.run(kind, args(kind))
                    assert.equal(outcome.isError, false)
                    assert.equal(h.content(), content)
                    assert.equal(h.writes(), 0)
                    assert.equal(h.aborted(), false)
                    assert.ok(isFileReviewDetails(outcome.result.details))
                    assert.match(textOf(outcome), /^\[accepted\]/)
                    if (result === "AcceptModified") assert.match(textOf(outcome), /the user's modified version/)
                    assert.equal(h.hooks.has("message_end"), false)
                } finally {
                    await h.cleanup()
                }
            })
        }
        for (const notes of [[], [note]]) {
            it(`${kind} rejection ${notes.length ? "with" : "without"} notes preserves its abort policy`, async () => {
                const h = await fixture()
                try {
                    h.choose(JSON.stringify({ result: "Rejected", notes }))
                    const outcome = await h.run(kind, args(kind))
                    assert.equal(outcome.isError, true)
                    assert.equal(h.content(), "before")
                    assert.equal(h.writes(), 0)
                    assert.equal(h.aborted(), notes.length === 0)
                    assert.match(textOf(outcome), /^\[rejected\]/)
                    if (notes.length) assert.ok(textOf(outcome).includes(note.note))
                } finally {
                    await h.cleanup()
                }
            })
        }
        it(`${kind} denial and no-UI ask block before review or mutation`, async () => {
            for (const mode of ["deny", "ask"] as const) {
                const h = await fixture(mode)
                try {
                    if (mode === "ask") h.context.hasUI = false
                    const outcome = await h.run(kind, args(kind))
                    assert.equal(outcome.isError, true)
                    assert.equal(h.content(), "before")
                    assert.equal(h.prompts(), 0)
                    assert.equal(h.writes(), 0)
                    // Neither a deny nor a no-UI ask ends the turn.
                    assert.equal(h.aborted(), false)
                } finally {
                    await h.cleanup()
                }
            }
        })
        it(`${kind} rule denial names the rule and keeps the turn`, async () => {
            const h = await fixture("allow", { deny: [`${kind}(target.txt)`] })
            try {
                const outcome = await h.run(kind, args(kind))
                assert.equal(outcome.isError, true)
                assert.ok(textOf(outcome).includes(`Denied by permission rule \`${kind}(target.txt)\``))
                assert.equal(h.content(), "before")
                assert.equal(h.writes(), 0)
                assert.equal(h.aborted(), false)
            } finally {
                await h.cleanup()
            }
        })
    }

    describe("auto-accept toggle", () => {
        const AUTO = "▶︎ Auto-accept edits"
        const REVIEW = "◉ Review edits"
        type Outcome = "applied" | "reviewed" | "denied"
        type Rules = Parameters<typeof fixture>[1]

        // Session overrides are process-wide: track them so every test leaves none behind.
        function toggler(h: Awaited<ReturnType<typeof fixture>>) {
            let overridden = false
            return {
                async toggle() {
                    await h.command("permissions-toggle-auto-accept")
                    overridden = !overridden
                },
                async mode() {
                    await h.command("permissions-mode")
                    overridden = true
                },
                async reset() {
                    if (overridden) await h.command("permissions-toggle-auto-accept")
                },
            }
        }

        // Runs one call against a fresh target and reports what happened to it.
        async function attempt(h: Awaited<ReturnType<typeof fixture>>, kind: "edit" | "write"): Promise<Outcome> {
            fs.writeFileSync(h.file, "before")
            const prompts = h.prompts()
            const outcome = await h.run(kind, args(kind))
            if (outcome.isError) {
                assert.equal(h.content(), "before")
                return "denied"
            }
            assert.equal(h.content(), "after")
            return h.prompts() > prompts ? "reviewed" : "applied"
        }

        // Outcome and status before toggling, after the first toggle, and after the second.
        const cases: {
            name: string
            mode: "allow" | "ask"
            rules: (kind: "edit" | "write") => Rules
            steps: [Outcome, string | undefined][]
        }[] = [
            {
                name: "review default turns auto-accept on, then back to review",
                mode: "ask",
                rules: () => ({}),
                steps: [
                    ["reviewed", undefined],
                    ["applied", AUTO],
                    ["reviewed", undefined],
                ],
            },
            {
                name: "auto-accept default turns review on, then back to auto-accept",
                mode: "ask",
                rules: () => ({ allow: ["edit", "write"] }),
                steps: [
                    ["applied", undefined],
                    ["reviewed", REVIEW],
                    ["applied", undefined],
                ],
            },
            {
                name: "defaultMode allow is an auto-accept default",
                mode: "allow",
                rules: () => ({}),
                steps: [
                    ["applied", undefined],
                    ["reviewed", REVIEW],
                    ["applied", undefined],
                ],
            },
            {
                name: "tool(*) allows count as an auto-accept default",
                mode: "ask",
                rules: () => ({ allow: ["edit(*)", "write(*)"] }),
                steps: [
                    ["applied", undefined],
                    ["reviewed", REVIEW],
                    ["applied", undefined],
                ],
            },
            {
                name: "path-scoped allows leave a review default",
                mode: "ask",
                rules: () => ({ allow: ["edit(target.txt)", "write(target.txt)"] }),
                steps: [
                    ["applied", undefined],
                    ["applied", AUTO],
                    ["applied", undefined],
                ],
            },
            {
                name: "allowing only the other tool leaves a review default",
                mode: "ask",
                rules: (kind) => ({ allow: [kind === "edit" ? "write" : "edit"] }),
                steps: [
                    ["reviewed", undefined],
                    ["applied", AUTO],
                    ["reviewed", undefined],
                ],
            },
            {
                name: "an explicit path ask still prompts with auto-accept on",
                mode: "ask",
                rules: (kind) => ({ ask: [`${kind}(target.txt)`] }),
                steps: [
                    ["reviewed", undefined],
                    ["reviewed", AUTO],
                    ["reviewed", undefined],
                ],
            },
            {
                name: "a blanket ask keeps review and shows no auto-accept status",
                mode: "allow",
                rules: (kind) => ({ ask: [kind] }),
                steps: [
                    ["reviewed", undefined],
                    ["reviewed", undefined],
                    ["reviewed", undefined],
                ],
            },
            {
                name: "an explicit deny blocks with auto-accept on",
                mode: "ask",
                rules: (kind) => ({ deny: [`${kind}(target.txt)`] }),
                steps: [
                    ["denied", undefined],
                    ["denied", AUTO],
                    ["denied", undefined],
                ],
            },
            {
                name: "an explicit deny blocks with review on",
                mode: "ask",
                rules: (kind) => ({ allow: ["edit", "write"], deny: [`${kind}(target.txt)`] }),
                steps: [
                    ["denied", undefined],
                    ["denied", REVIEW],
                    ["denied", undefined],
                ],
            },
        ]

        for (const kind of ["edit", "write"] as const) {
            for (const testCase of cases) {
                it(`${kind}: ${testCase.name}`, async () => {
                    const h = await fixture(testCase.mode, testCase.rules(kind))
                    const t = toggler(h)
                    try {
                        await h.start()
                        for (const [index, [outcome, status]] of testCase.steps.entries()) {
                            if (index > 0) await t.toggle()
                            assert.equal(h.status(), status, `status at step ${index}`)
                            assert.equal(await attempt(h, kind), outcome, `outcome at step ${index}`)
                        }
                    } finally {
                        await t.reset()
                        await h.cleanup()
                    }
                })
            }
        }

        it("refreshes the status after /permissions-mode and shows none for a session deny", async () => {
            const h = await fixture("ask", { allow: ["edit", "write"] })
            const t = toggler(h)
            const selections = ["ask", "deny"]
            Object.assign(h.context.ui, {
                input: async () => "write",
                select: async () => selections.shift(),
            })
            try {
                await h.start()
                assert.equal(h.status(), undefined)
                await t.mode()
                assert.equal(h.status(), REVIEW)
                await t.mode()
                assert.equal(h.status(), undefined)
                // Toggling clears the session deny and returns to the default.
                await t.toggle()
                assert.equal(h.status(), undefined)
                await t.toggle()
                assert.equal(h.status(), REVIEW)
            } finally {
                await t.reset()
                await h.cleanup()
            }
        })
    })

    it("preserves native schemas, preparation, prompt contributions, and rendering", async () => {
        const h = await fixture()
        try {
            for (const native of [createEditToolDefinition(h.root), createWriteToolDefinition(h.root)]) {
                const wrapped = h.tools.get(native.name)!
                assert.deepEqual(wrapped.parameters, native.parameters)
                assert.equal(wrapped.prepareArguments, native.prepareArguments)
                assert.equal(wrapped.renderCall, native.renderCall)
                assert.equal(wrapped.renderShell, native.renderShell)
                assert.equal(wrapped.promptSnippet, native.promptSnippet)
                assert.deepEqual(wrapped.promptGuidelines, native.promptGuidelines)
                assert.deepEqual(wrapped.constrainedSampling, native.constrainedSampling)
            }
        } finally {
            await h.cleanup()
        }
    })

    it("runs the rules gate before editor review even when permission registered first", async () => {
        const h = await fixture()
        try {
            fs.mkdirSync(path.join(h.root, ".agents/rules"), { recursive: true })
            fs.writeFileSync(
                path.join(h.root, ".agents/rules/scoped.md"),
                '---\npaths: ["target.txt"]\n---\nRead this scope before editing.\n',
            )
            registerRules(h.pi)
            await h.start()
            const outcome = await h.run("edit", args("edit"))
            assert.equal(outcome.isError, true)
            assert.match(textOf(outcome), /rules extension/)
            assert.equal(h.prompts(), 0)
            assert.equal(h.writes(), 0)
        } finally {
            await h.cleanup()
        }
    })

    it("blocks invalid permission settings without asking or writing", async () => {
        const h = await fixture()
        try {
            fs.writeFileSync(path.join(h.root, ".piton/config.toml"), "[tools.permissions]\nallow = [7]\n")
            const outcome = await h.run("write", args("write"))
            assert.equal(outcome.isError, true)
            assert.equal(h.prompts(), 0)
            assert.equal(h.writes(), 0)
            assert.equal(h.aborted(), true)
        } finally {
            await h.cleanup()
        }
    })

    it("keeps checking tools when other tables of config.toml are broken", async () => {
        const h = await fixture("allow")
        try {
            const file = path.join(h.root, ".piton/config.toml")
            fs.writeFileSync(file, `tracker = 1\n${fs.readFileSync(file, "utf8")}[branches]\nunknown = 1\n`)
            const outcome = await h.run("write", args("write"))
            assert.equal(outcome.isError, false)
            assert.equal(h.writes(), 1)
            assert.equal(h.aborted(), false)
        } finally {
            await h.cleanup()
        }
    })
})

describe("protected files", () => {
    it("recognizes a shell write the sandbox denied on a protected file of this workspace", () => {
        // This workspace's protected files, as the resolver answers.
        const asked: string[] = []
        const isProtected = (file: string) => {
            asked.push(file)
            return !file.startsWith("/other/") && !file.startsWith("/etc/")
        }
        for (const output of [
            "sh: .piton/config.toml: Operation not permitted",
            "error: unable to unlink old '.piton/config.toml': Operation not permitted",
            "sh: .PITON/config.toml: Operation not permitted",
            "sh: apps/fnox.local.toml: Operation not permitted",
            // Configuration outside the checkout: the global tier, pi's agent directory.
            "sh: /Users/a/.config/piton/config.toml: Operation not permitted",
            "mkdir: /Users/a/.pi/agent/extensions/x: Operation not permitted",
        ]) {
            assert.equal(deniedProtected(output, isProtected), "write", output)
        }
        // A delete, a rename, and a move in or out: each gets the way out that works for it.
        for (const [output, change] of [
            ["rm: /u/repo/.pi/settings.json: Operation not permitted", "delete"],
            ["mv: rename .pi/a.json to .pi/b.json: Operation not permitted", "rename"],
            ["mv: rename /tmp/x.ts to .pi/extensions/x.ts: Operation not permitted", "moveIn"],
            ["mv: rename .pi/extensions/x.ts to /tmp/x.ts: Operation not permitted", "moveOut"],
        ] as const) {
            assert.equal(
                deniedProtected(output, (file) => !file.startsWith("/tmp/") && isProtected(file)),
                change,
                output,
            )
        }
        asked.length = 0
        for (const output of [
            "sh: /etc/hosts: Operation not permitted",
            "cat .piton/config.toml",
            "touch .piton/.local/x: Operation not permitted",
            "sh: apps/.pix/f: Operation not permitted",
            // Skills aren't protected: a denial there is something else.
            "mkdir: apps/.agents/skills/x: Operation not permitted",
            // Another checkout's folder the sandbox can't read: not a protected write here.
            "ls: /other/repo/.piton: Operation not permitted",
        ]) {
            assert.equal(deniedProtected(output, isProtected), undefined, output)
        }
        // Only absolute paths and names that could be protected are asked about.
        assert.deepEqual(asked, ["/etc/hosts", "/other/repo/.piton"])
    })

    it("asks on the host even when edits are allowed, and leaves other files alone", async () => {
        const h = await fixture("allow", { allow: ["edit", "write"] })
        try {
            const plain = await h.run("write", args("write"))
            assert.equal(plain.isError, false)
            assert.equal(h.prompts(), 0, "an allowed ordinary file doesn't ask")
            const reviewed = await h.run("write", protectedArgs("write"))
            assert.equal(reviewed.isError, false)
            assert.equal(h.prompts(), 1, "a protected file always asks")
        } finally {
            await h.cleanup()
        }
    })
})

describe("native codemode review handoff", () => {
    for (const result of ["Accepted", "AcceptModified", "Rejected"] as const) {
        for (const caught of [false, true]) {
            it(`${result} notes survive ${caught ? "caught errors" : "discarded results"} and stop later calls`, async () => {
                const h = await fixture()
                const outer = new AbortController()
                try {
                    const longNote = { ...note, note: note.note + " Full review text.".repeat(600) }
                    h.choose(
                        JSON.stringify({ result, content: "modified", notes: [longNote] }),
                        result === "Rejected" ? undefined : result === "Accepted" ? "after" : "modified",
                    )
                    const call = `await tools.edit(${JSON.stringify(args("edit"))});`
                    const code =
                        '// @options: {"max_output_tokens":1}\ntext("prior output"); ' +
                        (caught ? `try { ${call} } catch (_) {}` : call) +
                        " await tools.later({});"
                    const outcome = await h.run("codemode", { code }, outer.signal)
                    assert.equal(outcome.isError, false)
                    assert.equal(
                        h.content(),
                        result === "Rejected" ? "before" : result === "Accepted" ? "after" : "modified",
                    )
                    assert.equal(h.writes(), 0)
                    assert.equal(h.later(), 0)
                    assert.equal(h.aborted(), false)
                    assert.equal(outer.signal.aborted, false)
                    assert.ok(textOf(outcome).includes(longNote.note))
                    // The reviewed edit and the call the handoff refused aren't failures the script hid.
                    assert.doesNotMatch(textOf(outcome), new RegExp(FAILED_CALLS_HEADING))
                    const details = outcome.result.details
                    assert.equal(details.reviewHandoff.status, "returned-to-model")
                    assert.equal(details.reviewHandoff.outcomes[0].isError, result === "Rejected")
                    assert.equal(details.calls[0].status, result === "Rejected" ? "cancelled" : "ok")
                    assert.ok(details.fullOutputPath, "Native truncated output stays available")
                } finally {
                    await h.cleanup()
                }
            })
        }
    }

    it("continues normally after acceptance without notes and preserves genuine script failures", async () => {
        for (const fail of [false, true]) {
            const h = await fixture()
            try {
                h.choose(JSON.stringify({ result: "Accepted" }), "after")
                const code =
                    'text("prior output"); ' +
                    `await tools.edit(${JSON.stringify(args("edit"))}); ` +
                    (fail ? 'throw new Error("genuine failure");' : "await tools.later({});")
                const outcome = await h.run("codemode", { code })
                assert.equal(outcome.isError, fail)
                assert.equal(h.later(), fail ? 0 : 1)
                assert.equal(h.content(), "after")
                assert.equal(h.writes(), 0)
                assert.equal(h.aborted(), false)
                assert.match(textOf(outcome), /prior output/)
                if (fail) assert.match(textOf(outcome), /genuine failure/)
                assert.equal(outcome.result.details.reviewHandoff, undefined)
            } finally {
                await h.cleanup()
            }
        }
    })

    it("preserves external cancellation", async () => {
        const h = await fixture()
        const outer = new AbortController()
        try {
            h.context.ui.select = async () => {
                outer.abort(new Error("External cancellation"))
                return "Accept"
            }
            const outcome = await h.run(
                "codemode",
                { code: `await tools.edit(${JSON.stringify(args("edit"))});` },
                outer.signal,
            )
            assert.equal(outcome.isError, true)
            assert.equal(h.content(), "before")
            assert.equal(h.writes(), 0)
            assert.equal(outcome.result.details.reviewHandoff, undefined)
        } finally {
            await h.cleanup()
        }
    })

    it("retains native parent usage and partial output during owned handoff", async () => {
        const h = await fixture()
        try {
            h.choose(JSON.stringify({ result: "Accepted", notes: [note] }), "after")
            const usage = {
                input: 2,
                output: 3,
                cacheRead: 0,
                cacheWrite: 0,
                totalTokens: 5,
                cost: { input: 0.1, output: 0.2, cacheRead: 0, cacheWrite: 0, total: 0.3 },
            }
            const native: ToolDefinition = {
                name: "parent",
                label: "parent",
                description: "Fixture parent result",
                parameters: Type.Unknown(),
                async execute(_id, _input, _signal, _update, ctx) {
                    await ctx.executeTool("edit", args("edit"), { signal: new AbortController().signal })
                    return {
                        content: [{ type: "text", text: "partial output" }],
                        details: { calls: [], retained: "native" },
                        usage,
                        isError: true,
                    }
                },
            }
            const result = await decorateReviewCodemode(native).execute("parent", {}, undefined, undefined, h.context)
            assert.equal(result.isError, false)
            assert.equal(result.usage, usage)
            assert.match(JSON.stringify(result.content), /partial output/)
            assert.equal((result.details as { retained: string }).retained, "native")
        } finally {
            await h.cleanup()
        }
    })
})

const FAILED_CALLS_HEADING = "Tool calls that failed during this script"

describe("native codemode failed-call list", () => {
    async function failing(deny: readonly string[] = []) {
        const h = await fixture("ask", { allow: ["strict", "structured", "slow"], deny })
        h.pi.registerTool({
            name: "strict",
            label: "strict",
            description: "Takes an outcome",
            parameters: Type.Object({ outcome: Type.String() }),
            async execute() {
                return { content: [{ type: "text", text: "recorded" }], details: undefined }
            },
        })
        h.pi.registerTool({
            name: "structured",
            label: "structured",
            description: "Returns its failure as a value",
            parameters: Type.Object({}),
            outputSchema: Type.Object({ exit_code: Type.Number() }),
            async execute() {
                return {
                    content: [{ type: "text", text: "exit 1" }],
                    details: undefined,
                    structuredContent: { exit_code: 1 },
                    isError: true,
                }
            },
        })
        return h
    }
    const listed = (text: string) => text.slice(text.indexOf(FAILED_CALLS_HEADING))

    it("lists a caught validation failure below the output and keeps the script's success", async () => {
        const h = await failing()
        try {
            const code =
                'await tools.strict({ response: "reject" }).catch((e) => "dropped"); ' +
                'await tools.strict({ outcome: "rejected" }); text("script output");'
            const outcome = await h.run("codemode", { code })
            assert.equal(outcome.isError, false)
            const text = textOf(outcome)
            assert.ok(text.indexOf("script output") < text.indexOf(FAILED_CALLS_HEADING))
            const list = listed(text)
            assert.match(list, /- strict: Validation failed/)
            assert.match(list, /outcome/)
            assert.equal(list.match(/^- strict/gm)?.length, 1, "the successful call isn't listed")
        } finally {
            await h.cleanup()
        }
    })

    it("keeps call order for failures that finish out of order", async () => {
        const h = await failing()
        try {
            h.pi.registerTool({
                name: "slow",
                label: "slow",
                description: "Fails after a delay",
                parameters: Type.Object({}),
                async execute() {
                    await new Promise((resolve) => setTimeout(resolve, 50))
                    throw new Error("slow failed")
                },
            })
            const code = "await Promise.all([tools.slow({}).catch(() => {}), tools.strict({}).catch(() => {})]);"
            const list = listed(textOf(await h.run("codemode", { code })))
            assert.ok(list.indexOf("- slow: slow failed") < list.indexOf("- strict: "), list)
        } finally {
            await h.cleanup()
        }
    })

    it("lists a caught permission denial", async () => {
        const h = await failing(["strict"])
        try {
            const outcome = await h.run("codemode", {
                code: 'try { await tools.strict({ outcome: "x" }) } catch (_) {}',
            })
            assert.match(listed(textOf(outcome)), /- strict: .*Denied/)
        } finally {
            await h.cleanup()
        }
    })

    it("leaves out failures the script received as values, and adds nothing to a clean script", async () => {
        const h = await failing()
        try {
            for (const code of ["text(JSON.stringify(await tools.structured({})));", 'text("clean");']) {
                const outcome = await h.run("codemode", { code })
                assert.equal(outcome.isError, false)
                assert.doesNotMatch(textOf(outcome), new RegExp(FAILED_CALLS_HEADING))
            }
        } finally {
            await h.cleanup()
        }
    })

    it("lists failures of a failed script too, and names calls past the cap", async () => {
        const h = await failing()
        try {
            const code =
                "for (let i = 0; i < 12; i++) await tools.strict({}).catch(() => {}); " + 'throw new Error("stop")'
            const outcome = await h.run("codemode", { code })
            assert.equal(outcome.isError, true)
            const list = listed(textOf(outcome))
            assert.equal(list.match(/^- strict: /gm)?.length, 10)
            assert.match(list, /^- 2 more failed: strict, strict$/m)
        } finally {
            await h.cleanup()
        }
    })
})

describe("native codemode nested views", () => {
    const view = { type: "review", findings: [], signoff: "approved" }

    it("carries a nested call's view under the call's id, as pi lists it", async () => {
        const h = await fixture("ask", { allow: ["viewing", "plain"] })
        try {
            h.pi.registerTool({
                name: "viewing",
                label: "viewing",
                description: "Declares a view",
                parameters: Type.Object({}),
                async execute() {
                    return { content: [{ type: "text", text: "done" }], details: { view, signoff: "approved" } }
                },
            })
            h.pi.registerTool({
                name: "plain",
                label: "plain",
                description: "Declares nothing",
                parameters: Type.Object({}),
                async execute() {
                    return { content: [{ type: "text", text: "done" }], details: { view: "not a view" } }
                },
            })
            const outcome = await h.run("codemode", { code: "await tools.plain({}); await tools.viewing({});" })
            const details = outcome.result.details as {
                calls: { id: string; name: string }[]
                views: Record<string, unknown>
            }
            const viewing = details.calls.find((call) => call.name === "viewing")!
            assert.deepEqual(details.views, { [viewing.id]: view })
        } finally {
            await h.cleanup()
        }
    })

    it("leaves a script without nested views unchanged", async () => {
        const h = await fixture()
        try {
            const outcome = await h.run("codemode", { code: 'text("clean");' })
            assert.equal((outcome.result.details as { views?: unknown }).views, undefined)
        } finally {
            await h.cleanup()
        }
    })
})
