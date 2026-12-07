import "./host-runtime.ts"
import { writePermissions } from "./config-fixture.ts"
import { resetGlobalSettings, TEST_CONFIG_HOME, writeConfig } from "./host-runtime.ts"

import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import { getCurrentSystemMessage, getSystemMessageText } from "@earendil-works/pi-ai"
import type { AgentSessionEvent } from "@earendil-works/pi-coding-agent"
import registerPermission from "../extensions/permissions/index.ts"
import registerRules from "../extensions/rules/index.ts"
import { BASE_RULES_DIR, isBaseRuleActive, ruleName, scanRules } from "../extensions/__lib/rules.ts"
import { BIN_ENV, clearSettingsCache } from "../extensions/__lib/settings.ts"
import registerIntegrations from "../workflows/extensions/integrations/index.ts"
import { PROJECT_POLICY_PRECEDENCE } from "../workflows/extensions/__lib/project-config.ts"
import { WORKFLOW_CONTEXT } from "../workflows/extensions/integrations/workflow-context.ts"
import registerPitonContext from "../extensions/piton-context/index.ts"

/** The `<piton>` section's text, or empty when the request has none. */
function pitonSection(text: string): string {
    return text.match(/<piton>\n([\s\S]*?)\n<\/piton>/)?.[1] ?? ""
}
import { answer, call, failure, nativeSessionFixture, requestText } from "./native-session-fixture.ts"

const body = "Scoped fixture rule: name the contract before replacing its implementation."
const untouched = "This unrelated scoped rule must stay out of initial context."
function setup(root: string) {
    fs.mkdirSync(path.join(root, ".agents/rules"), { recursive: true })
    writePermissions(root, { defaultMode: "allow" })
    fs.writeFileSync(path.join(root, ".agents/rules/always.md"), "Always-on fixture instruction.")
    scope(root, body)
    fs.writeFileSync(path.join(root, ".agents/rules/untouched.md"), `---\npaths: ["unrelated/**"]\n---\n${untouched}\n`)
    for (const file of ["target.txt", "other.txt"]) fs.writeFileSync(path.join(root, file), "before")
}
function scope(root: string, text: string) {
    fs.writeFileSync(path.join(root, ".agents/rules/scoped.md"), `---\npaths: ["*.txt"]\n---\n${text}\n`)
}
const read = () => call({ name: "read", arguments: { path: "target.txt" } })
const write = () => call({ name: "write", arguments: { path: "target.txt", content: "after" } })
const extensions = [registerPermission, registerRules]
function toolResults(events: AgentSessionEvent[], name: string) {
    return events.filter((event) => event.type === "tool_execution_end").filter((event) => event.toolName === name)
}

