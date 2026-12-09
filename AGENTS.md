# AGENTS.md

Piton: the user's setup for running pi coding agents on macOS.

## Areas

- `pi/`: the pi package (TypeScript): extensions, skills, and the Epic and Task workflows. Rules for it are in
  `.agents/rules/` and load by path. The workflows (`pi/workflows/`) are optional per project: nothing outside them
  imports from them (`pi/tests/package-boundaries.test.ts`); shared code lives in `pi/extensions/`.
- `cli/`: the Rust crate for the `piton` binary (daemon + CLI). Owns `pi --mode rpc` processes so sessions outlive their clients, creates
  and deletes worker clones, and serves the apps. pi.nvim (public) joins running sessions through `piton attach`.
- `apps/`: the Swift side (iOS, iPadOS, macOS). All code lives in Swift packages under `apps/packages/`; app targets
  (`apps/ios`, `apps/macos`) stay thin.
- `nvim/`: the Neovim plugin (Lua) over `piton worker`: the agent picker, tabs, worker deletion. Public API and
  integration hooks are in `nvim/README.md`; no globals or built-in keymaps. Snacks and pi.nvim are dependencies,
  not the user's dotfiles. `mise run nvim:test` loads every module and tests the UI boundaries in clean Neovim.

Each area's code structure (where a new module, file, or type goes, and how it's named) is a path-scoped rule in
`.agents/rules/`: `cli-structure.md`, `pi-extensions-structure.md`, `pi-workflows-structure.md`, `apps-structure.md`,
`nvim-structure.md`. Update an area's rule in the same change that reshapes its structure.

## Docs

- `docs/design.md`: problem, principles, architecture, scope, and what Piton relies on from pi.nvim. Read before
  changing architecture or protocols.
- `docs/pi-findings.md`: pi RPC behavior Piton relies on, verified against real pi. Re-verify before relying on
  anything not listed.
- `docs/development.md`: layout, tasks, sandbox, signing.
- `docs/daemon.md`: running the daemon and CLI, configuration.
- `docs/logging.md`: local logging controls, bounded files, collector setup, and sandbox log access.

## Rules

- Piton hasn't shipped: never add compatibility for earlier versions (format version bumps, aliases, messages naming
  removed keys). Change formats in place. The exception is the state database (`cli/src/state/db.rs`): its schema
  changes only through a new migration appended to `MIGRATIONS`, never by editing an existing one, so a database
  already at that version is migrated instead of silently missing the change.
- Clients hold no logic. Branches, names, and every other decision live in the piton core (`cli/`); the apps, the
  Neovim plugin, and the pi package's tools send intent and show results. Design for the native apps first; the
  Neovim plugin adapts to the core afterwards.
- Piton is a product: design for every user's setup. This machine's configuration, Git settings, and checkout state
  are one example, never the basis for a design decision. Use them only to reproduce or verify behavior.
- Run project tasks through mise from the repository root: `mise run <task>` (`pi:test`, `pi:typecheck`,
  `cli:build`, `cli:test`, `cli:lint`, `apps:build`, `apps:test`, `nvim:test`, `build`, `test`, `lint`, `format`).
  `mise tasks` lists them. Tests are grouped by what they need (`pi:test:unit`, `pi:test:sockets`, `cli:test:unit`,
  `cli:test:sockets`, `cli:test:host`, `apps:test:unit`, `apps:test:e2e`): the aggregates run what the environment
  allows and list the groups they skipped (`docs/development.md`).
- `apps:bench` (`piton-bench`) takes over the user's screen while it runs: its window stays in front and receives the
  scroll and key events it sends. Run it only for a reason you can name: a Task's before and after measurements, a
  regression it showed that needs finding or a fix that needs confirming (bisecting commits, checking a fix), or the
  user asking. Never run it just in case, to explore, or for what a unit test or a probe that doesn't take the screen
  can answer. Each run measures only the phases the reason concerns (`--phase`). Don't ask or wait for the user: say in
  one line why it runs, that it's taking the screen, and for how long, then run it (`docs/development.md`, "Measuring
  the conversation").
- `apps/Piton.xcodeproj` and `apps/*/Info.plist` are generated from `apps/project.yml` by XcodeGen. Never edit or
  commit them; Info.plist keys go in the target's `info.properties`.
- Piton must not change how pi works: the daemon runs `pi --mode rpc` as the user would and never touches pi's
  settings, agent directory, session files, or extensions, except to write a change to a protected file (pi's agent
  directory included) that the user approved as a diff, and to delete a session's file when the user confirmed deleting
  that session.
- Domain modeling: sum types matched exhaustively, no wildcard arms over domain enums (enforced by clippy lints in
  `cli/Cargo.toml`), typed errors.
- Installing or launching (`cli:install`, running an app), device-log collection (`logs:install`,
  `piton logging collect`), and `cli:test:host` are host-only. For any of them, ask for a host run up front with the
  reason, and never start it in the sandbox first. In a sandboxed worker, build and run the other test groups. Agents read the dedicated
  `~/.local/state/piton/logs/` directory, never its parent or the daemon socket.
- Host steps for the user: list them in the final message with each step's exact commands or edits, never a pointer
  to notes. For configuration, read the user's files first and say what changes on this machine, or that nothing
  does. `config.local.toml` files (a checkout's or a parent's `.piton/`, the global `~/.config/piton/`) are
  gitignored, so `rg --files` skips them: take the list from `piton config check` in each project, or search with
  `rg --files -uu`. Say which steps end live sessions (the agent's own included), keep to one daemon restart as the last step,
  and say which branch the host checkout must be on.
- When a change alters documented behavior, update the docs in the same change.
