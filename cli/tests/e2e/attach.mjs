// End-to-end tests of the piton daemon and `piton attach` against real pi with the faux extension: attach joins a
// running session of its checkout (started with `piton start`) and launches nothing.
// Usage (in cli/): cargo build && node tests/e2e/attach.mjs [test-name...], or `mise run cli:test`
// Host mode (sandboxes don't nest, so a sandboxed session can't start a sandboxed pi); mise and the login-shell
// environment are off.
import { spawn } from "node:child_process";
import { mkdtempSync, mkdirSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import assert from "node:assert/strict";

import { pitonArgs, startSession, testEnv, writeConfig } from "./config.mjs";

const root = resolve(import.meta.dirname, "../..");
const piton = join(root, "target/debug/piton");
const ext = join(root, "tests/fixtures/faux-extension.ts");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const queueExt = join(root, "../pi/extensions/queue/index.ts");

/// `options.queue` loads the pi package's queue extension: the daemon holds the session's queue.
function setup(options = {}) {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), "piton-e2e-")));
    const ws = join(dir, "ws");
    const agent = join(dir, "agent");
    mkdirSync(join(ws, ".git"), { recursive: true });
    mkdirSync(agent);
    const socket = join(dir, "piton.sock");
    const config = writeConfig(dir, {
        daemon: {
            socket,
            log: join(dir, "piton.log"),
            pi: { args: ["-e", ext, ...(options.queue ? ["-e", queueExt] : []), "--model", "faux/faux-1"] },
            env: { login_shell: false },
            integrations: { mise: { enabled: false }, tailscale: { enabled: false } },
            stop: { terminate_after: "3s", kill_after: "1s" },
        },
    });
    const env = testEnv({ PI_CODING_AGENT_DIR: agent, PITON_FAUX_TPS: "40" });
    return { dir, ws, agent, socket, config, env };
}

async function startDaemon(ctx) {
    const d = spawn(piton, pitonArgs(ctx.dir, ["daemon"]), { env: ctx.env, stdio: ["ignore", "ignore", "pipe"] });
    let err = "";
    d.stderr.on("data", (c) => (err += c));
    for (let i = 0; i < 100; i++) {
        if (err.includes("listening")) break;
        await sleep(50);
    }
    assert.ok(err.includes("listening"), "daemon didn't start: " + err);
    d.exited = new Promise((r) => d.on("exit", (code, signal) => r({ code, signal })));
    d.stderrText = () => err;
    return d;
}

function attach(ctx, name, cwd = ctx.ws) {
    const child = spawn(piton, pitonArgs(ctx.dir, ["attach"]), { cwd, env: ctx.env, stdio: ["pipe", "pipe", "pipe"] });
    const c = { name, child, records: [], waiters: [], stderr: "", n: 0 };
    let buf = "";
    child.stdout.on("data", (chunk) => {
        buf += chunk;
        let nl;
        while ((nl = buf.indexOf("\n")) >= 0) {
            const line = buf.slice(0, nl);
            buf = buf.slice(nl + 1);
            if (!line.trim()) continue;
            const rec = JSON.parse(line);
            c.records.push(rec);
            for (const w of [...c.waiters]) if (w.pred(rec)) { c.waiters.splice(c.waiters.indexOf(w), 1); w.resolve(rec); }
        }
    });
    child.stderr.on("data", (d) => (c.stderr += d));
    c.exited = new Promise((r) => child.on("exit", (code, signal) => r({ code, signal })));
    c.send = (cmd) => {
        const id = cmd.id ?? `${name}-${++c.n}`;
        child.stdin.write(JSON.stringify({ ...cmd, id }) + "\n");
        return id;
    };
    c.raw = (obj) => child.stdin.write(JSON.stringify(obj) + "\n");
    c.wait = (pred, ms = 15000) => {
        const hit = c.records.find(pred);
        if (hit) return Promise.resolve(hit);
        return new Promise((res, rej) => {
            const w = { pred, resolve: res };
            c.waiters.push(w);
            setTimeout(() => rej(new Error(`${name}: timeout; last ${JSON.stringify(c.records.slice(-3).map((r) => r.type))}; stderr ${c.stderr}`)), ms);
        });
    };
    c.waitNew = (pred, ms) => {
        const from = c.records.length;
        return c.wait((r) => c.records.indexOf(r) >= from && pred(r), ms);
    };
    c.call = async (cmd, ms) => {
        const id = c.send(cmd);
        return c.wait((r) => r.type === "response" && r.id === id, ms);
    };
    c.close = () => {
        child.stdin.end();
        return c.exited;
    };
    return c;
}