describe("base rules", () => {
    const baseNames = fs
        .readdirSync(BASE_RULES_DIR)
        .filter((file) => file.endsWith(".md"))
        .map((file) => ruleName(file))
    function repository() {
        const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "piton-base-rules-")))
        execFileSync("git", ["init", "--quiet"], { cwd: root })
        return root
    }
    const names = (root: string) => scanRules(root).rules.map((rule) => ruleName(rule.filePath))

    it("ship with the package and load before every user rule", () => {
        resetGlobalSettings()
        const root = repository()
        try {
            fs.mkdirSync(path.join(root, ".agents/rules"), { recursive: true })
            fs.writeFileSync(path.join(root, ".agents/rules/own.md"), "Own rule.")
            const inventory = scanRules(root)
            assert.ok(baseNames.includes("coherent-design"))
            assert.deepEqual(
                inventory.rules.map((rule) => rule.level),
                [...baseNames.map(() => "base"), "repository"],
            )
            assert.deepEqual(inventory.issues, [])
            assert.ok(isBaseRuleActive(root, "coherent-design"))
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("turn off by name, and a nearer level turns one back on", () => {
        resetGlobalSettings()
        const root = repository()
        try {
            writeConfig("global", { rules: { "coherent-design": false, claims: false } })
            writeConfig(root, { "rules.claims": true }, true)
            assert.ok(!names(root).includes("coherent-design"))
            assert.ok(names(root).includes("claims"))
            assert.equal(isBaseRuleActive(root, "coherent-design"), false)
        } finally {
            resetGlobalSettings()
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("are replaced by a same-named file at the top of a user rules folder, under the same switch", () => {
        resetGlobalSettings()
        const root = repository()
        try {
            const replacement = path.join(TEST_CONFIG_HOME, "agents/rules/claims.md")
            fs.mkdirSync(path.dirname(replacement), { recursive: true })
            fs.writeFileSync(replacement, "My own claims rule.")
            // An area rule that happens to share the name is a user's own rule; the base rule stays.
            fs.mkdirSync(path.join(root, ".agents/rules/api"), { recursive: true })
            fs.writeFileSync(path.join(root, ".agents/rules/api/file-editing.md"), "API file editing.")
            clearSettingsCache()
            const rules = scanRules(root).rules
            const claims = rules.filter((rule) => ruleName(rule.filePath) === "claims")
            assert.equal(claims.length, 1)
            assert.equal(claims[0].filePath, replacement)
            assert.equal(claims[0].role.kind, "replacement")
            assert.equal(rules.filter((rule) => ruleName(rule.filePath) === "file-editing").length, 2)
            assert.ok(isBaseRuleActive(root, "claims"))

            writeConfig("global", { rules: { claims: false } })
            assert.ok(!names(root).includes("claims"))
        } finally {
            resetGlobalSettings()
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("report unknown names and unusable switches, and still load", () => {
        resetGlobalSettings()
        const root = repository()
        try {
            writeConfig("global", { rules: { "no-such-rule": false } })
            assert.deepEqual(scanRules(root).issues, [{ kind: "unknownSwitch", name: "no-such-rule" }])

            fs.writeFileSync(path.join(TEST_CONFIG_HOME, "config.toml"), '[rules]\nclaims = "off"\n')
            clearSettingsCache()
            const broken = scanRules(root)
            assert.equal(broken.issues[0]?.kind, "switches")
            assert.ok(broken.rules.some((rule) => ruleName(rule.filePath) === "claims"))
        } finally {
            resetGlobalSettings()
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("load with their defaults when the configuration can't be resolved", () => {
        const bin = process.env[BIN_ENV]
        process.env[BIN_ENV] = "/nowhere/piton"
        clearSettingsCache()
        try {
            const inventory = scanRules(os.tmpdir())
            assert.equal(inventory.issues[0]?.kind, "configuration")
            assert.deepEqual(
                inventory.rules.map((rule) => ruleName(rule.filePath)),
                baseNames,
            )
        } finally {
            process.env[BIN_ENV] = bin
            clearSettingsCache()
        }
    })
})

describe("native rules model delivery", () => {
    it("keeps rules lazy and blocks an edit in the same pre-authored batch", async () => {
        const h = await nativeSessionFixture({ extensions, setup, tools: ["read", "write", "edit"] })
        try {
            h.respond(
                (context) => {
                    assert.match(requestText(context), /Always-on fixture instruction/)
                    assert.ok(!requestText(context).includes(body))
                    assert.ok(!requestText(context).includes(untouched))
                    return call(
                        { name: "read", arguments: { path: "target.txt" } },
                        { name: "write", arguments: { path: "target.txt", content: "premature" } },
                    )
                },
                (context) => {
                    assert.equal(fs.readFileSync(path.join(h.root, "target.txt"), "utf8"), "before")
                    assert.ok(requestText(context).includes(body))
                    return write()
                },
                answer("Done"),
            )
            await h.prompt("Read the target, then apply the change.")
            assert.equal(fs.readFileSync(path.join(h.root, "target.txt"), "utf8"), "after")
            const writes = toolResults(h.events, "write")
            assert.equal(writes.length, 2)
            assert.equal(writes[0].isError, true)
            assert.equal(writes[1].isError, false)
            assert.equal(h.requests.length, 3)
        } finally {
            await h.cleanup()
        }
    })

    for (const workflows of ["on", "off", "unreadable"] as const)
        it(`sends rules with the workflows part ${workflows === "off" ? "left out when workflows are off" : `when workflows are ${workflows}`}`, async () => {
            const h = await nativeSessionFixture({
                extensions: [...extensions, registerPitonContext, registerIntegrations],
                setup(root) {
                    setup(root)
                    // On needs no [tracker] or [forge]: the switch alone decides.
                    if (workflows === "off") writeConfig(root, { "workflows.enabled": false })
                    // A workflows key that isn't a table fails only that part (top-level, before any table).
                    if (workflows === "unreadable") {
                        const file = path.join(root, ".piton/config.toml")
                        fs.mkdirSync(path.dirname(file), { recursive: true })
                        const existing = fs.existsSync(file) ? fs.readFileSync(file, "utf8") : ""
                        fs.writeFileSync(file, `workflows = 1\n${existing}`)
                    }
                },
                tools: ["read", "codemode"],
            })
            try {
                h.respond((context) => {
                    const system = getCurrentSystemMessage(context.messages)
                    assert.ok(system, "the request has a system message")
                    const text = getSystemMessageText(system)
                    // The rules sit in their own section; pi's built-in `rules` section stays.
                    assert.match(
                        text,
                        /<project_rules>\n[\s\S]*Always-on fixture instruction\.[\s\S]*\n<\/project_rules>/,
                    )
                    assert.match(text, /<rules>\n/)
                    // The workflow rule is the workflows' part of Piton's one section.
                    assert.doesNotMatch(text, /<workflows>/)
                    switch (workflows) {
                        case "on":
                            assert.ok(pitonSection(text).includes(`# Workflows\n\n${WORKFLOW_CONTEXT}`))
                            break
                        case "unreadable":
                            // A broken file never silently drops the rule; the reason comes with it.
                            assert.ok(pitonSection(text).includes(`# Workflows\n\n${WORKFLOW_CONTEXT}`))
                            assert.match(pitonSection(text), /config\.toml/)
                            break
                        case "off":
                            assert.doesNotMatch(text, /<piton>/)
                            break
                    }
                    return answer("Done")
                })
                await h.prompt("What should I know?")
            } finally {
                await h.cleanup()
            }
        })

    const policy = "Fixture policy: the AGENTS.md setup doesn't apply to Piton workflows."
    for (const policies of ["present", "absent", "unreadable", "with workflows off"] as const)
        it(`sends Project Policies with their precedence when they are ${policies}`, async () => {
            const h = await nativeSessionFixture({
                extensions: [...extensions, registerPitonContext, registerIntegrations],
                setup(root) {
                    setup(root)
                    if (policies === "with workflows off") writeConfig(root, { "workflows.enabled": false })
                    const file = path.join(root, ".piton/policies.md")
                    fs.mkdirSync(path.dirname(file), { recursive: true })
                    switch (policies) {
                        case "present":
                        case "with workflows off":
                            fs.writeFileSync(file, `${policy}\n`)
                            break
                        case "unreadable":
                            // A directory in place of the file fails only the policies part.
                            fs.mkdirSync(file)
                            break
                        case "absent":
                            break
                    }
                },
                tools: ["read", "codemode"],
            })
            try {
                h.respond((context) => {
                    const system = getCurrentSystemMessage(context.messages)
                    assert.ok(system, "the request has a system message")
                    const text = getSystemMessageText(system)
                    // The policies are the workflows' second part of Piton's one section, after the rule.
                    assert.doesNotMatch(text, /<project_policies>/)
                    const piton = pitonSection(text)
                    switch (policies) {
                        case "present":
                            assert.ok(piton.includes(`# Project Policies\n\n${PROJECT_POLICY_PRECEDENCE}\n\n${policy}`))
                            assert.ok(piton.indexOf("# Workflows") < piton.indexOf("# Project Policies"))
                            break
                        case "unreadable":
                            // A broken file never silently drops the policies; the reason comes with the precedence.
                            assert.ok(piton.includes(`# Project Policies\n\n${PROJECT_POLICY_PRECEDENCE}`))
                            assert.match(piton, /can't be read; tell the user[^\n]*policies\.md/)
                            break
                        case "absent":
                            assert.doesNotMatch(piton, /# Project Policies/)
                            break
                        case "with workflows off":
                            assert.equal(piton, "")
                            break
                    }
                    return answer("Done")
                })
                await h.prompt("What should I know?")
            } finally {
                await h.cleanup()
            }
        })

    it("stops the rest of a batch after a blocked edit, except reads, until the next turn", async () => {
        const h = await nativeSessionFixture({ extensions, setup, tools: ["read", "write", "edit"] })
        try {
            h.respond(
                // The scoped write is blocked; the unscoped write after it would run on the unchanged file, so it
                // doesn't run either. The read after them still runs and delivers the rule.
                call(
                    { name: "write", arguments: { path: "target.txt", content: "premature" } },
                    { name: "write", arguments: { path: "notes.md", content: "depends on the edit" } },
                    { name: "read", arguments: { path: "target.txt" } },
                ),
                (context) => {
                    assert.equal(fs.existsSync(path.join(h.root, "notes.md")), false)
                    assert.ok(requestText(context).includes(body))
                    // A new turn starts clean: both writes run.
                    return call(
                        { name: "write", arguments: { path: "target.txt", content: "after" } },
                        { name: "write", arguments: { path: "notes.md", content: "done" } },
                    )
                },
                answer("Done"),
            )
            await h.prompt("Apply the change and record it.")
            const writes = toolResults(h.events, "write")
            assert.deepEqual(
                writes.map((event) => event.isError),
                [true, true, false, false],
            )
            assert.match(
                JSON.stringify(writes[1].result),
                /earlier write of [^ ]*target\.txt in this batch was blocked/,
            )
            assert.equal(toolResults(h.events, "read")[0].isError, false)
            assert.equal(fs.readFileSync(path.join(h.root, "target.txt"), "utf8"), "after")
            assert.equal(fs.readFileSync(path.join(h.root, "notes.md"), "utf8"), "done")
        } finally {
            await h.cleanup()
        }
    })

    it("stops a script's later calls after it catches a blocked edit", async () => {
        const h = await nativeSessionFixture({ extensions, setup })
        try {
            h.respond(
                call({
                    name: "codemode",
                    arguments: {
                        code: 'try { await tools.write({path:"target.txt",content:"premature"}); } catch (_) {} try { await tools.write({path:"notes.md",content:"depends on the edit"}); } catch (e) { text(String(e)); }',
                    },
                }),
                answer("Stopped"),
            )
            await h.prompt("Apply the change in a script.")
            assert.equal(fs.existsSync(path.join(h.root, "notes.md")), false)
            const writes = toolResults(h.events, "write")
            assert.deepEqual(
                writes.map((event) => event.isError),
                [true, true],
            )
            assert.match(JSON.stringify(writes[1].result), /in this batch was blocked/)
        } finally {
            await h.cleanup()
        }
    })

    it("returns discarded nested rules to the model and retains them for later requests and known scopes", async () => {
        const h = await nativeSessionFixture({ extensions, setup })
        try {
            h.respond(
                call({
                    name: "codemode",
                    arguments: {
                        code: 'await tools.read({path:"target.txt"}); try { await tools.write({path:"target.txt",content:"premature"}); } catch (_) {} text("discarded read");',
                    },
                }),
                (context) => {
                    assert.equal(fs.readFileSync(path.join(h.root, "target.txt"), "utf8"), "before")
                    assert.ok(
                        requestText(context).includes(body),
                        JSON.stringify(context.messages.filter((message) => message.role === "toolResult")),
                    )
                    return call({
                        name: "codemode",
                        arguments: { code: 'await tools.write({path:"other.txt",content:"after"}); text("done");' },
                    })
                },
                (context) => {
                    assert.ok(
                        requestText(context).includes(body),
                        "Nested rules must persist, not disappear after one request",
                    )
                    return answer("Done")
                },
            )
            await h.prompt("Read in a script and continue only after receiving its rules.")
            assert.equal(fs.readFileSync(path.join(h.root, "target.txt"), "utf8"), "before")
            assert.equal(fs.readFileSync(path.join(h.root, "other.txt"), "utf8"), "after")
            assert.equal(h.requests.length, 3)
            const nestedWrites = toolResults(h.events, "write")
            assert.deepEqual(
                nestedWrites.map((event) => event.isError),
                [true, false],
            )
            assert.equal(
                h.manager
                    .getBranch()
                    .filter((entry) => entry.type === "custom_message" && entry.customType === "rules-delivery").length,
                1,
            )
        } finally {
            await h.cleanup()
        }
    })

    it("does not persist visibility after a failed model response", async () => {
        const h = await nativeSessionFixture({ extensions, setup, tools: ["read", "write", "edit"] })
        try {
            h.respond(read(), (context) => {
                assert.ok(requestText(context).includes(body))
                return failure("Fixture provider request failed")
            })
            await h.prompt("Read the target")
            assert.equal(
                h.manager.getBranch().filter((entry) => entry.type === "custom" && entry.customType === "rules-state")
                    .length,
                0,
            )
            await h.reopen()
            h.respond(write(), answer("Done"))
            await h.prompt("Continue after the failed request")
            assert.equal(fs.readFileSync(path.join(h.root, "target.txt"), "utf8"), "after")
        } finally {
            await h.cleanup()
        }
    })

    it("delivers the complete rule after reading only the first line of its own file", async () => {
        const h = await nativeSessionFixture({ extensions, setup, tools: ["read", "write", "edit"] })
        try {
            h.respond(
                call({ name: "read", arguments: { path: ".agents/rules/scoped.md", limit: 1 } }),
                (context) => {
                    assert.ok(requestText(context).includes(body))
                    return write()
                },
                answer("Done"),
            )
            await h.prompt("Read the rule header, then apply the change")
            assert.equal(fs.readFileSync(path.join(h.root, "target.txt"), "utf8"), "after")
        } finally {
            await h.cleanup()
        }
    })

    it("keeps visibility on its branch across tree navigation and a fresh session runtime", async () => {
        const h = await nativeSessionFixture({ extensions, setup, tools: ["read", "write", "edit"] })
        try {
            const beforeRead = h.manager.getLeafId()
            assert.ok(beforeRead)
            h.respond(read(), answer("Rules received"))
            await h.prompt("Read the target")
            const visibleBranch = h.manager.getLeafId()
            assert.ok(visibleBranch)
            assert.equal((await h.session.navigateTree(beforeRead, { summarize: false })).cancelled, false)
            h.respond(write(), answer("Read rules before editing"))
            await h.prompt("Attempt the edit on the earlier branch")
            assert.equal(fs.readFileSync(path.join(h.root, "target.txt"), "utf8"), "before")
            assert.equal((await h.session.navigateTree(visibleBranch, { summarize: false })).cancelled, false)
            await h.reopen()
            h.respond((context) => {
                assert.ok(requestText(context).includes(body))
                return write()
            }, answer("Done"))
            await h.prompt("Continue the branch that received its rules")
            assert.equal(fs.readFileSync(path.join(h.root, "target.txt"), "utf8"), "after")
            assert.deepEqual(
                toolResults(h.events, "write").map((event) => event.isError),
                [true, false],
            )
            assert.equal(toolResults(h.events, "read").length, 1)
        } finally {
            await h.cleanup()
        }
    })

    it("clears visibility on native compaction even when old rule text is retained", async () => {
        const h = await nativeSessionFixture({
            extensions: [
                ...extensions,
                (pi) => {
                    pi.on("session_before_compact", (event) => {
                        const kept = event.branchEntries.find(
                            (entry) =>
                                entry.type === "message" &&
                                entry.message.role === "assistant" &&
                                entry.message.content.some((part) => part.type === "toolCall"),
                        )
                        assert.ok(kept)
                        return {
                            compaction: {
                                summary: "Fixture compaction summary",
                                firstKeptEntryId: kept.id,
                                tokensBefore: event.preparation.tokensBefore,
                            },
                        }
                    })
                },
            ],
            setup,
            tools: ["read", "write", "edit"],
        })
        try {
            h.respond(read(), answer("Rules received"))
            await h.prompt("Read the target")
            h.settingsManager.applyOverrides({ compaction: { keepRecentTokens: 1 } })
            await h.session.compact()
            h.respond(
                (context) => {
                    assert.ok(requestText(context).includes(body), "The native retained tail includes the old reminder")
                    return write()
                },
                read(),
                write(),
                answer("Done"),
            )
            await h.prompt("Edit only after fresh rule delivery")
            assert.deepEqual(
                toolResults(h.events, "write").map((event) => event.isError),
                [true, false],
            )
            const reads = toolResults(h.events, "read")
            assert.equal(reads.length, 2)
            assert.ok(JSON.stringify(reads[1].result).includes(body))
        } finally {
            await h.cleanup()
        }
    })

    it("records newly loaded rules as a rules:load history entry once per visible scope", async () => {
        const h = await nativeSessionFixture({ extensions, setup, tools: ["read", "write", "edit"] })
        const loads = () =>
            h.manager
                .getBranch()
                .flatMap((entry) => (entry.type === "custom" && entry.customType === "rules:load" ? [entry.data] : []))
        try {
            h.respond(read(), answer("Rules received"))
            await h.prompt("Read the target")
            assert.deepEqual(loads(), [{ paths: [".agents/rules/scoped.md"] }])
            h.respond(call({ name: "read", arguments: { path: "other.txt" } }), answer("Done"))
            await h.prompt("Read another file in the same scope")
            assert.equal(loads().length, 1)
        } finally {
            await h.cleanup()
        }
    })

    it("supplies a rule's full text once per batch of parallel reads", async () => {
        const h = await nativeSessionFixture({ extensions, setup, tools: ["read", "write", "edit"] })
        const occurrences = (text: string) => text.split(body).length - 1
        try {
            h.respond(
                call(
                    { name: "read", arguments: { path: "target.txt" } },
                    { name: "read", arguments: { path: "other.txt" } },
                ),
                (context) => {
                    assert.equal(occurrences(requestText(context)), 1)
                    return write()
                },
                answer("Done"),
            )
            await h.prompt("Read both files, then apply the change")
            assert.equal(fs.readFileSync(path.join(h.root, "target.txt"), "utf8"), "after")
            const reads = toolResults(h.events, "read").map((event) => JSON.stringify(event.result))
            assert.deepEqual(
                reads.map((result) => result.includes(body)),
                [true, false],
            )
            assert.doesNotMatch(reads[1], /system-reminder/)
            h.respond(call({ name: "read", arguments: { path: "other.txt" } }), answer("Done"))
            await h.prompt("Read a file in the already-visible scope")
            const later = JSON.stringify(toolResults(h.events, "read").at(-1)?.result)
            assert.ok(!later.includes(body))
            assert.match(later, /system-reminder/)
        } finally {
            await h.cleanup()
        }
    })

    it("supplies a discarded batch of nested reads' rule once after the script returns", async () => {
        const h = await nativeSessionFixture({ extensions, setup })
        try {
            h.respond(
                call({
                    name: "codemode",
                    arguments: {
                        code: 'await Promise.all([tools.read({path:"target.txt"}), tools.read({path:"other.txt"})]); text("discarded reads");',
                    },
                }),
                (context) => {
                    assert.equal(requestText(context).split(body).length - 1, 1)
                    return answer("Done")
                },
            )
            await h.prompt("Read both files in a script")
            assert.equal(h.requests.length, 2)
        } finally {
            await h.cleanup()
        }
    })

    it("counts a rule the model wrote, or edited from a seen version, as seen in its new version", async () => {
        const h = await nativeSessionFixture({ extensions, setup, tools: ["read", "write", "edit"] })
        try {
            h.respond(read(), answer("Rules received"))
            await h.prompt("Read the target")
            const rewritten = "Rewritten fixture contract: the model wrote this version itself."
            h.respond(
                // A write authors the whole file: its new version is seen, so the next edit in its scope goes through.
                call({
                    name: "write",
                    arguments: {
                        path: ".agents/rules/scoped.md",
                        content: `---\npaths: ["*.txt"]\n---\n${rewritten}\n`,
                    },
                }),
                write(),
                // An edit from a seen version: the result is known too.
                call({
                    name: "edit",
                    arguments: {
                        path: ".agents/rules/scoped.md",
                        edits: [{ oldText: "wrote this version itself", newText: "edited this version" }],
                    },
                }),
                call({ name: "write", arguments: { path: "other.txt", content: "after" } }),
                answer("Done"),
            )
            await h.prompt("Update the rule, then apply the change")
            assert.deepEqual(
                toolResults(h.events, "write").map((event) => event.isError),
                [false, false, false],
            )
            assert.equal(fs.readFileSync(path.join(h.root, "target.txt"), "utf8"), "after")
            assert.equal(fs.readFileSync(path.join(h.root, "other.txt"), "utf8"), "after")
            // The edit landed, so the last write ran against the edited version, not the written one.
            assert.equal(toolResults(h.events, "edit")[0].isError, false)
            assert.match(fs.readFileSync(path.join(h.root, ".agents/rules/scoped.md"), "utf8"), /edited this version/)
        } finally {
            await h.cleanup()
        }
    })

    it("keeps a rule unseen when the model edited a version it hadn't seen", async () => {
        const h = await nativeSessionFixture({ extensions, setup, tools: ["read", "write", "edit"] })
        try {
            h.respond(
                // The model never read the scoped rule: an edit changes text it doesn't know.
                call({
                    name: "edit",
                    arguments: {
                        path: ".agents/rules/scoped.md",
                        edits: [{ oldText: "name the contract", newText: "state the contract" }],
                    },
                }),
                write(),
                read(),
                write(),
                answer("Done"),
            )
            await h.prompt("Edit the rule, then apply the change")
            assert.equal(toolResults(h.events, "edit")[0].isError, false)
            assert.deepEqual(
                toolResults(h.events, "write").map((event) => event.isError),
                [true, false],
            )
        } finally {
            await h.cleanup()
        }
    })

    it("requires delivery of changed rule contents before another edit", async () => {
        const h = await nativeSessionFixture({ extensions, setup, tools: ["read", "write", "edit"] })
        try {
            h.respond(read(), answer("Rules received"))
            await h.prompt("Read the target")
            const changed = "Changed fixture contract: use the newly delivered instruction."
            scope(h.root, changed)
            h.respond(
                write(),
                read(),
                (context) => {
                    assert.equal(fs.readFileSync(path.join(h.root, "target.txt"), "utf8"), "before")
                    assert.ok(requestText(context).includes(changed))
                    return write()
                },
                answer("Done"),
            )
            await h.prompt("Apply the change under current rules")
            const writes = toolResults(h.events, "write")
            assert.deepEqual(
                writes.map((event) => event.isError),
                [true, false],
            )
        } finally {
            await h.cleanup()
        }
    })
})

for (const result of ["Accepted", "AcceptModified", "Rejected"] as const) {
    it(`continues the actual native session after ${result} codemode review notes`, async () => {
        const note = "Explain the complete naming choice before more work.\nDo not omit this second line."
        const quoted = note
            .split("\n")
            .map((line) => `> ${line}`)
            .join("\n")
        const content = result === "Rejected" ? "before" : result === "AcceptModified" ? "user modified" : "after"
        let prompts = 0
        const h = await nativeSessionFixture({
            extensions: [registerPermission],
            setup(root) {
                fs.mkdirSync(path.join(root, ".piton"))
                writePermissions(root, { defaultMode: "ask", allow: ["codemode"] })
                fs.writeFileSync(path.join(root, "target.txt"), "before")
            },
            async review(root) {
                prompts++
                if (result !== "Rejected") fs.writeFileSync(path.join(root, "target.txt"), content)
                return JSON.stringify({
                    result,
                    content,
                    notes: [{ path: "target.txt", side: "proposed", lineStart: 1, lineEnd: 1, lines: ["after"], note }],
                })
            },
        })
        try {
            h.respond(
                call({
                    name: "codemode",
                    arguments: {
                        code: 'await tools.edit({path:"target.txt",edits:[{oldText:"before",newText:"after"}]}); await tools.write({path:"later.txt",content:"must not run"});',
                    },
                }),
                (context) => {
                    assert.ok(requestText(context).includes(note))
                    assert.equal(fs.existsSync(path.join(h.root, "later.txt")), false)
                    return answer(`${quoted}\n\nI will explain the naming choice before further tools.`)
                },
            )
            await h.prompt("Apply the reviewed edit and address every note")
            assert.equal(prompts, 1)
            assert.equal(h.requests.length, 2)
            assert.equal(fs.readFileSync(path.join(h.root, "target.txt"), "utf8"), content)
            assert.equal(fs.existsSync(path.join(h.root, "later.txt")), false)
            assert.ok(h.session.getLastAssistantText()?.includes(quoted))
            assert.equal(toolResults(h.events, "edit")[0].isError, result === "Rejected")
        } finally {
            await h.cleanup()
        }
    })
}
