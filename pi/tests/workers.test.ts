import "./host-runtime.ts"

import assert from "node:assert/strict"
import { describe, it } from "node:test"

import type { ExtensionAPI, ToolDefinition } from "@earendil-works/pi-coding-agent"

import { daemonDecides } from "../extensions/permissions/index.ts"
import { WORKER_TOOLS } from "../extensions/__lib/workers.ts"
import workers from "../extensions/workers/index.ts"

// Requests to the daemon: tests/sockets/workers.test.ts.
describe("workers extension", () => {
    it("registers nothing outside a Piton session", () => {
        const saved = { socket: process.env.PITON_AGENT_SOCKET, token: process.env.PITON_AGENT_TOKEN }
        delete process.env.PITON_AGENT_SOCKET
        delete process.env.PITON_AGENT_TOKEN
        try {
            const names: string[] = []
            workers({ registerTool: (tool: ToolDefinition) => names.push(tool.name) } as unknown as ExtensionAPI)
            assert.deepEqual(names, [])
        } finally {
            if (saved.socket !== undefined) process.env.PITON_AGENT_SOCKET = saved.socket
            if (saved.token !== undefined) process.env.PITON_AGENT_TOKEN = saved.token
        }
    })

    it("is decided by the daemon, not the permissions extension", () => {
        for (const name of WORKER_TOOLS) assert.ok(daemonDecides(name), name)
        assert.ok(!daemonDecides("bash"))
    })
})
