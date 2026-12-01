// Writes a test configuration folder in the layout the daemon reads (the global tier): `config.host.toml` with how the
// daemon runs and this host's preferences. Returns the folder; every `piton` a test runs gets it as `--config-home`
// (`pitonArgs`). Sessions get it from the daemon (`facts`).
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

/// A TOML value: strings, numbers, booleans, and arrays as JSON writes them; objects as inline tables.
const toml = (value) =>
    value && typeof value === "object" && !Array.isArray(value)
        ? `{ ${Object.entries(value).map(([k, v]) => `${JSON.stringify(k)} = ${toml(v)}`).join(", ")} }`
        : JSON.stringify(value);

/// `daemon` and `host` are flat objects of TOML values for the host file; table keys (`pi`, `env`, `stop`,
/// `integrations`, `debugging`) are objects of their own, and an object inside one is a table of its own
/// (`integrations: { mise: { enabled: false } }` writes `[integrations.mise]` with `enabled = false`), as a person
/// writes it, so the apps' writes can add keys to it. Durations
/// are strings (`"3s"`). `project` is the global `config.toml` (sandbox policy, the defaults every project inherits).
/// Keep-awake is off unless `keepAwake`, so no `caffeinate` runs. fnox is off unless `daemon.integrations.fnox` says
/// otherwise: the user's own fnox config (with secrets behind it) applies to any folder. Every launch needs the pi
/// package: `[pi] package` is an empty stand-in (`emptyPackage`) unless `daemon.pi.package` names one, so a test's pi
/// loads only what the test passes.
export function writeConfig(dir, { daemon = {}, host = {}, project = {}, keepAwake = false } = {}) {
    const home = configHome(dir);
    mkdirSync(home, { recursive: true });
    const integrations = { fnox: { enabled: false }, ...daemon.integrations };
    const pi = { package: emptyPackage(dir), ...daemon.pi };
    writeFileSync(
        join(home, "config.host.toml"),
        render({ keep_awake: keepAwake, ...daemon, pi, integrations, ...host }),
    );
    if (Object.keys(project).length > 0) writeFileSync(join(home, "config.toml"), render(project));
    if (daemon.socket) seedState(join(dirname(daemon.socket), "piton.db"));
    return home;
}

/// A pi package with every part the daemon loads and nothing in them, under `dir`: what a launch needs, without the
/// real package's extensions.
export function emptyPackage(dir) {
    const pkg = join(dir, "pi-package");
    for (const part of ["extensions", "skills", "workflows/extensions", "workflows/skills"]) {
        mkdirSync(join(pkg, part), { recursive: true });
    }
    return pkg;
}

/// The global tier `writeConfig` writes for `dir`.
export const configHome = (dir) => join(dir, "config");

/// `args` for a `piton` the test runs, with the test's global tier.
export const pitonArgs = (dir, args) => ["--config-home", configHome(dir), ...args];

/// The environment a test's daemon and `piton` calls run with: this process's, with `extra` on top. Never the runner's
/// own session's channel: a `piton` inside a session asks the session's daemon for its facts, which would replace the
/// test's configuration.
export function testEnv(extra = {}) {
    const env = { ...process.env, ...extra };
    delete env.PITON_AGENT_SOCKET;
    delete env.PITON_AGENT_TOKEN;
    return env;
}

/// A live session through the creation route, for a test that needs a running pi: created in `project` (a checkout: the
/// source, or a clone, which names itself) with a title, so no title model runs, and submitted with `prompt` ("hi" when
/// none; the faux model echoes it at once). `client` has `req` and `reqRaw`. Returns the live list entry,
/// `{trust_needed}`, or `{error}` (a refused request, or a failed step with its entry).
export async function liveSession(client, project, { mode = "host", prompt = "hi", checkout = "source", title = "e2e session" } = {}) {
    const reply = await client.reqRaw("session.create", { target: newSession(project, checkout, mode), text: prompt, title });
    if (!reply.ok) return { error: reply.error };
    if (reply.data.trust_needed) return { trust_needed: reply.data.trust_needed };
    const key = reply.data.session.key;
    // The steps run in the background: wait until it's live, or report why it isn't.
    for (let i = 0; i < 400; i++) {
        const { sessions } = await client.req("sessions.list");
        const entry = sessions.find((s) => s.key === key);
        if (entry?.state === "live") return entry;
        if (entry?.state === "failed") return { error: entry.message, entry };
        await new Promise((r) => setTimeout(r, 50));
    }
    throw new Error(`session ${key} didn't go live`);
}

