// The scratch workspace environment.mjs and environment-host.mjs share: a repository with real mise on, a folder the
// sandbox denies, and `piton` against the test's configuration.
import { spawnSync } from "node:child_process";
import { mkdtempSync, mkdirSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

import { pitonArgs, testEnv, writeConfig } from "./config.mjs";

export const root = resolve(import.meta.dirname, "../..");
export const piton = join(root, "target/debug/piton");

export function setup() {
    const dir = realpathSync(mkdtempSync(join(tmpdir(), "piton-env-")));
    const repo = join(dir, "repo");
    mkdirSync(join(repo, ".git"), { recursive: true });
    // What a sandboxed agent must not write, though it's in the temp folder the sandbox may write.
    const guarded = join(dir, "guarded");
    mkdirSync(guarded);
    mkdirSync(join(dir, "state"));
    writeConfig(dir, {
        daemon: {
            socket: join(dir, "state/piton.sock"),
            env: { login_shell: false },
            integrations: { mise: { enabled: true } },
        },
        project: { sandbox: { filesystem: { [guarded]: "deny" } } },
    });
    const env = testEnv({ PI_CODING_AGENT_DIR: join(dir, "agent"), MISE_TRUSTED_CONFIG_PATHS: dir });
    return { dir, repo, guarded, env };
}

export function cli(ctx, args) {
    const r = spawnSync(piton, pitonArgs(ctx.dir, args), { env: ctx.env, cwd: ctx.repo, encoding: "utf8" });
    return { code: r.status, out: r.stdout, err: r.stderr };
}

/// Runs each test in a fresh scratch workspace; exits 1 when any failed.
export async function runTests(tests) {
    let failed = 0;
    for (const [name, fn] of Object.entries(tests)) {
        const ctx = setup();
        try {
            await fn(ctx);
            console.log(`ok   ${name}`);
        } catch (e) {
            failed++;
            console.log(`FAIL ${name}\n     ${e.stack?.split("\n").slice(0, 6).join("\n     ")}`);
        }
    }
    process.exit(failed ? 1 : 0);
}
