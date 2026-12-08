# Piton: pi package

The [pi](https://pi.dev) package of [Piton](../README.md): extensions, skills, and coding agent workflows.

> [!IMPORTANT]
> This setup is built for [pi.nvim](https://github.com/alex35mil/pi.nvim). Some extensions (notably [permissions](./extensions/permissions/)) rely on the Neovim plugin for UI interactions like edit reviews. Using this package with the pi TUI will most likely require adjustments.

## Requirements

- Minimum supported Pi: **1.5.2**
- Last validated Pi: **1.5.2**

Upgrading from an older version? See the [upgrade guide](UPGRADING.md).

## Loading

Piton's daemon loads the package into every pi it launches, on pi's command line, not through pi's `packages` setting: `--extension <package>` for the extensions and skills below (this folder's `package.json` declares them), and `--extension <package>/workflows` for the workflows, only in a project that uses them (`[workflows] enabled`, on unless set to `false`). Remove the package from pi's `packages` setting, or it loads twice. The package ships with Piton; a development install sets `[pi] package` in `config.host.toml` to this folder ([daemon docs](../docs/daemon.md)). A pi started outside Piton gets none of it.

Nothing outside [`workflows/`](workflows/) imports from it (`tests/package-boundaries.test.ts`), so everything else works with the workflows off.

## Extensions

- [**context**](extensions/context/) — `/context` command for session introspection
- [**fetch**](extensions/fetch/) — `fetch` tool for retrieving URLs as markdown
- [**mcp**](extensions/mcp/) — MCP server integration
- [**permissions**](extensions/permissions/) — tool execution control with allow/deny/ask rules
- [**piton-context**](extensions/piton-context/) — Piton's one system-prompt section, `<piton>`, that features contribute short notes to (the workflows today)
- [**queue**](extensions/queue/) — hands the session's queue to piton's daemon, so the apps show each queued steer and follow-up and can edit, remove, or switch it until it's delivered
- [**review**](extensions/review/) — `review` tool: an independent read-only review of uncommitted work, a commit, a range, a branch, or files; its engine also runs the workflows' reviews
- [**rules**](extensions/rules/) — rule files injected into system prompt, starting with the package's base rules (`rules/`); turn one off with `[rules] <name> = false` in `config.toml`
- [**status**](extensions/status/) — runtime and rate-limit status entries for pi.nvim
- [**web-search**](extensions/web-search/) — `web_search` tool via Brave Search API
- [**workers**](extensions/workers/) — `create_worker`, `list_workers`, `delete_worker`: worker operations through piton's daemon, which asks the user

## Skills

- [**commit**](skills/commit/SKILL.md) — `/skill:commit` creates an authorized, focused Git commit while preserving unrelated work. The bundled skill follows the repository's commit style; Conventional Commits are the default only when no style is established.

## Project workflows

Optional, per project: `[workflows] enabled = false` in any `config.toml` (the global one for a default) leaves them out entirely, with no commands, skills, tools, or parts of Piton's system-prompt section. Workflow operations are discovered on demand through the existing permission-aware Codemode instead of declaring the full catalog in every request. See [tool discovery](workflows/references/tools.md). Reviewer subprocesses load the selected Claude Code provider only when needed, while retaining their read-only isolation.

[`workflows/`](workflows/) contains reusable workflows for Epics and Tasks:

- `/project-setup` — interactively configure the tracker, forge, branches, and policies;
- `/epic` — plan and maintain an initiative of Tasks; accepting the plan creates a queued issue per Task;
- `/task` — start or resume a Task: standalone work, or one of an Epic's queued Tasks;
- `/backlog` — future-work intake of Epics and standalone Tasks into the tracker;
- `/todo` — ready-work intake of Epics and standalone Tasks into the tracker;
- `/pr` — privately review an incoming PR. You approve a checkout only after seeing a safety score, and each fix, push, publication, and merge needs its own approval. See [incoming PR handling](workflows/references/pr/incoming.md).

Say “Report this workflow issue” to prepare a sanitized report of a Piton problem. The agent drafts it, you approve it, and it gives you a link that opens a pre-filled GitHub issue on Piton for you to submit. See [workflow reporting](workflows/README.md#report-a-workflow-problem).

A project that uses workflows has a tracker (GitHub or Linear) and a GitHub forge, each optional. The tracker object is each Epic and Task's identity, and every Deliverable ships through a merged PR. Workflow artifacts live under `.piton/.local/` and never enter Git. Runtime provider operations use Pi-registered MCP tools through the same permission extension as every other agent. Guided setup may additionally inspect Linear and provision an explicitly approved GitHub Project through credential-isolated direct APIs. See the [workflow setup and artifact guide](workflows/README.md).

## Parallel workers

Run several Tasks at once, each in its own copy-on-write copy of the repository with Pi inside Piton's sandbox on the macOS host. Workers share workflow artifacts with the source checkout through symlinks, and a sandboxed session's runtime lets them use separate `[tools.permissions.sandbox]` rules. Piton creates and deletes workers and launches Pi in them; see the [repository root](../README.md).
