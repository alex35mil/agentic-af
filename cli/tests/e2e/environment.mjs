// End-to-end tests of how a sandboxed launch builds pi's environment with real mise: a `PI_CODING_AGENT_DIR` the
// workspace's mise configuration sets is accepted only inside the checkout.
// Usage (in cli/): cargo build && node tests/e2e/environment.mjs, or `mise run cli:test:unit`.
//
// Checked through `piton sandbox show|why`, which prepare a launch exactly as the daemon does. That mise runs inside
// the launch's sandbox needs the host: environment-host.mjs.
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import assert from "node:assert/strict";

import { cli, runTests } from "./environment-fixture.mjs";

await runTests({
    async "an agent directory the workspace sets out of the checkout is refused"(ctx) {
        writeFileSync(join(ctx.repo, "mise.toml"), `[env]\nPI_CODING_AGENT_DIR = "${join(ctx.dir, "elsewhere")}"\n`);
        const shown = cli(ctx, ["sandbox", "show", "--workspace", ctx.repo]);
        assert.equal(shown.code, 3, shown.err);
        assert.match(shown.err, /PI_CODING_AGENT_DIR/);
        assert.ok(shown.err.includes(join(ctx.repo, "mise.toml")), shown.err);
    },

    async "an agent directory the workspace sets inside the checkout is granted"(ctx) {
        writeFileSync(join(ctx.repo, "mise.toml"), '[env]\nPI_CODING_AGENT_DIR = "./agent"\n');
        const why = cli(ctx, ["sandbox", "why", "--workspace", ctx.repo, "--write", join(ctx.repo, "agent/crashes.json")]);
        assert.equal(why.code, 0, why.out + why.err);
        assert.match(why.out, /agent directory/);
    },

    // A file above the checkout the sandbox can't write is trusted (unit tests); this one is in the temp folder, which
    // the sandbox may write, so it counts as the agent's.
    async "one set by a file above the checkout that the sandbox may write is refused"(ctx) {
        writeFileSync(join(ctx.dir, "mise.toml"), `[env]\nPI_CODING_AGENT_DIR = "${join(ctx.dir, "shared")}"\n`);
        const shown = cli(ctx, ["sandbox", "show", "--workspace", ctx.repo]);
        assert.equal(shown.code, 3, shown.err);
        assert.ok(shown.err.includes(join(ctx.dir, "mise.toml")), shown.err);
    },
});
