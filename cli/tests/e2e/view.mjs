// End-to-end tests of the `view` protocol (native clients) against real pi with the faux extension.
// Usage (in cli/): cargo build && node tests/e2e/view.mjs, or `mise run cli:test`.
import { execFileSync, spawn } from "node:child_process";
import { existsSync, lstatSync, mkdtempSync, mkdirSync, readdirSync, readFileSync, rmSync, symlinkSync, writeFileSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import net from "node:net";
import assert from "node:assert/strict";

import { liveSession, newSession, pitonArgs, testEnv, writeConfig } from "./config.mjs";

const root = resolve(import.meta.dirname, "../..");
const piton = join(root, "target/debug/piton");
const ext = join(root, "tests/fixtures/faux-extension.ts");
const queueExt = join(root, "../pi/extensions/queue/index.ts");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
// The conversation's messages, without each run's closing line (`run`: "Cooked in 1m 3s").
const messages = (items) => items.filter((i) => i.type !== "run");
// The fonts: overrides of the font tokens for every theme, keyed as TOML dotted keys.
const TEXT_FONT = 'appearance.tokens."font.body.family"';
const CODE_FONT = 'appearance.tokens."font.mono.family"';

/// A live session through the creation route (see `liveSession`); fails the test when it doesn't go live.
async function live(c, project, options) {
    const session = await liveSession(c, project, options);
    assert.equal(session.state, "live", JSON.stringify(session));
    return session;
}

/// Waits for session `key` to be live in the list.
async function waitLive(c, key) {
    for (let i = 0; i < 400; i++) {
        const entry = (await c.req("sessions.list")).sessions.find((s) => s.key === key);
        if (entry?.state === "live") return entry;
        if (entry?.state === "failed") throw new Error(`session ${key} failed: ${entry.message}`);
        await sleep(50);
    }
    throw new Error(`session ${key} never went live`);
}

/// The faux model makes the project's titles, so a draft's session gets past its title step.
async function writeTitleModel(ctx) {
    mkdirSync(join(ctx.ws, ".piton"), { recursive: true });
    writeFileSync(join(ctx.ws, ".piton/config.local.toml"), '[models]\ntitles = "faux/faux-1"\n');
}

/// A live session whose first prompt ("hi") is answered and settled, watched by `c`: what a test that sends its own
/// messages starts from. Its view holds that first exchange (a user and an assistant item).
async function settled(c, project, options) {
    const { key } = await live(c, project, options);
    await c.req("session.watch", { session: key });
    await c.wait(() => c.model(key).state?.status === "idle" && c.model(key).items.some((i) => i.type === "assistant" && !i.streaming), 20000);
    return key;
}

/// `options.roots: false` leaves `roots` out of the config, as for a user who hasn't set any. `options.agentApart` puts pi's
/// agent folder outside the daemon's state folder, as a sandboxed launch (a title run, a new worker's Git) needs. pi's
/// settings load the faux extension, so a title run (which loads only the model's provider extension) finds the faux
/// model.
function setup(options = {}) {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), "piton-view-")));
    // Native apps start sessions only in checkouts under a root.
    const root = join(dir, "Projects");
    const ws = join(root, "ws");
    const agent = options.agentApart ? realpathSync(mkdtempSync(join(tmpdir(), "piton-view-agent-"))) : join(dir, "agent");
    mkdirSync(join(ws, ".git"), { recursive: true });
    mkdirSync(join(root, "group", "inner", ".git"), { recursive: true });
    if (!options.agentApart) mkdirSync(agent);
    writeFileSync(join(agent, "settings.json"), JSON.stringify({ extensions: [ext] }));
    const socket = join(dir, "piton.sock");
    const config = writeConfig(dir, {
        daemon: {
            socket,
            log: join(dir, "piton.log"),
            // `options.queue` loads the pi package's queue extension: the daemon holds the session's queue.
            pi: { args: ["-e", ext, ...(options.queue ? ["-e", queueExt] : []), "--model", "faux/faux-1"] },
            env: { login_shell: false },
            // fnox off: no test resolves the user's secrets (the tracker test's credential lookup stops at the environment).
            integrations: { mise: { enabled: false }, fnox: { enabled: false }, tailscale: { enabled: false } },
            stop: { terminate_after: "3s", kill_after: "1s" },
        },
        host: { ...(options.roots === false ? {} : { roots: [root] }) },
    });
    return { dir, root, ws, socket, config, env: testEnv({ PI_CODING_AGENT_DIR: agent, PITON_FAUX_TPS: "40" }) };
}

async function startDaemon(ctx) {
    const d = spawn(piton, pitonArgs(ctx.dir, ["daemon"]), { env: ctx.env, stdio: ["ignore", "ignore", "pipe"] });
    let err = "";
    d.stderr.on("data", (c) => (err += c));
    for (let i = 0; i < 100 && !err.includes("listening"); i++) await sleep(50);
    assert.ok(err.includes("listening"), "daemon didn't start: " + err);
    d.exited = new Promise((r) => d.on("exit", (code) => r(code)));
    d.err = () => err;
    return d;
}

/// A view client on `device` (`mac`, `iphone`, `ipad`): requests with ids, replies, and pushed lines.
function viewClient(ctx, name, device = "mac") {
    const sock = net.connect(ctx.socket);
    const c = { name, lines: [], waiters: [], n: 0 };
    let buf = "";
    sock.on("data", (chunk) => {
        buf += chunk;
        let nl;
        while ((nl = buf.indexOf("\n")) >= 0) {
            const line = buf.slice(0, nl);
            buf = buf.slice(nl + 1);
            if (!line.trim()) continue;
            const msg = JSON.parse(line);
            c.lines.push(msg);
            for (const w of [...c.waiters]) if (w.pred(msg)) { c.waiters.splice(c.waiters.indexOf(w), 1); w.resolve(msg); }
        }
    });
    sock.write(JSON.stringify({ protocol: "view", version: 1, client: name, device }) + "\n");
    c.wait = (pred, ms = 15000) => {
        const hit = c.lines.find(pred);
        if (hit) return Promise.resolve(hit);
        return new Promise((res, rej) => {
            c.waiters.push({ pred, resolve: res });
            setTimeout(() => rej(new Error(`${name}: timeout; last ${JSON.stringify(c.lines.slice(-3)).slice(0, 600)}`)), ms);
        });
    };
    c.waitNew = (pred, ms) => {
        const from = c.lines.length;
        return c.wait((m) => c.lines.indexOf(m) >= from && pred(m), ms);
    };
    c.req = async (type, args = {}) => {
        const id = `${name}-${++c.n}`;
        sock.write(JSON.stringify({ id, type, ...args }) + "\n");
        const reply = await c.wait((m) => m.type === "reply" && m.id === id);
        if (!reply.ok) throw new Error(`${type}: ${reply.error}`);
        return reply.data;
    };
    c.reqRaw = async (type, args = {}) => {
        const id = `${name}-${++c.n}`;
        sock.write(JSON.stringify({ id, type, ...args }) + "\n");
        return c.wait((m) => m.type === "reply" && m.id === id);
    };
    c.close = () => sock.end();
    /// Applies snapshot, catch-up, and change lines for `session` to a local model, like a client would. `from` is a model
    /// carried over from an earlier connection, as a client resuming has.
    c.model = (session, from = { items: [], state: null }) => {
        let items = structuredClone(from.items);
        let state = from.state;
        for (const m of c.lines) {
            if (m.session !== session) continue;
            if (m.type === "snapshot") {
                items = structuredClone(m.items);
                state = m.state;
            } else if (m.type === "catch_up") {
                for (const item of m.items) {
                    const at = items.findIndex((i) => i.id === item.id);
                    if (at >= 0) items[at] = structuredClone(item);
                    else items.push(structuredClone(item));
                }
                state = m.state;
            } else if (m.type === "change") {
                const ch = m.change;
                if (ch.op === "append") items.push(structuredClone(ch.item));
                else if (ch.op === "replace") items = items.map((i) => (i.id === ch.item.id ? structuredClone(ch.item) : i));
                else if (ch.op === "delta") {
                    const item = items.find((i) => i.id === ch.item);
                    const key = ch.field === "text" ? "text" : "thinking";
                    item.content[ch.index][key] = (item.content[ch.index][key] ?? "") + ch.text;
                } else if (ch.op === "state") state = ch.state;
                else if (ch.op === "reset") items = [];
            }
        }
        return { items, state };
    };
    return c;
}

/// One request on the daemon's agent socket (or the faux extension's relay to it, which sends from pi's process).
function agentRequest(socket, token, request) {
    return new Promise((resolve, reject) => {
        const sock = net.connect(socket);
        let buf = "";
        sock.on("data", (chunk) => (buf += chunk));
        sock.on("end", () => {
            try {
                resolve(JSON.parse(buf));
            } catch (e) {
                reject(e);
            }
        });
        sock.on("error", reject);
        sock.write(JSON.stringify({ token, request }) + "\n");
    });
}

