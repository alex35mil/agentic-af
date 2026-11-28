import "../host-runtime.ts"
import { factsLine } from "../host-runtime.ts"
import { fixture, note, protectedArgs, textOf } from "../permissions-files-fixture.ts"

import assert from "node:assert/strict"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"
import { Worker } from "node:worker_threads"

import { clearFactsCache } from "../../extensions/__lib/agent.ts"
import { clearProtectedCache } from "../../extensions/__lib/protected.ts"
import { daemonDecides } from "../../extensions/permissions/index.ts"
import { PROTECTED_TOOLS, registerProtectedTools } from "../../extensions/permissions/protected.ts"

/**
 * A fake daemon on `agent.sock` for a host session in `workspace`: answers `facts` (also to the `piton config protected`
 * pi runs synchronously, so it serves from a worker thread), records each protected write, and answers it with the next
 * outcome.
 */
function fakeDaemon(workspace: string, outcomes: unknown[]) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "piton-agent-"))
    const socket = path.join(dir, "agent.sock")
    const requests: { token: string; type: string; path?: string; content?: string; from?: string; to?: string }[] = []
    let worker: Worker | undefined
    const env = {
        PITON_AGENT_SOCKET: process.env.PITON_AGENT_SOCKET,
        PITON_AGENT_TOKEN: process.env.PITON_AGENT_TOKEN,
    }
    return {
        requests,
        async start() {
            worker = new Worker(
                `const net = require("node:net"); const { parentPort, workerData } = require("node:worker_threads");
                const outcomes = [...workerData.outcomes];
                net.createServer((c) => {
                    let buf = "";
                    c.setEncoding("utf-8");
                    c.on("data", (chunk) => {
                        buf += chunk;
                        if (!buf.includes("\\n")) return;
                        const envelope = JSON.parse(buf);
                        if (envelope.request.type === "facts") return c.end(JSON.stringify(workerData.facts) + "\\n");
                        parentPort.postMessage(envelope);
                        c.end(JSON.stringify({ type: envelope.request.type, ...outcomes.shift() }) + "\\n");
                    });
                }).listen(workerData.socket, () => parentPort.postMessage("listening"));`,
                { eval: true, workerData: { socket, outcomes, facts: factsLine("host", workspace) } },
            )
            await new Promise<void>((resolve) =>
                worker!.on("message", (message: unknown) => {
                    if (message === "listening") return resolve()
                    const envelope = message as {
                        token: string
                        request: { type: string; path?: string; content?: string; from?: string; to?: string }
                    }
                    requests.push({ token: envelope.token, ...envelope.request })
                }),
            )
            process.env.PITON_AGENT_SOCKET = socket
            process.env.PITON_AGENT_TOKEN = "t0ken"
            clearProtectedCache()
            clearFactsCache()
        },
        async stop() {
            for (const [key, value] of Object.entries(env)) {
                if (value === undefined) delete process.env[key]
                else process.env[key] = value
            }
            clearProtectedCache()
            clearFactsCache()
            await worker?.terminate()
            fs.rmSync(dir, { recursive: true, force: true })
        },
    }
}

