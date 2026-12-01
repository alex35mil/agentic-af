#!/usr/bin/env node
// The test groups, by what each needs, and the runner the mise test tasks use.
//
//   node scripts/tests.mjs need <task>      exit 0 when <task> can run here; otherwise print why and exit 1
//   node scripts/tests.mjs run <task>...    run each group that can run here, skip the rest, then list both
//
// Needs: `none`; `sockets`, connecting to a Unix socket the test creates in the temp folder, which a sandbox refuses
// unless a grant opens it; `host`, not inside a sandbox (real sandboxes don't nest, and `log` refuses inside one).
// See docs/development.md.
import { spawnSync, execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import net from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const root = resolve(import.meta.dirname, "..");
const piton = join(root, "cli/target/debug/piton");

/// Every test group: its mise task and what it needs.
export const GROUPS = {
    "pi:test:unit": "none",
    "pi:test:sockets": "sockets",
    "cli:test:unit": "none",
    "cli:test:sockets": "sockets",
    "cli:test:host": "host",
    "apps:test:unit": "none",
    "apps:test:e2e": "sockets",
    "nvim:test": "none",
};

/// What each need is, how to check it here, and where a group with that need runs when this place doesn't meet it.
const NEEDS = {
    none: { what: "nothing", probe: async () => ({ kind: "met" }), whereToRun: (task) => `run ${howToRun(task)}` },
    sockets: {
        what: "local Unix sockets",
        probe: probeSockets,
        // A sandbox entry matches only the exact command (a pipe into a safe filter keeps it), so chaining (`&&`, `;`),
        // a redirect, a wrapper, or a pipe into anything else loses its grant.
        whereToRun: (task) =>
            `run exactly \`${howToRun(task)}\`, alone in its own call with no \`&&\`, \`;\`, redirect, or wrapper, in a sandbox whose per-command entry grants $TMPDIR sockets (docs/development.md#test-groups), or on the host`,
    },
    host: {
        what: "the host, outside any sandbox",
        probe: probeHost,
        whereToRun: (task) => `run \`${howToRun(task)}\` on the host`,
    },
};

/// Listens on a socket in a fresh temp folder and connects to it, within 2 s.
async function probeSockets() {
    const dir = mkdtempSync(join(tmpdir(), "piton-probe-"));
    const socket = join(dir, "probe.sock");
    const server = net.createServer((c) => c.end("ok"));
    try {
        return await new Promise((done) => {
            const timer = setTimeout(() => done({ kind: "unmet", reason: "a connection to a test socket timed out" }), 2000);
            const finish = (outcome) => {
                clearTimeout(timer);
                done(outcome);
            };
            server.on("error", (e) => finish({ kind: "unmet", reason: `can't create a test socket (${e.code ?? e.message})` }));
            server.listen(socket, () => {
                const client = net.connect(socket);
                client.on("data", () => {
                    client.destroy();
                    finish({ kind: "met" });
                });
                client.on("error", (e) => finish({ kind: "unmet", reason: `this environment refuses connections to test sockets (${e.code ?? e.message})` }));
            });
        });
    } finally {
        server.close();
        rmSync(dir, { recursive: true, force: true });
    }
}

/// Asks this checkout's build whether this process runs inside a sandbox, as the kernel says.
async function probeHost() {
    let out;
    try {
        out = execFileSync(piton, ["sandbox", "inside"], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim();
    } catch (e) {
        return { kind: "error", reason: `can't ask ${piton} whether this is a sandbox (build it: mise run cli:build): ${e.message.split("\n")[0]}` };
    }
    switch (out) {
        case "false":
            return { kind: "met" };
        case "true":
            return { kind: "unmet", reason: "this runs inside a sandbox, and sandboxes don't nest" };
        default:
            return { kind: "error", reason: `\`piton sandbox inside\` answered ${JSON.stringify(out)}` };
    }
}

function groupOf(task) {
    const need = GROUPS[task];
    if (need === undefined) {
        console.error(`tests: no test group ${task}; groups: ${Object.keys(GROUPS).join(", ")}`);
        process.exit(2);
    }
    return need;
}

async function check(task) {
    const need = groupOf(task);
    return { need, outcome: await NEEDS[need].probe() };
}

function howToRun(task) {
    return `mise run ${task}`;
}

async function need(task) {
    const { need, outcome } = await check(task);
    switch (outcome.kind) {
        case "met":
            return 0;
        case "unmet":
            console.error(`${task} needs ${NEEDS[need].what}: ${outcome.reason}; ${NEEDS[need].whereToRun(task)}`);
            return 1;
        case "error":
            console.error(`${task}: ${outcome.reason}`);
            return 1;
    }
}

async function run(tasks) {
    const results = [];
    for (const task of tasks) {
        const { need, outcome } = await check(task);
        switch (outcome.kind) {
            case "met": {
                const r = spawnSync("mise", ["run", task], { cwd: root, stdio: "inherit" });
                results.push({ task, kind: r.status === 0 ? "passed" : "failed" });
                break;
            }
            case "unmet":
                console.log(`skip  ${task}: needs ${NEEDS[need].what} (${outcome.reason})`);
                results.push({ task, kind: "skipped", need });
                break;
            case "error":
                console.error(`${task}: ${outcome.reason}`);
                results.push({ task, kind: "failed" });
                break;
        }
    }
    const of = (kind) => results.filter((r) => r.kind === kind);
    console.log(`\ntest groups: ${of("passed").length} passed, ${of("failed").length} failed, ${of("skipped").length} skipped`);
    for (const r of of("failed")) console.log(`  failed:  ${r.task}`);
    for (const r of of("skipped")) console.log(`  skipped: ${r.task} (needs ${NEEDS[r.need].what}); ${NEEDS[r.need].whereToRun(r.task)}`);
    return of("failed").length ? 1 : 0;
}

const [command, ...args] = process.argv.slice(2);
switch (command) {
    case "need":
        if (args.length !== 1) break;
        process.exit(await need(args[0]));
    case "run":
        if (args.length === 0) break;
        for (const task of args) groupOf(task);
        process.exit(await run(args));
}
console.error("usage: node scripts/tests.mjs need <task> | run <task>...");
process.exit(2);
