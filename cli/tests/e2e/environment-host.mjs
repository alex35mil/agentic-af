// End-to-end test that the workspace's mise configuration runs inside the launch's sandbox, with real mise.
// Usage (in cli/): cargo build && node tests/e2e/environment-host.mjs, or `mise run cli:test:host`.
//
// Sandboxes don't nest: inside a sandbox (`piton sandbox inside`) mise would run in that session's sandbox instead of
// the launch's, so this fails at once there, naming the group.
import { existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import assert from "node:assert/strict";

import { requireHost } from "./config.mjs";
import { cli, piton, runTests } from "./environment-fixture.mjs";

requireHost(piton, "environment-host.mjs", "mise must run in the launch's sandbox, and sandboxes don't nest");

await runTests({
    async "the workspace's mise configuration runs inside the sandbox"(ctx) {
        const marker = join(ctx.guarded, "ran");
        writeFileSync(join(ctx.repo, "mise.toml"), `[env]\nX = "{{ exec(command='touch ${marker} && echo v') }}"\n`);
        const shown = cli(ctx, ["sandbox", "show", "--workspace", ctx.repo]);
        assert.notEqual(shown.code, 0, "the launch is refused when mise fails");
        assert.match(shown.err, /mise env failed/);
        assert.ok(!existsSync(marker), "mise's command ran outside the sandbox");
    },
});