describe("protected files in a session", () => {
    for (const kind of ["edit", "write"] as const) {
        it(`${kind} goes through the daemon under piton, even when edits are allowed`, async () => {
            const h = await fixture("allow", { allow: ["edit", "write"] })
            const daemon = fakeDaemon(h.root, [{ outcome: "approved", modified: false, content: "x", notes: [] }])
            await daemon.start()
            try {
                const before = fs.readFileSync(path.join(h.root, ".piton/config.toml"), "utf-8")
                const outcome = await h.run(kind, protectedArgs(kind))
                assert.equal(outcome.isError, false, textOf(outcome))
                assert.equal(daemon.requests.length, 1)
                const request = daemon.requests[0]!
                assert.equal(request.type, "write")
                assert.equal(request.token, "t0ken")
                // The daemon canonicalizes the path itself; the pi sends it as the tool resolved it.
                assert.equal(fs.realpathSync(request.path!), path.join(fs.realpathSync(h.root), ".piton/config.toml"))
                assert.equal(request.content, kind === "edit" ? before.replace('"codemode"', '"codemode", "read"') : "")
                // The daemon writes; the pi never does.
                assert.equal(fs.readFileSync(path.join(h.root, ".piton/config.toml"), "utf-8"), before)
                assert.equal(h.prompts(), 0)
            } finally {
                await daemon.stop()
                await h.cleanup()
            }
        })
    }

    it("returns the user's version, rejection, and refusals as the outcome", async () => {
        const h = await fixture("allow")
        const daemon = fakeDaemon(h.root, [
            { outcome: "approved", modified: true, content: "mine", notes: [note] },
            { outcome: "rejected", notes: [] },
            { outcome: "refused", reason: "another protected write is waiting" },
        ])
        await daemon.start()
        try {
            const modified = await h.run("write", protectedArgs("write"))
            assert.equal(modified.isError, false)
            assert.match(textOf(modified), /user's version[\s\S]*mine/)
            assert.ok(textOf(modified).includes(note.note))

            const rejected = await h.run("write", protectedArgs("write"))
            assert.equal(rejected.isError, true)
            assert.match(textOf(rejected), /^\[rejected\]/)
            assert.equal(h.aborted(), true, "a rejection without notes ends the turn, like the review")

            const refused = await h.run("write", protectedArgs("write"))
            assert.equal(refused.isError, true)
            assert.match(textOf(refused), /another protected write/)
        } finally {
            await daemon.stop()
            await h.cleanup()
        }
    })

    it("deletes and renames protected files through the daemon, which decides them alone", async () => {
        // A deny rule on everything: the daemon's question is the only one, and no rule here applies.
        const h = await fixture("deny")
        const daemon = fakeDaemon(h.root, [
            { outcome: "done" },
            { outcome: "done" },
            { outcome: "refused", reason: "src/a.ts isn't a protected file of this session; delete it with bash" },
            { outcome: "denied" },
        ])
        await daemon.start()
        try {
            registerProtectedTools(h.pi, { kind: "session", socket: process.env.PITON_AGENT_SOCKET!, token: "t0ken" })
            for (const tool of PROTECTED_TOOLS) assert.equal(daemonDecides(tool), true, tool)

            const deleted = await h.run("delete_protected_file", { path: ".pi/settings.json" })
            assert.equal(deleted.isError, false, textOf(deleted))
            const renamed = await h.run("rename_protected_file", { from: ".pi/a.json", to: "/abs/.pi/b.json" })
            assert.equal(renamed.isError, false, textOf(renamed))
            assert.deepEqual(
                daemon.requests.map(({ type, path: p, from, to }) => ({ type, path: p, from, to })),
                [
                    {
                        type: "delete",
                        path: path.join(h.context.cwd, ".pi/settings.json"),
                        from: undefined,
                        to: undefined,
                    },
                    {
                        type: "rename",
                        path: undefined,
                        from: path.join(h.context.cwd, ".pi/a.json"),
                        to: "/abs/.pi/b.json",
                    },
                ],
                "paths are sent resolved",
            )

            const refused = await h.run("delete_protected_file", { path: "src/a.ts" })
            assert.equal(refused.isError, true)
            assert.match(textOf(refused), /with bash/)
            assert.equal(h.aborted(), false, "a refusal keeps the turn")

            const denied = await h.run("delete_protected_file", { path: ".pi/settings.json" })
            assert.match(textOf(denied), /^\[rejected\]/)
            assert.equal(h.aborted(), true, "a denial ends the turn")
            assert.equal(h.prompts(), 0, "nothing asked here")
        } finally {
            await daemon.stop()
            await h.cleanup()
        }
    })

    it("registers the protected-file tools only in a session", async () => {
        const names = async () => {
            const h = await fixture()
            try {
                return h.pi.getAllTools().map((tool) => tool.name)
            } finally {
                await h.cleanup()
            }
        }
        assert.equal((await names()).includes("delete_protected_file"), false)
        const daemon = fakeDaemon(os.tmpdir(), [])
        await daemon.start()
        try {
            const inSession = await names()
            for (const tool of PROTECTED_TOOLS) assert.ok(inSession.includes(tool), tool)
        } finally {
            await daemon.stop()
        }
    })
})
