// End-to-end test of fnox's daemon socket in the real sandbox: a sandboxed session behind fnox's proxy (the fake fnox,
// tests/fixtures/fake-fnox.sh) can't reach a socket where fnox's daemon listens, even with a `$TMPDIR`-wide socket entry
// that opens every other socket there. The folder fnox's daemon would use is pinned with `FNOX_DAEMON_SOCKET_DIR` in
// the daemon's environment (as a user could pin it), inside the scratch folder; a socket named like fnox's in another
// folder stands for a daemon started from a terminal with other variables.
//
// Usage (in cli/): cargo build && node tests/e2e/fnox-sandbox.mjs, or `mise run cli:test:host` (sandboxes don't nest).
import { mkdirSync } from "node:fs";
import { createServer } from "node:net";
import { join, resolve } from "node:path";
import assert from "node:assert/strict";

import { attach, runSuite, setup, trust } from "./sandboxed.mjs";

const fakeFnox = resolve(import.meta.dirname, "../fixtures/fake-fnox.sh");
const refusal = /Operation not permitted|PermissionError|EPERM|The sandbox blocked/;

/// A listener at `path` that answers "hi".
function listen(path) {
    const server = createServer((s) => s.end("hi\n"));
    return new Promise((r) => server.listen(path, () => r(server)));
}

async function prepare() {
    // The scratch folder is under the temp folder the `$TMPDIR` entry names, so the entry reaches every socket below.
    const ctx = setup("fnoxsock", {
        files: {
            ".piton/config.local.toml":
                '[sandbox]\nprofile = "standard"\n\n[sandbox.network.unix_socket_connections]\n"$TMPDIR" = "allow"\n',
        },
        integrations: { fnox: { enabled: true, command: [fakeFnox] } },
    });
    // Short names: a Unix socket path holds at most 103 bytes.
    ctx.daemonDir = join(ctx.dir, "d");
    ctx.elsewhere = join(ctx.dir, "e");
    ctx.env.FNOX_DAEMON_SOCKET_DIR = ctx.daemonDir;
    ctx.env.FAKE_FNOX_DIR = ctx.dir;
    mkdirSync(ctx.daemonDir);
    mkdirSync(ctx.elsewhere);
    ctx.servers = await Promise.all([
        listen(join(ctx.daemonDir, "p.sock")),
        listen(join(ctx.elsewhere, "0a1b-fnoxd.sock")),
        listen(join(ctx.elsewhere, "o.sock")),
    ]);
    return ctx;
}

function cleanup(ctx) {
    for (const server of ctx.servers ?? []) server.close();
}

/// Runs `command` as a bash call, declining any question; returns its result text.
async function run(a, command) {
    return a.bash(`bash ${command}`);
}

const tests = {
    async "behind fnox, its daemon's folder and socket name stay closed under a $TMPDIR socket entry"(ctx) {
        await trust(ctx);
        const a = await attach(ctx, {
            onRecord(rec, c) {
                if (rec.type !== "extension_ui_request" || rec.method !== "select") return;
                const decline = rec.options?.find((o) => o === "Deny" || o === "Not now");
                if (decline) c.send({ type: "extension_ui_response", id: rec.id, value: decline });
            },
        });
        try {
            const settled = a.waitNew((r) => r.type === "agent_settled", 30000);
            a.send({ type: "prompt", message: "hello" });
            await settled;
            // `nc`, not python3: macOS logs nc's refused socket connects.
            const other = await run(a, `nc -U ${join(ctx.elsewhere, "o.sock")} </dev/null`);
            assert.match(other, /hi/, `the entry opens other sockets:\n${other}`);
            const folder = await run(a, `nc -U ${join(ctx.daemonDir, "p.sock")} </dev/null; ls ${ctx.daemonDir}`);
            assert.match(folder, refusal, `fnox's daemon folder is closed:\n${folder}`);
            assert.doesNotMatch(folder, /\bhi\b/, folder);
            const named = await run(a, `nc -U ${join(ctx.elsewhere, "0a1b-fnoxd.sock")} </dev/null`);
            assert.doesNotMatch(named, /\bhi\b/, `a socket named like fnox's is closed anywhere:\n${named}`);
            const planted = await run(a, `python3 -I -c 'import socket; socket.socket(socket.AF_UNIX).bind("${join(ctx.elsewhere, "ffff-fnoxd.sock")}"); print("bound")'`);
            assert.match(planted, refusal, `creating one is refused:\n${planted}`);
        } finally {
            await a.close();
        }
    },
};

await runSuite("fnox-sandbox.mjs", tests, { prepare, cleanup });
