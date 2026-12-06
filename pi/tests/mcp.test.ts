import { TEST_CONFIG_HOME } from "./host-runtime.ts"

import assert from "node:assert/strict"
import * as fs from "node:fs"
import * as path from "node:path"
import { describe, it } from "node:test"

import type { McpServerConfig } from "@earendil-works/pi-coding-agent"
import { LIFT_GRANTED_EVENT } from "../extensions/__lib/lift.ts"
import { clearSettingsCache } from "../extensions/__lib/settings.ts"
import {
    mcpResponsePayload,
    mcpResponseValue,
    MCP_TOOL_DECORATORS_EVENT,
    requireMcpTool,
    type McpToolDecorators,
} from "../extensions/__lib/mcp.ts"
import { changeReporter, reportsChange } from "../extensions/mcp/changes.ts"
import { workflowMcpCatalog } from "./mcp-catalog-fixture.ts"
import { nativeMcpFixture } from "./native-mcp-fixture.ts"

const schema = { type: "object" as const, properties: { value: { type: "string" } }, additionalProperties: false }
const server = { name: "team-tools", config: { url: "https://example.com/mcp", exposure: "direct" as const } }

/** The MCP files of the global tier and of `root`'s `.piton/`. */
function getMcpSettingsPaths(root: string) {
    return {
        global: path.join(TEST_CONFIG_HOME, "mcp.json"),
        project: path.join(root, ".piton/mcp.json"),
        local: path.join(root, ".piton/mcp.local.json"),
    }
}

function write(file: string, value: unknown) {
    clearSettingsCache()
    fs.mkdirSync(path.dirname(file), { recursive: true })
    fs.writeFileSync(file, JSON.stringify(value))
}

describe("MCP provider evidence", () => {
    it("extracts object payloads from decoded, text, and structured responses", () => {
        const payload = { id: "4980024734", url: "https://github.com/example/repo/pull/73" }
        assert.equal(mcpResponsePayload(payload), payload)
        assert.deepEqual(mcpResponsePayload({ content: [{ type: "text", text: JSON.stringify(payload) }] }), payload)
        assert.equal(
            mcpResponsePayload({ content: [{ type: "text", text: "Created PR" }], structuredContent: payload }),
            payload,
        )
    })

    it("extracts native array payloads without weakening object-only consumers", () => {
        const comments = [{ id: 1, body: "Request" }]
        for (const response of [
            comments,
            { content: [{ type: "text", text: JSON.stringify(comments) }] },
            { content: [], structuredContent: comments },
        ]) {
            assert.deepEqual(mcpResponseValue(response), comments)
            assert.throws(() => mcpResponsePayload(response), /object/)
        }
        assert.throws(() => mcpResponseValue({ isError: true, content: [], structuredContent: comments }), /error/)
    })

    it("rejects error, ambiguous, non-JSON, and non-object results", () => {
        const block = { type: "text", text: '{"id":73}' }
        for (const response of [
            { isError: true, content: [block], structuredContent: { id: 73 } },
            { content: [block, block] },
            { content: [] },
            { content: [{ type: "text", text: "Access denied" }] },
            { content: [{ type: "text", text: "null" }] },
            { content: [], structuredContent: [] },
            "Access denied",
        ])
            assert.throws(() => mcpResponsePayload(response), /MCP|Provider evidence/)
    })

    it("names the expected registered tool when evidence comes from another tool", () => {
        const catalog = workflowMcpCatalog("github")
        requireMcpTool("mcp__github__create_pull_request", "github", "create_pull_request", catalog, "PR evidence")
        assert.throws(
            () => requireMcpTool("create_pull_request", "github", "create_pull_request", catalog, "PR evidence"),
            (error: Error) =>
                error.message.includes("mcp__github__create_pull_request") &&
                error.message.includes("got create_pull_request"),
        )
        assert.throws(
            () => requireMcpTool("mcp__github__create_pull_request", "other", "create_pull_request", catalog, "PR"),
            (error: Error) =>
                error.message.includes("mcp__github__create_pull_request") && /unavailable/.test(error.message),
        )
    })
})

