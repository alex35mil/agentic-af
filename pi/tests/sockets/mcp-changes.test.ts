import "../host-runtime.ts"

import assert from "node:assert/strict"
import * as fs from "node:fs"
import * as net from "node:net"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import { changeReporter } from "../../extensions/mcp/changes.ts"

/** A fake daemon that records each request and answers `ok`. */
async function fakeDaemon() {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "piton-agent-"))
    const socket = path.join(dir, "agent.sock")
    const requests: unknown[] = []
    let seen: () => void = () => {}
    const server = net.createServer((c) => {
        let buf = ""
        c.setEncoding("utf-8")
        c.on("data", (chunk) => {
            buf += chunk
            if (!buf.includes("\n")) return
            requests.push(JSON.parse(buf))
            c.end(`${JSON.stringify({ type: "ok" })}\n`)
            seen()
        })
    })
    await new Promise<void>((resolve) => server.listen(socket, resolve))
    return {
        socket,
        requests,
        next: () => new Promise<void>((resolve) => (seen = resolve)),
        close: async () => {
            await new Promise<void>((resolve) => server.close(() => resolve()))
            fs.rmSync(dir, { recursive: true, force: true })
        },
    }
}

const tool = (result: unknown) =>
    ({
        name: "mcp__github__merge_pull_request",
        label: "github/merge_pull_request",
        description: "d",
        parameters: { type: "object" },
        execute: async () => result,
    }) as never

describe("MCP write reports on the daemon's channel", () => {
    it("sends `changed` with the server after a successful write, and nothing after an error", async () => {
        const daemon = await fakeDaemon()
        try {
            const reporter = changeReporter(() => ({ kind: "session", socket: daemon.socket, token: "pi-token" }))
            const meta = { serverName: "github", serverToolName: "merge_pull_request", inputSchema: {} }
            const seen = daemon.next()
            await reporter(tool({ content: [] }), meta, { type: "stdio" }).execute(
                "id",
                {} as never,
                undefined,
                undefined,
                undefined as never,
            )
            await seen
            assert.deepEqual(daemon.requests, [{ token: "pi-token", request: { type: "changed", server: "github" } }])

            await reporter(tool({ isError: true, content: [] }), meta, { type: "stdio" }).execute(
                "id",
                {} as never,
                undefined,
                undefined,
                undefined as never,
            )
            await new Promise((resolve) => setTimeout(resolve, 50))
            assert.equal(daemon.requests.length, 1, "an error reports nothing")
        } finally {
            await daemon.close()
        }
    })
})