const tests = {
    async "protected writes: asked of the user in every client, written by the daemon"(ctx) {
        const c = viewClient(ctx, "mac");
        // The pi gets its token and the socket from the daemon.
        const key = (await live(c, ctx.ws, { prompt: "env" })).key;
        await c.req("session.watch", { session: key });
        await c.wait(() => c.model(key).items.some((i) => i.type === "tool" && i.status === "done") && c.model(key).state?.status === "idle", 20000);
        const tool = c.model(key).items.find((i) => i.type === "tool");
        const { token, socket, relay, childRelay, factVariables } = JSON.parse((await c.req("session.tool_output", { session: key, call_id: tool.call_id })).content[0].text);
        assert.equal(socket, join(ctx.dir, "agent.sock"));
        assert.match(token, /^[0-9a-f]{64}$/);
        assert.deepEqual(factVariables, [], "facts are asked, not inherited");

        // Facts: pi asks, and so does a process pi started, with pi's token; that process may ask nothing else.
        const facts = await agentRequest(relay, token, { type: "facts" });
        assert.equal(facts.type, "facts");
        assert.equal(facts.runtime, "host");
        assert.equal(facts.global, ctx.config);
        assert.equal(facts.workspace.path, realpathSync(ctx.ws));
        assert.deepEqual(facts.workspace.relation, { kind: "source" });
        assert.deepEqual(await agentRequest(childRelay, token, { type: "facts" }), facts);
        const childWrite = await agentRequest(childRelay, token, { type: "write", path: join(ctx.ws, ".piton/config.toml"), content: "{}" });
        assert.deepEqual([childWrite.type, childWrite.why, childWrite.caller], ["refused", "not_allowed", "pi_child"]);
        assert.equal((await agentRequest(socket, token, { type: "facts" })).reason, "wrong_process", "not pi's, nor started by it");
        const write = (path, content, as = token) => agentRequest(relay, as, { type: "write", path, content });

        const target = join(ctx.ws, ".piton", "config.toml");
        // pi's token from another process (this test's): refused, whatever it asks.
        const stolen = await agentRequest(socket, token, { type: "write", path: target, content: "{}" });
        assert.deepEqual([stolen.type, stolen.why, stolen.reason], ["refused", "token", "wrong_process"]);
        // A request only the launch helper may send: refused for pi.
        const launched = await agentRequest(relay, token, { type: "launched" });
        assert.deepEqual([launched.type, launched.why, launched.caller], ["refused", "not_allowed", "pi"]);
        // Not this session's, or not protected, or not a request at all: refused without asking.
        const guessed = await write(target, "{}", "guess");
        assert.deepEqual([guessed.type, guessed.reason], ["refused", "unknown_token"]);
        assert.equal((await agentRequest(relay, token, { type: "write", path: target })).why, "invalid");
        const plain = await write(join(ctx.ws, "src.rs"), "x");
        assert.equal(plain.outcome, "refused");

        // A protected write waits for the user: a dialog in the shape pi.nvim's diff view opens.
        const pending = write(target, '{"allow":["read"]}\n');
        const st = await c.waitNew((m) => m.type === "change" && m.change.op === "state" && m.change.state.dialogs.length === 1);
        assert.equal(st.change.state.status, "needs_input");
        const dialog = st.change.state.dialogs[0];
        assert.match(dialog.id, /^piton:write:/);
        const title = JSON.parse(dialog.title);
        assert.equal(title.toolName, "write");
        assert.equal(title.toolInput.path, realpathSync(ctx.ws) + "/.piton/config.toml");
        // The current content, so a client that can't read the file shows a diff (null: the file is new).
        assert.equal(title.current, null);
        // The daemon marks it as a review, and serves its diff highlighted: a new file, every line added.
        assert.deepEqual(dialog.review, { path: title.toolInput.path, language: "toml" });
        const review = await c.req("session.file_review", { session: key, dialog: dialog.id });
        assert.equal(review.language, "toml");
        assert.equal(review.diff.kind, "files");
        assert.deepEqual(review.diff.lines.map((l) => l.kind), ["added"]);
        assert.ok(review.diff.lines[0].runs.some((r) => r.meaning === "string" && r.text === '"read"'), JSON.stringify(review));
        // One at a time: a second write waits its turn instead of being refused, and shows once the first is answered.
        const second = write(target, "{}");
        await sleep(300);
        assert.deepEqual(c.model(key).state.dialogs.map((d) => d.id), [dialog.id], "the second waits");
        // The user approves with their own version and a note; the daemon writes it, and never tells pi. The second
        // write's dialog follows (waited for from before the answer, so the change can't slip past).
        const shown = c.waitNew((m) => m.type === "change" && m.change.op === "state" && m.change.state.dialogs.length === 1 && m.change.state.dialogs[0].id !== dialog.id);
        await c.req("session.answer", {
            session: key,
            request_id: dialog.id,
            answer: { value: JSON.stringify({ result: "AcceptModified", content: '{"allow":[]}\n', notes: [{ note: "n" }] }) },
        });
        const outcome = await pending;
        assert.deepEqual(outcome, { type: "write", outcome: "approved", modified: true, content: '{"allow":[]}\n', notes: [{ note: "n" }] });
        assert.equal(readFileSync(target, "utf8"), '{"allow":[]}\n');
        const secondDialog = (await shown).change.state.dialogs[0];
        assert.match(secondDialog.id, /^piton:write:/);
        // Its diff is against the file as it is when it's shown: the first write's content.
        assert.equal(JSON.parse(secondDialog.title).current, '{"allow":[]}\n');
        const closed = c.waitNew((m) => m.type === "change" && m.change.op === "state" && m.change.state.dialogs.length === 0);
        await c.req("session.answer", { session: key, request_id: secondDialog.id, answer: { value: "Reject" } });
        assert.equal((await second).outcome, "rejected");
        assert.equal((await closed).change.state.status, "idle");

        // A dialog of pi's own holds the slot: a write asked while it's open shows only once it's answered.
        await c.req("session.send", { session: key, message_id: "a", text: "ask" });
        const asked = await c.waitNew((m) => m.type === "change" && m.change.op === "state" && m.change.state.dialogs.length === 1);
        const piDialog = asked.change.state.dialogs[0];
        assert.doesNotMatch(piDialog.id, /^piton:/);
        const behind = write(target, "behind");
        await sleep(300);
        assert.deepEqual(c.model(key).state.dialogs.map((d) => d.id), [piDialog.id], "the write waits for pi's dialog");
        const after = c.waitNew((m) => m.type === "change" && m.change.op === "state" && m.change.state.dialogs.some((d) => d.id.startsWith("piton:write:")));
        await c.req("session.answer", { session: key, request_id: piDialog.id, answer: { value: "alpha" } });
        const writeDialog = (await after).change.state.dialogs.find((d) => d.id.startsWith("piton:write:"));
        await c.req("session.answer", { session: key, request_id: writeDialog.id, answer: { value: "Reject" } });
        assert.equal((await behind).outcome, "rejected");
        await c.wait((m) => m.type === "change" && m.change.op === "state" && m.change.state.status === "idle" && m.change.state.dialogs.length === 0, 20000);

        // Rejected: nothing written.
        const rejected = write(target, "bad");
        const again = await c.waitNew((m) => m.type === "change" && m.change.op === "state" && m.change.state.dialogs.length === 1);
        await c.req("session.answer", { session: key, request_id: again.change.state.dialogs[0].id, answer: { value: "Reject" } });
        assert.equal((await rejected).outcome, "rejected");
        assert.equal(readFileSync(target, "utf8"), '{"allow":[]}\n');

        // A skill isn't protected: the agent writes it itself, and a request for it is refused without asking.
        const skill = join(ctx.ws, ".agents", "skills", "s", "SKILL.md");
        const skillWrite = await write(skill, "x");
        assert.equal(skillWrite.outcome, "refused");
        assert.match(skillWrite.reason, /isn't a protected file/);

        // The agent stops waiting (its tool call was aborted): the dialog closes, and the next request is asked again
        // instead of being refused as "another is waiting".
        const abandoned = net.connect(relay);
        abandoned.write(JSON.stringify({ token, request: { type: "write", path: target, content: "left" } }) + "\n");
        await c.waitNew((m) => m.type === "change" && m.change.op === "state" && m.change.state.dialogs.length === 1);
        const closing = c.waitNew((m) => m.type === "change" && m.change.op === "state" && m.change.state.dialogs.length === 0);
        abandoned.destroy();
        await closing;
        const next = write(target, "again");
        const reasked = await c.waitNew((m) => m.type === "change" && m.change.op === "state" && m.change.state.dialogs.length === 1);
        await c.req("session.answer", { session: key, request_id: reasked.change.state.dialogs[0].id, answer: { value: "Reject" } });
        assert.equal((await next).outcome, "rejected");
        assert.equal(readFileSync(target, "utf8"), '{"allow":[]}\n');

        // Deletes and renames: asked like a write, with a dialog that says what happens; only protected files.
        const change = (request) => agentRequest(relay, token, request);
        const shownChange = () => c.waitNew((m) => m.type === "change" && m.change.op === "state" && m.change.state.dialogs.length === 1);
        const answerChange = async (pending, value) => {
            const dialog = (await shownChange()).change.state.dialogs[0];
            await c.req("session.answer", { session: key, request_id: dialog.id, answer: { value } });
            return [dialog, await pending];
        };
        const old = join(ctx.ws, ".pi", "old.json");
        mkdirSync(join(ctx.ws, ".pi"), { recursive: true });
        writeFileSync(old, "{}");
        const [renameDialog, renamed] = await answerChange(
            change({ type: "rename", from: old, to: join(ctx.ws, ".pi", "extensions", "new.json") }),
            "Rename",
        );
        assert.match(renameDialog.id, /^piton:rename:/);
        assert.match(renameDialog.title, /^rename \(protected\): .*old\.json → .*new\.json \(runs code in every session\)$/);
        assert.deepEqual(renamed, { type: "rename", outcome: "done" });
        const moved = join(ctx.ws, ".pi", "extensions", "new.json");
        assert.ok(existsSync(moved) && !existsSync(old));
        const [, kept] = await answerChange(change({ type: "delete", path: moved }), "Deny");
        assert.deepEqual(kept, { type: "delete", outcome: "denied" });
        assert.ok(existsSync(moved), "denied: nothing deleted");
        const [deleteDialog, deleted] = await answerChange(change({ type: "delete", path: moved }), "Delete");
        assert.match(deleteDialog.id, /^piton:delete:/);
        assert.match(deleteDialog.title, /\na file of 2 bytes$/);
        assert.deepEqual(deleted, { type: "delete", outcome: "done" });
        assert.ok(!existsSync(moved) && !existsSync(join(ctx.ws, ".pi", "extensions")), "the emptied folder went too");
        const plainDelete = await change({ type: "delete", path: join(ctx.ws, "src.rs") });
        assert.equal(plainDelete.outcome, "refused");
        assert.match(plainDelete.reason, /with bash/);
        assert.equal((await agentRequest(childRelay, token, { type: "delete", path: target })).why, "not_allowed");
        assert.equal(c.model(key).state.dialogs.length, 0, "refusals ask nothing");

        // The session ends: its token stops working.
        await c.req("session.stop", { session: key });
        await sleep(300);
        const ended = await agentRequest(socket, token, { type: "write", path: target, content: "{}" });
        assert.deepEqual([ended.type, ended.reason], ["refused", "unknown_token"]);
        c.close();
    },

    "tracker: the creation route's issues say why there are none, and a missing credential is named, never sent": {
        setup: { agentApart: true },
        async run(ctx) {
        const c = viewClient(ctx, "mac");
        assert.deepEqual(await c.req("tracker.issues", { workspace: ctx.ws, list: "priority" }), { state: "no_tracker", reason: "absent" });
        mkdirSync(join(ctx.ws, ".piton"), { recursive: true });
        const config = join(ctx.ws, ".piton/config.toml");
        writeFileSync(config, "[workflows]\nenabled = false\n");
        assert.deepEqual(await c.req("tracker.search", { workspace: ctx.ws, query: "#1" }), { state: "workflows_off", path: config });
        const status = '{ backlog = "Backlog", todo = "Todo", in_progress = "In Progress", in_review = "In Review", done = "Done", canceled = "Canceled" }';
        writeFileSync(
            config,
            `[tracker]\nprovider = "linear"\nmcp_server = "linear"\nteam = "ENG"\nstatuses = { issues = ${status}, projects = ${status} }\n`,
        );
        // The user's own file: a committed `mcp.json` would need the repository's trust first.
        writeFileSync(
            join(ctx.ws, ".piton/mcp.local.json"),
            JSON.stringify({ mcpServers: { linear: { url: "https://mcp.linear.app/mcp", headers: { Authorization: "Bearer ${PITON_E2E_TRACKER_TOKEN}" } } } }),
        );
        const missing = await c.reqRaw("tracker.issues", { workspace: ctx.ws, list: "recent" });
        assert.equal(missing.ok, false);
        assert.match(missing.error, /PITON_E2E_TRACKER_TOKEN isn't set/);
        const outside = await c.reqRaw("tracker.issues", { workspace: ctx.dir, list: "priority" });
        assert.equal(outside.ok, false);
        c.close();
        },
    },

    async "trust: a project is asked about when it's chosen, before any prompt; the answer is for the grants shown"(ctx) {
        const repo = join(ctx.root, "group", "inner");
        mkdirSync(join(repo, ".piton"), { recursive: true });
        writeFileSync(join(repo, ".piton/config.toml"), '[sandbox]\npresets = ["rust"]\n[tools.permissions]\ndeny = ["bash(rm *)"]\n');
        const c = viewClient(ctx, "mac");
        const open = () => c.req("project.open", { project: repo });
        const asked = await open();
        assert.equal(asked.state, "trust_needed", "asked before anything else");
        assert.deepEqual(asked.needed.grants, ['sandbox.presets "rust"']);
        assert.deepEqual(asked.needed.added, asked.needed.grants);
        // Creating is refused the same way until it's decided.
        const early = await c.req("session.create", { target: newSession(repo), text: "hi" });
        assert.ok(early.trust_needed && !early.session, "no session before the decision");
        // The grants changed after they were shown: refused, so the user never trusts what they didn't see.
        writeFileSync(join(repo, ".piton/config.toml"), '[sandbox]\npresets = ["rust", "node"]\n');
        const stale = await c.reqRaw("trust.decide", { workspace: repo, decision: "trusted", grants: asked.needed.grants });
        assert.equal(stale.ok, false);
        assert.match(stale.error, /changed since they were shown/);
        const again = await open();
        const { trust } = await c.req("trust.decide", { workspace: repo, decision: "trusted", grants: again.needed.grants });
        assert.equal(trust.state, "trusted");
        const opened = await open();
        assert.equal(opened.state, "ready", "open once decided");
        // Workflows are on and the project has `.piton/`, but no tracker or forge.
        assert.deepEqual([opened.project.workflows, opened.project.tracker], ["ready", "none"]);
        // A repository with nothing to trust, and no `.piton/`, opens as not set up.
        const plain = await c.req("project.open", { project: ctx.ws });
        assert.deepEqual([plain.state, plain.project.workflows], ["ready", "not_set_up"]);
        c.close();
    },

    async "start, watch, prompt, stream, settle"(ctx) {
        const c = viewClient(ctx, "phone");
        await c.req("sessions.subscribe");
        const key = (await live(c, ctx.ws, { title: "Streaming" })).key;
        await c.wait((m) => m.type === "sessions" && m.sessions.some((s) => s.key === key));
        await c.req("session.watch", { session: key });
        await c.wait((m) => m.type === "snapshot" && m.session === key);
        await c.wait(() => c.model(key).state?.status === "idle" && c.model(key).items.length >= 2, 20000);
        const before = c.lines.length;
        await c.req("session.send", { session: key, message_id: "m1", text: "slow 30" });
        await c.waitNew((m) => m.type === "change" && m.change.op === "delta");
        // Settled after this run's deltas: four messages, the last one done streaming.
        await c.wait(() => {
            const items = messages(c.model(key).items);
            return items.length === 4 && items[3].streaming === false && c.lines.slice(before).some((l) => l.change?.op === "delta");
        }, 20000);
        const { state } = c.model(key);
        const items = messages(c.model(key).items);
        const kinds = items.map((i) => i.type);
        assert.deepEqual(kinds, ["user", "assistant", "user", "assistant"]);
        assert.equal(items[3].streaming, false);
        assert.match(items[3].content[0].text, /^word0 word1 .* word29$/);
        // The session's title names pi's session from its launch.
        assert.equal(state.title, "Streaming");
        const list = await c.wait((m) => m.type === "sessions" && m.sessions.some((s) => s.key === key && s.title === "Streaming" && s.state === "live"));
        assert.ok(list);
        c.close();
    },

    async "the session's widgets: a watched live session gets context lines, after a daemon restart too"(ctx) {
        let c = viewClient(ctx, "mac");
        await c.req("sessions.subscribe");
        const key = await settled(c, ctx.ws);
        await c.req("session.watch", { session: key });
        const first = await c.wait((m) => m.type === "context" && m.session === key, 20000);
        assert.ok(first.context.environment, "every context has its environment");
        assert.deepEqual(first.context.environment.clients, [{ kind: "app", device: "mac", name: "mac" }]);
        // The daemon restarts: the session resumes; a new watcher (the app reconnecting) gets its context again.
        c.close();
        ctx.daemon.kill("SIGTERM");
        await ctx.daemon.exited;
        ctx.daemon = await startDaemon(ctx);
        c = viewClient(ctx, "mac");
        // Watched as soon as it's live, while its view still rebuilds from pi's entries (what an app reconnecting after
        // the restart does): its context comes after its snapshot, with pi's stats, without waiting for a new run.
        for (let i = 0; i < 400; i++) {
            const s = (await c.req("sessions.list")).sessions.find((s) => s.key === key);
            if (s?.state === "live") break;
            await sleep(20);
        }
        await c.req("session.watch", { session: key });
        const snapshot = await c.wait((m) => m.type === "snapshot" && m.session === key, 20000);
        const withStats = await c.wait((m) => m.type === "context" && m.session === key && m.context.context, 20000);
        assert.ok(c.lines.indexOf(withStats) > c.lines.indexOf(snapshot), "after the snapshot");
        assert.ok(withStats.context.context.window > 0, JSON.stringify(withStats.context));
        c.close();
    },

    async "the widgets follow the checkout's Git: a commit shows its diff without a settled run; no diff, no Diff widget"(ctx) {
        // A real repository with an origin: the diff is measured against `origin/main`.
        const git = (cwd, ...args) => execFileSync("git", ["-C", cwd, ...args], { stdio: "pipe" }).toString().trim();
        const origin = join(ctx.dir, "origin.git");
        const repo = join(ctx.root, "repo");
        execFileSync("git", ["init", "-q", "--bare", "-b", "main", origin]);
        mkdirSync(repo);
        git(repo, "init", "-q", "-b", "main");
        git(repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init");
        git(repo, "remote", "add", "origin", origin);
        git(repo, "push", "-q", "-u", "origin", "main");
        git(repo, "remote", "set-head", "origin", "main");
        const c = viewClient(ctx, "mac");
        await c.req("sessions.subscribe");
        const key = await settled(c, repo);
        const contexts = () => c.lines.filter((m) => m.type === "context" && m.session === key);
        await c.wait(() => contexts().length > 0, 20000);
        // Nothing would ship on `main` against `origin/main`: no diff, so no Diff widget (and no `main → main` either).
        await sleep(2500);
        const clean = contexts().at(-1).context;
        assert.equal(clean.diff, undefined, JSON.stringify(clean));
        // A commit, with no prompt and no settled run: the watch reads the facts again and the Diff widget appears.
        writeFileSync(join(repo, "a.txt"), "one\ntwo\n");
        git(repo, "add", "a.txt");
        git(repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "a");
        const changed = await c.wait((m) => m.type === "context" && m.session === key && m.context.diff?.files === 1, 10000);
        assert.equal(changed.context.diff.added, 2);
        // The daemon's own reads don't set the watch off again: the context stops changing.
        const settledCount = contexts().length;
        await sleep(5000);
        assert.equal(contexts().length, settledCount, "no read loop");
        c.close();
    },

    async "tools and dialogs; answering from the view"(ctx) {
        const c = viewClient(ctx, "phone");
        const key = await settled(c, ctx.ws);
        await c.req("session.send", { session: key, message_id: "m1", text: "ask" });
        const st = await c.wait((m) => m.type === "change" && m.change.op === "state" && m.change.state.dialogs.length === 1);
        assert.equal(st.change.state.status, "needs_input");
        const dialog = st.change.state.dialogs[0];
        assert.equal(dialog.method, "select");
        // An ordinary select isn't a file review: no `review`, and its diff is refused.
        assert.equal(dialog.review, undefined);
        const notReview = await c.reqRaw("session.file_review", { session: key, dialog: dialog.id });
        assert.equal(notReview.ok, false);
        assert.match(notReview.error, /isn't a file review/);
        // Code is highlighted by its name, and comes back plain without one it knows.
        const code = await c.req("code.highlight", { language: "rs", code: "fn x() {}\n" });
        assert.equal(code.language, "rust");
        assert.deepEqual(code.lines[0][0], { text: "fn", meaning: "keyword" });
        const plain = await c.req("code.highlight", { language: "haskell", code: "main = 1" });
        assert.deepEqual(plain, { lines: [[{ text: "main = 1" }]] });
        await c.req("session.answer", { session: key, request_id: dialog.id, answer: { value: "beta" } });
        const late = await c.reqRaw("session.answer", { session: key, request_id: dialog.id, answer: { value: "alpha" } });
        assert.equal(late.ok, false, "a second answer is refused");
        await c.wait((m) => m.type === "change" && m.change.op === "state" && m.change.state.status === "idle" && m.change.state.dialogs.length === 0, 20000);
        await sleep(300);
        const { items } = c.model(key);
        const tool = items.find((i) => i.type === "tool");
        assert.equal(tool.name, "faux_ask");
        assert.equal(tool.status, "done");
        assert.equal(tool.preview, "picked beta");
        const owner = items.find((i) => i.id === tool.message);
        assert.equal(owner.type, "assistant", "tool links to its assistant message");
        const out = await c.req("session.tool_output", { session: key, call_id: tool.call_id });
        assert.equal(out.content[0].text, "picked beta");
        c.close();
    },

    async "an edit call carries its kind, and session.tool_diff returns its diff"(ctx) {
        const c = viewClient(ctx, "phone");
        const key = await settled(c, ctx.ws);
        writeFileSync(join(ctx.ws, "a.rs"), "fn a() {}\nfn b() {}\nfn c() {}\n");
        await c.req("session.send", { session: key, message_id: "m1", text: "edit a.rs|fn b() {}|fn bb() {}" });
        await c.wait((m) => m.type === "change" && m.change.op === "state" && m.change.state.status === "idle" && c.model(key).items.some((i) => i.type === "tool" && i.status === "done"), 20000);
        const tool = c.model(key).items.find((i) => i.type === "tool");
        assert.deepEqual(tool.kind, { type: "edit", path: "a.rs" });
        assert.equal(tool.args, undefined, "pi's arguments stay in the core");
        // Made already: taken back out of the file, with its own line numbers.
        const diff = await c.req("session.tool_diff", { session: key, call_id: tool.call_id });
        assert.equal(diff.language, "rust");
        assert.equal(diff.diff.kind, "files");
        const changed = diff.diff.lines.filter((l) => l.kind === "removed" || l.kind === "added");
        assert.deepEqual(changed.map((l) => [l.kind, l.old ?? l.new]), [["removed", 2], ["added", 2]]);
        const unknown = await c.reqRaw("session.tool_diff", { session: key, call_id: "nope" });
        assert.equal(unknown.ok, false);
        assert.match(unknown.error, /isn't an edit or a write/);
        c.close();
    },

    async "images travel as references; session.image returns the data"(ctx) {
        const c = viewClient(ctx, "phone");
        const key = await settled(c, ctx.ws);
        await c.req("session.send", { session: key, message_id: "m1", text: "picture" });
        await c.wait((m) => m.type === "change" && m.change.op === "state" && m.change.state.status === "idle" && c.model(key).items.some((i) => i.type === "tool" && i.status === "done"), 20000);
        await sleep(300);
        const tool = c.model(key).items.find((i) => i.type === "tool");
        assert.equal(tool.name, "faux_picture");
        assert.equal(tool.truncated, true, "the preview can't show the image");
        const out = await c.req("session.tool_output", { session: key, call_id: tool.call_id });
        const ref = out.content.find((b) => b.type === "image");
        assert.equal(ref.data, undefined, "no image data in the tool output");
        assert.equal(ref.mime_type, "image/png");
        const image = await c.req("session.image", { session: key, image: ref.image });
        assert.equal(image.mime_type, "image/png");
        assert.equal(Buffer.from(image.data, "base64").length, 1536 * 1024);
        // A fresh watcher's snapshot stays small, whatever the conversation's images weigh.
        const late = viewClient(ctx, "late");
        await late.req("session.watch", { session: key });
        const snap = await late.wait((m) => m.type === "snapshot" && m.session === key);
        assert.ok(JSON.stringify(snap).length < 64 * 1024, "snapshot carries no image data");
        const missing = await c.reqRaw("session.image", { session: key, image: 999 });
        assert.equal(missing.ok, false);
        late.close();
        c.close();
    },

    async "draft images: an attach or a removal sent again settles"(ctx) {
        const c = viewClient(ctx, "mac");
        const png = Buffer.from("89504e470d0a1a0a0000000d4948445200000002000000020802000000fdd49a730000001449444154789c63f8cfc0c000c20cffffffff0f001fee05fbb0b897c90000000049454e44ae426082", "hex").toString("base64");
        const target = newSession(ctx.ws);
        // The same attach twice (its reply lost): one image, one file.
        await c.req("draft.attach", { draft: "rep-1", image: "x1", target, mime_type: "image/png", data: png, at: 1 });
        const { draft } = await c.req("draft.attach", { draft: "rep-1", image: "x1", target, mime_type: "image/png", data: png, at: 1 });
        assert.deepEqual(draft.images.map((i) => i.id), ["x1"]);
        await c.req("draft.attach", { draft: "rep-1", image: "x2", target, mime_type: "image/png", data: png, at: 2 });
        assert.equal(readdirSync(join(ctx.dir, "attachments", "rep-1")).length, 2);
        // An id that could name another file is refused.
        const bad = await c.reqRaw("draft.attach", { draft: "rep-1", image: "../x", target, mime_type: "image/png", data: png, at: 3 });
        assert.equal(bad.ok, false);
        // The same removal twice: the second finds the image gone and keeps the draft.
        await c.req("draft.detach", { draft: "rep-1", image: "x1" });
        const again = await c.req("draft.detach", { draft: "rep-1", image: "x1" });
        assert.deepEqual(again.draft.images.map((i) => i.id), ["x2"]);
        // The last image's removal twice: the first removes the draft, the second finds it gone.
        assert.deepEqual(await c.req("draft.detach", { draft: "rep-1", image: "x2" }), {});
        assert.deepEqual(await c.req("draft.detach", { draft: "rep-1", image: "x2" }), {});
        assert.equal((await c.req("sessions.list")).drafts.length, 0);
        c.close();
    },

    async "draft images: kept with the draft, sent with its message, gone with it"(ctx) {
        const c = viewClient(ctx, "mac");
        // A 2×2 RGB PNG.
        const png = Buffer.from("89504e470d0a1a0a0000000d4948445200000002000000020802000000fdd49a730000001449444154789c63f8cfc0c000c20cffffffff0f001fee05fbb0b897c90000000049454e44ae426082", "hex").toString("base64");
        const target = newSession(ctx.ws);
        // An image alone makes a draft: listed with the draft, fetched by id.
        const { draft } = await c.req("draft.attach", { draft: "img-1", image: "a1", target, mime_type: "image/png", data: png, at: 1 });
        assert.equal(draft.images[0].id, "a1", "the client's id names the image");
        assert.equal(draft.text, "");
        assert.deepEqual(draft.images.map((i) => i.mime_type), ["image/png"]);
        assert.equal((await c.req("sessions.list")).drafts[0].images.length, 1);
        const fetched = await c.req("draft.image", { draft: "img-1", image: draft.images[0].id });
        assert.equal(fetched.data, png);
        // Refusals are typed and attach nothing.
        const heic = await c.reqRaw("draft.attach", { draft: "img-1", image: "a2", target, mime_type: "image/heic", data: png, at: 2 });
        assert.equal(heic.ok, false);
        assert.match(heic.error, /isn't an image type/);
        // Text saves keep the images; removing the last image of a draft without text removes the draft.
        await c.req("draft.save", { draft: "img-1", target, text: "look", at: 3 });
        assert.equal((await c.req("sessions.list")).drafts[0].images.length, 1);
        await c.req("draft.save", { draft: "img-1", target, text: "", at: 4 });
        assert.equal((await c.req("sessions.list")).drafts.length, 1, "images keep a draft without text");
        assert.deepEqual(await c.req("draft.detach", { draft: "img-1", image: draft.images[0].id }), {});
        assert.equal((await c.req("sessions.list")).drafts.length, 0);
        const files = join(ctx.dir, "attachments", "img-1");
        assert.ok(!existsSync(files), "its files go with it");

        // A new session's first prompt takes its draft's images: pi gets them (the user item shows an image).
        await writeTitleModel(ctx);
        await c.req("draft.attach", { draft: "img-2", image: "b1", target, mime_type: "image/png", data: png, at: 5 });
        await c.req("draft.save", { draft: "img-2", target, text: "what's this", at: 6 });
        const { session } = await c.req("session.create", { draft: "img-2" });
        await waitLive(c, session.key);
        await c.req("session.watch", { session: session.key });
        await c.wait(() => c.model(session.key).items.some((i) => i.type === "assistant" && !i.streaming), 20000);
        const first = c.model(session.key).items.find((i) => i.type === "user");
        assert.ok(first.content.some((b) => b.type === "image"), JSON.stringify(first));
        assert.ok(!existsSync(join(ctx.dir, "attachments", "img-2")), "sent: the images are gone");

        // A live session's message takes its box's images too, and ends its draft.
        const box = { kind: "session", session: session.key };
        await c.req("draft.attach", { draft: "img-3", image: "c1", target: box, mime_type: "image/png", data: png, at: 7 });
        await c.req("session.send", { session: session.key, message_id: "m-img", text: "", draft: "img-3" });
        await c.wait(() => c.model(session.key).items.filter((i) => i.type === "user").length >= 2, 20000);
        const second = c.model(session.key).items.filter((i) => i.type === "user")[1];
        assert.ok(second.content.some((b) => b.type === "image"), JSON.stringify(second));
        for (let i = 0; i < 100 && existsSync(join(ctx.dir, "attachments", "img-3")); i++) await sleep(50);
        assert.ok(!existsSync(join(ctx.dir, "attachments", "img-3")), "sent: the box's images are gone");

        // A session has one draft: another device's image under its own key replaces the text draft, files and all.
        await c.req("draft.attach", { draft: "img-4", image: "d1", target: box, mime_type: "image/png", data: png, at: 8 });
        await c.req("draft.attach", { draft: "img-5", image: "e1", target: box, mime_type: "image/png", data: png, at: 9 });
        const entry = (await c.req("sessions.list")).sessions.find((s) => s.key === session.key);
        assert.equal(entry.draft.key, "img-5");
        assert.ok(!existsSync(join(ctx.dir, "attachments", "img-4")), "the replaced draft's images are gone");

        // A new session's draft made by an image takes later choices: retargeted, it's created with them.
        await c.req("draft.attach", { draft: "img-6", image: "f1", target, mime_type: "image/png", data: png, at: 10 });
        await c.req("draft.retarget", { draft: "img-6", target: { ...target, choice: { model: { provider: "faux", id: "faux-2" } } } });
        const { session: retargeted } = await c.req("session.create", { draft: "img-6" });
        await waitLive(c, retargeted.key);
        await c.req("session.watch", { session: retargeted.key });
        const model = () => c.model(retargeted.key).state?.model?.id;
        for (let i = 0; i < 200 && model() !== "faux-2"; i++) await sleep(50);
        assert.equal(model(), "faux-2");
        assert.equal((await c.req("sessions.list")).sessions.find((s) => s.key === retargeted.key).title, "Images");
        c.close();
    },

    async "nvim and phone on one session: same conversation both ways"(ctx) {
        // The phone starts a session; pi.nvim joins it through piton attach.
        const c = viewClient(ctx, "phone");
        const key = await settled(c, ctx.ws, { prompt: "from phone first" });
        const nvim = spawn(piton, pitonArgs(ctx.dir, ["attach"]), { cwd: ctx.ws, env: ctx.env, stdio: ["pipe", "pipe", "pipe"] });
        const nrecs = [];
        let nbuf = "";
        nvim.stdout.on("data", (d) => {
            nbuf += d;
            let i;
            while ((i = nbuf.indexOf("\n")) >= 0) {
                const l = nbuf.slice(0, i);
                nbuf = nbuf.slice(i + 1);
                if (l.trim()) nrecs.push(JSON.parse(l));
            }
        });
        const waitN = async (pred, ms = 15000) => {
            const t = Date.now();
            while (Date.now() - t < ms) {
                const hit = nrecs.find(pred);
                if (hit) return hit;
                await sleep(25);
            }
            throw new Error("nvim timeout: " + JSON.stringify(nrecs.slice(-3)).slice(0, 400));
        };
        nvim.stdin.write(JSON.stringify({ id: "s", type: "get_state" }) + "\n");
        const st = await waitN((r) => r.id === "s");
        const { sessions } = await c.req("sessions.list");
        const s = sessions.find((x) => x.key === key);
        assert.equal(st.data.sessionId, s.pi_id, "nvim joined the phone's session");
        assert.equal(s.clients, 2, "the phone watching and nvim attached");
        nvim.stdin.write(JSON.stringify({ id: "p", type: "prompt", message: "from nvim" }) + "\n");
        await waitN((r) => r.type === "agent_settled");
        await c.wait(() => c.model(key).items.filter((i) => i.type === "user").length === 2);
        assert.equal(messages(c.model(key).items)[2].content[0].text, "from nvim");
        await c.req("session.send", { session: s.key, message_id: "m1", text: "from phone" });
        await waitN((r) => r.type === "message_end" && r.message.role === "user" && JSON.stringify(r.message.content).includes("from phone"));
        await waitN((r) => r.type === "agent_settled" && nrecs.indexOf(r) > nrecs.findIndex((x) => JSON.stringify(x).includes("from phone")));
        await sleep(300);
        const items = messages(c.model(s.key).items);
        assert.deepEqual(items.map((i) => i.type), ["user", "assistant", "user", "assistant", "user", "assistant"]);
        nvim.stdin.end();
        c.close();
    },

    async "resume after a drop: one catch-up line, or a snapshot"(ctx) {
        const a = viewClient(ctx, "a");
        const key = await settled(a, ctx.ws, { prompt: "first" });
        const view = a.lines.find((m) => m.session === key && m.type === "snapshot").view;
        const lastSeq = Math.max(...a.lines.filter((m) => m.session === key && m.seq).map((m) => m.seq));
        const before = a.model(key);
        a.close();
        // Something happens while the client is away.
        const other = viewClient(ctx, "other");
        await other.req("session.send", { session: key, message_id: "m1", text: "while away" });
        await sleep(1500);
        const b = viewClient(ctx, "b");
        await b.req("session.watch", { session: key, from: { view, seq: lastSeq } });
        const catchUp = await b.wait((m) => m.type === "catch_up" && m.session === key);
        await sleep(300);
        assert.ok(!b.lines.some((m) => m.type === "snapshot"), "caught up, no snapshot");
        assert.ok(!b.lines.some((m) => m.type === "change"), "no replay of the changes it missed");
        assert.equal(catchUp.view, view);
        assert.ok(catchUp.seq > lastSeq);
        assert.ok(catchUp.items.length > 0 && catchUp.items.length < 10, JSON.stringify(catchUp.items.map((i) => i.type)));
        // The caught-up copy is what a fresh watcher gets.
        const fresh = viewClient(ctx, "fresh");
        await fresh.req("session.watch", { session: key });
        await fresh.wait((m) => m.type === "snapshot" && m.session === key);
        assert.deepEqual(b.model(key, before), fresh.model(key));
        // A copy of another view, or ahead of this one, gets a snapshot.
        const c = viewClient(ctx, "c");
        await c.req("session.watch", { session: key, from: { view: view + 1, seq: lastSeq } });
        await c.wait((m) => m.type === "snapshot");
        const d = viewClient(ctx, "d");
        await d.req("session.watch", { session: key, from: { view, seq: 999999 } });
        await d.wait((m) => m.type === "snapshot");
        for (const client of [other, b, fresh, c, d]) client.close();
    },

    async "models: listed for a new session, chosen at its launch, switched while live, never in pi's settings"(ctx) {
        const c = viewClient(ctx, "mac");
        const settingsFile = join(ctx.env.PI_CODING_AGENT_DIR, "settings.json");
        const settings = readFileSync(settingsFile, "utf8");
        // Before a session runs: pi's SDK lists the extension's models where the project's sessions run.
        const listed = await c.req("models.list", { target: newSession(ctx.ws) });
        const ids = listed.models.map((m) => `${m.provider}/${m.id}`);
        assert.ok(ids.includes("faux/faux-1") && ids.includes("faux/faux-2"), JSON.stringify(listed));
        assert.deepEqual(listed.models.find((m) => m.id === "faux-1").thinking, ["off"]);
        assert.ok(listed.models.find((m) => m.id === "faux-2").thinking.includes("high"), "faux-2 reasons");
        // A draft's choice launches its session with it.
        const target = { ...newSession(ctx.ws), choice: { model: { provider: "faux", id: "faux-2" }, thinking: "low" } };
        await c.req("draft.save", { draft: "models-e2e", target, text: "hi", at: 1 });
        assert.deepEqual((await c.req("sessions.list")).drafts[0].target.choice, target.choice);
        await writeTitleModel(ctx);
        const { session } = await c.req("session.create", { draft: "models-e2e" });
        await waitLive(c, session.key);
        await c.req("session.watch", { session: session.key });
        const state = () => c.model(session.key).state;
        // Polls the state built from every line so far: `c.wait` matches one new line, and the line that makes the state
        // hold may have arrived before the wait.
        const until = async (pred, what) => {
            for (let i = 0; i < 400; i++) {
                if (pred(state() ?? {})) return;
                await sleep(50);
            }
            const { model, thinking_level } = state() ?? {};
            throw new Error(`${what}: never; model ${JSON.stringify(model)}, thinking ${thinking_level}`);
        };
        await until((s) => s.model?.id === "faux-2", "launched with faux-2");
        assert.equal(state().thinking_level, "low");
        assert.ok(state().model.thinking.includes("high"));
        // A live session lists its pi's models, and switches its model and level from the next turn.
        const live = await c.req("models.list", { session: session.key });
        assert.deepEqual(live.default, { model: { provider: "faux", id: "faux-2" }, thinking: "low" });
        await c.req("session.set_thinking", { session: session.key, level: "high" });
        await until((s) => s.thinking_level === "high", "thinking high");
        await c.req("session.set_model", { session: session.key, model: { provider: "faux", id: "faux-1" } });
        // faux-1 doesn't reason: pi clamps the level, and the state follows without an event.
        await until((s) => s.model?.id === "faux-1" && s.thinking_level === "off", "faux-1 clamped to off");
        const unknown = await c.reqRaw("session.set_model", { session: session.key, model: { provider: "faux", id: "nope" } });
        assert.equal(unknown.ok, false);
        assert.match(unknown.error, /not found/i);
        // A live session's model is its pi's: a first run's choice can't change it.
        const chosen = await c.reqRaw("session.choose", { session: session.key, model: { provider: "faux", id: "faux-2" } });
        assert.equal(chosen.ok, false);
        assert.equal(readFileSync(settingsFile, "utf8"), settings, "pi's settings are never written");
        c.close();
    },

    async "models: a failed first run picks another model, and its retry launches with it"(ctx) {
        const c = viewClient(ctx, "mac");
        await writeTitleModel(ctx);
        // A provider pi doesn't have fails the launch. (An unknown id of a known provider doesn't: pi runs it as a custom
        // model id, and the provider refuses it at the first turn.)
        const target = { ...newSession(ctx.ws), choice: { model: { provider: "gone", id: "model" } } };
        await c.req("draft.save", { draft: "models-retry", target, text: "hi", at: 1 });
        const { session } = await c.req("session.create", { draft: "models-retry" });
        const entry = async () => (await c.req("sessions.list")).sessions.find((s) => s.key === session.key);
        let failed;
        for (let i = 0; i < 400 && failed?.state !== "failed"; i++) {
            failed = await entry();
            await sleep(50);
        }
        assert.equal(failed.state, "failed", JSON.stringify(failed));
        assert.deepEqual(failed.choice, target.choice, "the list shows the run's choice");
        // Its pickers list the project's models while it isn't live.
        const listed = await c.req("models.list", { session: session.key });
        assert.ok(listed.models.some((m) => m.id === "faux-2"));
        await c.req("session.choose", { session: session.key, model: { provider: "faux", id: "faux-2" } });
        assert.deepEqual((await entry()).choice, { model: { provider: "faux", id: "faux-2" } });
        await c.req("session.retry", { session: session.key });
        await waitLive(c, session.key);
        await c.req("session.watch", { session: session.key });
        await c.wait(() => c.model(session.key).state?.model?.id === "faux-2", 20000);
        c.close();
    },

    async "a repeated message id reaches pi once"(ctx) {
        const a = viewClient(ctx, "phone");
        const key = await settled(a, ctx.ws);
        // The phone sends, then its connection drops before the reply; it sends again on a new connection, and once
        // more after the run (a late retry). Both repeats get the first reply.
        const first = a.req("session.send", { session: key, message_id: "walk-1", text: "slow 20" });
        const b = viewClient(ctx, "phone-again");
        const repeat = await b.req("session.send", { session: key, message_id: "walk-1", text: "slow 20" });
        assert.deepEqual(repeat, await first);
        await a.wait((m) => m.type === "change" && m.change.op === "state" && m.change.state.status === "idle" && a.model(key).items.length >= 4, 20000);
        const late = await b.req("session.send", { session: key, message_id: "walk-1", text: "slow 20" });
        assert.deepEqual(late, await first);
        await sleep(500);
        // The first prompt's exchange, then one message and one reply.
        assert.deepEqual(messages(a.model(key).items).map((i) => i.type), ["user", "assistant", "user", "assistant"], "one message, one reply");
        // A new id is a new message.
        await b.req("session.send", { session: key, message_id: "walk-2", text: "again" });
        await a.wait((m) => m.type === "change" && m.change.op === "state" && m.change.state.status === "idle" && a.model(key).items.length >= 6, 20000);
        const missing = await b.reqRaw("session.send", { session: key, text: "no id" });
        assert.equal(missing.ok, false, "message_id is required");
        a.close();
        b.close();
    },

    async "a slow request doesn't hold up the connection; messages keep their order"(ctx) {
        const c = viewClient(ctx, "phone");
        await c.req("sessions.subscribe");
        const key = await settled(c, ctx.ws);
        // Three messages written back to back, without waiting for replies: pi gets them in that order (the first a
        // prompt, the others follow-ups queued behind it).
        const sent = ["slow 20", "second", "third"].map((text, i) =>
            c.req("session.send", { session: key, message_id: `order-${i}`, text }),
        );
        await Promise.all(sent);
        const text = (i) => (typeof i.content === "string" ? i.content : i.content.find((b) => b.type === "text")?.text);
        await c.wait((m) => m.type === "change" && m.change.op === "replace" && m.change.item.type === "assistant" && text(m.change.item) === "echo: third", 30000);
        const users = c.model(key).items.filter((i) => i.type === "user").map(text);
        assert.deepEqual(users, ["hi", "slow 20", "second", "third"], JSON.stringify(messages(c.model(key).items).map((i) => [i.type, text(i)])));

        // A stop that waits for pi to exit (a frozen pi: the grace periods, then SIGKILL) doesn't hold up requests
        // behind it.
        const other = await live(c, ctx.ws);
        process.kill(other.pid, "SIGSTOP");
        const stopping = c.req("session.stop", { session: other.key });
        const t = Date.now();
        await c.req("daemon.state");
        assert.ok(Date.now() - t < 1000, "daemon.state answered while the stop was pending");
        assert.deepEqual(await stopping, { forced: true });
        c.close();
    },

    async "history pages and errors"(ctx) {
        const c = viewClient(ctx, "phone");
        const { key } = await live(c, ctx.ws, { prompt: "zero" });
        await sleep(700);
        for (const t of ["one", "two", "three"]) {
            await c.req("session.send", { session: key, message_id: t, text: t });
            await sleep(700);
        }
        await c.req("session.watch", { session: key, limit: 2 });
        const snap = await c.wait((m) => m.type === "snapshot");
        assert.equal(snap.items.length, 2);
        assert.equal(snap.has_more, true);
        const page = await c.req("conversation.history", { session: key, before: snap.items[0].id, limit: 10 });
        // Everything before the snapshot's two: four prompts, their replies, and each run's line.
        assert.equal(page.has_more, false);
        assert.equal(messages([...page.items, ...snap.items]).length, 8, "four prompts and their replies");
        assert.equal(page.items.filter((i) => i.type === "run").length + snap.items.filter((i) => i.type === "run").length, 4, "one line per run");
        const bad = await c.reqRaw("session.watch", { session: 424242 });
        assert.equal(bad.ok, false);
        const junk = await c.reqRaw("no.such.thing");
        assert.equal(junk.ok, false);
        c.close();
    },

    async "keep-awake: held while sessions live (idle too), toggled from the view"(ctx) {
        const c = viewClient(ctx, "mac");
        await c.req("sessions.subscribe");
        const daemonLine = (pred) => c.wait((m) => m.type === "daemon" && pred(m.state));
        // The test's host file has keep-awake off.
        await daemonLine((s) => s.keep_awake === false && s.awake === false && s.sessions === 0);
        const keepAwake = (on) => c.req("settings.set", { scope: "host", key: "keep_awake", value: on });
        await keepAwake(true);
        await daemonLine((s) => s.keep_awake === true && s.awake === false);
        const session = await live(c, ctx.ws);
        // Held for an idle session too.
        await daemonLine((s) => s.awake === true && s.sessions === 1);
        const off = await keepAwake(false);
        assert.equal(off.state.keep_awake, false);
        await daemonLine((s) => s.keep_awake === false && s.awake === false && s.sessions === 1);
        await keepAwake(true);
        await daemonLine((s) => s.keep_awake === true && s.awake === true);
        await c.req("session.stop", { session: session.key });
        await daemonLine((s) => s.awake === false && s.sessions === 0);
        const state = await c.req("daemon.state");
        const { version, settings, theme, ...rest } = state.state;
        // No client file and no theme files: the built-in theme, Light and Graphite following the system.
        assert.equal(theme.resolved.theme, "piton");
        assert.equal(theme.resolved.light.id, "light");
        assert.equal(theme.resolved.dark.id, "graphite");
        assert.equal(theme.resolved.dark.colors["color.surface.base"], "#272B30");
        assert.deepEqual(theme.themes.map((t) => t.id), ["piton"]);
        assert.match(version, /^\d+\.\d+\.\d+ \([0-9a-f]{10}(-dirty)?\)$/, "version with the git commit");
        assert.deepEqual(settings.find((s) => s.key === "keep_awake"), {
            key: "keep_awake",
            scope: "host",
            value: true,
            location: { kind: "file", placement: "shared" },
            value_type: { kind: "bool" },
            applies: { kind: "live" },
            editable: true,
        });
        assert.deepEqual(rest, {
            settings_error: null,
            credential_refresh: { state: "none" },
            host_id: "e2e0e2e0e2e0e2e0e2e0e2e0e2e0e2e0",
            keep_awake: true,
            awake: false,
            sessions: 0,
            logging: { policy: { mode: "info" }, default: "info" },
            // The test writes no client file.
            keyboard_shortcuts: [],
        });
        c.close();
        // The choice is configuration: it's in the host file for the next start.
        assert.match(readFileSync(join(ctx.config, "config.host.toml"), "utf8"), /keep_awake = true/);
    },

    async "settings: changed from the view, kept in the files, hand edits applied live"(ctx) {
        const c = viewClient(ctx, "mac");
        await c.req("sessions.subscribe");
        const setting = (state, scope, key) => state.settings.find((s) => s.scope === scope && s.key === key);
        const daemonLine = (pred) => c.waitNew((m) => m.type === "daemon" && pred(m.state));
        const hostFile = join(ctx.config, "config.host.toml");
        const localFile = join(ctx.config, "config.host.local.toml");
        const clientFile = join(ctx.config, "config.client.toml");
        const set = (scope, key, value, local) => c.req("settings.set", { scope, key, value, ...(local === undefined ? {} : { local }) });

        // A preference moves to this host's local file and the shared one keeps its comments and order.
        writeFileSync(hostFile, "# mine\n" + readFileSync(hostFile, "utf8"));
        const roots = [ctx.root];
        const moved = await set("host", "favorites", [ctx.ws], true);
        assert.deepEqual(setting(moved.state, "host", "favorites").location, { kind: "file", placement: "local" });
        assert.equal(readFileSync(localFile, "utf8"), `favorites = ${JSON.stringify([ctx.ws])}\n`);
        assert.match(readFileSync(hostFile, "utf8"), /^# mine\n/);
        assert.deepEqual(setting(moved.state, "host", "roots").value, roots);

        // A key that needs a restart is written, and waits.
        const port = await set("host", "integrations.tailscale.port", 9123);
        assert.deepEqual(setting(port.state, "host", "integrations.tailscale.port").applies, { kind: "restart", pending: true });

        // Refused before anything is written.
        assert.equal((await c.reqRaw("settings.set", { scope: "host", key: "socket", value: "/elsewhere" })).ok, false);
        assert.equal((await c.reqRaw("settings.set", { scope: "host", key: "roots", value: "not a list" })).ok, false);
        assert.equal((await c.reqRaw("settings.set", { scope: "host", key: "stop.kill_after", value: 61000 })).ok, false);
        assert.equal((await c.reqRaw("settings.set", { scope: "host", key: "stop_empty_session_after", value: "61s" })).ok, false, "removed");
        assert.equal((await c.reqRaw("settings.set", { scope: "client", key: "roots", value: [], section: "default" })).ok, false);
        // A client setting is set per device section: no Local, and a section is required.
        assert.equal((await c.reqRaw("settings.set", { scope: "client", key: "appearance.theme", value: "x", local: true })).ok, false);
        assert.equal((await c.reqRaw("settings.set", { scope: "client", key: "appearance.theme", value: "x" })).ok, false);

        // A hand edit applies without a restart; a broken one keeps that file's last good values and says why.
        writeFileSync(localFile, `favorites = []\n`);
        await daemonLine((s) => setting(s, "host", "favorites").value.length === 0);
        writeFileSync(localFile, "favorites = [\n");
        await daemonLine((s) => s.settings_error !== null && setting(s, "host", "roots").value.length === 1);
        writeFileSync(localFile, "");
        await daemonLine((s) => s.settings_error === null);

        // Changes to two files at once: both kept, each in its own file.
        await Promise.all([
            set("host", "approval_timeout", "61s"),
            c.req("settings.set", { scope: "client", key: TEXT_FONT, value: "Iosevka", section: "default" }),
        ]);
        assert.match(readFileSync(hostFile, "utf8"), /approval_timeout = "61s"/);
        assert.match(readFileSync(clientFile, "utf8"), /\[appearance\.tokens\]\n"font\.body\.family" = "Iosevka"/);

        // A theme file dropped into themes/ applies live: choosing it changes what the device draws with.
        mkdirSync(join(ctx.config, "themes"), { recursive: true });
        writeFileSync(
            join(ctx.config, "themes", "neon.toml"),
            `name = "Neon"\n[palettes.night]\nname = "Night"\nappearance = "dark"\ntokens = { "color.accent.fg" = "#FF2BD6" }\n`,
        );
        await daemonLine((s) => s.theme.themes.some((t) => t.id === "neon"));
        const neon = await c.req("settings.set", { scope: "client", key: "appearance.theme", value: "neon", section: "default" });
        assert.equal(neon.state.theme.resolved.dark.colors["color.accent.fg"], "#FF2BD6");
        assert.deepEqual(neon.state.theme.resolved.tokens["font.body.family"], ["Iosevka"]);
        // A broken theme file is reported; the selection keeps resolving against the last good themes.
        writeFileSync(join(ctx.config, "themes", "bad.toml"), `name = "Bad"\nextends = "nope"\n`);
        const broken = await daemonLine((s) => s.settings_error !== null);
        assert.match(broken.state.settings_error, /nope/);
        assert.equal(broken.state.theme.resolved.theme, "neon");
        rmSync(join(ctx.config, "themes", "bad.toml"));
        await daemonLine((s) => s.settings_error === null);

        // A file linked into a dotfiles folder after the daemon started: edits there apply too, and app writes keep
        // the link.
        const dotfiles = join(ctx.dir, "dotfiles");
        mkdirSync(dotfiles);
        const linked = join(dotfiles, "config.host.local.toml");
        writeFileSync(linked, "");
        rmSync(localFile);
        symlinkSync(linked, localFile);
        await sleep(500);
        writeFileSync(linked, `favorites = ["/from/dotfiles"]\n`);
        await daemonLine((s) => setting(s, "host", "favorites").value[0] === "/from/dotfiles");
        await set("host", "favorites", ["/from/app"]);
        assert.ok(lstatSync(localFile).isSymbolicLink());
        assert.match(readFileSync(linked, "utf8"), /\/from\/app/);
        c.close();
    },

    async "client settings: each device sees its own section; a choice made on a device is in effect there"(ctx) {
        const clientFile = join(ctx.config, "config.client.toml");
        writeFileSync(clientFile, `[appearance.tokens]\n"font.mono.family" = { default = "D", ipad = "P" }\n`);
        const mac = viewClient(ctx, "mac", "mac");
        const ipad = viewClient(ctx, "ipad", "ipad");
        await Promise.all([mac.req("sessions.subscribe"), ipad.req("sessions.subscribe")]);
        const font = (state) => state.settings.find((s) => s.scope === "client" && s.key === CODE_FONT);
        const seen = async (c) => font((await c.req("daemon.state")).state);
        // The file was written as the daemon started: wait for it to be read.
        await Promise.all([mac, ipad].map((c) => c.wait((m) => m.type === "daemon" && font(m.state).value !== null)));
        const onMac = await seen(mac);
        assert.equal(onMac.value, "D");
        assert.deepEqual(onMac.location, { kind: "devices", sections: { default: "D", ipad: "P" }, section: "default" });
        const onIpad = await seen(ipad);
        assert.equal(onIpad.value, "P");
        assert.equal(onIpad.location.section, "ipad");

        // The Mac sets every Mac: both connections get their own pushed values.
        const macPush = mac.waitNew((m) => m.type === "daemon" && font(m.state).value === "C");
        const ipadPush = ipad.waitNew((m) => m.type === "daemon" && font(m.state).location.sections.mac === "C");
        await mac.req("settings.set", { scope: "client", key: CODE_FONT, value: "C", section: "mac" });
        await macPush;
        assert.equal(font((await ipadPush).state).value, "P", "the iPad keeps its own");

        // From the iPad, every device: its own `ipad` goes, so the choice is in effect there; the Mac keeps `mac`.
        const moved = await ipad.req("settings.set", { scope: "client", key: CODE_FONT, value: "E", section: "default" });
        assert.equal(font(moved.state).value, "E");
        assert.equal(font(moved.state).location.section, "default");
        assert.equal(readFileSync(clientFile, "utf8"), `[appearance.tokens]\n"font.mono.family" = { default = "E", mac = "C" }\n`);
        // Each device's resolved theme carries its own font.
        assert.deepEqual(moved.state.theme.resolved.tokens["font.mono.family"], ["E"]);
        assert.deepEqual((await mac.req("daemon.state")).state.theme.resolved.tokens["font.mono.family"], ["C"]);
        assert.equal((await seen(mac)).value, "C");
        mac.close();
        ipad.close();

        // A hello without a device is refused.
        const sock = net.connect(ctx.socket);
        let reply = "";
        sock.on("data", (chunk) => (reply += chunk));
        sock.write(JSON.stringify({ protocol: "view", version: 1, client: "nameless" }) + "\n");
        await new Promise((res) => sock.on("close", res));
        assert.match(reply, /invalid hello.*device/);
    },

    async "workspaces: the roots' tree; start only inside them"(ctx) {
        const c = viewClient(ctx, "phone");
        const tree = await c.req("workspaces.tree");
        assert.equal(tree.truncated, false);
        assert.deepEqual(tree.roots.map((n) => [n.kind, n.path]), [["group", ctx.root]]);
        assert.deepEqual(
            tree.roots[0].children.map((n) => [n.kind, n.name]),
            [["group", "group"], ["workspace", "ws"]],
        );
        assert.deepEqual(tree.roots[0].children[0].children.map((n) => [n.kind, n.name]), [["workspace", "inner"]]);
        const save = (project) =>
            c.reqRaw("draft.save", { draft: `d-${Math.random().toString(36).slice(2)}`, target: newSession(project), text: "hi", at: Date.now() });
        const escape = await save(join(ctx.root, ".."));
        assert.equal(escape.ok, false, "no draft outside the roots");
        const notCheckout = await save(join(ctx.root, "group"));
        assert.match(notCheckout.error, /isn't a git checkout/);
        const ok = await save(join(ctx.root, "group", "inner"));
        assert.equal(ok.data.draft.text, "hi");
        // Workers and the folders that hold them aren't offered.
        mkdirSync(join(ctx.root, "group", "inner.workers", "w", ".git"), { recursive: true });
        const listed = (await c.req("workspaces.tree")).roots[0].children[0].children.map((n) => n.name);
        assert.deepEqual(listed, ["inner"]);
        // Projects only under the roots too.
        assert.equal((await c.reqRaw("project.sessions", { project: ctx.dir })).ok, false);
        // Favorites: written to the host file, listed first, removed again; twice is once; outside the roots refused.
        const inner = join(ctx.root, "group", "inner");
        const added = await c.req("project.favorite", { project: inner, favorite: true });
        assert.deepEqual(added.favorites.map((p) => p.path), [inner]);
        await c.req("project.favorite", { project: inner, favorite: true });
        const hostFile = () => readFileSync(join(ctx.config, "config.host.toml"), "utf8");
        assert.equal(hostFile().split(inner).length - 1, 1, "listed once in the host file");
        const removed = await c.req("project.favorite", { project: inner, favorite: false });
        assert.deepEqual(removed.favorites, []);
        assert.equal((await c.reqRaw("project.favorite", { project: ctx.dir, favorite: true })).ok, false);
        c.close();
    },

    "the creation route: drafts survive a restart, submit runs the steps, failures keep the prompt, stopped sessions resume": {
        setup: { agentApart: true },
        async run(ctx) {
        let daemon = ctx.daemon;
        const c0 = viewClient(ctx, "mac");
        // A draft: saved under the client's id, listed with its text, nothing launched; no session until it's submitted.
        const draftKey = "draft-e2e-1";
        const save = (client, text, at, target = newSession(ctx.ws)) =>
            client.req("draft.save", { draft: draftKey, target, text, at });
        const first = await save(c0, "half a thought", 1);
        assert.equal(first.draft.text, "half a thought");
        // A save racing the first one with the same id updates it, never makes a second.
        await save(c0, "a whole thought", 2);
        const listed = await c0.req("sessions.list");
        assert.deepEqual(listed.drafts.map((d) => [d.key, d.text]), [[draftKey, "a whole thought"]]);
        assert.equal(listed.sessions.length, 0, "a draft isn't a session");
        // An older save loses and gets the kept draft back.
        const older = await save(c0, "stale", 1);
        assert.equal(older.draft.text, "a whole thought");
        assert.equal((await c0.reqRaw("draft.save", { draft: draftKey, target: newSession(ctx.ws), text: "x".repeat(256 * 1024 + 1), at: 3 })).ok, false, "bounded");
        // Emptied, it's gone; typed again, it's back.
        assert.equal((await save(c0, "", 4)).draft, undefined);
        assert.equal((await c0.req("sessions.list")).drafts.length, 0);
        await save(c0, "a whole thought", 5);
        // Where it runs is the draft's; switching it is checked as a new one is.
        await c0.req("draft.retarget", { draft: draftKey, target: newSession(ctx.ws, "new_worker") });
        assert.equal((await c0.reqRaw("draft.retarget", { draft: draftKey, target: newSession(ctx.ws, { worker: "nope" }) })).ok, false);
        await c0.req("draft.retarget", { draft: draftKey, target: newSession(ctx.ws) });
        c0.close();

        // The daemon restarts: the draft and its text are there.
        daemon.kill("SIGTERM");
        await daemon.exited;
        daemon = ctx.daemon = await startDaemon(ctx);
        const c = viewClient(ctx, "mac");
        await c.req("sessions.subscribe");
        const entry = async (key) => (await c.req("sessions.list")).sessions.find((s) => s.key === key);
        const until = async (key, pred, what) => {
            for (let i = 0; i < 400; i++) {
                const e = await entry(key);
                if (pred(e)) return e;
                await sleep(50);
            }
            throw new Error(`session ${key} never ${what}: ${JSON.stringify(await entry(key))}`);
        };
        const kept = (await c.req("sessions.list")).drafts;
        assert.deepEqual(kept.map((d) => d.text), ["a whole thought"], "the draft survives a restart");

        // Submitting with no title model: the session is created, the title step fails, and the prompt stays with it.
        const { session: draft } = await c.req("session.create", { draft: draftKey });
        const failed = await until(draft.key, (e) => e.state === "failed", "failed");
        assert.deepEqual([failed.run, failed.step, failed.error.kind], ["first", "title", "title"]);
        assert.deepEqual([failed.draft.key, failed.draft.text], [draftKey, "a whole thought"]);
        assert.equal((await c.req("sessions.list")).drafts.length, 0, "the draft is the session's now");
        assert.ok(failed.message.length > 0);
        // Clearing a failed run's prompt clears only its text: the session and its error stay.
        await c.req("draft.save", { draft: draftKey, target: { kind: "session", session: draft.key }, text: "", at: 10 });
        assert.equal((await entry(draft.key)).state, "failed");
        await c.req("draft.save", { draft: draftKey, target: { kind: "session", session: draft.key }, text: "a whole thought", at: 11 });
        // A title model fixes it: the retry runs the steps from there, and the title names pi's session.
        mkdirSync(join(ctx.ws, ".piton"), { recursive: true });
        writeFileSync(join(ctx.ws, ".piton/config.local.toml"), '[models]\ntitles = "faux/faux-1"\n');
        await c.req("session.retry", { session: draft.key });
        const lived = await until(draft.key, (e) => e.state === "live", "went live");
        assert.equal(lived.title, "echo: a whole thought", "the faux model echoes the prompt as the title");
        assert.equal(lived.draft, undefined, "the first prompt is sent: the draft is done");
        await c.req("session.watch", { session: draft.key });
        await c.wait(() => c.model(draft.key).items.some((i) => i.type === "assistant" && !i.streaming), 20000);
        assert.equal(c.model(draft.key).state.title, "echo: a whole thought");
        // A live session's composer keeps a draft too; sending the message ends it.
        const composer = { kind: "session", session: draft.key };
        await c.req("draft.save", { draft: "composer-e2e", target: composer, text: "next thing", at: 20 });
        assert.equal((await entry(draft.key)).draft.text, "next thing");
        await c.req("session.send", { session: draft.key, message_id: "m-composer", text: "next thing" });
        await c.wait(() => c.model(draft.key).items.filter((i) => i.type === "assistant" && !i.streaming).length >= 2, 20000);
        assert.equal((await entry(draft.key)).draft, undefined, "sent: the composer's draft is gone");
        const file = (await entry(draft.key)).pi_file;
        assert.ok(file);

        // Renaming a live session renames pi's session too.
        await c.req("session.rename", { session: draft.key, title: "Renamed" });
        await c.wait(() => c.model(draft.key).state.title === "Renamed");

        // Stopped isn't gone: listed, resumable, and resuming keeps the key and the conversation.
        await c.req("session.stop", { session: draft.key });
        await until(draft.key, (e) => e.state === "stopped", "stopped");
        const history = await c.req("project.sessions", { project: ctx.ws });
        assert.deepEqual(history.sessions.map((s) => [s.kind, s.key]), [["session", draft.key]]);
        await c.req("session.resume", { session: draft.key });
        const resumed = await until(draft.key, (e) => e.state === "live", "resumed");
        assert.equal(resumed.pi_file, file, "the same conversation");
        assert.equal(resumed.title, "Renamed");
        await c.req("session.unwatch", { session: draft.key });
        await c.req("session.watch", { session: draft.key });
        await c.wait((m) => m.type === "snapshot" && m.session === draft.key && m.items.some((i) => i.type === "user"));
        // An unsent composer draft, kept across the restart below.
        await c.req("draft.save", { draft: "composer-kept", target: composer, text: "half a reply", at: 30 });

        // A restart brings it back as it was: live, on the same conversation, its composer draft with it.
        daemon.kill("SIGTERM");
        await daemon.exited;
        daemon = ctx.daemon = await startDaemon(ctx);
        const restored = viewClient(ctx, "mac");
        let after;
        for (let i = 0; i < 400; i++) {
            after = (await restored.req("sessions.list")).sessions.find((s) => s.key === draft.key);
            if (after.state === "live") break;
            await sleep(50);
        }
        assert.deepEqual([after.state, after.pi_file], ["live", file], JSON.stringify(after));
        assert.deepEqual([after.draft?.key, after.draft?.text], ["composer-kept", "half a reply"], JSON.stringify(after));
        // Stopped by hand, it stays stopped across a restart.
        await restored.req("session.stop", { session: draft.key });
        for (let i = 0; i < 400; i++) {
            after = (await restored.req("sessions.list")).sessions.find((s) => s.key === draft.key);
            if (after.state === "stopped") break;
            await sleep(50);
        }
        restored.close();
        daemon.kill("SIGTERM");
        await daemon.exited;
        daemon = ctx.daemon = await startDaemon(ctx);
        const d = viewClient(ctx, "mac");
        after = (await d.req("sessions.list")).sessions.find((s) => s.key === draft.key);
        assert.equal(after.state, "stopped");

        // pi's files with no record are the project's history too, and resume as a new session: pi.nvim's
        // `:PiNewSession` (pi's own `new_session`) moves a session to a new file and leaves its old one unrecorded.
        const other = await live(d, ctx.ws, { prompt: "from an older conversation", title: "other" });
        const nvim = spawn(piton, pitonArgs(ctx.dir, ["attach"]), { cwd: ctx.ws, env: ctx.env, stdio: ["pipe", "pipe", "pipe"] });
        let out = "";
        nvim.stdout.on("data", (b) => (out += b));
        const response = async (id) => {
            for (let i = 0; i < 200 && !out.includes(`"id":"${id}"`); i++) await sleep(50);
            return out.split("\n").filter(Boolean).map((l) => JSON.parse(l)).find((r) => r.id === id);
        };
        nvim.stdin.write(JSON.stringify({ id: "s", type: "get_state" }) + "\n");
        const oldFile = (await response("s")).data.sessionFile;
        assert.equal(oldFile, other.pi_file, "nvim joined the session that changed last");
        nvim.stdin.write(JSON.stringify({ id: "n", type: "new_session" }) + "\n");
        assert.equal((await response("n")).success, true);
        nvim.stdin.end();
        for (let i = 0; i < 100; i++) {
            const now = (await d.req("sessions.list")).sessions.find((s) => s.key === other.key);
            if (now.pi_file !== oldFile) break;
            await sleep(50);
        }
        const found = (await d.req("project.sessions", { project: ctx.ws })).sessions.find((s) => s.file === oldFile);
        // Its title is pi's session name: the session's title, which pi's file kept.
        assert.deepEqual([found.kind, found.title, found.checkout.kind], ["file", "other", "source"]);
        const { session: adopted } = await d.req("session.resume", { project: ctx.ws, file: oldFile });
        assert.notEqual(adopted.key, other.key, "a session of its own");
        assert.ok(!(await d.req("project.sessions", { project: ctx.ws })).sessions.some((s) => s.file === oldFile), "recorded now");

        // A stopped session isn't discarded (discard is for a failed run).
        assert.equal((await d.reqRaw("session.discard", { session: draft.key })).ok, false, "a stopped session isn't discarded");
        // A stopped session's prompt box takes no draft.
        assert.equal(
            (await d.reqRaw("draft.save", { draft: "late", target: { kind: "session", session: draft.key }, text: "x", at: 30 })).ok,
            false,
        );

        // Delete: a live session is refused; a stopped one goes with its file. An unrecorded file in History is
        // deleted by path; a recorded one's file isn't, and neither is a file outside the project's session folders.
        // (`c` was the daemon before the restarts: these ask `d`.)
        const entryNow = async (key) => (await d.req("sessions.list")).sessions.find((s) => s.key === key);
        const untilNow = async (key, pred, what) => {
            for (let i = 0; i < 400; i++) {
                const e = await entryNow(key);
                if (pred(e)) return e;
                await sleep(50);
            }
            throw new Error(`session ${key} never ${what}: ${JSON.stringify(await entryNow(key))}`);
        };
        await d.req("session.resume", { session: draft.key });
        await untilNow(draft.key, (e) => e.state === "live", "resumed again");
        const liveDelete = await d.reqRaw("session.delete", { session: draft.key });
        assert.equal(liveDelete.ok, false);
        assert.match(liveDelete.error, /stop it first/);
        assert.equal((await d.reqRaw("session.delete", { project: ctx.ws, file })).ok, false, "a recorded file isn't deleted by path");
        await d.req("session.stop", { session: draft.key });
        await untilNow(draft.key, (e) => e.state === "stopped", "stopped again");
        await d.req("session.delete", { session: draft.key });
        assert.ok(!(await d.req("sessions.list")).sessions.some((s) => s.key === draft.key));
        assert.ok(!existsSync(file), "its conversation went with it");
        const stray = join(ctx.dir, "stray.jsonl");
        writeFileSync(stray, '{"type":"session","id":"x","cwd":"/"}\n');
        const outside = await d.reqRaw("session.delete", { project: ctx.ws, file: stray });
        assert.equal(outside.ok, false);
        assert.ok(existsSync(stray), "a file outside the project's sessions stays");
        // The adopted session went live on its file; stopped, it deletes with it.
        const adoptedFile = oldFile;
        await untilNow(adopted.key, (e) => e.state === "live" || e.state === "stopped" || e.state === "failed", "settled");
        if ((await entryNow(adopted.key)).state === "live") await d.req("session.stop", { session: adopted.key });
        await untilNow(adopted.key, (e) => e.state === "stopped" || e.state === "failed", "adopted stopped");
        await d.req("session.delete", { session: adopted.key });
        assert.ok(!existsSync(adoptedFile));
        d.close();
        c.close();
        },
    },

    "the creation route in workers: an existing worker, a new one, any number of sessions in each": {
        setup: { agentApart: true },
        async run(ctx) {
        // A real repository with an origin, so workers can be created.
        const git = (cwd, ...args) => execFileSync("git", ["-C", cwd, ...args], { stdio: "pipe" }).toString().trim();
        const origin = join(ctx.dir, "origin.git");
        const repo = join(ctx.root, "repo");
        execFileSync("git", ["init", "-q", "--bare", "-b", "main", origin]);
        mkdirSync(repo);
        git(repo, "init", "-q", "-b", "main");
        git(repo, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "init");
        git(repo, "remote", "add", "origin", origin);
        git(repo, "push", "-q", "-u", "origin", "main");
        git(repo, "remote", "set-head", "origin", "main");
        const c = viewClient(ctx, "mac");
        // A new worker, named from the title.
        const created = await live(c, repo, { checkout: "new_worker", title: "Fix login" });
        assert.deepEqual(created.checkout, { kind: "worker", name: "fix-login" });
        assert.equal(created.workspace, join(ctx.root, "repo.workers", "fix-login"));
        assert.ok(existsSync(join(ctx.root, "repo.workers", "fix-login", ".git")));
        // The project's workers, for the sheet.
        const { workers } = await c.req("project.workers", { project: repo });
        assert.deepEqual(workers.map((w) => w.name), ["fix-login"]);
        // A second session in that worker, and two in the source checkout, side by side.
        const second = await live(c, repo, { checkout: { worker: "fix-login" } });
        assert.equal(second.workspace, created.workspace);
        await live(c, repo);
        await live(c, repo);
        const { sessions } = await c.req("sessions.list");
        assert.equal(sessions.filter((s) => s.state === "live").length, 4);
        // A worker that isn't there is refused.
        assert.equal((await c.reqRaw("session.create", { target: newSession(repo, { worker: "nope" }), text: "hi" })).ok, false);
        // Projects: the route made this one recent.
        const projects = await c.req("projects.list");
        assert.ok(projects.recent.some((p) => p.path === repo && p.state === "available"));

        // A tracker item: its title is the session's (no title step), and it names the worker and becomes the worker's
        // item. Its prompt is the item's (the app sends what the daemon gave it).
        const item = { id: "github:me/repo#12", reference: "#12", title: "Fix login flow" };
        await c.req("draft.save", { draft: "item-12", target: newSession(repo, "new_worker", "host", item), text: "/task #12 Fix login flow ", at: 1 });
        const { session: drafted } = await c.req("session.create", { draft: "item-12" });
        assert.equal(drafted.title, "Fix login flow");
        let itemSession;
        for (let i = 0; i < 400 && itemSession?.state !== "live"; i++) {
            itemSession = (await c.req("sessions.list")).sessions.find((s) => s.key === drafted.key);
            if (itemSession.state === "failed") assert.fail(itemSession.message);
            await sleep(50);
        }
        assert.deepEqual(itemSession.checkout, { kind: "worker", name: "12-fix-login-flow" });
        const itemWorker = (await c.req("project.workers", { project: repo })).workers.find((w) => w.name === "12-fix-login-flow");
        assert.equal(itemWorker.item_id, "github:me/repo#12");
        // Watched, its widgets follow the work relations: a Task and its PR recorded mid-session by a session's workflow
        // tools (as start and submission record them) show in the Work widget without a prompt or a settled run. The widget
        // comes from what's kept at once, before the live read's 2 s debounce.
        const watchedAt = Date.now();
        await c.req("session.watch", { session: drafted.key });
        const contextsOf = () => c.lines.filter((m) => m.type === "context" && m.session === drafted.key).map((m) => m.context);
        const first = await c.wait((m) => m.type === "context" && m.session === drafted.key && m.context.work, 20000).catch((e) => {
            throw new Error(`no Work widget: ${JSON.stringify(contextsOf()).slice(0, 800)} (${e.message.slice(0, 80)})`);
        });
        assert.ok(Date.now() - watchedAt < 1900, `the Work widget came after ${Date.now() - watchedAt} ms: not before the live read`);
        assert.equal(first.context.work.current.item.reference, "#12");
        assert.deepEqual(first.context.work.branch, { kind: "base", name: "main" }, "on its base: the base row");
        const recorder = (await live(c, repo, { prompt: "env" })).key;
        await c.req("session.watch", { session: recorder });
        await c.wait(() => c.model(recorder).items.some((i) => i.type === "tool" && i.status === "done") && c.model(recorder).state?.status === "idle", 20000);
        const envTool = c.model(recorder).items.find((i) => i.type === "tool");
        const pi = JSON.parse((await c.req("session.tool_output", { session: recorder, call_id: envTool.call_id })).content[0].text);
        const taskDir = join(repo, ".piton/.local/tasks/12-fix-login-flow");
        const started = await agentRequest(pi.relay, pi.token, {
            type: "workflow_entity_started",
            directory: taskDir,
            owner: { kind: "tracked", item },
            shape: { kind: "task", branch: { name: "12-fix-login-flow", start: "main", target: "main" } },
            workflow: { kind: "bugfix" },
        });
        assert.equal(started.type, "relations", JSON.stringify(started));
        const pullRequestRecorded = await agentRequest(pi.relay, pi.token, {
            type: "pull_request_recorded",
            directory: taskDir,
            repository: "me/repo",
            number: 77,
            url: "https://github.com/me/repo/pull/77",
            head: "12-fix-login-flow",
            target: "main",
        });
        assert.equal(pullRequestRecorded.type, "relations", JSON.stringify(pullRequestRecorded));
        const recorded = await c
            .wait(
                (m) => m.type === "context" && m.session === drafted.key && m.context.work?.current?.pull_requests?.some((p) => p.number === 77),
                10000,
            )
            .catch((e) => {
                throw new Error(`no recorded PR: ${JSON.stringify(contextsOf().at(-1)?.work).slice(0, 600)} (${e.message.slice(0, 80)})`);
            });
        assert.equal(recorded.context.work.current.pull_requests[0].url, "https://github.com/me/repo/pull/77");
        // The recorder started no item; its tools starting #12 make it its current item: in its widgets and in the list.
        const taken = await c
            .wait((m) => m.type === "context" && m.session === recorder && m.context.work?.current?.item?.reference === "#12", 10000)
            .catch((e) => {
                throw new Error(`the recorder's widgets didn't follow its item (${e.message.slice(0, 80)})`);
            });
        assert.equal(taken.context.work.history, undefined, "one item: no History");
        const recorderEntry = (await c.req("sessions.list")).sessions.find((s) => s.key === recorder);
        assert.equal(recorderEntry.item?.id, "github:me/repo#12", "the list shows its current item");
        await c.req("session.unwatch", { session: drafted.key });
        await c.req("session.unwatch", { session: recorder });
        await c.req("session.stop", { session: recorder });

        // A failed first run in a new worker: discarding it removes the session; its worker stays. A trust question at
        // launch fails the launch step: the grant is committed right after the session is created, while its worker
        // step copies the repository (creation itself checked trust before).
        const { session: failing } = await c.req("session.create", {
            target: newSession(repo, "new_worker"), text: "hi", title: "Doomed",
        });
        mkdirSync(join(repo, ".piton"), { recursive: true });
        writeFileSync(join(repo, ".piton/config.toml"), '[sandbox]\npresets = ["rust"]\n');
        let doomed;
        for (let i = 0; i < 400 && doomed?.state !== "failed"; i++) {
            doomed = (await c.req("sessions.list")).sessions.find((s) => s.key === failing.key);
            await sleep(50);
        }
        assert.deepEqual([doomed.step, doomed.error.kind], ["launch", "trust_needed"]);
        assert.deepEqual(doomed.checkout, { kind: "worker", name: "doomed" });
        assert.ok(existsSync(join(ctx.root, "repo.workers", "doomed")));
        await c.req("session.discard", { session: failing.key });
        assert.ok(existsSync(join(ctx.root, "repo.workers", "doomed")), "discard leaves the worker");
        assert.ok(!(await c.req("sessions.list")).sessions.some((s) => s.key === failing.key));
        rmSync(join(repo, ".piton"), { recursive: true, force: true });

        // Deleting a worker: the check lists its sessions and what the deletion does to each; the deletion archives a
        // stopped session (out of the list, into History, not resumable) and stops a live one first.
        const fixWorker = join(ctx.root, "repo.workers", "fix-login");
        await c.req("session.stop", { session: second.key });
        for (let i = 0; i < 200 && (await c.req("sessions.list")).sessions.find((s) => s.key === second.key)?.state !== "stopped"; i++) await sleep(50);
        const check = await c.req("worker.delete_check", { path: fixWorker });
        assert.deepEqual(
            check.sessions.map((s) => [s.key, s.fate]).sort(),
            [[created.key, "stops"], [second.key, "archived"]].sort(),
        );
        assert.deepEqual(check.leftovers, []);
        // A stale confirmation is refused: a session added after the check wasn't seen.
        const late = await live(c, repo, { checkout: { worker: "fix-login" } });
        const stale = await c.req("worker.delete", { path: fixWorker, seen: check.seen });
        assert.equal(stale.refused.kind, "changed");
        assert.ok(existsSync(fixWorker));
        const fresh = await c.req("worker.delete_check", { path: fixWorker });
        const deleted = await c.req("worker.delete", { path: fixWorker, seen: fresh.seen });
        assert.equal(deleted.refused, undefined, JSON.stringify(deleted));
        assert.ok(!existsSync(fixWorker));
        const listed = (await c.req("sessions.list")).sessions;
        for (const key of [created.key, second.key, late.key]) assert.ok(!listed.some((s) => s.key === key), `session ${key} left the list`);
        const history = (await c.req("project.sessions", { project: repo })).sessions;
        const archived = history.filter((s) => s.kind === "archived").map((s) => [s.key, s.worker]).sort();
        assert.deepEqual(archived, [[created.key, "fix-login"], [second.key, "fix-login"], [late.key, "fix-login"]].sort());
        const notResumable = await c.reqRaw("session.resume", { session: second.key });
        assert.equal(notResumable.ok, false);
        // An archived session deletes like any other: its record and its file.
        await c.req("session.delete", { session: second.key });
        assert.ok(!(await c.req("project.sessions", { project: repo })).sessions.some((s) => s.key === second.key));

        // "Delete all worker sessions": the item's worker goes with its sessions and their files.
        const itemPath = join(ctx.root, "repo.workers", "12-fix-login-flow");
        const itemFile = itemSession.pi_file;
        const itemCheck = await c.req("worker.delete_check", { path: itemPath });
        await c.req("worker.delete", { path: itemPath, seen: itemCheck.seen, delete_sessions: true });
        assert.ok(!existsSync(itemPath));
        assert.ok(!existsSync(itemFile), "the session's conversation went with it");
        assert.ok(!(await c.req("project.sessions", { project: repo })).sessions.some((s) => s.key === drafted.key));

        // A worker deleted outside Piton: its stopped session is archived at the next resume instead of failing.
        const outside = await live(c, repo, { checkout: { worker: "doomed" } });
        await c.req("session.stop", { session: outside.key });
        for (let i = 0; i < 200 && (await c.req("sessions.list")).sessions.find((s) => s.key === outside.key)?.state !== "stopped"; i++) await sleep(50);
        rmSync(join(ctx.root, "repo.workers", "doomed"), { recursive: true, force: true });
        await c.req("session.resume", { session: outside.key });
        let gone;
        for (let i = 0; i < 200; i++) {
            gone = (await c.req("project.sessions", { project: repo })).sessions.find((s) => s.key === outside.key);
            if (gone?.kind === "archived") break;
            await sleep(50);
        }
        assert.equal(gone?.kind, "archived");

        // A worker deleted while its session resumes: the deletion waits for the launch, then stops the pi it started,
        // so no pi is left running in the deleted folder.
        const racePath = join(ctx.root, "repo.workers", "race");
        const race = await live(c, repo, { checkout: "new_worker", title: "Race" });
        await c.req("session.stop", { session: race.key });
        for (let i = 0; i < 200 && (await c.req("sessions.list")).sessions.find((s) => s.key === race.key)?.state !== "stopped"; i++) await sleep(50);
        const raceCheck = await c.req("worker.delete_check", { path: racePath });
        await c.req("session.resume", { session: race.key });
        const raced = await c.req("worker.delete", { path: racePath, seen: raceCheck.seen });
        assert.equal(raced.refused, undefined, JSON.stringify(raced));
        assert.ok(!existsSync(racePath));
        const after = (await c.req("sessions.list")).sessions;
        assert.ok(!after.some((s) => s.key === race.key), "no live pi left for it");
        assert.ok(
            (await c.req("project.sessions", { project: repo })).sessions.some((s) => s.key === race.key && s.kind === "archived"),
        );

        // A worker removed by hand while the daemon is down, with a live session in it: at the next start the session
        // is archived, and no pi is launched in the missing folder.
        const downPath = join(ctx.root, "repo.workers", "down");
        const down = await live(c, repo, { checkout: "new_worker", title: "Down" });
        c.close();
        ctx.daemon.kill("SIGTERM");
        await ctx.daemon.exited;
        rmSync(downPath, { recursive: true, force: true });
        ctx.daemon = await startDaemon(ctx);
        const d = viewClient(ctx, "mac");
        const afterStart = (await d.req("project.sessions", { project: repo })).sessions;
        assert.equal(afterStart.find((s) => s.key === down.key)?.kind, "archived");
        assert.ok(!(await d.req("sessions.list")).sessions.some((s) => s.key === down.key));
        assert.ok(!readFileSync(join(ctx.dir, "piton.log"), "utf8").includes(`session ${down.key}: resuming`), "not resumed");
        d.close();
        },
    },

    "the creation route from the CLI: not limited by roots; the apps don't resume what's outside them": {
        setup: { roots: false },
        async run(ctx) {
        const start = (args) =>
            new Promise((res) => {
                const p = spawn(piton, pitonArgs(ctx.dir, ["start", ...args]), { env: ctx.env, stdio: ["ignore", "pipe", "pipe"] });
                let out = "";
                let err = "";
                p.stdout.on("data", (d) => (out += d));
                p.stderr.on("data", (d) => (err += d));
                p.on("exit", (code) => res({ code, out, err }));
            });
        // No roots at all: the CLI still saves a draft (--draft), and starts a session.
        const drafted = await start([ctx.ws, "--host", "--prompt", "later", "--draft"]);
        assert.equal(drafted.code, 0, drafted.err);
        assert.match(drafted.out, /^drafted \S+/);
        const submitted = await start([ctx.ws, "--host", "--title", "From the CLI", "--prompt", "hi"]);
        assert.equal(submitted.code, 0, submitted.err);
        assert.match(submitted.out, /^started \d+ in /);
        const c = viewClient(ctx, "phone");
        const sessions = async () => (await c.req("sessions.list")).sessions;
        let cli;
        for (let i = 0; i < 200 && cli?.state !== "live"; i++) {
            cli = (await sessions()).find((s) => s.title === "From the CLI");
            await sleep(50);
        }
        assert.equal(cli.state, "live");
        const file = cli.pi_file;
        assert.ok(file);
        assert.deepEqual(
            (await c.req("sessions.list")).drafts.map((d) => d.text),
            ["later"],
            "the draft is listed for the apps",
        );
        // Stopped, it's outside the apps' roots: they can't resume it, by key or by file.
        await c.req("session.stop", { session: cli.key });
        for (let i = 0; i < 100 && (await sessions()).find((s) => s.key === cli.key).state !== "stopped"; i++) await sleep(50);
        const byKey = await c.reqRaw("session.resume", { session: cli.key });
        assert.equal(byKey.ok, false);
        assert.match(byKey.error, /no workspace roots configured/);
        const byFile = await c.reqRaw("session.resume", { project: ctx.ws, file });
        assert.equal(byFile.ok, false);
        c.close();
        },
    },

    "the queue: shown, edited, removed, switched, and delivered at pi's boundaries": {
        setup: { queue: true },
        async run(ctx) {
            const c = viewClient(ctx, "mac");
            await c.req("sessions.subscribe");
            const key = await settled(c, ctx.ws);
            const text = (i) => (typeof i.content === "string" ? i.content : i.content.find((b) => b.type === "text")?.text);
            const queue = () => c.model(key).state?.queue?.messages ?? [];
            const users = () => c.model(key).items.filter((i) => i.type === "user").map((i) => [text(i), i.delivery ?? null]);

            // A tool call keeps the run busy: everything sent meanwhile waits in the daemon's queue, shown in the state.
            await c.req("session.send", { session: key, message_id: "q-run", text: "tool" });
            await c.wait(() => c.model(key).items.some((i) => i.type === "tool" && i.status === "running"), 20000);
            for (const [id, text, mode] of [["q1", "first steer", "steer"], ["q2", "second steer", "steer"], ["q3", "a follow-up", "follow_up"], ["q4", "dropped", "follow_up"], ["q5", "switched", "follow_up"]]) {
                await c.req("session.send", { session: key, message_id: id, text, mode });
            }
            await c.wait(() => queue().length === 5);
            assert.deepEqual(queue().map((m) => [m.lane, m.text, m.state]), [
                ["steer", "first steer", "waiting"],
                ["steer", "second steer", "waiting"],
                ["follow_up", "a follow-up", "waiting"],
                ["follow_up", "dropped", "waiting"],
                ["follow_up", "switched", "waiting"],
            ]);
            const id = (t) => queue().find((m) => m.text === t).id;
            // Removed and switched; a message that's gone is refused with its code.
            const dropped = id("dropped");
            assert.deepEqual(await c.req("queue.remove", { session: key, message: dropped }), {});
            const again = await c.req("queue.remove", { session: key, message: dropped });
            assert.equal(again.refused.code, "already_sent", JSON.stringify(again));
            await c.req("queue.switch", { session: key, message: id("switched") });
            // Opened in the prompt box, which had text: the box shows it, and it's held there.
            await c.req("draft.save", { draft: "box-1", target: { kind: "session", session: key }, text: "half-written", at: Date.now() });
            const opened = await c.req("queue.edit", { session: key, message: id("second steer"), draft: "box-1" });
            assert.equal(opened.draft.text, "second steer");
            await c.wait(() => queue().find((m) => m.text === "second steer")?.state === "editing");
            const busy = await c.req("queue.remove", { session: key, message: id("second steer") });
            assert.equal(busy.refused.code, "being_edited");

            // The tool ends: the steers before the one being edited go; it and what's after it (the switched one) wait,
            // and the follow-ups wait behind the steers, so the run ends with them all queued.
            await c.wait(() => users().some(([t]) => t === "first steer"), 20000);
            await c.wait(() => c.model(key).state?.status === "idle", 20000);
            assert.deepEqual(users().at(-1), ["first steer", "steer"]);
            assert.deepEqual(queue().map((m) => [m.lane, m.text, m.state]), [
                ["steer", "second steer", "editing"],
                ["follow_up", "a follow-up", "waiting"],
                ["steer", "switched", "waiting"],
            ]);

            // Saved from the box (⌥↩ too keeps its lane): in its place. The agent is idle, so what's next goes at once:
            // the steers, merged, then the follow-up when that run would stop.
            // Without the box's key, as a box sends a text-only message: the box gets its text back under its own key.
            const sent = await c.req("session.send", { session: key, message_id: "q-edit", text: "second, edited", mode: "follow_up" });
            assert.equal(sent.disposition, "edited", JSON.stringify(sent));
            assert.equal(sent.draft?.text, "half-written", "the box gets back what it had");
            assert.equal(sent.draft?.key, "box-1");
            await c.wait(() => queue().length === 0 && users().some(([t]) => t === "a follow-up") && c.model(key).state?.status === "idle", 30000);
            assert.deepEqual(users().slice(-3), [
                ["first steer", "steer"],
                ["second, edited\n\nswitched", "steer"],
                ["a follow-up", "follow_up"],
            ]);

            // Opened and cancelled after the run ended: it goes as it would have.
            await c.req("session.send", { session: key, message_id: "q-slow0", text: "slow 60" });
            await c.wait(() => c.model(key).items.some((i) => i.type === "assistant" && i.streaming), 20000);
            await c.req("session.send", { session: key, message_id: "q-later", text: "later", mode: "follow_up" });
            await c.wait(() => queue().length === 1);
            await c.req("queue.edit", { session: key, message: id("later"), draft: "box-1" });
            await c.wait(() => c.model(key).state?.status === "idle", 20000);
            assert.equal(queue()[0]?.state, "editing", "held while open");
            const cancelled = await c.req("queue.cancel_edit", { session: key, draft: "box-1" });
            assert.equal(cancelled.draft, null, "the messages sent since emptied the box");
            await c.wait(() => users().some(([t]) => t === "later") && c.model(key).state?.status === "idle", 20000);
            assert.equal(queue().length, 0);

            // An abort keeps what waits; sending it later runs it.
            await c.req("session.send", { session: key, message_id: "q-slow", text: "slow 400" });
            await c.wait(() => c.model(key).items.some((i) => i.type === "assistant" && i.streaming), 20000);
            await c.req("session.send", { session: key, message_id: "q-kept", text: "kept", mode: "follow_up" });
            await c.wait(() => queue().length === 1);
            // While the agent works, Send Now can't make it go sooner: refused, and not offered.
            assert.equal(queue()[0].sendable, false);
            const early = await c.req("queue.send", { session: key, message: id("kept") });
            assert.equal(early.refused?.code, "agent_working", JSON.stringify(early));
            await c.req("session.abort", { session: key });
            await c.wait(() => c.model(key).state?.status === "idle" && queue()[0]?.state === "paused" && queue()[0]?.sendable, 20000);
            await sleep(500);
            assert.equal(queue().length, 1, "nothing sent by itself");
            await c.req("queue.send", { session: key, message: id("kept") });
            await c.wait(() => users().some(([t]) => t === "kept") && c.model(key).state?.status === "idle", 20000);
            assert.equal(queue().length, 0);

            // A new message after an abort resumes what the abort kept: it goes when the new run would stop.
            await c.req("session.send", { session: key, message_id: "q-slow2", text: "slow 400" });
            await c.wait(() => c.model(key).items.filter((i) => i.type === "assistant" && i.streaming).length > 0, 20000);
            await c.req("session.send", { session: key, message_id: "q-kept2", text: "kept again", mode: "follow_up" });
            await c.wait(() => queue().length === 1);
            await c.req("session.abort", { session: key });
            await c.wait(() => c.model(key).state?.status === "idle" && queue()[0]?.state === "paused", 20000);
            await c.req("session.send", { session: key, message_id: "q-new", text: "a new one" });
            await c.wait(() => users().some(([t]) => t === "kept again") && c.model(key).state?.status === "idle", 20000);
            assert.deepEqual(users().slice(-2), [["a new one", null], ["kept again", "follow_up"]]);
            assert.equal(queue().length, 0);
            c.close();
        },
    },

    "workspaces: without roots, the apps can't browse or start sessions": {
        setup: { roots: false },
        async run(ctx) {
            const c = viewClient(ctx, "phone");
            const tree = await c.reqRaw("workspaces.tree");
            assert.equal(tree.ok, false);
            assert.match(tree.error, /no workspace roots configured/);
            const start = await c.reqRaw("session.create", { target: newSession(ctx.ws), text: "hi" });
            assert.equal(start.ok, false);
            assert.match(start.error, /no workspace roots configured/);
            c.close();
        },
    },
};

const only = process.argv.slice(2);
let failed = 0;
for (const [name, test] of Object.entries(tests)) {
    if (only.length && !only.some((o) => name.includes(o))) continue;
    // A test is a function, or `{ setup, run }` when it needs a different config.
    const { setup: options, run } = typeof test === "function" ? { run: test } : test;
    const ctx = setup(options);
    // A test that restarts the daemon replaces `ctx.daemon`.
    ctx.daemon = await startDaemon(ctx);
    const t = Date.now();
    try {
        await run(ctx);
        console.log(`ok   ${name} (${Date.now() - t} ms)`);
    } catch (e) {
        failed++;
        console.log(`FAIL ${name}\n     ${e.stack?.split("\n").slice(0, 25).join("\n     ")}\n     daemon: ${ctx.daemon.err().slice(-1500)}`);
    } finally {
        ctx.daemon.kill("SIGTERM");
        await ctx.daemon.exited;
    }
}
process.exit(failed ? 1 : 0);