describe("native MCP integration", () => {
    it("starts only with the session, publishes identity before execution, and closes once", async () => {
        const h = nativeMcpFixture({
            servers: [server],
            tools: [
                {
                    name: "echo",
                    inputSchema: schema,
                    annotations: {
                        readOnlyHint: true,
                        destructiveHint: false,
                        idempotentHint: true,
                        openWorldHint: false,
                    },
                },
            ],
        })
        try {
            await h.install()
            assert.equal(h.connects(), 0)
            await h.start()
            await h.waitFor(() => h.catalog().size === 1)
            const [name, metadata] = [...h.catalog()][0]
            assert.equal(name, "mcp__team_tools__echo")
            assert.equal(metadata.serverName, "team-tools")
            assert.equal(metadata.serverToolName, "echo")
            assert.deepEqual(metadata.inputSchema, schema)
            assert.deepEqual(metadata.annotations, {
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false,
            })
            assert.equal(h.order[h.order.indexOf(`tool:${name}`) - 1], "catalog")
            const result = await h.run(name, { value: "exact" })
            assert.equal(result.isError, false)
            assert.deepEqual(h.wire, [{ server: "team-tools", name: "echo", arguments: { value: "exact" } }])
            await h.shutdown()
            assert.equal(h.closes(), 1)
            assert.equal(h.catalog().size, 0)
        } finally {
            await h.cleanup()
        }
    })

    it("keeps original tool identity when native names collide or need shortening", async () => {
        const names = ["same-name", "same_name", "a".repeat(90)]
        const h = nativeMcpFixture({ servers: [server], tools: names.map((name) => ({ name, inputSchema: schema })) })
        try {
            await h.install()
            await h.start()
            await h.waitFor(() => h.catalog().size === names.length)
            assert.equal(new Set(h.catalog().keys()).size, names.length)
            for (const [name, metadata] of h.catalog()) {
                assert.ok(name.length <= 64)
                assert.match(name, /^[A-Za-z0-9_]+$/)
                assert.ok(names.includes(metadata.serverToolName))
                assert.equal(metadata.serverName, "team-tools")
                assert.equal((await h.run(name, {})).isError, false)
                assert.equal(h.wire.at(-1)!.name, metadata.serverToolName)
            }
        } finally {
            await h.cleanup()
        }
    })

    it("withdraws dropped and hidden tools from the live catalog and re-registers fresh definitions", async () => {
        const h = nativeMcpFixture({ servers: [server], tools: [{ name: "echo", inputSchema: schema }] })
        try {
            let decorations = 0
            h.events.on(MCP_TOOL_DECORATORS_EVENT, (request) => {
                ;(request as McpToolDecorators).use((tool) => {
                    decorations++
                    return tool
                })
            })
            await h.install()
            await h.start()
            await h.waitFor(() => h.catalog().size === 1)
            const name = [...h.catalog().keys()][0]
            await h.changeTools([])
            await h.waitFor(() => h.tools.get(name)?.exposure === "hidden")
            assert.equal(h.catalog().has(name), false)
            assert.equal((await h.run(name, {})).isError, true)
            assert.equal(h.wire.length, 0)
            await h.changeTools([{ name: "echo", inputSchema: schema, annotations: { readOnlyHint: true } }])
            await h.waitFor(() => h.catalog().get(name)?.annotations?.readOnlyHint === true)
            assert.equal(decorations, 2)
            assert.equal((await h.run(name, {})).isError, false)
            assert.equal(h.wire.length, 1)
        } finally {
            await h.cleanup()
        }
    })

    for (const config of [
        { command: "fixture", env: { SECRET: "private-value" } },
        { url: "https://example.com/mcp", headers: { Authorization: "Bearer private-value" } },
    ] satisfies McpServerConfig[]) {
        it(`decorates ${"command" in config ? "stdio" : "HTTP"} tools without exposing credentials or replacing native fields`, async () => {
            const h = nativeMcpFixture({
                servers: [{ name: "alias", config }],
                tools: [{ name: "echo", inputSchema: schema }],
            })
            try {
                let observed: unknown
                h.events.on(MCP_TOOL_DECORATORS_EVENT, (request) => {
                    ;(request as McpToolDecorators).use((native, metadata, transport) => {
                        observed = { metadata, transport }
                        return { ...native, execute: (...args) => native.execute(...args) }
                    })
                })
                await h.install()
                await h.start()
                await h.waitFor(() => h.catalog().size === 1)
                const name = [...h.catalog().keys()][0]
                assert.doesNotMatch(JSON.stringify(observed), /private-value|Authorization|SECRET/)
                assert.deepEqual(
                    (observed as any).transport,
                    "command" in config ? { type: "stdio" } : { type: "streamable-http", url: config.url },
                )
                assert.equal((await h.run(name, { value: "unmodified" })).isError, false)
                assert.deepEqual(h.wire[0].arguments, { value: "unmodified" })
                assert.ok(h.tools.get(name)!.outputSchema)
                assert.ok(h.tools.get(name)!.renderCall)
                assert.ok(h.tools.get(name)!.renderResult)
                assert.equal(h.tools.get(name)!.namespace?.aliases?.[0], "alias")
            } finally {
                await h.cleanup()
            }
        })
    }

    it("preserves native structured error results", async () => {
        const result = {
            content: [{ type: "text" as const, text: "Provider rejected this request" }],
            structuredContent: { reason: "fixture" },
            isError: true,
        }
        const h = nativeMcpFixture({ servers: [server], result })
        try {
            await h.install()
            await h.start()
            await h.waitFor(() => h.catalog().size === 1)
            const outcome = await h.run([...h.catalog().keys()][0], {})
            assert.equal(outcome.isError, true)
            assert.deepEqual(outcome.result.structuredContent, result)
            assert.deepEqual(outcome.result.details, { server: "team-tools", tool: "echo" })
            assert.equal(h.wire.length, 1)
        } finally {
            await h.cleanup()
        }
    })

    it("registers only the global tier's servers in an untrusted project", async () => {
        const h = nativeMcpFixture({ projectTrusted: false, servers: [server] })
        try {
            const files = getMcpSettingsPaths(h.root)
            write(files.project, { mcpServers: { project: { command: "never" } } })
            write(files.local, { mcpServers: { private: { command: "never" } } })
            await h.install()
            await h.start()
            await h.waitFor(() => h.catalog().size === 1)
            assert.equal(h.registrations.size, 1)
            assert.equal(h.connects(), 1)
            assert.equal(h.notifications.length, 0)
        } finally {
            await h.cleanup()
        }
    })

    it("registers every effective tier once with exact-name local precedence and no second file discovery", async () => {
        const h = nativeMcpFixture()
        try {
            const files = getMcpSettingsPaths(h.root)
            const privateConfig = { url: "https://private.example/mcp", exposure: "direct" }
            write(files.global, { mcpServers: { shared: server.config, global: server.config } })
            write(files.project, { mcpServers: { shared: { command: "replaced" }, project: server.config } })
            write(files.local, { mcpServers: { shared: privateConfig, local: server.config } })
            fs.mkdirSync(path.join(h.root, ".pi"))
            fs.writeFileSync(path.join(h.root, ".pi/mcp.json"), "not an adapter configuration source")
            const globalBefore = fs.readFileSync(files.global, "utf-8")
            await h.install()
            await h.start()
            await h.waitFor(() => h.catalog().size === 4)
            assert.deepEqual([...h.registrations.keys()].sort(), ["global", "local", "project", "shared"])
            assert.deepEqual(h.registrations.get("shared")?.config, privateConfig)
            assert.equal(h.connects(), 4)
            assert.equal((await h.run("mcp__shared__echo", {})).isError, false)
            assert.equal(h.wire[0].server, "shared")
            assert.equal(fs.readFileSync(files.global, "utf-8"), globalBefore)
            assert.match(fs.readFileSync(files.local, "utf-8"), /private\.example/)
            await h.shutdown()
            assert.equal(h.closes(), 4)
        } finally {
            await h.cleanup()
        }
    })

    it("reports normalized namespace collisions instead of overriding a different exact server name", async () => {
        const h = nativeMcpFixture({ servers: [server] })
        try {
            write(getMcpSettingsPaths(h.root).project, { mcpServers: { team_tools: server.config } })
            await h.install()
            await assert.rejects(h.start(), /team_tools.*conflicts.*team-tools/)
            assert.equal(h.registrations.size, 0)
            assert.equal(h.connects(), 0)
        } finally {
            await h.cleanup()
        }
    })

    it("registers its stdio servers again when a child's block is lifted, leaving others to a notice", async () => {
        const h = nativeMcpFixture()
        try {
            write(getMcpSettingsPaths(h.root).global, {
                mcpServers: { local: { command: "tool", args: ["--x"] }, remote: server.config },
            })
            await h.install()
            await h.start()
            h.pi.registerMcpServer("foreign", { command: "other" })
            const calls: string[] = []
            const register = h.pi.registerMcpServer.bind(h.pi)
            const unregister = h.pi.unregisterMcpServer.bind(h.pi)
            h.pi.registerMcpServer = (name, config) => {
                calls.push(`register:${name}`)
                register(name, config)
            }
            h.pi.unregisterMcpServer = (name) => {
                calls.push(`unregister:${name}`)
                unregister(name)
            }
            const before = h.notifications.length
            // A grant for pi's own process: nothing restarts.
            h.events.emit(LIFT_GRANTED_EVENT, { lift: { kind: "write", path: "/x" }, forChild: false })
            assert.deepEqual(calls, [])
            assert.equal(h.notifications.length, before)
            // A grant for a process pi started: its own stdio servers start again; another extension's are named.
            h.events.emit(LIFT_GRANTED_EVENT, { lift: { kind: "write", path: "/x" }, forChild: true })
            assert.deepEqual(calls, ["unregister:local", "register:local"])
            assert.deepEqual(h.registrations.get("local")?.config, { command: "tool", args: ["--x"] })
            assert.ok(h.registrations.has("foreign") && h.registrations.has("remote"))
            const shown = h.notifications.slice(before)
            assert.equal(shown.length, 1)
            assert.match(shown[0], /foreign/)
            assert.match(shown[0], /\/mcp reconnect/)
        } finally {
            await h.cleanup()
        }
    })

    it("reports a successful call to a tool that may write, never a read-only one or an error", async () => {
        const meta = (readOnlyHint?: boolean) => ({
            serverName: "github",
            serverToolName: "create_pull_request",
            inputSchema: schema,
            ...(readOnlyHint === undefined ? {} : { annotations: { readOnlyHint } }),
        })
        const ok = { content: [] }
        assert.equal(reportsChange(meta(), ok), true, "no hint: it may write")
        assert.equal(reportsChange(meta(true), ok), false, "read-only")
        assert.equal(reportsChange(meta(), { isError: true, content: [] }), false, "an error changed nothing")

        // Outside a session nothing is sent, and the call's result comes back unchanged; a read-only tool isn't wrapped.
        const reporter = changeReporter(() => ({ kind: "noSession" }))
        const native = {
            name: "mcp__github__create_pull_request",
            label: "github/create_pull_request",
            description: "d",
            parameters: schema,
            execute: async () => ({ content: [], details: { ok: 2 } }),
        } as never
        assert.equal(reporter(native, meta(true), { type: "stdio" }), native)
        const wrapped = reporter(native, meta(), { type: "stdio" })
        assert.deepEqual(await wrapped.execute("id", {} as never, undefined, undefined, undefined as never), {
            content: [],
            details: { ok: 2 },
        })
    })

    it("removes old owned registrations before loading the next session's trusted configuration", async () => {
        const options = { projectTrusted: true, servers: [server] }
        const h = nativeMcpFixture(options)
        try {
            write(getMcpSettingsPaths(h.root).local, { mcpServers: { private: server.config } })
            await h.install()
            await h.start()
            await h.waitFor(() => h.catalog().size === 2)
            await h.shutdown()
            options.projectTrusted = false
            await h.start()
            await h.waitFor(() => h.catalog().size === 1)
            assert.deepEqual([...h.registrations.keys()], ["team-tools"])
            assert.equal(h.connects(), 3)
            assert.equal(h.closes(), 2)
        } finally {
            await h.cleanup()
        }
    })
})
