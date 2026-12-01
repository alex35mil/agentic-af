// What worker.mjs and worker-host.mjs share: a source checkout with an origin, the debug daemon, `piton` against the
// test's configuration, a view client that answers worker dialogs, the agent channel, and the loop that runs each test
// against a daemon of its own.
import { spawn, execFileSync } from "node:child_process";
import { mkdtempSync, mkdirSync, writeFileSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import net from "node:net";
import assert from "node:assert/strict";

import { liveSession, pitonArgs, testEnv, writeConfig } from "./config.mjs";

const root = resolve(import.meta.dirname, "../..");
export const piton = join(root, "target/debug/piton");
const ext = join(root, "tests/fixtures/faux-extension.ts");
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
export const git = (cwd, ...args) => execFileSync("git", ["-C", cwd, ...args], { stdio: "pipe" }).toString().trim();

function setup() {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), "piton-worker-")));
    const agent = join(dir, "agent");
    mkdirSync(agent);
    // Source checkout with an origin, workflow artifacts, sandbox grants, and a skipped editor index.
    const origin = join(dir, "origin.git");
    const source = join(dir, "repo");
    mkdirSync(source);
    execFileSync("git", ["init", "-q", "--bare", "-b", "main", origin]);
    git(source, "init", "-q", "-b", "main");
    git(source, "config", "user.email", "t@t");
    git(source, "config", "user.name", "t");
    writeFileSync(join(source, ".gitignore"), "/apps/.build\n/.piton/.local\n");
    mkdirSync(join(source, ".piton"));
    writeFileSync(
        join(source, ".piton/config.toml"),
        '[workers]\nskip = ["apps/.build/index-build"]\n[sandbox.filesystem]\n"/source-grant" = "write"\n',
    );
    git(source, "add", ".");
    git(source, "commit", "-q", "-m", "init");
    git(source, "remote", "add", "origin", origin);
    git(source, "push", "-q", "-u", "origin", "main");
    git(source, "remote", "set-head", "origin", "main");
    mkdirSync(join(source, ".piton/.local"), { recursive: true });
    mkdirSync(join(source, "apps/.build/index-build"), { recursive: true });

    // The daemon's state folder is its socket's: apart from pi's agent directory, which a sandbox may write.
    mkdirSync(join(dir, "state"));
    const socket = join(dir, "state/piton.sock");
    const log = join(dir, "piton.log");
    writeConfig(dir, {
        daemon: {
            socket,
            log,
            pi: { args: ["-e", ext, "--model", "faux/faux-1"] },
            env: { login_shell: false },
            integrations: { mise: { enabled: false }, tailscale: { enabled: false } },
            stop: { terminate_after: "3s", kill_after: "1s" },
        },
        // The apps' `session.create` (used to watch a session's dialogs) takes checkouts under a root.
        host: { default_attach_mode: "sandbox", roots: [dir] },
        project: { sandbox: { presets: ["rust"], filesystem: { "/global-grant": "write" } } },
    });
    const env = testEnv({ PI_CODING_AGENT_DIR: agent });
    return { dir, source, log, env };
}

async function startDaemon(ctx) {
    const d = spawn(piton, pitonArgs(ctx.dir, ["daemon"]), { env: ctx.env, stdio: ["ignore", "ignore", "pipe"] });
    let err = "";
    d.stderr.on("data", (c) => (err += c));
    for (let i = 0; i < 100 && !err.includes("listening"); i++) await sleep(50);
    assert.ok(err.includes("listening"), "daemon didn't start: " + err);
    d.exited = new Promise((r) => d.on("exit", (code) => r(code)));
    return d;
}

export function cli(ctx, args, cwd) {
    return new Promise((res) => {
        const p = spawn(piton, pitonArgs(ctx.dir, args), { env: ctx.env, cwd: cwd ?? ctx.source, stdio: ["ignore", "pipe", "pipe"] });
        let out = "";
        let err = "";
        p.stdout.on("data", (d) => (out += d));
        p.stderr.on("data", (d) => (err += d));
        p.on("exit", (code) => res({ code, out, err, json: args.includes("--json") && out.trim() ? JSON.parse(out) : undefined }));
    });
}

