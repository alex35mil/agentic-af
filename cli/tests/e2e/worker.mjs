// End-to-end tests of `piton worker` and worker-aware sandbox resolution, through the daemon.
// Usage (in cli/): cargo build && node tests/e2e/worker.mjs, or `mise run cli:test:sockets`.
//
// The sandboxed launch is checked here through `piton sandbox show|why`, the daemon's own resolver. Launching it, and
// what runs in the source's sandbox, need the host: worker-host.mjs.
import { execFileSync } from "node:child_process";
import { writeFileSync, readFileSync, existsSync, lstatSync, mkdirSync } from "node:fs";
import { dirname, join } from "node:path";
import assert from "node:assert/strict";

import { agentRequest, cli, git, piSession, runTests, sleep, viewClient } from "./worker-fixture.mjs";

await runTests({
    async "create, resolve its sandbox from the source's settings, delete"(ctx) {
        // The source's committed grant applies only once the user trusts the source; its workers share the decision.
        const needsTrust = await cli(ctx, ["start", ctx.source, "--prompt", "hi"]);
        assert.equal(needsTrust.code, 1);
        assert.match(needsTrust.err, /needs your trust before a launch/);
        const untrusted = JSON.parse((await cli(ctx, ["sandbox", "show"])).out);
        assert.ok(untrusted.untrusted.some((g) => g.includes("/source-grant")), "left out until trusted");
        // A decision for grants other than the repository's now is refused, naming the change (exit 4).
        const stale = await cli(ctx, ["trust", "allow", "--grants", "[]"]);
        assert.equal(stale.code, 4, stale.err);
        assert.match(stale.err, /changed since they were shown/);
        const status = await cli(ctx, ["trust", "status", "--json"]);
        assert.equal(status.json.trust.state, "needed");
        const allowed = await cli(ctx, ["trust", "allow", "--grants", JSON.stringify(status.json.trust.grants)]);
        assert.equal(allowed.code, 0, allowed.err);
        assert.match(allowed.out, /trusted/);
        const created = await cli(ctx, ["worker", "create", "Fix X", "--item-id", "KID-5", "--json"]);
        assert.equal(created.code, 0, created.err);
        assert.equal(created.json.type, "worker");
        const worker = created.json.worker.path;
        assert.equal(worker, join(ctx.dir, "repo.workers", "fix-x"));
        assert.equal(created.json.worker.item_id, "KID-5");
        assert.ok(lstatSync(join(worker, ".piton/.local")).isSymbolicLink());
        assert.ok(!existsSync(join(worker, "apps/.build/index-build")), "skip list honored");
        // An agent edits its worker's grants to widen its sandbox: ignored.
        writeFileSync(join(worker, ".piton/config.toml"), '[sandbox.filesystem]\n"/" = "write"\n');

        // The worker's sandbox, as the daemon resolves it: the global and source grants and the source's artifacts,
        // never the worker's edit; the worker's checkout is the protected `.pi/` root.
        const shown = await cli(ctx, ["sandbox", "show", "--workspace", worker]);
        assert.equal(shown.code, 0, shown.err);
        const rules = JSON.parse(shown.out).policy.rules;
        const writes = rules.filter((r) => r.effect === "allow" && r.access.includes("write")).map((r) => r.target.path);
        for (const path of ["/global-grant", "/source-grant", join(ctx.source, ".piton/.local"), worker]) {
            assert.ok(writes.includes(path), `${path} is writable`);
        }
        assert.ok(rules.some((r) => r.source.kind === "preset" && r.source.preset === "rust"), "the global preset");
        assert.ok(!writes.includes("/"), "the worker's own grants are ignored");
        const protectedRule = rules.find((r) => r.target.kind === "protected");
        assert.deepEqual(protectedRule.target, { kind: "protected", source: ctx.source, checkout: worker });
        const why = await cli(ctx, ["sandbox", "why", "--workspace", worker, "--write", join(worker, ".pi/settings.json")]);
        assert.equal(why.code, 4, why.out);
        assert.match(why.out, /protected file/);

        const listed = await cli(ctx, ["worker", "ls", "--json"]);
        assert.equal(listed.json.workers.length, 1);
        assert.deepEqual(listed.json.workers[0].sessions, []);

        // Leftovers (the worker's own config.toml edit) refuse a delete; --force deletes it.
        const refused = await cli(ctx, ["worker", "delete", worker, "--json"]);
        assert.equal(refused.code, 4);
        assert.equal(refused.json.refusal.kind, "leftovers");
        const deleted = await cli(ctx, ["worker", "delete", worker, "--force", "--json"]);
        assert.equal(deleted.code, 0, deleted.err);
        assert.equal(deleted.json.stopped, 0);
        assert.ok(!existsSync(worker));
        assert.ok(existsSync(join(ctx.source, ".piton/.local")), "source's artifacts survive");
        const after = await cli(ctx, ["ls", "--json"]);
        assert.equal(after.json.length, 0);
    },

    async "workers get no pi.nvim descriptor (a spawned one would bypass piton)"(ctx) {
        const created = await cli(ctx, ["worker", "create", "plain", "--json"]);
        assert.equal(created.code, 0, created.err);
        const worker = created.json.worker.path;
        assert.ok(!existsSync(join(worker, ".agents/pi.nvim.json")));
        assert.equal(git(worker, "status", "--porcelain"), "", "a fresh worker is clean");
        const old = await cli(ctx, ["worker", "create", "old", "--descriptor", ".agents/pi.nvim.json", "--json"]);
        assert.notEqual(old.code, 0, "--descriptor is gone");
    },

    async "refusals: existing name, not a worker; a busy source still gives a clean worker"(ctx) {
        await cli(ctx, ["worker", "create", "one", "--json"]);
        const exists = await cli(ctx, ["worker", "create", "one", "--json"]);
        assert.equal(exists.code, 4);
        assert.equal(exists.json.refusal.kind, "exists");
        const notWorker = await cli(ctx, ["worker", "delete", ctx.source, "--json"]);
        assert.equal(notWorker.json.refusal.kind, "not_a_worker");

        // Uncommitted work on another branch: cloned as it is, the clone reset to the default branch.
        git(ctx.source, "checkout", "-q", "-b", "feature");
        writeFileSync(join(ctx.source, "dirty"), "x");
        const status = git(ctx.source, "status", "--porcelain");
        const busy = await cli(ctx, ["worker", "create", "two", "--json"]);
        assert.equal(busy.code, 0, busy.err);
        const worker = busy.json.worker.path;
        assert.equal(git(worker, "branch", "--show-current"), "main");
        assert.equal(git(worker, "status", "--porcelain"), "");
        assert.equal(git(ctx.source, "branch", "--show-current"), "feature", "the source keeps its branch");
        assert.equal(git(ctx.source, "status", "--porcelain"), status, "and its changes");
    },

    // A new worker's reset and the source's fast-forward after a deletion run in sandboxes that can't write protected
    // files: an update that changes them waits for the user's approval of that exact commit, before anything changes.
    async "an update that changes protected files asks first"(ctx) {
        const upstream = join(ctx.dir, "upstream");
        execFileSync("git", ["clone", "-q", join(ctx.dir, "origin.git"), upstream]);
        git(upstream, "config", "user.email", "t@t");
        git(upstream, "config", "user.name", "t");
        const push = (file, content) => {
            git(upstream, "pull", "-q", "origin", "main");
            mkdirSync(dirname(join(upstream, file)), { recursive: true });
            writeFileSync(join(upstream, file), content);
            git(upstream, "add", ".");
            git(upstream, "commit", "-q", "-m", file);
            git(upstream, "push", "-q", "origin", "HEAD:main");
            return git(upstream, "rev-parse", "HEAD");
        };
        const head = () => git(ctx.source, "rev-parse", "HEAD");

        // An ordinary update: the new worker gets it without asking; the source stays where it was.
        const before = head();
        const ordinary = push("README", "hello");
        const one = await cli(ctx, ["worker", "create", "one", "--json"]);
        assert.equal(one.code, 0, one.err);
        assert.equal(git(one.json.worker.path, "rev-parse", "HEAD"), ordinary);
        assert.equal(head(), before, "creating never updates the source");

        // The new worker's protected files would differ from the source's: asked first, nothing left behind.
        const target = push(".pi/settings.json", "{}\n");
        const refused = await cli(ctx, ["worker", "create", "two", "--json"]);
        assert.equal(refused.code, 4, refused.err);
        assert.equal(refused.json.refusal.kind, "protected_files_update");
        assert.equal(refused.json.refusal.target, target);
        assert.equal(refused.json.refusal.into.kind, "new_worker");
        assert.deepEqual(refused.json.refusal.files, [".pi/settings.json"]);
        assert.ok(!existsSync(join(ctx.dir, "repo.workers", "two")));
        const human = await cli(ctx, ["worker", "create", "two"]);
        assert.match(human.err, new RegExp(`--approve-protected-files ${target}`));
        assert.match(human.err, /runs in the sandbox/);
        assert.doesNotMatch(human.err, /outside the sandbox/);

        // Approved: the daemon writes the approved file itself. That the checkout's hooks can't write a protected file
        // needs the worker's sandbox: worker-host.mjs.
        const approved = await cli(ctx, ["worker", "create", "two", "--approve-protected-files", target, "--json"]);
        assert.equal(approved.code, 0, approved.err);
        assert.equal(readFileSync(join(approved.json.worker.path, ".pi/settings.json"), "utf8"), "{}\n");
        assert.equal(head(), before, "the source still hasn't moved");

        // Deleting fast-forwards the source, which changes its protected files: asked too, before deleting.
        const worker = one.json.worker.path;
        const asked = await cli(ctx, ["worker", "delete", worker, "--json"]);
        assert.equal(asked.json.refusal.kind, "protected_files_update");
        assert.equal(asked.json.refusal.into.kind, "source");
        assert.ok(existsSync(worker), "nothing deleted before the answer");
        const skipped = await cli(ctx, ["worker", "delete", worker, "--skip-source-update", "--json"]);
        assert.equal(skipped.code, 0, skipped.err);
        assert.ok(!existsSync(worker));
        assert.equal(head(), before);
        const updated = await cli(ctx, ["worker", "delete", approved.json.worker.path, "--approve-protected-files", target, "--json"]);
        assert.equal(updated.code, 0, updated.err);
        assert.equal(head(), target, "deleting updated the source");
    },

    // A session's agent asks the daemon over its channel; the daemon decides from `[workers.permissions]` and asks the
    // user, and only a client answers.
    async "a session creates, lists, and deletes workers after the user approves"(ctx) {
        const trusted = await cli(ctx, ["trust", "status", "--json"]);
        await cli(ctx, ["trust", "allow", "--grants", JSON.stringify(trusted.json.trust.grants)]);
        const c = viewClient(join(ctx.dir, "state/piton.sock"));
        const { key, token, relay } = await piSession(c, ctx.source);
        const ask = (request, onSent) => agentRequest(relay, token, request, onSent);

        // Listing never asks.
        assert.deepEqual(await ask({ type: "worker_list" }), { type: "workers", workers: [] });

        // Asked: denied, then allowed once. A second request while the first question is open waits for it, and is
        // asked once it's answered.
        const denied = ask({ type: "worker_create", name: "one" });
        const first = await c.dialog();
        const waiting = ask({ type: "worker_create", name: "waited" });
        await sleep(300);
        const shown = c.lines.filter((m) => m.type === "change" && m.change.op === "state").at(-1).change.state.dialogs;
        assert.deepEqual(shown.map((d) => d.id), [first.id], "one question at a time");
        await c.answer(key, first, "Deny");
        assert.equal((await denied).type, "not_done");
        const second = await c.dialog();
        assert.notEqual(second.id, first.id);
        await c.answer(key, second, "Deny");
        assert.equal((await waiting).type, "not_done");
        assert.ok(!existsSync(join(ctx.dir, "repo.workers", "one")));
        const once = ask({ type: "worker_create", name: "one", item_id: "github:7" });
        const dialog = await c.dialog();
        assert.match(dialog.title, /create a worker/);
        assert.match(dialog.title, /Item: github:7/);
        await c.answer(key, dialog, "Allow once");
        const created = await once;
        assert.equal(created.type, "worker_created", JSON.stringify(created));
        assert.equal(created.worker.item_id, "github:7");
        // The item is the worker's `workers` row, not its Git config: `piton worker info` reads it without the daemon.
        assert.throws(() => git(created.worker.path, "config", "--local", "agent.itemId"));
        const info = await cli(ctx, ["worker", "info", created.worker.path, "--json"]);
        assert.equal(info.json.worker.item_id, "github:7", info.err);

        // A call that stops waiting after the user approved still gets its worker.
        const abandoned = ask({ type: "worker_create", name: "two" }, (sock) => (c.abandon = sock));
        await c.answer(key, await c.dialog(), "Allow for this session");
        c.abandon.destroy();
        await abandoned;
        for (let i = 0; i < 100 && !existsSync(join(ctx.dir, "repo.workers", "two", ".git")); i++) await sleep(100);
        await sleep(500);
        assert.ok(existsSync(join(ctx.dir, "repo.workers", "two")), "created after the call left");
        // For this session: no more questions for creating.
        const third = await ask({ type: "worker_create", name: "three" });
        assert.equal(third.type, "worker_created");

        // Outside the project: refused without asking.
        const outside = await ask({ type: "worker_delete", path: ctx.source });
        assert.equal(outside.type, "worker_refused");
        assert.equal(outside.refusal.kind, "not_a_worker");

        // Leftovers: "Delete anyway" after the delete question.
        writeFileSync(join(ctx.dir, "repo.workers", "three", "wip"), "x");
        const deleting = ask({ type: "worker_delete", path: join(ctx.dir, "repo.workers", "three") });
        await c.answer(key, await c.dialog(), "Allow once");
        const leftovers = await c.dialog();
        assert.match(leftovers.title, /isn't pushed/);
        await c.answer(key, leftovers, "Delete anyway (this work is lost)");
        assert.equal((await deleting).type, "worker_deleted");
        assert.ok(!existsSync(join(ctx.dir, "repo.workers", "three")));

        // A setting decides first: deny refuses, allow runs without asking.
        writeFileSync(join(ctx.source, ".git/info/exclude"), "/.piton/*.local.*\n");
        writeFileSync(join(ctx.source, ".piton/config.local.toml"), '[workers.permissions]\ndelete_by_agent = "deny"\n');
        const off = await ask({ type: "worker_delete", path: join(ctx.dir, "repo.workers", "two") });
        assert.equal(off.type, "not_done");
        assert.match(off.reason, /delete_by_agent/);
        writeFileSync(join(ctx.source, ".piton/config.local.toml"), '[workers.permissions]\ndelete_by_agent = "allow"\n');
        assert.equal((await ask({ type: "worker_delete", path: join(ctx.dir, "repo.workers", "two") })).type, "worker_deleted");
        c.close();
    },

    async "a session deletes the worker it runs in"(ctx) {
        const created = await cli(ctx, ["worker", "create", "self", "--json"]);
        const worker = created.json.worker.path;
        const trusted = await cli(ctx, ["trust", "status", "--json"]);
        await cli(ctx, ["trust", "allow", "--grants", JSON.stringify(trusted.json.trust.grants)]);
        const c = viewClient(join(ctx.dir, "state/piton.sock"));
        const { key, token, relay } = await piSession(c, worker);
        const deleting = agentRequest(relay, token, { type: "worker_delete", path: worker });
        const dialog = await c.dialog();
        assert.match(dialog.title, /This session runs in it/);
        await c.answer(key, dialog, "Allow once");
        // pi stops, so the agent may hear nothing; the worker goes anyway.
        await deleting.catch(() => null);
        for (let i = 0; i < 100 && existsSync(worker); i++) await sleep(100);
        assert.ok(!existsSync(worker), "deleted though the requester ended");
        c.close();
    },

    // The workflow tools record relations over the channel, from pi's process; each answer is what's stored.
    async "a session records and reads work relations"(ctx) {
        const trusted = await cli(ctx, ["trust", "status", "--json"]);
        await cli(ctx, ["trust", "allow", "--grants", JSON.stringify(trusted.json.trust.grants)]);
        const c = viewClient(join(ctx.dir, "state/piton.sock"));
        const { key, token, relay } = await piSession(c, ctx.source);
        const ask = (request) => agentRequest(relay, token, request);
        const local = join(ctx.source, ".piton/.local");
        const item = (n) => ({ id: `github:o/r#${n}`, reference: `#${n}`, title: `Item ${n}` });

        const epic = await ask({
            type: "workflow_entity_started",
            directory: join(local, "epics/10-e"),
            owner: { kind: "tracked", item: item(10) },
            shape: { kind: "epic", branches: { base: "main", umbrella: "10-e", relation: "umbrella" } },
            workflow: { kind: "epic" },
        });
        assert.equal(epic.type, "relations", JSON.stringify(epic));
        assert.equal(epic.workflow_entity.directory, "epics/10-e");
        assert.deepEqual(epic.workflow_entity.sessions, [key]);
        assert.deepEqual([epic.workflow_entity.workflow, epic.workflow_entity.revision], [{ kind: "epic" }, 1]);
        // A write over a revision the tool didn't read changes nothing.
        const stale = await ask({ type: "workflow_entity_workflow", directory: join(local, "epics/10-e"), revision: 0, workflow: {} });
        assert.deepEqual(stale.refusal, { why: "stale_state", revision: 1 });
        const written = await ask({
            type: "workflow_entity_workflow",
            directory: join(local, "epics/10-e"),
            revision: 1,
            workflow: { kind: "epic", accepted: true },
        });
        assert.deepEqual([written.workflow_entity.workflow, written.workflow_entity.revision], [{ kind: "epic", accepted: true }, 2]);
        const planned = await ask({ type: "children_planned", parent: "github:o/r#10", children: [item(11)] });
        assert.deepEqual(planned.workflow_entity.children.map((child) => child.id), ["github:o/r#11"]);
        const task = await ask({
            type: "workflow_entity_started",
            directory: join(local, "epics/10-e/tasks/11-t"),
            owner: { kind: "tracked", item: item(11) },
            shape: { kind: "task", branch: { name: "11-t", start: "10-e", target: "10-e" } },
            parent: "github:o/r#10",
            workflow: { kind: "feature" },
        });
        assert.equal(task.workflow_entity.parent.directory, "epics/10-e");
        const pull = await ask({
            type: "pull_request_recorded",
            directory: join(local, "epics/10-e/tasks/11-t"),
            repository: "o/r",
            number: 3,
            url: "https://github.com/o/r/pull/3",
            head: "11-t",
            target: "10-e",
        });
        assert.deepEqual(pull.workflow_entity.pull_requests.map((p) => p.number), [3]);
        const status = await ask({ type: "tracker_item_status", item: "github:o/r#11", status: "in_review" });
        assert.equal(status.type, "tracker_item");
        assert.deepEqual(status.tracker_item.status.value, { kind: "lifecycle", lifecycle: "in_review" });
        assert.deepEqual(status.tracker_item.status.source, { kind: "intent", session: key });
        const merged = await ask({ type: "pull_request_state", repository: "O/R", number: 3, state: "merged" });
        assert.equal(merged.pull_request.state.value, "merged");
        const read = await ask({ type: "relations", by: { kind: "directory", directory: join(local, "epics/10-e") } });
        assert.deepEqual(read.workflow_entity.children.map((child) => [child.id, child.status.value.lifecycle, child.directory]), [
            ["github:o/r#11", "in_review", "epics/10-e/tasks/11-t"],
        ]);
        const listed = await ask({ type: "workflow_entities" });
        assert.deepEqual(listed.workflow_entities.map((e) => [e.directory, e.shape.kind, e.item]), [
            ["epics/10-e", "epic", "github:o/r#10"],
            ["epics/10-e/tasks/11-t", "task", "github:o/r#11"],
        ]);
        const forgotten = await ask({
            type: "pull_request_forgotten",
            directory: join(local, "epics/10-e/tasks/11-t"),
            repository: "o/r",
            number: 3,
        });
        assert.deepEqual(forgotten.workflow_entity.pull_requests, []);

        // Refusals name why; nothing changes.
        const outside = await ask({ type: "plan_published", directory: join(ctx.source, "src"), url: "https://p" });
        assert.equal(outside.type, "refused_relation");
        assert.equal(outside.refusal.why, "outside_shared");
        const unknown = await ask({ type: "tracker_item_phase", item: "github:o/r#99", phase: "planning" });
        assert.equal(unknown.refusal.why, "unknown_tracker_item");
        const invalid = await ask({ type: "tracker_item_phase", item: "KID-5", phase: "planning" });
        assert.equal(invalid.type, "refused");
        assert.equal(invalid.why, "invalid");

        // A worker's base comes from the relations: #11 starts from the umbrella branch, which this remote doesn't have.
        const umbrella = await cli(ctx, ["worker", "create", "umbrella", "--item-id", "github:o/r#11", "--json"]);
        assert.equal(umbrella.json?.refusal?.kind, "fetch", umbrella.err);
        assert.match(umbrella.json.refusal.message, /10-e/);
        // A worker the daemon creates and deletes keeps its row in step.
        const created = await cli(ctx, ["worker", "create", "rel", "--item-id", "github:o/r#99", "--json"]);
        assert.equal(created.code, 0, created.err);
        const rows = () =>
            execFileSync("sqlite3", [join(ctx.dir, "state/piton.db"), "SELECT path, item, base FROM workers"], { encoding: "utf8" }).trim();
        assert.equal(rows(), `${created.json.worker.path}|github:o/r#99|${created.json.worker.base.branch}`);
        const deleted = await cli(ctx, ["worker", "delete", created.json.worker.path, "--json"]);
        assert.equal(deleted.code, 0, deleted.err);
        assert.equal(rows(), "");
        c.close();
    },
});