async function pitonCli(ctx, args) {
    const p = spawn(piton, pitonArgs(ctx.dir, args), { env: ctx.env, stdio: ["ignore", "pipe", "pipe"] });
    let out = "";
    let err = "";
    p.stdout.on("data", (d) => (out += d));
    p.stderr.on("data", (d) => (err += d));
    const { code } = await new Promise((r) => p.on("exit", (code) => r({ code })));
    return { code, out, err };
}

async function ls(ctx) {
    const { out } = await pitonCli(ctx, ["ls", "--json"]);
    return JSON.parse(out);
}

/// A session started in the workspace, then joined: the attached client and the session's state.
async function joined(ctx, name, options) {
    const key = await startSession(piton, ctx, ctx.ws, options);
    const c = attach(ctx, name);
    const state = await c.call({ type: "get_state" });
    return { c, key, state };
}

const tests = {
    async "attach joins the checkout's session; detach keeps pi running"(ctx) {
        const { c: a, key, state: st } = await joined(ctx, "a");
        assert.equal(st.success, true);
        assert.ok(st.data.messageCount > 0, "the session's conversation, not a fresh pi's");
        a.send({ type: "prompt", message: "hello" });
        await a.waitNew((r) => r.type === "agent_settled");
        assert.ok(a.records.some((r) => r.type === "message_end" && r.message.role === "user"), "user message relayed");
        const res = await a.close();
        assert.equal(res.code, 0, "detach exits 0");
        const sessions = await ls(ctx);
        assert.deepEqual(sessions.map((s) => [s.key, s.clients]), [[key, 0]], "the session's pi still runs, nothing else");
    },

    "the daemon's queue: pi.nvim sees it as pi's queue_update, and its clear_queue clears it": {
        setup: { queue: true },
        async run(ctx) {
            const { c: a } = await joined(ctx, "a");
            a.send({ type: "prompt", message: "tool" });
            await a.waitNew((r) => r.type === "tool_execution_start");
            const from = a.records.length;
            for (const [message, behavior] of [["keep me", "followUp"], ["and me", "followUp"]]) {
                const r = await a.call({ type: "prompt", message, streamingBehavior: behavior });
                assert.equal(r.data.disposition, "handled", "the daemon took it");
            }
            await a.wait((r) => r.type === "queue_update" && r.followUp?.length === 2);
            const cleared = await a.call({ type: "clear_queue" });
            assert.deepEqual(cleared.data, { steering: [], followUp: ["keep me", "and me"] });
            await a.waitNew((r) => r.type === "agent_settled");
            const updates = a.records.slice(from).filter((r) => r.type === "queue_update");
            assert.deepEqual(
                updates.map((r) => r.followUp),
                [["keep me"], ["keep me", "and me"], []],
                "only the daemon's queue, never pi's",
            );
            assert.ok(
                !a.records.slice(from).some((r) => r.type === "message_start" && r.message.role === "user"),
                "nothing cleared was delivered",
            );
            await a.close();
        },
    },

    async "no running session in the checkout: attach exits 3 and launches nothing"(ctx) {
        const a = attach(ctx, "a");
        const { code } = await a.exited;
        assert.equal(code, 3);
        assert.match(a.stderr, /no running session in .*piton start/);
        assert.deepEqual(await ls(ctx), [], "no pi launched");
    },

    async "two live sessions: attach joins the one that changed last"(ctx) {
        const first = await startSession(piton, ctx, ctx.ws, { title: "first" });
        const second = await startSession(piton, ctx, ctx.ws, { title: "second" });
        const a = attach(ctx, "a");
        const st = await a.call({ type: "get_state" });
        const live = await ls(ctx);
        assert.equal(st.data.sessionFile, live.find((s) => s.key === second).file);
        assert.notEqual(first, second);
        await a.close();
    },

    async "prompts sent together all run"(ctx) {
        // pi 1.5 drops a prompt that arrives while the previous one is still starting its run (it answers "started"
        // to both and runs only the first), so piton sends pi one prompt at a time.
        const { c: a } = await joined(ctx, "a");
        const lines = ["slow 10", "second", "third"].map((message, i) =>
            JSON.stringify({ type: "prompt", message, streamingBehavior: "followUp", id: `p${i}` }),
        );
        a.child.stdin.write(lines.join("\n") + "\n");
        const responses = await Promise.all(["p0", "p1", "p2"].map((id) => a.wait((r) => r.type === "response" && r.id === id)));
        assert.deepEqual(
            responses.map((r) => [r.success, r.data?.disposition]),
            [[true, "started"], [true, "queued"], [true, "queued"]],
        );
        await a.wait((r) => r.type === "message_end" && r.message.role === "assistant" && r.message.content[0]?.text === "echo: third");
        const users = a.records.filter((r) => r.type === "message_end" && r.message.role === "user");
        assert.deepEqual(users.map((r) => r.message.content[0].text), ["slow 10", "second", "third"]);
        await a.close();
    },

    async "switch_session to a live session moves the connection, with replay mid-stream"(ctx) {
        const first = await startSession(piton, ctx, ctx.ws, { title: "first" });
        const { c: a, state: sa } = await joined(ctx, "a", { title: "second" });
        assert.notEqual(sa.data.sessionFile, (await ls(ctx)).find((s) => s.key === first).file);
        const firstFile = (await ls(ctx)).find((s) => s.key === first).file;
        // a's session streams; b joins the first one, then moves to a's.
        a.send({ type: "prompt", message: "slow 120" });
        await a.wait((r) => r.assistantMessageEvent?.type === "text_delta");
        const b = attach(ctx, "b");
        const sw0 = await b.call({ type: "switch_session", sessionPath: firstFile });
        assert.equal(sw0.success, true);
        await sleep(300);

        const sw = b.send({ type: "switch_session", sessionPath: sa.data.sessionFile });
        const resp = await b.wait((r) => r.type === "response" && r.id === sw);
        assert.equal(resp.success, true);
        assert.deepEqual(resp.data, { cancelled: false });
        // Replay follows the response: the in-progress message's start and deltas so far.
        await b.wait((r) => b.records.indexOf(r) > b.records.indexOf(resp) && r.type === "message_update");
        await sleep(100);
        const after = b.records.slice(b.records.indexOf(resp) + 1);
        assert.equal(after[0]?.type, "message_start", "replay starts with message_start");
        assert.equal(after[0].message.role, "assistant");
        assert.ok(after.filter((r) => r.type === "message_update").length > 3, "deltas replayed");
        const st = await b.call({ type: "get_state" });
        assert.equal(st.data.sessionId, sa.data.sessionId, "b now talks to a's pi");
        assert.equal(st.data.isStreaming, true);
        const endA = await a.wait((r) => r.type === "message_end" && r.message.role === "assistant" && r.message.content[0]?.text?.startsWith("word"));
        const endB = await b.wait((r) => r.type === "message_end" && r.message.role === "assistant" && r.message.content[0]?.text?.startsWith("word"));
        assert.equal(endB.message.content[0].text, endA.message.content[0].text);
        // Reconstructing text from b's replay + live deltas gives the whole message.
        const startIdx = b.records.indexOf(after[0]);
        const text = b.records
            .slice(startIdx)
            .filter((r) => r.type === "message_update" && r.assistantMessageEvent.type === "text_delta")
            .map((r) => r.assistantMessageEvent.delta)
            .join("");
        assert.equal(text, endA.message.content[0].text, "replay + live has no gap or duplicate");
        await Promise.all([a.close(), b.close()]);
        assert.equal((await ls(ctx)).length, 2, "both sessions keep running");
    },

    async "switch_session to a stopped session resumes it and moves there"(ctx) {
        const stopped = await startSession(piton, ctx, ctx.ws, { title: "stopped", prompt: "saved one" });
        const file = (await ls(ctx)).find((s) => s.key === stopped).file;
        assert.equal((await pitonCli(ctx, ["stop", "--session", String(stopped)])).code, 0);
        const { c: a, key } = await joined(ctx, "a", { title: "live" });
        const sw = await a.call({ type: "switch_session", sessionPath: file }, 60000);
        assert.equal(sw.success, true, sw.error);
        const st = await a.call({ type: "get_state" });
        assert.equal(st.data.sessionFile, file);
        assert.ok(st.data.messageCount > 0);
        const live = await ls(ctx);
        assert.deepEqual(live.map((s) => s.key).sort(), [key, stopped].sort(), "the stopped session runs again, as itself");
        await a.close();
    },

    async "switch_session to a pi file of the project with no record resumes it as a session"(ctx) {
        const { c: a, key, state } = await joined(ctx, "a");
        // pi's own new conversation: its old file has no record once the session moved to the new one.
        const old = state.data.sessionFile;
        const ns = await a.call({ type: "new_session" });
        assert.equal(ns.success, true, "new_session goes to pi");
        a.send({ type: "prompt", message: "in the new one" });
        await a.waitNew((r) => r.type === "agent_settled");
        const moved = await a.call({ type: "get_state" });
        assert.notEqual(moved.data.sessionFile, old);
        const sw = await a.call({ type: "switch_session", sessionPath: old }, 60000);
        assert.equal(sw.success, true, sw.error);
        const st = await a.call({ type: "get_state" });
        assert.equal(st.data.sessionFile, old);
        const live = await ls(ctx);
        assert.equal(live.length, 2, "a second session for the old conversation");
        assert.ok(live.some((s) => s.key === key && s.file === moved.data.sessionFile), "the first stays on its new file");
        await a.close();
    },

    async "a switch_session the route refuses answers false and stays"(ctx) {
        const { c: a, state } = await joined(ctx, "a");
        const sw = await a.call({ type: "switch_session", sessionPath: join(ctx.dir, "elsewhere.jsonl") });
        assert.equal(sw.success, false);
        assert.match(sw.error, /pi session files/);
        const st = await a.call({ type: "get_state" });
        assert.equal(st.data.sessionId, state.data.sessionId);
        await a.close();
    },

    async "responses go only to the client that asked; events go to all"(ctx) {
        const { c: a } = await joined(ctx, "a");
        const b = attach(ctx, "b");
        await b.call({ type: "get_state" });
        // Same request id from both clients.
        a.send({ id: "same", type: "get_state" });
        b.send({ id: "same", type: "get_session_stats" });
        const ra = await a.wait((r) => r.type === "response" && r.id === "same");
        const rb = await b.wait((r) => r.type === "response" && r.id === "same");
        assert.equal(ra.command, "get_state");
        assert.equal(rb.command, "get_session_stats");
        await sleep(200);
        assert.equal(a.records.filter((r) => r.id === "same").length, 1);
        assert.equal(b.records.filter((r) => r.id === "same").length, 1);
        b.send({ type: "prompt", message: "from b" });
        await a.wait((r) => r.type === "message_end" && r.message.role === "user" && JSON.stringify(r.message.content).includes("from b"));
        await Promise.all([a.close(), b.close()]);
    },

    async "pending dialog is replayed to a new client; first answer wins"(ctx) {
        const { c: a } = await joined(ctx, "a");
        a.send({ type: "prompt", message: "ask" });
        const req = await a.wait((r) => r.type === "extension_ui_request" && r.method === "select");
        const b = attach(ctx, "b");
        const replayed = await b.wait((r) => r.type === "extension_ui_request" && r.id === req.id);
        assert.equal(replayed.title, "Pick one");
        const status = await ls(ctx);
        assert.equal(status[0].status, "needs_input");
        b.raw({ type: "extension_ui_response", id: req.id, value: "beta" });
        // Two connections race; answer from a only once b's answer reached pi (the tool finished).
        await a.wait((r) => r.type === "tool_execution_end");
        a.raw({ type: "extension_ui_response", id: req.id, value: "alpha" });
        await a.waitNew((r) => r.type === "agent_settled");
        const last = await a.call({ type: "get_last_assistant_text" });
        assert.match(last.data.text, /picked beta/);
        await Promise.all([a.close(), b.close()]);
    },

    async "piton stop: all connections exit 3"(ctx) {
        const { c: a, key } = await joined(ctx, "a");
        const b = attach(ctx, "b");
        await b.call({ type: "get_state" });
        const stop = await pitonCli(ctx, ["stop", "--session", String(key)]);
        assert.equal(stop.code, 0, stop.err);
        const [ea, eb] = await Promise.all([a.exited, b.exited]);
        assert.equal(ea.code, 3);
        assert.equal(eb.code, 3);
        assert.deepEqual(await ls(ctx), []);
    },

    async "commands in flight get an error when the connection moves"(ctx) {
        const other = await startSession(piton, ctx, ctx.ws, { title: "other" });
        const otherFile = (await ls(ctx)).find((s) => s.key === other).file;
        const { c: b } = await joined(ctx, "b", { title: "mine" });
        const slow = b.send({ type: "bash", command: "sleep 2; echo hi" });
        await sleep(200);
        const sw = b.send({ type: "switch_session", sessionPath: otherFile });
        const failed = await b.wait((r) => r.type === "response" && r.id === slow);
        assert.equal(failed.success, false);
        assert.equal(failed.error, "connection moved to another session");
        const ok = await b.wait((r) => r.type === "response" && r.id === sw);
        assert.ok(b.records.indexOf(failed) < b.records.indexOf(ok), "error before the move's success");
        await sleep(2500);
        assert.equal(b.records.filter((r) => r.id === slow).length, 1, "no late response from the old pi");
        await b.close();
    },

    async "daemon restart: a reconnect joins the resumed session"(ctx, daemon) {
        const { c: a, key, state } = await joined(ctx, "a");
        daemon.kill("SIGTERM");
        const ea = await a.exited;
        assert.equal(ea.code, 1, "a shutdown isn't exit 3, so pi.nvim reconnects");
        await daemon.exited;
        ctx.daemon = await startDaemon(ctx);
        // Right away, as pi.nvim's reconnect does: the session is still resuming.
        const b = attach(ctx, "b");
        const st = await b.call({ type: "get_state" }, 60000);
        assert.equal(st.data.sessionFile, state.data.sessionFile, "the same conversation");
        assert.deepEqual((await ls(ctx)).map((s) => s.key), [key]);
        await b.close();
    },

    async "daemon not running: attach fails fast"(ctx, daemon) {
        daemon.kill("SIGTERM");
        await daemon.exited;
        const t = Date.now();
        const b = attach(ctx, "b");
        const eb = await b.exited;
        assert.equal(eb.code, 1);
        assert.ok(Date.now() - t < 2000, "fails fast");
        assert.match(b.stderr, /not reachable/);
    },
};

const only = process.argv.slice(2);
let failed = 0;
for (const [name, test] of Object.entries(tests)) {
    if (only.length && !only.some((o) => name.includes(o))) continue;
    // A test is a function, or `{ setup, run }` when it needs a different config.
    const { setup: options, run: fn } = typeof test === "function" ? { run: test } : test;
    const ctx = setup(options);
    ctx.daemon = await startDaemon(ctx);
    const t = Date.now();
    try {
        await fn(ctx, ctx.daemon);
        console.log(`ok   ${name} (${Date.now() - t} ms)`);
    } catch (e) {
        failed++;
        console.log(`FAIL ${name}\n     ${e.stack?.split("\n").slice(0, 4).join("\n     ")}\n     daemon: ${ctx.daemon.stderrText().slice(-800)}`);
    } finally {
        if (ctx.daemon.exitCode === null) {
            ctx.daemon.kill("SIGTERM");
            await ctx.daemon.exited;
        }
    }
}
process.exit(failed ? 1 : 0);