/// A `view` client that watches one session and answers its dialogs.
export function viewClient(socketPath) {
    const sock = net.connect(socketPath);
    const c = { lines: [], waiters: [], n: 0 };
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
    sock.write(JSON.stringify({ protocol: "view", version: 1, client: "test", device: "mac" }) + "\n");
    c.wait = (pred, ms = 20000) => {
        const hit = c.lines.find(pred);
        if (hit) return Promise.resolve(hit);
        return new Promise((res, rej) => {
            c.waiters.push({ pred, resolve: res });
            setTimeout(() => rej(new Error(`timeout; last ${JSON.stringify(c.lines.slice(-3)).slice(0, 600)}`)), ms);
        });
    };
    c.waitNew = (pred, ms) => {
        const from = c.lines.length;
        return c.wait((m) => c.lines.indexOf(m) >= from && pred(m), ms);
    };
    c.reqRaw = async (type, args = {}) => {
        const id = `t-${++c.n}`;
        sock.write(JSON.stringify({ id, type, ...args }) + "\n");
        return c.wait((m) => m.type === "reply" && m.id === id);
    };
    c.req = async (type, args = {}) => {
        const reply = await c.reqRaw(type, args);
        if (!reply.ok) throw new Error(`${type}: ${reply.error}`);
        return reply.data;
    };
    /// The next worker dialog shown: its id and options.
    c.dialog = async () => {
        const st = await c.wait((m) => m.type === "change" && m.change.op === "state" && m.change.state.dialogs.some((d) => d.id.startsWith("piton:worker:") && !c.answered?.has(d.id)));
        return st.change.state.dialogs.find((d) => d.id.startsWith("piton:worker:") && !c.answered?.has(d.id));
    };
    c.answered = new Set();
    c.answer = async (session, dialog, value) => {
        c.answered.add(dialog.id);
        await c.req("session.answer", { session, request_id: dialog.id, answer: { value } });
    };
    c.close = () => sock.end();
    return c;
}

/// One request on the agent socket; `onSent` gets the open socket (to close it early).
export function agentRequest(socket, token, request, onSent) {
    return new Promise((resolve, reject) => {
        const sock = net.connect(socket);
        let buf = "";
        sock.on("data", (chunk) => (buf += chunk));
        sock.on("close", () => {
            try {
                resolve(buf.trim() ? JSON.parse(buf) : null);
            } catch (e) {
                reject(e);
            }
        });
        sock.on("error", reject);
        sock.write(JSON.stringify({ token, request }) + "\n");
        onSent?.(sock);
    });
}

/// Starts a host session in `workspace` (a checkout: the source or a clone) through the creation route, its first prompt
/// `env`, and returns its key, pi's token, and the relay that sends as pi.
export async function piSession(c, workspace) {
    const session = await liveSession(c, workspace, { prompt: "env" });
    assert.equal(session.state, "live", JSON.stringify(session));
    const key = session.key;
    await c.req("session.watch", { session: key });
    // The prompt's tool call may have finished before the watch: in the snapshot, or in a change after it. The run must
    // have settled too: a question asked during it would end with it.
    const lines = () => c.lines.filter((l) => l.session === key);
    const doneTool = () =>
        lines()
            .flatMap((l) => (l.type === "snapshot" ? l.items : l.change?.item ? [l.change.item] : []))
            .find((i) => i?.type === "tool" && i.status === "done");
    const status = () => lines().map((l) => (l.type === "snapshot" ? l.state?.status : l.change?.op === "state" ? l.change.state.status : undefined)).filter(Boolean).at(-1);
    await c.wait(() => doneTool() !== undefined && status() === "idle");
    const tool = doneTool();
    const { token, relay } = JSON.parse((await c.req("session.tool_output", { session: key, call_id: tool.call_id })).content[0].text);
    return { key, token, relay };
}


/// Runs each test against a fresh source checkout and a daemon of its own; exits 1 when any failed.
export async function runTests(tests) {
    let failed = 0;
    for (const [name, fn] of Object.entries(tests)) {
        const ctx = setup();
        const daemon = await startDaemon(ctx);
        try {
            await fn(ctx);
            console.log(`ok   ${name}`);
        } catch (e) {
            failed++;
            console.log(`FAIL ${name}\n     ${e.stack?.split("\n").slice(0, 6).join("\n     ")}`);
        } finally {
            daemon.kill("SIGTERM");
            await daemon.exited;
        }
    }
    process.exit(failed ? 1 : 0);
}
