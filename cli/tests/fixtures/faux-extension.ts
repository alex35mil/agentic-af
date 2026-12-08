// Test-only pi extension: registers a credential-free "faux" provider whose replies are scripted by the prompt text.
//
// Prompt directives (anything else gets a short text reply):
//   "slow <n>"   reply with n words, streamed slowly, so a test can attach mid-stream
//   "tool"       call the built-in bash tool with `sleep 2; echo done`, then answer
//   "bash <cmd>" call the bash tool with <cmd>; "rerun <reason>|<cmd>" with <cmd> and a sandbox rerun;
//                "rerun-host <reason>|<cmd>" with a host rerun
//   "codemode <script>" call pi's `codemode` tool with <script> (pi must run with `--tools` naming `codemode`)
//   "edit <path>|<old>|<new>" call pi's `edit` tool on <path>, replacing <old> with <new>
//   "write <path>" call the `faux_write` tool: pi's own process writes <path> (a block that isn't a bash call), once a
//                second for up to 10 s while it's refused: macOS may not report a process's first refusals for a
//                few seconds (docs/pi-findings.md)
//   "lift <path>" call the `faux_lift` tool: asks the daemon to widen pi's sandbox for writing <path>, writes it, and
//                releases (piton's `lift`), then checks the write is refused again
//   "flaky"      fail once with a retryable error ("overloaded"), then answer: pi retries the run
//   "ask"        ask a select dialog through the `faux_ask` tool, then answer with the choice
//   "picture"    call the `faux_picture` tool, which returns a 2 MB image (larger than a phone's WebSocket message)
//   "status"     call the `faux_status` tool, which sets a status line and a widget, then clears them on "status clear"
//   "env"        call the `faux_env` tool, which returns the daemon's variables for this pi (token, agent socket, and
//                what the fake fnox set), which of the removed fact variables pi still has, and two relays: sockets
//                that forward each connection to the agent socket from pi's own process (`relay`) and from a child
//                process pi started (`childRelay`), so a test can send requests as either (the daemon checks the
//                connecting process)
import * as net from "node:net";
import * as os from "node:os";
import * as path from "node:path";

import { fauxProvider, fauxAssistantMessage, fauxText, fauxToolCall } from "@earendil-works/pi-ai";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

/** Forwards each connection to `target` from a child process of this one: a process pi started. */
async function childRelay(target: string): Promise<string> {
    const { spawn } = await import("node:child_process");
    const at = path.join(os.tmpdir(), `faux-child-${process.pid}-${Math.random().toString(36).slice(2, 8)}.sock`);
    const script = `const net = require("node:net");
        net.createServer((d) => { const u = net.connect(${JSON.stringify(target)}); d.pipe(u); u.pipe(d);
            d.on("close", () => u.destroy()); u.on("close", () => d.destroy()); d.on("error", () => u.destroy());
            u.on("error", () => d.destroy()); })
          .listen(${JSON.stringify(at)}, () => process.stdout.write("listening\\n"));
        process.stdin.on("end", () => process.exit(0)); process.stdin.resume();`;
    const child = spawn(process.execPath, ["-e", script], { stdio: ["pipe", "pipe", "ignore"] });
    await new Promise<void>((resolve, reject) => {
        child.stdout.once("data", () => resolve());
        child.once("exit", () => reject(new Error("the child relay exited")));
    });
    child.unref();
    process.on("exit", () => child.kill());
    return at;
}

/** Forwards each connection to `target` from this process; either side closing closes the other. */
async function relay(target: string): Promise<string> {
    const at = path.join(os.tmpdir(), `faux-relay-${process.pid}-${Math.random().toString(36).slice(2, 8)}.sock`);
    const server = net.createServer((downstream) => {
        const upstream = net.connect(target);
        downstream.pipe(upstream);
        upstream.pipe(downstream);
        downstream.on("close", () => upstream.destroy());
        upstream.on("close", () => downstream.destroy());
        downstream.on("error", () => upstream.destroy());
        upstream.on("error", () => downstream.destroy());
    });
    await new Promise<void>((resolve, reject) => {
        server.once("error", reject);
        server.listen(at, resolve);
    });
    server.unref();
    process.on("exit", () => server.close());
    return at;
}