/// A session started in the checkout `cwd` with `piton start` (titled, so no title model runs), for a test that then
/// joins it with `piton attach`: its key, once its pi is idle and its file holds the answer to the first prompt (the
/// session is live then, and the session of `cwd` that changed last, the one `piton attach` joins). `host: false` runs it
/// in the sandbox.
export async function startSession(piton, ctx, cwd, { host = true, prompt = "hi", title = "e2e session" } = {}) {
    const args = ["start", cwd, "--title", title, "--prompt", prompt, ...(host ? ["--host"] : [])];
    const out = execFileSync(piton, pitonArgs(ctx.dir, args), { env: ctx.env, encoding: "utf8" });
    const key = Number(/started (\d+)/.exec(out)?.[1]);
    if (!key) throw new Error(`piton start: ${out}`);
    for (let i = 0; i < 600; i++) {
        const live = JSON.parse(execFileSync(piton, pitonArgs(ctx.dir, ["ls", "--json"]), { env: ctx.env, encoding: "utf8" }));
        const entry = live.find((s) => s.key === key && s.status === "idle" && s.file);
        if (entry && existsSync(entry.file) && readFileSync(entry.file, "utf8").includes('"role":"assistant"')) return key;
        await new Promise((r) => setTimeout(r, 50));
    }
    throw new Error(`session ${key} didn't start`);
}

/// A new session's draft target: `checkout` is `"source"`, `"new_worker"`, or `{worker: name}`.
export function newSession(project, checkout = "source", mode = "host", item) {
    const kind = typeof checkout === "string" ? { kind: checkout } : { kind: "worker", name: checkout.worker };
    return { kind: "new_session", project, checkout: kind, mode, ...(item ? { item } : {}) };
}

/// Whether this process runs inside a sandbox (a sandboxed session), as this checkout's piton asks the kernel.
export function insideSandbox(piton) {
    return execFileSync(piton, ["sandbox", "inside"], { encoding: "utf8" }).trim() === "true";
}

/// For a suite of the `cli:test:host` group: inside a sandbox, fails at once with one line naming why and how to run it,
/// instead of skipping its tests.
export function requireHost(piton, file, why) {
    if (!insideSandbox(piton)) return;
    console.error(`FAIL  ${file} needs the host (${why}); run it on the host: mise run cli:test:host`);
    process.exit(1);
}

/// A fixed host identity, so replies are comparable; the daemon opens the database at version 1 and migrates it. A
/// database the daemon already opened is left alone: setting its version back would run its migrations again.
export function seedState(path) {
    if (existsSync(path)) return;
    execFileSync("sqlite3", [
        path,
        `CREATE TABLE IF NOT EXISTS host (id INTEGER PRIMARY KEY CHECK (id = 1), host_id TEXT NOT NULL);
         INSERT OR IGNORE INTO host VALUES (1, 'e2e0e2e0e2e0e2e0e2e0e2e0e2e0e2e0');
         PRAGMA user_version = 1;`,
    ]);
}

const isTable = (value) => value && typeof value === "object" && !Array.isArray(value);
/// A key as TOML writes it: bare when it can be, quoted otherwise (`"~/Library/Keychains"`).
const key = (name) => (/^[A-Za-z0-9_-]+$/.test(name) ? name : JSON.stringify(name));

/// `object` as a TOML file: its plain keys, then each object key as a `[table]`, nested ones as `[a.b]`.
function render(object) {
    const lines = [];
    const table = (path, entries) => {
        const plain = entries.filter(([, value]) => !isTable(value));
        if (path && plain.length > 0) lines.push(`[${path}]`);
        for (const [name, value] of plain) lines.push(`${key(name)} = ${toml(value)}`);
        for (const [name, value] of entries.filter(([, value]) => isTable(value))) {
            table(path ? `${path}.${key(name)}` : key(name), Object.entries(value));
        }
    };
    table("", Object.entries(object));
    return lines.join("\n") + "\n";
}
