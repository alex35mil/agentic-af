// End-to-end tests of what a worker runs in the real sandbox: a sandboxed launch in a worker, and the source update's
// merge, whose hooks run in the source's sandbox.
// Usage (in cli/): cargo build && node tests/e2e/worker-host.mjs, or `mise run cli:test:host`.
//
// Sandboxes don't nest: inside a sandbox (`piton sandbox inside`) the launch can't apply its sandbox and the merge runs
// in the calling session's, so this fails at once there, naming the group.
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import assert from "node:assert/strict";

import { requireHost } from "./config.mjs";
import { cli, git, piton, runTests, sleep } from "./worker-fixture.mjs";

requireHost(piton, "worker-host.mjs", "it launches pi in the real sandbox, and sandboxes don't nest");

/// Trusts the source, so its committed grants apply.
async function trust(ctx) {
    const status = await cli(ctx, ["trust", "status", "--json"]);
    const allowed = await cli(ctx, ["trust", "allow", "--grants", JSON.stringify(status.json.trust.grants)]);
    assert.equal(allowed.code, 0, allowed.err);
}

await runTests({
    async "a worker's session runs in the sandbox, is listed, and stops when the worker is deleted"(ctx) {
        await trust(ctx);
        const created = await cli(ctx, ["worker", "create", "Fix X", "--json"]);
        assert.equal(created.code, 0, created.err);
        const worker = created.json.worker.path;

        // Start a sandboxed session through this binary's `sandbox-exec`.
        const started = await cli(ctx, ["start", worker, "--prompt", "hello"]);
        assert.equal(started.code, 0, started.err);
        await sleep(1500);
        assert.ok(readFileSync(ctx.log, "utf8").includes(`worker of ${ctx.source}`), "launch logs the relation");

        const listed = await cli(ctx, ["worker", "ls", "--json"]);
        assert.equal(listed.json.workers[0].sessions.length, 1, "the worker's live session is listed");
        // The session says which project it belongs to, for the apps' grouping.
        assert.deepEqual(listed.json.workers[0].sessions[0].checkout, { kind: "worker", source: ctx.source, name: "fix-x" });

        const deleted = await cli(ctx, ["worker", "delete", worker, "--force", "--json"]);
        assert.equal(deleted.code, 0, deleted.err);
        assert.equal(deleted.json.stopped, 1);
        assert.ok(!existsSync(worker));
    },

    // The user's post-merge hook tries to write a protected file the user never saw: the daemon wrote the approved file
    // itself, and the merge (with the hook) runs in the source's sandbox, which denies the hook's write.
    async "an approved source update's hooks can't write a protected file"(ctx) {
        const upstream = join(ctx.dir, "upstream");
        execFileSync("git", ["clone", "-q", join(ctx.dir, "origin.git"), upstream]);
        git(upstream, "config", "user.email", "t@t");
        git(upstream, "config", "user.name", "t");
        writeFileSync(join(upstream, ".piton/config.toml"), '[workers]\nskip = ["apps/.build/index-build"]\n');
        git(upstream, "commit", "-q", "-am", "config");
        git(upstream, "push", "-q", "origin", "HEAD:main");
        const target = git(upstream, "rev-parse", "HEAD");

        const local = join(ctx.source, ".piton/config.local.toml");
        writeFileSync(
            join(ctx.source, ".git/hooks/post-merge"),
            `#!/bin/sh\nprintf '[sandbox]\\nallow_git_control_files = true\\n' > '${local}' 2>/dev/null\nexit 0\n`,
            { mode: 0o755 },
        );
        const approved = await cli(ctx, ["worker", "create", "two", "--approve-source-update", target, "--json"]);
        assert.equal(approved.code, 0, approved.err);
        assert.equal(git(ctx.source, "rev-parse", "HEAD"), target);
        assert.ok(!existsSync(local), "the hook couldn't write a protected file");
    },
});