export default async function (pi: ExtensionAPI) {
    const agentSocket = process.env.PITON_AGENT_SOCKET;
    const relayed = agentSocket ? await relay(agentSocket).catch(() => null) : null;
    const faux = fauxProvider({
        provider: "faux",
        // faux-2 reasons: a session switches to it, and its thinking levels, in the model tests.
        models: [
            { id: "faux-1", name: "Faux 1", contextWindow: 100000, maxTokens: 4096 },
            { id: "faux-2", name: "Faux 2", contextWindow: 100000, maxTokens: 4096, reasoning: true },
        ],
        tokensPerSecond: Number(process.env.PITON_FAUX_TPS ?? 200),
    });

    const flaked = new Set<string>();
    const reply = (context: { messages: Array<{ role: string; content: unknown }> }) => {
        const last = context.messages[context.messages.length - 1];
        if (last?.role === "toolResult") {
            return fauxAssistantMessage(fauxText(`tool finished: ${JSON.stringify(last.content).slice(0, 80)}`));
        }
        const text = textOf(last?.content);
        const slow = /^slow (\d+)/.exec(text);
        if (slow) {
            const words = Array.from({ length: Number(slow[1]) }, (_, i) => `word${i}`).join(" ");
            return fauxAssistantMessage(fauxText(words));
        }
        const bash = /^bash (.+)$/s.exec(text);
        if (bash) {
            return fauxAssistantMessage([fauxToolCall("bash", { command: bash[1] })], { stopReason: "toolUse" });
        }
        const edit = /^edit ([^|]+)\|([^|]*)\|(.*)$/s.exec(text);
        if (edit) {
            const edits = [{ oldText: edit[2], newText: edit[3] }];
            return fauxAssistantMessage([fauxToolCall("edit", { path: edit[1], edits })], { stopReason: "toolUse" });
        }
        const codemode = /^codemode (.+)$/s.exec(text);
        if (codemode) {
            return fauxAssistantMessage([fauxToolCall("codemode", { code: codemode[1] })], { stopReason: "toolUse" });
        }
        const rerun = /^rerun(-host)? ([^|]*)\|(.+)$/s.exec(text);
        if (rerun) {
            const runtime = rerun[1] ? "host" : "sandbox";
            return fauxAssistantMessage(
                [fauxToolCall("bash", { command: rerun[3], rerun: { runtime }, reason: rerun[2] })],
                { stopReason: "toolUse" },
            );
        }
        const write = /^write (.+)$/.exec(text);
        if (write) {
            return fauxAssistantMessage([fauxToolCall("faux_write", { path: write[1] })], { stopReason: "toolUse" });
        }
        const lifted = /^lift (.+)$/.exec(text);
        if (lifted) {
            return fauxAssistantMessage([fauxToolCall("faux_lift", { path: lifted[1] })], { stopReason: "toolUse" });
        }
        if (text.startsWith("flaky") && !flaked.has(text)) {
            flaked.add(text);
            return fauxAssistantMessage([], { stopReason: "error", errorMessage: "overloaded" });
        }
        if (text.startsWith("tool")) {
            return fauxAssistantMessage([fauxToolCall("bash", { command: "sleep 2; echo done" })], {
                stopReason: "toolUse",
            });
        }
        if (text.startsWith("ask")) {
            return fauxAssistantMessage([fauxToolCall("faux_ask", { question: "Pick one" })], { stopReason: "toolUse" });
        }
        if (text.startsWith("picture")) {
            return fauxAssistantMessage([fauxToolCall("faux_picture", {})], { stopReason: "toolUse" });
        }
        if (text.startsWith("env")) {
            return fauxAssistantMessage([fauxToolCall("faux_env", {})], { stopReason: "toolUse" });
        }
        if (text.startsWith("status")) {
            return fauxAssistantMessage([fauxToolCall("faux_status", { clear: text.includes("clear") })], {
                stopReason: "toolUse",
            });
        }
        return fauxAssistantMessage(fauxText(`echo: ${text}`));
    };

    // Each model call takes the next scripted response; a factory answers every call.
    const refill = () => faux.setResponses(Array.from({ length: 1000 }, () => reply));
    refill();

    pi.registerProvider(faux.provider);

    // A slow turn boundary: pi has already taken a queued message from its agent queue when `turn_start` runs, and
    // reports it delivered only at its `message_start` (docs/pi-findings.md, "Editing the queue").
    const turnStartDelay = Number(process.env.PITON_FAUX_TURN_START_MS ?? 0);
    if (turnStartDelay > 0) {
        pi.on("turn_start", async () => {
            await new Promise((resolve) => setTimeout(resolve, turnStartDelay));
        });
    }

    pi.registerTool({
        name: "faux_ask",
        label: "Faux ask",
        description: "Ask the user to pick an option (test tool).",
        parameters: { type: "object", properties: { question: { type: "string" } }, required: ["question"] },
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const choice = await ctx.ui.select(String(params.question), ["alpha", "beta"]);
            return { content: [{ type: "text", text: `picked ${choice ?? "nothing"}` }], details: {} };
        },
    });

    pi.registerTool({
        name: "faux_status",
        label: "Faux status",
        description: "Set or clear a status line and a widget (test tool).",
        parameters: { type: "object", properties: { clear: { type: "boolean" } } },
        async execute(_id, params, _signal, _onUpdate, ctx) {
            const clear = Boolean(params.clear);
            ctx.ui.setStatus("faux", clear ? undefined : "busy");
            ctx.ui.setWidget("faux", clear ? undefined : ["line one", "line two"]);
            return { content: [{ type: "text", text: clear ? "cleared" : "set" }], details: {} };
        },
    });

    pi.registerTool({
        name: "faux_env",
        label: "Faux env",
        description: "Return the daemon's variables for this pi (test tool).",
        parameters: { type: "object", properties: {} },
        async execute() {
            const removed = ["PITON_RUNTIME", "PITON_TRUST", "PITON_PROTECTED", "PITON_CONFIG_HOME"];
            const env = {
                token: process.env.PITON_AGENT_TOKEN ?? null,
                socket: process.env.PITON_AGENT_SOCKET ?? null,
                relay: relayed,
                childRelay: agentSocket ? await childRelay(agentSocket).catch(() => null) : null,
                factVariables: removed.filter((name) => process.env[name] !== undefined),
                fnox: process.env.FAKE_FNOX ?? null,
                githubToken: process.env.GITHUB_TOKEN ?? null,
                fnoxProfile: process.env.FNOX_PROFILE ?? null,
                workspaceMarker: process.env.PITON_WORKSPACE_MARKER ?? null,
            };
            return { content: [{ type: "text", text: JSON.stringify(env) }], details: env };
        },
    });

    pi.registerTool({
        name: "faux_write",
        label: "Faux write",
        description: "Write a file from pi's own process (test tool).",
        parameters: { type: "object", properties: { path: { type: "string" } }, required: ["path"] },
        async execute(_id, params) {
            const fs = await import("node:fs");
            let failure: unknown;
            for (let attempt = 0; attempt < 10; attempt++) {
                if (attempt > 0) await new Promise((resolve) => setTimeout(resolve, 1000));
                try {
                    fs.writeFileSync(String(params.path), "x");
                    return { content: [{ type: "text", text: "written" }], details: {} };
                } catch (error) {
                    failure = error;
                }
            }
            return { content: [{ type: "text", text: String(failure) }], details: {} };
        },
    });

    pi.registerTool({
        name: "faux_lift",
        label: "Faux lift",
        description: "Write a file through an explicit lift of pi's sandbox (test tool).",
        parameters: { type: "object", properties: { path: { type: "string" } }, required: ["path"] },
        async execute(_id, params) {
            const fs = await import("node:fs");
            // Piton's pi package, loaded from the same checkout in the e2e setup (its path comes from the daemon's
            // test configuration).
            const lib = process.env.PITON_FAUX_LIFT_LIB;
            if (!lib) return { content: [{ type: "text", text: "no lift library" }], details: {} };
            const { lift } = await import(lib);
            const target = String(params.path);
            const outcome = await lift([{ kind: "write", path: target }], "test write", async () => {
                fs.writeFileSync(target, "lifted");
            });
            let after = "open";
            try {
                fs.writeFileSync(`${target}.after`, "x");
            } catch {
                after = "closed";
            }
            const text = JSON.stringify({ outcome: outcome.kind, after });
            return { content: [{ type: "text", text }], details: {} };
        },
    });

    pi.registerTool({
        name: "faux_picture",
        label: "Faux picture",
        description: "Return a large image (test tool).",
        parameters: { type: "object", properties: {} },
        async execute() {
            const data = Buffer.alloc(1536 * 1024, 7).toString("base64");
            return {
                content: [
                    { type: "text", text: "a picture" },
                    { type: "image", mimeType: "image/png", data },
                ],
                details: {},
            };
        },
    });
}

function textOf(content: unknown): string {
    if (typeof content === "string") return content;
    if (Array.isArray(content)) {
        return content
            .filter((b): b is { type: "text"; text: string } => b?.type === "text")
            .map((b) => b.text)
            .join("");
    }
    return "";
}
