import "../host-runtime.ts"

import assert from "node:assert/strict"
import * as fs from "node:fs"
import * as net from "node:net"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import {
    channelRelationTransport,
    type WorkflowEntityView,
    RelationRefused,
    Relations,
    relationTransport,
    setRelationTransport,
} from "../../extensions/__lib/agent.ts"
import { installFakeDaemon } from "../fake-daemon.ts"

/** A daemon socket that records each request line and answers with the next of `answers`. */
async function daemon(answers: unknown[]) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "piton-relations-"))
    const socket = path.join(dir, "agent.sock")
    const requests: Array<Record<string, unknown>> = []
    const server = net.createServer((c) => {
        let buf = ""
        c.setEncoding("utf-8")
        c.on("data", (chunk) => {
            buf += chunk
            if (!buf.includes("\n")) return
            requests.push(JSON.parse(buf))
            c.end(`${JSON.stringify(answers.shift())}\n`)
        })
    })
    await new Promise<void>((resolve) => server.listen(socket, resolve))
    return {
        socket,
        requests,
        close: async () => {
            await new Promise<void>((resolve) => server.close(() => resolve()))
            fs.rmSync(dir, { recursive: true, force: true })
        },
    }
}

const shape = { kind: "task", branch: { name: "9-example", start: "main", target: "main" } }
const view: WorkflowEntityView = {
    state: "started",
    directory: "tasks/9-example",
    shape,
    item: { id: "github:o/r#9", reference: "#9", title: "Example" },
    workflow: { slug: "example" },
    revision: 2,
    children: [],
    pull_requests: [],
    sessions: [1],
} as unknown as WorkflowEntityView

describe("work relations on the daemon's channel", () => {
    it("sends each relation request on the session's channel and reads its answer or refusal", async () => {
        const d = await daemon([
            { type: "relations", workflow_entity: view },
            { type: "refused_relation", refusal: { why: "stale_state", revision: 3 }, message: "stale" },
            { type: "workflow_entities", workflow_entities: [{ directory: "tasks/9-example", shape }] },
        ])
        try {
            const client = new Relations(channelRelationTransport({ kind: "session", socket: d.socket, token: "t" }))
            const directory = path.join(os.tmpdir(), "src/.piton/.local/tasks/9-example")
            assert.deepEqual(await client.workflowEntityWorkflow(directory, 1, { slug: "example" }), view)
            await assert.rejects(
                () => client.workflowEntityWorkflow(directory, 1, { slug: "changed" }),
                (error: unknown) =>
                    error instanceof RelationRefused &&
                    error.refusal.why === "stale_state" &&
                    error.refusal.revision === 3,
            )
            assert.deepEqual(await client.workflowEntities(), [{ directory: "tasks/9-example", shape }])
            // Each line carries the token and the request; directories go out absolute.
            const sent = d.requests.map((line) => line.request as Record<string, unknown>)
            assert.deepEqual(
                d.requests.map((line, index) => [line.token, sent[index].type]),
                [
                    ["t", "workflow_entity_workflow"],
                    ["t", "workflow_entity_workflow"],
                    ["t", "workflow_entities"],
                ],
            )
            assert.equal(sent[0].directory, directory)
            assert.equal(sent[0].revision, 1)
        } finally {
            await d.close()
        }
    })

    it("refuses outside a Piton session, with no fallback", () => {
        setRelationTransport(undefined)
        const saved = { socket: process.env.PITON_AGENT_SOCKET, token: process.env.PITON_AGENT_TOKEN }
        delete process.env.PITON_AGENT_SOCKET
        delete process.env.PITON_AGENT_TOKEN
        try {
            assert.throws(() => relationTransport("workflow tools", "/src"), /need a Piton session/)
        } finally {
            if (saved.socket !== undefined) process.env.PITON_AGENT_SOCKET = saved.socket
            if (saved.token !== undefined) process.env.PITON_AGENT_TOKEN = saved.token
            installFakeDaemon()
        }
    })
})
