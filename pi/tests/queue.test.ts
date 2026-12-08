import "./host-runtime.ts"

import assert from "node:assert/strict"
import { describe, it } from "node:test"

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"

import type { QueueHandover, SessionChannel } from "../extensions/__lib/agent.ts"
import queue, { endedBy, Handoff } from "../extensions/queue/index.ts"

// The daemon's side, against real pi: cli/tests/e2e/view.mjs ("the queue") and attach.mjs.
const session: SessionChannel = { kind: "session", socket: "/nowhere", token: "t" }

type Sent = { content: unknown; options: unknown }

function harness(answers: { next?: QueueHandover; addFails?: boolean } = {}) {
    const calls: string[] = []
    const sent: Sent[] = []
    let releaseAdd: () => void = () => {}
    const added = new Promise<void>((resolve) => (releaseAdd = resolve))
    const handoff = new Handoff(
        { sendUserMessage: (content, options) => void sent.push({ content, options }) },
        session,
        {
            add: async (_session, lane, text) => {
                calls.push(`add ${lane} ${text}`)
                await added
                if (answers.addFails) throw new Error("daemon gone")
            },
            next: async (_session, boundary, ended) => {
                calls.push(`next ${boundary} ${ended}`)
                return answers.next
            },
        },
    )
    return { handoff, calls, sent, releaseAdd }
}

const working = { isIdle: () => false }
const idle = { isIdle: () => true }

describe("queue extension", () => {
    it("registers nothing outside a Piton session", () => {
        const saved = { socket: process.env.PITON_AGENT_SOCKET, token: process.env.PITON_AGENT_TOKEN }
        delete process.env.PITON_AGENT_SOCKET
        delete process.env.PITON_AGENT_TOKEN
        try {
            const events: string[] = []
            queue({ on: (event: string) => void events.push(event) } as unknown as ExtensionAPI)
            assert.deepEqual(events, [])
        } finally {
            if (saved.socket !== undefined) process.env.PITON_AGENT_SOCKET = saved.socket
            if (saved.token !== undefined) process.env.PITON_AGENT_TOKEN = saved.token
        }
    })

    it("asks for a boundary's message only after the adds before it reached the daemon", async () => {
        const h = harness()
        h.handoff.add("steer", "s", [], working)
        const boundary = h.handoff.boundary("turn_end", "normally", working)
        await new Promise((resolve) => setTimeout(resolve, 10))
        assert.deepEqual(h.calls, ["add steer s"], "the boundary waits")
        h.releaseAdd()
        await boundary
        assert.deepEqual(h.calls, ["add steer s", "next turn_end normally"])
    })

    it("hands pi the daemon's message at the boundary, expanded as pi would, with its images", async () => {
        const image = { type: "image" as const, data: "AA", mimeType: "image/png" }
        const h = harness({ next: { deliver_as: "steer", text: "a\n\nb", images: [image] } })
        h.releaseAdd()
        await h.handoff.boundary("turn_end", "normally", working)
        assert.deepEqual(h.sent, [
            {
                content: [{ type: "text", text: "a\n\nb" }, image],
                options: { deliverAs: "steer", expandPromptTemplates: true },
            },
        ])
    })

    it("starts a run with it once pi settled", async () => {
        const h = harness({ next: { deliver_as: "followUp", text: "later", images: [] } })
        h.releaseAdd()
        await h.handoff.boundary("settled", "normally", idle)
        assert.deepEqual(h.sent, [{ content: "later", options: { deliverAs: undefined, expandPromptTemplates: true } }])
    })

    it("asks at once for a message added after the run settled", async () => {
        const h = harness({ next: { deliver_as: "followUp", text: "f", images: [] } })
        h.handoff.add("follow_up", "f", [], idle)
        h.releaseAdd()
        await h.handoff.boundary("turn_end", "normally", working)
        assert.ok(h.calls.includes("next settled normally"), h.calls.join(", "))
    })

    it("gives pi the message back when the daemon can't take it", async () => {
        const h = harness({ addFails: true })
        h.handoff.add("follow_up", "f", [], working)
        h.releaseAdd()
        await h.handoff.boundary("agent_end", "normally", working)
        assert.deepEqual(h.sent[0], { content: "f", options: { deliverAs: "followUp", expandPromptTemplates: true } })
    })

    it("reads how a turn ended from its last message", () => {
        assert.equal(endedBy({ role: "assistant", stopReason: "stop" }), "normally")
        assert.equal(endedBy({ role: "assistant", stopReason: "toolUse" }), "normally")
        assert.equal(endedBy({ role: "assistant", stopReason: "aborted" }), "aborted")
        assert.equal(endedBy({ role: "assistant", stopReason: "error" }), "error")
        assert.equal(endedBy({ role: "assistant", stopReason: "length" }), "length")
        assert.equal(endedBy(undefined), "normally")
    })
})
