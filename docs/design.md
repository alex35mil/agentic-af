# Piton: design

Status: draft. Decisions below were settled in discussion; open questions are listed at the end.

## Problem

A pi RPC process lives exactly as long as the client that started it: Pi 1.3.0 RPC has one client per process, the
client owns pi's stdin, and closing stdin shuts pi down (still true on 1.5.2). Today that client is pi.nvim inside Neovide, so every session
dies with the editor and is unreachable away from the laptop.

Piton separates where pi runs from who is looking at it:

- pi processes run under a daemon on the laptop and outlive any client;
- pi.nvim becomes a client that connects and disconnects without interrupting a session;
- an iOS/iPadOS app (and a macOS menu bar app) connects over Tailscale to read and steer sessions;
- the user is notified by push when an agent needs them.

Piton is personal tooling for one user on one MacBook Pro. pi.nvim is a public, provider-neutral library; Piton is one
implementation of its generic connector contract and gets no special treatment there.

## Use cases

From the phone, in priority order:

1. Get told when an agent needs attention: a run finished (it stopped its loop), it asks a question (extension
   dialog), it failed, or pi exited.
2. Read a session live, including the reply that is still streaming.
3. Steer a drifting run, answer a finished one with a follow-up, answer a dialog, abort.
4. Start a new session in a workspace, or continue a saved one.
5. Later: review what the agent changed (diffs).

From the laptop: keep working in pi.nvim exactly as today, and pick up a session that was driven from the phone.

## Principles

- **Transparent to pi.** Piton runs `pi --mode rpc` in the workspace with the environment the user's shell would give
  it. It never changes pi's settings, agent directory, session files, or extensions, except to write a change the user
  approved as a diff ("Protected files") and to delete a session's file when the user confirmed deleting that session
  ("Sessions"), and never computes pi's session folder itself. Per-folder agent directories (set through mise) keep working because Piton makes no assumption about
  them.
- **Build on pi's protocol, don't replace it.** pi.nvim gets raw pi RPC. Piton types only the fields it acts on
  (command ids and types, event types, extension UI requests); everything else passes through as JSON.
- **One live pi per session file.** pi doesn't lock session files; two processes appending to one file corrupt its
  tree. Piton enforces the rule for every pi it owns. A pi started outside Piton (a terminal) is out of scope.
- **Single writer, many readers.** The last client to send a prompt, steer, follow-up, abort, or dialog answer becomes
  the session's writer. Everyone sees everything. No locks, no take-control step.
- **Exhaustive domain types.** Session lifecycle, connection, attention, and writer state are Rust enums matched
  exhaustively.

## Architecture

```
Neovide/pi.nvim ── stdio, raw pi RPC ── piton attach ──┐
                                                     ├─ Unix socket ──────────┐
Piton.app (macOS menu bar) ────────────────────────────┘                        ├─ piton daemon ── pi --mode rpc (× N)
iPhone / iPad ─────────── WebSocket over the tailnet ─────────────────────────┘        │
                                                                                       ├─ APNs (direct)
                                                                                       ├─ Telegram (optional)
                                                                                       └─ piton-sleepd (XPC)
```

### Components

- **`piton` (Rust, one binary):** the daemon (`piton daemon`) and the CLI (`piton attach`, `piton stop`, `piton ls`,
  `piton service install|uninstall`).
- **`Piton.app` (SwiftUI, one codebase for iOS, iPadOS, macOS):** session list, session view, steering, dialogs,
  notifications. On macOS it is a menu bar app that also bundles and registers the daemon and the sleep helper.
- **`piton-sleepd`:** privileged helper with exactly two operations (prevent sleep, restore sleep). Language decided
  during implementation (Swift is simplest for XPC).

The binary's crate (`cli/`) is one module per concept. Each module's `mod.rs` is its API, and its files are private:

- `commands/`: the command line, one file per command.
- `config/`: configuration files (see "Configuration and state"). `state/`: the state database.
- `daemon/`: the running daemon: startup, the session registry, the Unix socket (`rpc`, `control`, and the apps'
  `view` connections), keep-awake, reloading the global files, the local socket's messages (`protocol`), and the
  kernel's record of sandbox refusals (`refusals`).
- `session/`: one pi process, and the conversation model the apps render (`view`).
- `launch/`: pi's environment and command line, and the sandbox (`sandbox`: the built-in policy, one launch's
  resolved rules, and applying them with the `nono` library; the only code that knows the backend).
- `apps/`: serving the native apps: the `view` protocol, the tailnet WebSocket, browsing roots, the Settings list.
- `agent/`: the bridge between a sandboxed agent and the daemon: which files are protected and their Seatbelt rules
  (`protected`), the channel's contract (`channel`: callers, tokens, requests) and its transport `agent.sock`
  (`socket`) and Rust client (`client`), the answers approval-gated requests share (`answer`), a protected write asked
  of the user (`write`), bash calls the daemon runs (`run`) and the per-command grants it matches (`command`), the block
  question (`block`, `question`), and `open` (`open`).
- `project/`: a workspace's source or worker relation, and worker clones.
- `integrations/`: the external programs piton runs (mise, fnox, tailscale) and whether each is used.
- `tracker/`: a workspace's tracker read for the creation route ("Tracker issues").
- `setup/`: `piton setup` and the launchd agent. `logging/`: Piton's own logs, the logging policy, the collector.

### Packaging

One signed `Piton.app`, distributed outside the App Store (a sandboxed app can't spawn processes or install a helper):

```
Piton.app/Contents/
  MacOS/Piton                          SwiftUI app
  MacOS/piton                          Rust daemon + CLI
  MacOS/piton-sleepd                   privileged helper
  Resources/pi/                        the pi package, with its dependencies
  Library/LaunchAgents/…piton.plist    daemon, user login agent
  Library/LaunchDaemons/…sleepd.plist
```

The pi package ships beside the binary that runs the daemon, so every install loads the package matching its daemon
("Launching pi"). Bundling it, its Node dependencies included, goes with the DMG packaging below. A development
install points `[pi] package` in `config.host.toml` at its checkout's `pi/` instead.

The app registers both through `SMAppService` and offers a "Start at login" toggle. launchd restarts a crashed
daemon. Quitting the app leaves the daemon and sessions running. `piton service install|uninstall` writes the same
LaunchAgent for development without the app. The CLI is symlinked onto `PATH`. The Node-API addon pi widens its sandbox
with is built into `piton` and written out by the daemon ("Lifts for pi's live sandbox"), so no install ships it
separately.

**Onboarding.** On first launch the Mac app asks what this Mac does: host (runs the daemon; the app connects to its
socket) or client (connects to another host over the tailnet, like the phone). The choice is kept on the Mac and can
be changed in Settings > Connection. A host's onboarding lists the steps from `piton setup check --json`, run with
the bundled binary: tools (pi, required; mise, fnox, and tailscale, optional, with their state), the global configuration, the CLI link
(`~/.local/bin/piton` to the bundled `piton`), start at login, the state database, and remote access (this host's
tailnet name and port). Each is ok, missing with its fix, or failed: `piton setup apply <step>` does the steps
Piton can (create the global folder, link the CLI, create the database), the app registers the daemon, and the rest
are instructions. A development build has no bundled binary and uses the linked CLI; its daemon comes from `piton
service install`. DMG packaging, signing, and notarization are tracked separately.

### Launching pi

For every pi it starts, Piton:

0. decides the repository's trust ("Repository trust"): a launch a person started is refused with `TrustNeeded`
   until the user decides, and pi gets `--approve` or `--no-approve` from the decision;
1. builds the environment: the user's login-shell environment captured at daemon start (launchd's environment is
   minimal), plus the workspace's environment tools (`mise env -C <workspace> --json-extended`, when mise is used),
   computed once per launch. A sandboxed launch runs them inside its own sandbox (`<piton> sandbox-exec`, under the launch's policy
   with the host's agent directory), since a sandboxed agent can edit the workspace's `mise.toml` and its `exec()`
   templates, `_.source` scripts, and includes run commands. A host launch runs them on the host. When `piton` itself
   already runs sandboxed (an agent running `piton sandbox show`), the tools run inside that sandbox: macOS doesn't
   reliably start a sandbox inside another one, and nothing inside can widen it. The kernel says which
   (`sandbox_check`), never the environment;
2. reports an untrusted or failing mise config instead of launching. In a sandboxed launch that includes a config
   that reads a secret manager while `mise env` runs (`exec(op read …)`): the manager isn't reachable from the
   sandbox;
3. decides which of the pi package's parts pi loads (`launch/package.rs`): `--extension <package>` always (the
   general extensions and skills its `package.json` declares), and `--extension <package>/workflows` when the
   workspace uses workflows (`[workflows] enabled`, on unless the nearest level sets `false`; an unreadable value
   counts as on, and the workflow rule reports it). The package is `[pi] package`, else the copy bundled beside the
   binary; a launch without one is refused, since pi would run without the permissions extension. The package
   doesn't load through pi's own `packages` setting, which Piton never writes;
4. runs pi in the workspace, in the launch's mode (below).

The environment tools are one enum (`launch/env.rs`) matched exhaustively, and a sandboxed launch's environment is a
type only the sandboxed runner builds, carrying the file each value came from (mise reports it), so a later tool
(direnv, Nix) can't skip the sandbox or the provenance check below.

**pi's environment is visible to the agent** and to every command it runs, in either mode: the login shell's, the
workspace's mise environment, provider keys. In sandboxed sessions the `[tools.permissions]` rules steer the agent but
aren't the boundary: a rule that hides `mise.local.toml` doesn't stop another command from printing the environment.
Keep secrets out of the mise environment; with the credential proxy (below), pi holds placeholders instead.

**Integrations.** mise, fnox, and tailscale are optional. `integrations/` decides each one's state once at daemon
start from `[integrations.<name>] enabled` and the login shell's PATH: unset means used when installed and off
otherwise, `false` is off, and `true` uses it and is an error when it's missing. An enabled integration that's missing
is never run: the apps' Settings show a warning on its setting, and every operation that needs it fails with a typed
error naming the setting (a launch, a worker, remote access); a worker refusal carries that message, so clients show it
as is. `Integration` is one enum matched exhaustively, so a new one (direnv, Nix) answers every decision. The apps are
served on the tailnet exactly while Tailscale is used: `[integrations.tailscale]` holds the tailnet settings, with no
second switch.

**Credential proxy (fnox, experimental).** When fnox is used and `fnox proxy rules` in the workspace finds a
`[proxy]` table, the launch's command line (either mode) is wrapped as `fnox --non-interactive proxy run
--no-sandbox -- ...` (`launch/fnox.rs`): pi's environment holds placeholders and fnox, outside the sandbox, injects
the real secrets into the requests its rules allow. Before that:

- fnox runs, and its checks run, with the daemon's base environment only: the workspace's mise environment can set
  `HOME`, `XDG_CONFIG_HOME`, or `FNOX_*`, which pick the config fnox loads. pi's environment travels past fnox as
  JSON in `PITON_LAUNCH_ENV` (`launch/handoff.rs`); `piton sandbox-exec` (or `piton launch-exec` for a host launch)
  unpacks it and starts pi with it plus every change fnox made to the base (placeholders, proxy and certificate
  variables, removed credentials). `FNOX_*` in pi's environment come only from the base.
- `fnox proxy rules` validates the config without resolving secrets; any failure other than "no `[proxy]`" refuses
  the launch with fnox's message.
- For a sandboxed launch (`prepare_sandbox`), the proxy is prepared first, and `fnox config-files` lists what fnox
  loads. The policy write-denies each listed file and each folder entry on its path, both as listed and at the real
  path (`Source::FnoxConfig`, floor), so an agent can neither edit one nor swap a folder above it, even when the global
  config links into the workspace. The launch is refused only by a policy that can read
  `~/Library/Keychains` or reopens the keychain services: fnox runs inside the sandbox too, and could read its
  provider credentials from the keychain without a prompt. Project fnox files are protected files ("Agent access").
- fnox's daemon socket is closed too (`launch::fnox::DaemonSocket`, `Source::FnoxDaemon`, floor): fnox's optional
  daemon caches resolved secrets and answers anyone running as the user, and with `--non-interactive` resolves misses
  itself, outside the sandbox; a host fnox sends resolved values to whatever listens there. fnox 1.50 doesn't print
  its socket's path, so the policy derives the folders fnox's daemon guide names from the base environment
  (`FNOX_DAEMON_SOCKET_DIR` when absolute, `$XDG_RUNTIME_DIR/fnox`, the per-user temp folder's `fnox-<uid>`, and
  `/tmp/fnox-<uid>`, which also holds the hashed fallback) and denies each entirely (read, write, connect, bind),
  existing or not, with the folders on the way fixed in place. A daemon started from a terminal with other variables
  listens elsewhere, so connecting to, creating, or writing a file named like its socket (`<hex>-fnoxd.sock`, any
  case) is denied anywhere, as one regex rule (`Target::FnoxDaemonSocket`). Checked against Seatbelt on the host: the
  regex applies to Unix-socket connects and binds, and a socket can't be hard-linked or renamed out of a closed folder
  or reached through a symlink. A `$TMPDIR` socket entry, an approved command (`all`), and a live lift don't reopen it.
- The daemon's Git on a checkout (`CheckoutGit`: a new worker's checkout, the source's fast-forward after a deletion)
  is resolved through the same `prepare_sandbox` as a launch in that checkout, so fnox's files are closed to it too,
  it's refused where launches are, and hooks never run in a sandbox that can read the keychain.
  That Git doesn't run behind the proxy: it authenticates as an agent's Git does without fnox.

fnox starts the command even when a secret can't be resolved, and refuses only the requests that need it. The
session reads fnox's startup warnings from stderr (`StartupLog`; the format of fnox 1.48, pinned by a unit test) and
shows the unresolved secrets where the user looks: a warning `notice` in the session view, kept after the loaded
conversation through rebuilds (it isn't in pi's session file); and for attached clients a `notify` warning plus a
`setStatus` entry, both in pi's `extension_ui_request` format, so pi.nvim shows them unchanged and replay carries the
status to later clients.

**Refreshing credentials** (`daemon/credentials.rs`): the proxy reads each secret once when the session starts, and
fnox's daemon, when the user turns it on, serves a value until it's cleared (8 h idle by default), so a rotated secret
needs its cache cleared and every session behind the proxy restarted. The apps' Refresh Credentials action
(`refresh_credentials`, in the command palette; no default key) does both; clients send only the intent.

- `credentials.list` names the secrets the live sessions' proxy rules use (`RuleSource::Secret`; a lease is minted
  per request, so it's never stale), each with its sessions. The user checks some, or all.
- `credentials.refresh {secrets, wait}` takes the live sessions behind the proxy whose rules use a chosen secret. When
  any is busy (working, waiting for an answer, stopping) and `wait` is false, it answers `busy` and changes nothing;
  the app asks the user, then sends it again with `wait`. Otherwise fnox's daemon is cleared first, once per distinct
  fnox (program and base environment): `fnox daemon status --json`, then `fnox daemon clear [KEYS]` only while it
  runs (fnox 1.50's `clear` fails when none runs, and starts nothing). A failed clear refuses the refresh before
  anything restarts. Sessions started from then on read the new values and aren't part of it.
- The refresh is one daemon state machine (`Refresh`: none, waiting, restarting, ended, canceled), changed only by
  its transition function. It restarts the sessions together once every one of them is idle at the same moment
  (checked on every session-list change); a session that ends drops out. One refresh runs at a time; a waiting one is
  canceled with `credentials.cancel` (what was cleared stays cleared). `daemon.state` carries it as
  `credential_refresh`, so every client shows the wait and can cancel it, and the last outcome stays until the next
  refresh.
- A restart stops pi with `StopReason::Restart`; its end moves the live session straight to resuming on its file
  (`Event::PiRestarting`, so a client reconnecting meanwhile finds it starting, never stopped) and runs the launch,
  so the conversation and MCP servers pi starts come back behind a new proxy. A session not live again within 2
  minutes, or whose launch fails, is listed as failed. While it stops, a prompt sent through the daemon (`session.send`,
  or `prompt`, `steer`, `follow_up`, `bash` from an attached client) is refused with "restarting for new
  credentials" instead of reaching a pi that's stopping. Attached clients end with `EndReason::Restart`, which
  `piton attach` maps to exit 1, so pi.nvim reconnects and joins the resumed session. A turn pi or an extension
  starts on its own between the all-idle check and the stop is lost: it doesn't pass through the daemon.

Sessions started from nvim and from the phone get identical environments, and each worker clone gets its own mise
environment (today a `:tcd` worker inherits the Neovide launch folder's environment).

**One-off runs** (`launch/oneoff.rs`): a command the daemon starts in a workspace's launch and waits on, with no
session, starts exactly as a session's pi does (`launch::process`: the sandbox helper, the handoff, fnox's wrapping),
with the same environment, credential proxy, and policy, under the trust the user decided (never a new question). A
filtered network gets a gate of its own that decides as a session's does before it would ask (named-host entries,
pi's own hosts, generic entries) and refuses, with a log line, what a session would ask about. Behind fnox it routes
through fnox's proxy, which the helper reports over `agent.sock` with a one-time run token: a launch token names a
session or a run (`agent::channel::Launch`).

**Model runs** (`pi/`): Piton's own uses of a model (a session's title, `pi/title.rs`) take the model from `[models]`
of the workspace's chain, unset meaning pi's default. `pi/providers.mjs` resolves the pattern with pi's own SDK, in
the one-off launch (it runs the user's extension code): it loads the user's extensions as pi would in the workspace,
with no session (no `session_start`, no MCP connection), reads which extension registered each provider, and resolves
the pattern with pi's resolver. The run then loads only that extension (`pi --print --no-session --no-tools
--no-extensions -e <file> --no-skills --no-context-files --no-prompt-templates --no-themes`), prompt on stdin so pi
never expands `@file` in it. Loading every extension takes seconds, so lookups are cached per pi installation,
checkout, trust decision, and pattern until pi's settings, `models.json`, packages, or extensions, or the project's
`.pi/settings.json` or `.pi/extensions/`, change.

**Tracker issues** (`tracker/`): the creation route offers a workspace's open tracker items that no worker of the
project is for yet (the items of its `workers` rows), read by the daemon over HTTPS (`reqwest`), fresh on each request.
Nothing is read when the workspace doesn't use workflows or has no `[tracker]`; the reply says which, so the apps show
the tracker step only when there is one. Open means not the configured Done or Canceled Status and not closed (on
Linear, no `completed` or `canceled` state type, which also leaves out Duplicate). Items carry their Status (its name
and the lifecycle value it maps to, when it maps to one; unset for a GitHub Project item without one), Priority, kind
(Epic, Task with its parent, or unclassified), and creation time. On GitHub, a sub-issue is a Task of its parent when
no Epic Kind label is configured or the parent carries it; otherwise an issue is an Epic when it carries the Epic
label and a standalone Task when it doesn't, and unclassified when no Epic label is configured. On Linear, a Project is
an Epic and an issue is a Task of its Project, or standalone.

Each request is one round trip whose pages the tracker's server filters, sorts, and limits; nothing is read in full.
The apps show two lists as tabs and ask for each when its tab opens, 10 items each: by Priority (unset last), then the
tracker's manual order, and most recently created. A search takes a reference (`#12`, `ENG-12`: the item alone) or text,
20 at most.

- **GitHub:** by Priority is one Project items page per configured Priority value and one for none, each in Project
  position, requested in parallel (faster than one query aliasing them all); recent is the issue search (`project:<owner>/<number> sort:created-desc`)
  with each issue's board Status (open issues Done or Canceled on the board are dropped here, and another page read
  only if that leaves the list short); search is the Project items filter with the text. GitHub can't exclude given
  issues from a search, so each page asks for as many more as the repository has worker items and drops them.
- **Linear:** one query returns Projects and issues together, filtered (team, open states, worker items with
  `id: {nin}`) and sorted (`priority` then manual order, or `createdAt`) by the server; the daemon merges the two
  pages, Projects first within a Priority. Search is Projects by name and `searchIssues`, also in one query.

The daemon logs each request's steps and their times (configuration, workers, credential, tracker).

The credential is the one a session in the workspace would send, read under the user's trust decision (never a new
question): the variable the tracker's MCP registration authorizes with (`Authorization: Bearer ${VAR}`, from all MCP
files when pi trusts the project, the global ones otherwise). Behind fnox, when a `[[proxy.rules]]` secret rule for the
tracker's API host (`api.github.com`, `api.linear.app`) fills that variable, `fnox get <secret>` resolves it, run as
the launch runs fnox; a variable fnox fills only for other hosts or from a lease holds a placeholder, which is an error
naming the missing rule. Otherwise the variable comes from the environment a sandboxed session gets there (prepared only
then: fnox's rules are read first). The value lives only for the request: never cached, stored, logged, or in an error
or reply. With fnox, each request pays fnox's own read of the secret (about 2 s from 1Password; fnox's daemon caches it
if the user enables it).

### Launch mode: sandbox or host

The mode is chosen per launch, not per workspace. Seatbelt, through the `nono` library, is the only sandbox.

- **Sandbox (default):** `<piton> sandbox-exec -- pi --mode rpc [...]`, with Piton's environment passed through.
  `<piton>` is the daemon's own executable (in Piton.app, the bundled one). The daemon resolves the launch's policy
  ("Agent access") from Piton's built-in policy and the configuration chain's `[sandbox]` tables, and passes it in
  the environment; the helper applies it to itself, removes it from the environment, and becomes pi. The daemon is
  never sandboxed. See "Workers" for what "source" means.
- **Host:** `pi --mode rpc [...]` directly. Only chosen explicitly: `piton start --host`, or the host toggle in the app.
- A session's mode is recorded with it, and resuming it ("Sessions") launches in that mode; a pi session file with no
  record resumes in sandbox mode from the apps, and in the mode of the session it was switched from when pi.nvim moves
  to it. `piton attach` (pi.nvim) launches nothing: it joins a session in whatever mode it runs in.
- No workspace file decides the mode, so an agent can't change how its own pi is launched.

### Workers

A worker is an APFS copy-on-write clone of a source checkout, `<parent>/<repo>.workers/<name>` next to
`<parent>/<repo>`, with `.piton/.local` linked to the source's.

- **Layout:** each source's workers share one folder beside it, `<repo>.workers`, so a folder of repositories gains
  one entry per repository that has workers, and none for one without. The name is fixed, not configurable. The
  daemon creates the folder with the first worker and removes it with the last (a folder holding only Finder's
  `.DS_Store` counts as empty; anything else keeps it).
  - **Why next to the source:** a worker stays inside the source's parent folders, so whatever looks for its
    configuration in every parent folder (mise, fnox, pi's `AGENTS.md` and `CLAUDE.md`, Piton's levels) behaves in a
    worker exactly as in its source. A worker of `~/Projects/work/acme/app` lives at
    `~/Projects/work/acme/app.workers/fix-x` and still gets `~/Projects/work/acme/`'s mise environment and fnox
    secrets. A data folder elsewhere (`~/.local/share/...`) would lose them.
  - **Why not inside the source:** the source's Git status, editors, searches, cleanup commands (`git clean -dfx`),
    and sandbox would all reach its workers, and each worker would copy the others.
  - **Refused:** a `<repo>.workers` that isn't a plain folder (`bad_workers_dir`: a file, a symbolic link, or a Git
    checkout of its own) refuses creation before anything changes. Piton never follows a link there or nests a
    worker inside another repository.
- **Relation:** a workspace is a worker when its local git config has `agent.source` and the folder layout matches;
  otherwise it's a source. A claim without the layout is refused, so a stray config value can't point a sandbox
  elsewhere. A repository whose own name ends in `.workers` stays a source.
- **Source-only settings:** `.piton/` (sandbox grants, permissions, workflows, the shared artifacts folder) is read
  from the source, never from the worker, so an agent can't widen its own sandbox or change what new workers copy by
  editing its clone. An agent running in the source checkout itself is held back by the protected-file rules (see
  "Configuration and state"). A workspace inside a checkout (pi started in a subfolder) belongs to that checkout: its
  settings come from the checkout's source, and deleting a worker stops the sessions in its subfolders too.
- **`[workers] skip`** in `.piton/config.toml` lists paths not copied into new workers, such as editor indexes that
  break tooling in a clone (`apps/.build/index-build` here). It only removes things from the copy.
- **Names** (`project/name.rs`): one rule for every worker's folder, whatever names it (a client, an agent, the
  creation route): `deunicode` transliteration, ASCII letters lowercased, digits kept, every other run one `-`, cut at
  a word boundary to 48 characters; nothing left refuses (`invalid_name`). The creation route derives a name from a
  session's title, or from a tracker item's reference and title (`#208 Sessions: one creation route` →
  `208-sessions-one-creation-route`), and takes the first free of `<name>`, `<name>-2`, … in `<repo>.workers`; a name
  given explicitly that's taken is refused (`exists`).
- **`piton worker create <name> [--source <checkout>] [--label] [--item-id <id>] [--approve-protected-files <sha>]`:**
  clones the source's working tree as it is, whatever branch it's on and whatever it has uncommitted, so creating a
  worker never waits on the source and never changes it (no fetch, stash, or fast-forward there). It clones everything
  except the skip list, `.piton/.local`, and Git's state for an operation in progress there (`rebase-merge`,
  `rebase-apply`, `sequencer`, `MERGE_HEAD`, `CHERRY_PICK_HEAD`, `REVERT_HEAD`, the linked `worktrees`, and
  `index.lock`), one `clonefile(2)` per entry; links `.piton/.local`; and sets `agent.source` and `agent.label` in its
  Git config. The stable ID of the work item the worker is for (a tracker issue or Project, an incoming pull request)
  and its base branch (see "A worker's base" below) are its `workers` row in the state database, written once the
  worker exists and removed when it's deleted. Then it brings the clone to
  that branch (see "Updating a checkout" below): fetch, check out the base at the remote's commit with its upstream
  set, delete every other local branch (the source's branches stay in the source; in the worker they'd count as
  unpushed work), and `git clean -fd`. Ignored files, such as build caches, stay. The created worker's `base` says
  which branch and why (`work` with the record it came from, or `default` with the reason), and `piton worker create`
  prints it on stderr. The only refusals left are a source with no known default branch when one is needed
  (`unknown_default`), a fetch that fails or a remote with no such branch (`fetch`), protected files the user
  declines, and Git failures; any of them removes the clone. When mise trusts the
  source's own config, Piton trusts the worker's too (`mise trust <worker>`): its config files are the source's,
  cloned, so this grants nothing the user hasn't. An untrusted source gives an untrusted worker, and a launch there
  reports it (see "Launching pi"). It writes no pi.nvim
  descriptor: pi.nvim's global spec attaches through Piton, and a workspace descriptor would override that and bypass
  Piton (no phone access, no keep-awake). The worker's sandbox comes from Piton at launch (see "Launch mode").
- **`piton worker ls`:** the source's workers with their live sessions: the folders in `<repo>.workers` that resolve
  to it.
- **`piton worker info [<path>]`:** the worker containing a path (the worker itself or a folder inside it), or
  `not_a_worker`. Read by the CLI itself with the daemon's own resolver and the worker's row from the state database,
  opened read-only, so it works without the daemon. The Neovim plugin asks it instead of checking the layout itself.
- **A worker's item and base** come from its `workers` row. A worker with no row (one made before the daemon kept
  them) has no item, and the default branch as its base (`unrecorded`).
- **A worker's base** is the branch its work starts from and ships into. Piton's core decides it; clients send only the
  work item (`--item-id`), never a branch. The core looks the item up in the source's work relations (see
  "Relations"; `State::work_base`), the way the Task's PR finds its target:
  - a started Task: its branch's `start`;
  - an Epic or a parent Task: its umbrella branch, else its base;
  - a planned Task not started yet (a parent's planned child, from `children_planned`): the parent's child base, its
    umbrella branch when its relation is `umbrella`, else its base (`childBase` in
    `pi/workflows/extensions/__lib/parent.ts`); none while an `umbrella` relation's branch isn't recorded;
  - anything else (no item, an item no relation names, an incoming PR): the remote's default branch.

  The pi package's Task issue processing records a parent's planned children whenever it completes, so a parent fills
  them in on its next resume.
- **`piton worker delete <path> [--force] [--approve-protected-files <sha> | --skip-source-update]`:** refuses with
  the uncommitted changes and unpushed commits unless forced, and plans the update of the worker's base branch in the
  source, both before changing anything; then stops the worker's sessions, drops mise's trust in the folder, unlinks
  `.piton/.local`, deletes the folder, and brings the base up to the remote's commit, since a shipped worker's changes
  are there now. Whatever the source has checked out:
  - on the base, clean and behind: fast-forward in the sandbox, with the protected-files question below;
  - on another branch, with the base behind the remote: its ref moves forward (`update-ref`, compare-and-swap, on the
    host with hooks off); no file changes, so nothing is asked;
  - without the base: it's created at the remote's commit, tracking `origin/<base>`;
  - on the base with uncommitted changes, a base with commits the remote lacks, a base checked out in another
    worktree, or a fetch that fails: left as it is, with a warning;
  - a base the remote no longer has (it shipped and was deleted): nothing to update, logged.
- **Updating a checkout.** Two checkouts are updated: a new worker, checked out at the remote's commit of its base,
  and the source's base branch after a deletion. A sandboxed agent may have worked in either (the worker is a clone of
  the source's working tree, hooks and all), so what Git runs there (hooks, `core.fsmonitor`, and the files they read,
  including ones Git ignores, like husky's `.husky/_/`) may be the agent's. The daemon fetches, checks out, cleans,
  and fast-forwards inside the sandbox a launch in that checkout gets (`CheckoutGit`), with every hook on: the user's
  hooks keep running, contained, and no Git that could run them runs on the host. The fetch authenticates the way the
  agent's Git does (SSH through the SSH agent with `~/.ssh/config` and `known_hosts` readable, as the `standard`
  profile grants; HTTPS with the keychain readable, a `"read"` entry in `[sandbox.filesystem]`); when it can't,
  creation is refused naming that (`fetch`). The target is the commit `git ls-remote` reports, never a
  remote-tracking ref an agent could have rewritten. Read-only Git commands and index bookkeeping run on the host
  with hooks and fsmonitor off.
  - An update that changes protected files needs the user, since the sandbox can't write them. For a new worker those
    are its `.pi/` and fnox files that differ from the target on disk or in the index, or are untracked: the worker
    would get files the user didn't run in the source, and pi loads them there. For the source they're its `.piton/`,
    `.pi/`, and fnox files a fast-forward of the checked-out base changes (moving or creating a branch that isn't
    checked out changes no file). The daemon refuses with `protected_files_update` before changing
    anything (a new worker is removed): `into` names the checkout (`{kind: "new_worker", source, worker}` or
    `{kind: "source", checkout}`), with `upstream`, the `target` commit, and the `files`. The client asks and retries
    with `--approve-protected-files <target>`; deletion can instead `--skip-source-update`. An approval of a commit the
    remote has since moved past asks again.
  - Approved, the daemon writes exactly the approved files itself: each path's blob from the target commit (by hash,
    with its mode), or its removal, through the no-follow writer protected writes use, staged with `git update-index`.
    Then the checkout or merge runs in the sandbox with every rule in place, finding those paths done. Nothing is
    lifted, so a hook can't write any other protected file (`.piton/config.local.toml`, which no diff shows). A
    symlink or submodule among them refuses (change it by hand); a source merge that fails puts the paths back from
    `HEAD`.
  - The user's settings can answer before anyone is asked: `protected_files_update` in `[workers.permissions]` of the
    source checkout's chain. `"allow"` writes the protected files without asking, through the same approval path;
    `"deny"` refuses creation (`update_denied`) and, on deletion, deletes the worker and leaves the source as it is,
    with a warning; `"ask"` or no setting asks. The nearest level that sets it wins; a repository's committed
    `"allow"` counts only once the user trusts the repository.
  - An incoming-PR review that the pi package's `/pr` tools left untouched isn't an uncommitted change. Piton reads
    `.piton/.local/pull-requests/<number>/checkout.json`, which pi writes, and checks four fields: `phase`,
    `location.root`, and `workspace.{headSha, indexTree, diskCommit}`.
  - The review is untouched when all of these hold: the phase is `contributorReview` or `fixes`, the record's root is
    this worker, HEAD is detached at `headSha`, the index tree is `indexTree`, and the files on disk equal
    `diskCommit` with nothing untracked.
  - Any edit, untracked file, or staging change is still a leftover. Unpushed commits are reported as usual.
  - A review in `rebasing`, `rebased`, `committingFixes`, or `committedFixes` is always a leftover. The tools keep
    HEAD detached, so an unpublished fix commit, rebase result, or rebase in progress is on no branch, and Git
    status can be clean.
- **`piton tools`:** prints the registry of tools a repository can configure for itself, as JSON. The registry
  (`project/tools.rs`) covers environment managers (mise, direnv, Nix, devbox), agents (`AGENTS.md`, `.agents/`,
  `.pi/`, `.piton/`), and editors (Neovim, VS Code, Zed, JetBrains). Each entry lists the repository files the tool
  reads, as case-insensitive Git pathspecs that match at any depth. Incoming-PR review keeps those files at a
  trusted revision on disk.
- **`--json`:** every `piton worker` command prints its response, the daemon's (`info` builds the same shape itself);
  refusals are typed (`kind`: `exists`,
  `bad_workers_dir`, `unknown_default`, `invalid_name`, `not_a_repository`, `not_a_worker`, `leftovers`,
  `outside_project`, `invalid_configuration`, `fetch`, `protected_files_update`, `update_denied`,
  `integration_unavailable`, `failed`) with what a caller needs to explain or answer them, and exit 4.
- **One at a time per source.** A create or delete holds its source checkout's lock (`daemon/workers.rs`) from its
  first check to its last change, whoever asked (the CLI, nvim, a session), so two operations never race on one
  source. Listing doesn't take it. The control socket and a session's channel call the same operations.
- **From a session.** An agent asks through the pi package's `create_worker`, `list_workers`, and `delete_worker`
  tools, one per operation, which send `worker_create`, `worker_list`, and `worker_delete` on the channel ("The channel
  to the daemon"). The daemon decides, never pi: `[workers.permissions] create_by_agent` and `delete_by_agent`
  (`"ask"`, `"allow"`, or `"deny"`; unset asks; a repository's committed `"allow"` only once trusted) answer first,
  and on `"ask"` the session asks the user (`agent/workers.rs`): once, for this session, always in this project
  (`.piton/config.local.toml`) or everywhere (the global `config.toml`), which saves `"allow"`, or deny. The
  permissions extension leaves these tools to the daemon, so nothing is configured in two places or asked twice.
  - The source is the session's own (its workspace's source); a delete of a checkout that isn't one of that
    source's workers is refused (`not_a_worker`, `outside_project`).
  - Follow-up questions come after the first answer and before anything changes: protected files (as the CLI's
    `protected_files_update`, answered in the question: the new worker's on create, the source's update on delete),
    and, on delete, uncommitted or unpushed work, which offers "Delete anyway" every time, whatever the settings say.
  - The questions wait their turn in the session's questions ("Questions" under "The channel to the daemon"); an
    operation the user allowed for this session while its question waited is answered without showing it.
  - Only the wait for the first answer is tied to the agent's connection: closing it withdraws the question. Once
    approved, the operation runs as its own task to the end, so a session may delete the worker it runs in (the
    question says so); its pi stops, and the worker is still deleted.
  - The creation route's worker step ("Sessions") is the same operation; creating a worker keeps one interface for
    every caller.

The editor keeps its UI (tabs, picker, dialogs) and calls `piton worker` for the rest.

### pi version

Piton targets pi 1.5.2. pi is pinned in the user's global mise config and bumped centrally across tools, so this
repository doesn't pin pi itself (Piton launches whatever `pi` the workspace's environment resolves); the pi package's
minimum is in `pi/README.md`. The RPC protocol docs (`rpc-commands.md`, `json.md`, `rpc-extension-ui.md`) are
identical on 1.3.0, 1.5.0, 1.5.2, and `main` (checked 2026-11-07, 1.5.2 on 2026-11-11). Differences between
versions that shaped Piton:

- **Stopping pi.** On 1.3.0, a signal that arrives while pi is shutting down after stdin EOF cuts its cleanup short
  (for example a pending OAuth token save). So Piton stops a pi by closing its stdin only, waiting the grace period, and
  only then sending SIGTERM, and SIGKILL after a further short wait. The default grace is longer than pi.nvim's 5 s
  (proposed 15 s) because pi waits for pending work. This sequence is also correct on newer pi, where SIGTERM starts an
  orderly shutdown too.
- **Unrequested exits.** Newer pi exits at once when an extension calls `ctx.shutdown()` while idle (1.3.0 waits for
  the next command). Either way Piton must treat an exit it didn't request with code 0 as "pi ended" (connections exit
  3), not as a crash, in status and notifications.
- **Session writes.** 1.5.0 fixed failed session writes leaving entries in memory that never reached disk. On 1.3.0 a
  failed write can still make the live pi and its file disagree; Piton doesn't depend on the file matching the live pi
  except when resuming after a daemon restart.
- **Prompts sent together.** From 1.5, pi drops a `prompt` that arrives while the previous one is still being
  prepared, after answering it `"started"` (docs/pi-findings.md, "Queued prompts"). So the session task writes one
  `prompt` at a time, from every source (rpc clients, the apps, `start --prompt`), and holds the next until pi
  answered the previous one. Held prompts reach pi even if their client left.

### Workspace roots

Piton's config lists workspace roots (`roots`; `cli/src/apps/workspaces.rs`). There are none by default: until the owner
lists some, `workspaces.tree` and every project request from a `view` client (`session.create`, `project.sessions`,
`project.workers`, `tracker.*`) refuse with "no workspace roots configured",
and the apps say so. A root is a tree of grouping folders with repositories at varying depth, e.g. `~/Projects/personal/apps/app` and its worker `~/Projects/personal/apps/app.workers/fix-login`
beside it. A **workspace** is a folder under a root that
contains `.git`; Piton doesn't descend into a workspace, so subfolders of a repository aren't shown. Hidden folders are
skipped.

- `workspaces.tree` returns every project under the roots as `{roots, truncated}`: each node is either
  `{kind: "group", name, path, children}` (a folder without `.git` that holds projects somewhere below it; one that
  holds none is left out) or `{kind: "workspace", name, path}`. Groups first, then projects, by name. The walk reads
  at most 20,000 folders and doesn't follow symlinks; `truncated` says it stopped early (a root as wide as `~`), with
  what it found by then listed. The apps search and browse this one tree, so a project is found by name wherever it
  is. Every project request checks its path against the roots (canonicalized first, so `..` can't climb out).
- A repository's workers are in its `<repo>.workers` folder, which has no `.git`, so it's a group next to the
  repository, holding them.
- The roots are the boundary for the apps: there are no typed paths. A user who wants more sets a wider root (`~`).
  `session.create` from a `view` client rejects a path that isn't a git checkout under a root.
- `piton attach` and `piton start` are not limited by roots: they run locally, in a workspace you chose yourself.
  Neither is a resume that `piton attach` starts ("Attaching from pi.nvim").

### Projects

Where sessions start, for the apps' new-session flow (`daemon/projects.rs`):

- `project.open {project}` → a project chosen for a new session: `{state: "trust_needed", needed}` when the user
  hasn't decided its repository's trust (asked before any prompt), else `{state: "ready", project: {path, name,
  workflows, tracker}}`. `workflows` is `off`, `not_set_up` (on, but the source checkout has no `.piton/`: a
  candidate for project setup), or `ready`; `tracker` is `available` when there's a tracker or a GitHub forge.
  Computed under the trust the user gave. Where the flow goes next is its trigger's, never the project's.
- `workspaces.tree` lists grouping folders and projects only: workers and the `<repo>.workers` folders that hold
  them are left out.
- `tracker.issues` and `tracker.search` merge the tracker's items and the `[forge]`'s incoming pull requests (open
  ones not authored by the user, read with the forge role's own credential, newest first on Recent and in searches),
  each role read on its own: one that fails is a `problem` next to the other's items. Each item carries its `prompt`,
  the one rule for every client (`tracker::prompt_for`): `/epic <ref> <title> `, `/task <ref> <title> `,
  `/pr <ref> <title> `, or `<ref> <title> ` for an unclassified issue (no Epic Kind label), which the agent classifies
  (the workflow context tells it to). An item on the configured GitHub Project board (an issue, or a pull request
  added to it) carries `board_url`, its pane on the board, read in the same request (the board item's `databaseId`),
  so the apps show it without another request.

- `projects.list` → `{favorites, recent}`: the host file's `favorites`, in order, and the 10 projects sessions were
  most recently created in (the state database's `projects`, updated by `session.create`). Each is `{path, name,
  state}`, `state` `available` or `unavailable` with its `reason` (missing, not a checkout, outside the roots).
- `project.favorite {project, favorite}` → `{favorites, recent}` after the change: adds the project to the host file's
  `favorites` (last, written from the home folder as `~/…`) or removes every entry that expands to it. The project is
  checked against the roots; adding it twice or removing one that isn't listed changes nothing. The apps offer it as
  Add to Favorites and Remove from Favorites in a project row's ⌘K.
- `project.workers {project}` → `{workers}`: the project's workers (`name`, `path`, `label`, `item_id?`, `base`), the
  listing `piton worker ls` uses, for the prompt's choice of where it runs.
- `project.sessions {project, before?, limit?}` → `{sessions, has_more}`: the project's history, newest first, 20 a
  page: its `stopped` sessions (`{kind: "session", key, title?, checkout, updated_at}`), its archived ones (`{kind:
  "archived", key, title?, worker, updated_at}`: their worker was deleted), and pi's session files in its checkouts (the
  source and each existing worker) that no record has and no live pi holds (`{kind: "file", file, title?, checkout,
  updated_at}`). The next page asks for those older than the last page's oldest `updated_at` (`before`, Unix ms), so a
  session that stops meanwhile doesn't shift it. `session.resume {project, file}` resumes such a file, and
  `session.delete {project, file}` deletes it.
- pi's files (`pi/sessions.rs`, read-only): a workspace's folder is `PI_CODING_AGENT_SESSION_DIR`, else pi's
  `sessionDir` setting (the project's `.pi/settings.json` when pi trusts the project, then the agent directory's
  `settings.json`), else `<agent dir>/sessions/--<path>--/` (the path without its leading `/`, with `/`, `\`, `:` as
  `-`), as pi 1.5 computes it. A shared folder (a custom one) holds other workspaces' files: they're filtered by the
  header's `cwd`. A file's title is its latest `session_info` name, else its first user message's first line; a file
  with no user message is an empty pi's and isn't listed. Only the files a page can show are read.

### Sessions

A Piton session is piton's own: it exists before pi does and after pi stops (`session/record.rs`,
`session/lifecycle.rs`, `daemon/route.rs`).

- **The record:** piton's session `key` (the identity everywhere: the list, watch, send, stop), the project (its
  source checkout), the mode, the title, the tracker item it was created for, its placement, when it was created
  and last changed, and its conversation's newest message's time (`message_at`, from its live pi's view, so it outlives
  a restart). Saved in the state database (`sessions`). Keys are never reused: the daemon starts above the
  largest saved one. A project has any number of sessions, in its source checkout and in each of its workers, at once.
  A session exists from its submit on: until then its prompt is a draft (below).
- **The placement** says where the session runs, and so which states it can have, as one sum type changed only by
  `Placement::next(event)`, each result saved before anything else happens:
  - `source {lifecycle}`: the project's source checkout. It's never deleted, so these sessions are never archived.
  - `worker {pending {status}}`: "new worker" was chosen and it isn't created yet; only a first run's states up to
    the worker step (`creating` at `title` or `worker`, `failed` there).
  - `worker {active {name, lifecycle}}`: the worker `<repo>.workers/<name>` exists; any state.
  - `worker {archived {name, file}}`: the worker was deleted; pi's file is kept, not resumable (restoring is #493).

  The `lifecycle` is `creating {run, step}`; `live {file}`; `failed {run, step, error}`; `stopped {file}`. `run` is
  `first {file?}` (it ends by sending the session's draft as the first prompt; `file` once pi saved one) or
  `resume {file}`. pi's file lives in the states that have one, so `stopped` always means resumable. An event a state
  doesn't take is a typed `WrongState` refusal.
- **Drafts** are the unsent text and images of every prompt box, each its own record (`session/draft.rs`,
  `daemon/drafts.rs`, the state database's `drafts`): `{key, text, images, target, updated_at}`, `target` a new session (`{kind: "new_session",
  project, checkout: source | new_worker | worker {name}, mode, item?, choice?}`, `choice` the model and thinking
  level it launches with, see "Models") or a session (`{kind: "session", session}`:
  a live session's composer, a failed first run's prompt). `draft.save {draft, target, text, at}` creates one (the
  key is the client's id for its prompt box, so saves racing the first never make two), saves its text, or, empty,
  deletes it; a save typed (`at`) before the kept one loses, and the reply carries the kept draft. A draft exists only
  while it has text (at most 256 KiB, `DraftTooLarge`) or images. `draft.retarget` changes a new session's choices,
  checked as a new one is. New-session drafts are in the session list's `drafts`; a session's in its entry's `draft`.
  A message sent from a session's box ends its draft; a session's draft goes with it.
- **Images** (`session/attachments.rs`): a draft's `images` are `[{id, mime_type, size}]` in order, each a file in
  the state folder's `attachments/<draft key>/<id>` (owner-only). `draft.attach {draft, image, target, mime_type,
  data, at}` adds one (base64; PNG, JPEG, GIF, or WebP, what pi takes; at most 20 MB and 10 per draft, refused typed
  otherwise) under `image`, the client's id for it (1 to 64 letters, digits, `-`, `_`), creating the draft when it has
  none; sent again with an id the draft lists, it adds nothing and replies with the draft. `draft.detach` removes one;
  an image or a draft already gone is done (the draft as kept, or none), so a removal sent again settles too.
  `draft.image` returns one's data. Text saves leave them alone. They go to pi in its
  `images` field with the message: a live session's when `session.send` names the box's `draft`, a new session's
  first prompt (and every retry of it) from its draft. They're deleted with their draft (sent, emptied, deleted, its
  session gone), and at start the daemon deletes the files no kept draft lists. A first prompt of images only gets the
  title "Images": the title model takes text.
- **Creating** (`session.create`) takes a saved new-session draft (`{draft}`: the apps' submit) or a target and the
  first prompt (`{target, text, title?}`: `piton start`, and later #427's agents). It checks the project (roots for
  the apps, a checkout, trust: `trust_needed` creates nothing), saves the record at its first step, and the draft
  becomes the session's: its prompt until it's sent. The title is the request's, else the item's. The draft's
  `choice` goes with the first run (`Run::First`, or a pending worker until it's created) to its launch.
- **Models** (`pi/models.rs`): a first run's `choice` (`{model?: {provider, id}, thinking?}`, each left out for pi's
  default) launches pi with `--model provider/id` and `--thinking level`, also on the file a failed first run's pi
  saved (pi takes `--model` over the file's own); a stopped session's resume passes neither and keeps its file's. A
  failed first run changes it with `session.choose`, so a model that's gone can be replaced before the retry. A live
  session changes its pi's with `session.set_model` and `session.set_thinking` (pi's `set_model` and
  `set_thinking_level`, which record the change in the session's file and never in pi's settings) from its next turn.
  `models.list` lists what a session can use: a live session's from its pi (`get_available_models`); otherwise
  `models.mjs` loads the project's extensions through pi's SDK where its sessions run (as the provider lookup does)
  and answers pi's available models (providers with credentials, extension providers included) and the model and
  level pi would start with. That answer is cached per pi installation, checkout, mode, trust, and launch
  environment, until a file that can change it changes: pi's settings, packages, extensions, `models.json`, the
  project's `.pi/` settings and extensions, and `auth.json` (its modification time; the daemon never reads it). A new
  worker's models are its project's. Each model carries the levels it supports, as pi's `getSupportedThinkingLevels`
  decides them.
- **The steps** run in order, each reported in the session list as it runs: `title` (skipped when the
  session has one; else made from the draft, `pi::title`), `worker` (only for a pending worker: `create_worker` named
  `Naming::Item` from the item, else `Naming::Title`, with the item as the worker's `item_id`; the placement becomes
  `active`), `launch` (pi in the checkout, named with the title through `--name`, so naming can't half-fail apart from
  the launch; done once pi names its session file, which the state keeps), `prompt` (the draft through the session's
  prompt queue; pi's answer decides it). Then `live`, and the draft is gone.
- **Failing:** a step that fails or times out (worker 5 min, launch 60 s, prompt 30 s; the title has its own 30 s)
  leaves the session `failed` at that step with a typed error (`title`, `worker` with the worker refusal, `trust_needed`,
  `launch`, `prompt`, `timed_out`, `interrupted`, `file_in_use`) and the message, keeping a first run's prompt (its
  draft) to edit; clearing it clears only the text. `session.retry` runs again from that step, with the answers the failure asks for
  (`approve`: the commit whose protected files a new worker may write). A failed `prompt` whose pi has since ended retries
  from `launch`, on pi's file when pi saved one.
- **pi ends** (a stop, an exit, a crash): `live` becomes `stopped`. A run still going fails at `launch`.
- **The daemon shuts down:** its pis end, but each record keeps its state. At the next start, a `live` session resumes
  on its own (a resume run on its pi file; a failure shows as a failed resume), and a `creating` one is `failed`
  (`interrupted`) at its step, so a retry continues it. So a restart brings back what was running, and what was
  stopped stays stopped. At a macOS restart or logout every process is signalled, pi often a moment before the
  daemon, so a pi that exits by itself counts as ending with the daemon when the shutdown begins within 10 s of it
  (`EndedWithDaemon` takes it from `stopped` back to `live`, unless it was resumed meanwhile), or after the shutdown
  began. A stop a client asked for is never kept this way.
- **Stopped isn't dead:** listed under its project, and `session.resume` runs `launch` again on its pi file, in its
  mode, keeping its key and title. A resume whose file another session's pi holds (pi switched to it there) is refused
  (`file_in_use`), so two pis never write one file.
- **A worker is deleted** (through Piton, by any client; or found missing at daemon start, before the restart
  resumes, or by a resume's launch): its pis and steps end first, then each of its sessions takes `checkout_deleted`.
  One with a conversation (stopped, live, resuming, or a first run pi saved) is `archived`; one without (a first run
  pi never saved) is removed. A pending worker isn't created yet and is untouched. A source session can't
  take the event. With "delete all worker sessions", every one is deleted instead, with its file
  (`archive_worker_sessions`, `daemon/route.rs`).
- **Discarding** (`session.discard`): a failed first run is removed (a first run pi saved stops on its file
  instead). A failed resume goes back to `stopped`. A worker it created stays: deleting it is the worker's deletion.
- **Deleting** (`session.delete {session}`) removes a session for good: its record, its draft, and pi's file. Not
  while it's live or creating (`WrongState`: stop it first). `session.delete {project, file}` deletes a pi file of the
  project's History that no record has; refused when a record holds it (`recorded`), a live pi holds it
  (`file_in_use`), or it isn't a pi session file directly in one of the project's checkouts' session folders
  (`not_a_session_file`). The apps always confirm first.
- **Renaming** (`session.rename`) works in any state; a live session's pi gets the name too (`set_session_name`).
  pi's own name changes (`/name`, an extension) and its session file changes (`switch_session`, `new_session`, `fork`,
  `clone` inside the session) follow into the record.
- **Every pi is a session's.** The daemon launches pi only for a session's launch step, so every live pi has a
  record. `piton attach` joins sessions and never launches one ("Attaching from pi.nvim").
- Each session's route operations run one at a time.

The daemon also keeps one task per live pi: its workspace, process, pi's session id and file (from `get_state`,
refreshed after `switch_session`, `new_session`, `fork`, `clone`), status, connected clients, writer, pending dialogs,
and the session view (below).

### Attaching from pi.nvim

pi.nvim knows nothing about Piton: it supports any attached connector (its README, "Attached pi"), and Piton is one.
Piton relies on that generic contract:

- **Restore:** after connecting, after an automatic reconnect, and after every successful `switch_session` and
  `new_session`, pi.nvim rebuilds the chat from `get_state` and `get_entries`, holding back records that arrive before
  the `get_entries` response and dropping the ones the snapshot already has. Piton's replay (below) fills in what
  those two don't contain.
- **Reconnect:** a connector exit other than 3, when pi.nvim didn't ask for it, is a lost connection, retried with the
  same command. When the reached conversation is empty and idle and the previous one had messages, pi.nvim sends
  `switch_session` back to it; when it's another non-empty one, pi.nvim stays and warns.
- **Exit code 3:** nothing to reconnect to; pi.nvim shows the connector's stderr and stops retrying.

The global launch spec:

```lua
process = {
    kind = "attached",
    cmd = { "piton", "attach" },
    terminate = { "piton", "stop", "--session", "${{SESSION_ID}}" },
}
```

`piton attach` runs in the tab's workspace (its working directory, symlinks resolved), connects to the daemon's Unix
socket, sends a hello, and then relays pi RPC records in both directions. Its stdout carries protocol records only;
diagnostics go to stderr. It takes no options and launches nothing: it **joins** a running session of the checkout the
workspace is in (the source or a worker; `daemon/rpc.rs`, `Daemon::joinable_in`):

- the live session there whose record changed last;
- else one whose run is starting or resuming there (a daemon restart resumes every session that was live, so a
  reconnect during a restart lands back on it), once it's live;
- else none: the connection ends with `no_session` and `piton attach` exits 3 with a message naming the checkout and
  how to start a session (the apps, `piton start`).

The session keeps its mode and everything else. Creating sessions from Neovim is out of scope: it needs a client of the
`view` protocol (#339).

| pi.nvim action | What pi.nvim sends | What Piton does |
| --- | --- | --- |
| `:Pi` | runs the connector | joins the checkout's session, or exits 3 |
| `:PiContinue`, `:PiResume` | `switch_session <path>` | moves the connection to that conversation's session (below) |
| `:PiNewSession` | `new_session` (no `abort`) | passes through: the session's pi starts a new conversation |
| `:PiAbort` | `abort` | passes through |
| `:PiDetach`, tab close, Neovim exit | closes the connector's stdin | drops the client, exits 0; pi keeps running |
| `:PiStop` | confirms, runs `terminate` | `piton stop --session <id>`: see below |
| automatic reconnect | runs the connector, then `switch_session <previous file>` | joins again, then moves back |

#### `switch_session`

The one command Piton intercepts. With a `sessionPath` (`Daemon::join_file`):

- **another live session has that file:** move the connection there (the move sequence below);
- **the current session has it:** forward;
- **a recorded session that isn't running has it:** resume it through the route (`session.resume`'s operation), wait
  until it's live, then move;
- **no record has it:** resume the file as a new session in the current session's mode (`resume_file`: refused unless
  it's one of the project's pi session files), then move.

A refused or failed resume (trust needed, a launch error, `file_in_use`, not a session file) answers `success: false`
with the reason, and the connection stays. Everything else, `new_session`, `fork`, and `clone` included, goes to the
session's pi; the record follows pi's file changes ("Sessions"), and the conversation it left is a pi file in the
project's History. With other clients on the session, they move to the new conversation with it.

Move sequence, on the client's connection, in order:

1. a `success: false` response (`"connection moved to another session"`) for each of this client's commands still in
   flight on the old pi;
2. the success response to the intercepted command;
3. the target pi's replay (below);
4. the target pi's live records.

Nothing from the old pi is delivered after step 2. pi.nvim runs its restore after every successful `switch_session`
and `new_session`, so it rebuilds the chat from whatever pi it now talks to. Limitation: the old pi's
`session_before_switch` hook doesn't run on a move, because that pi isn't switching.

Not interceptable: an extension's `switch_session` or pi's own `/resume` handled inside pi. Piton doesn't detect a
resulting collision today; whether it can is open question 1 (#210).

With several live sessions in one checkout, attach lands on the one that changed last, and a reconnect may land on
another one; pi.nvim then warns, and `:PiResume` brings the tab back. With no live session, attach exits 3, so pi.nvim
can't open `:PiResume` there: resume from the apps first.

#### Ending connections

| `piton attach` exit | When |
| --- | --- |
| 0 | its stdin closed (detach); within a second or two |
| 3 | nothing to join: this session's pi ended (terminated or crashed; pi's last stderr lines are written to stderr first), or the checkout has no running session |
| other non-zero | connection lost: the daemon stopped or restarted, the session is restarting for new credentials ("Credential proxy"), the socket dropped, or the daemon isn't running (fails fast) |

pi.nvim reconnects on anything but 3 when it didn't ask to detach or terminate. A daemon shutdown or restart, or a
session's restart, must therefore never use 3, so pi.nvim reconnects and joins the session the restart resumes.

`piton stop --session <id>` stops that pi as described in "pi version" (stdin close, grace period, then signals; a
forced stop is reported on stderr). It exits 0 only once pi has stopped; every connection on that pi exits 3. Daemon
shutdown stops every pi the same way, in parallel.

### Multiple clients on one session

Pi has one stdin, so the daemon multiplexes:

- **Command ids:** each client's ids are rewritten to unique ids on the way to pi and restored on the way back, so
  responses reach only the client that asked. Events go to everyone.
- **Writer:** updated on every steering command from any client.
- **Dialogs:** Piton tracks every pending `extension_ui_request` (dialog methods) until a client answers, its timeout
  passes, or pi exits. Answers after the first are dropped by Piton (pi ignores them anyway). A dialog answered on
  another client stays open in pi.nvim until dismissed, since pi sends nothing when a dialog resolves.
- **Order:** each pi's stdout has one reader; every connection gets records in pi's order. Responses to other clients'
  commands are filtered out, never reordered.

#### Replay

Piton keeps the temporary state that neither `get_state` nor `get_entries` contains, and sends it to an `rpc` client as
pi's original records, unchanged, as the first records on the connector's stdout (or right after the success response
of a move), before any live record. Taking the snapshot and switching to live relaying is one step in the session's
task, so no live record is skipped or sent twice. Order:

1. `compaction_start`, if a compaction is running;
2. the in-progress assistant message: its `message_start` and `message_update` records so far;
3. tools still running: each `tool_execution_start` and its `tool_execution_update` records so far;
4. the latest `queue_update`;
5. pending dialogs, each `extension_ui_request` with its original `id`;
6. the latest `setStatus` and `setWidget` per key.

pi.nvim holds these back until its `get_entries` response and deduplicates them against the snapshot, so with Piton
there is no "response in progress" placeholder and no invisible dialog.

### Session view (Swift clients)

Swift clients don't get raw RPC. The daemon keeps a structured model of each live session (`cli/src/session/view.rs`) and
sends a snapshot plus numbered changes. It's built from pi's entries (`get_entries`, active branch) at launch and after
`switch_session`/`new_session`/`fork`/`clone` and successful compactions, and kept current from the event stream.

- **Items** (flat list, conversation order, each with a daemon-assigned `id`):
  - `user {content, delivery?}`: pi's content (string or blocks). `delivery` (`steer`, `follow_up`) says how a message
    from the queue ("The queue") was sent: the view tags the user message that starts after a hand-off with its lane.
    pi persists no such mark, so it's there only for messages this view saw delivered.
  - `assistant {content, streaming, stop_reason, error, model}`: pi's content blocks (`text`, `thinking`, `toolCall`).
  - `tool {call_id, message, name, kind, view?, status, preview, truncated, started_at?, duration_ms?, summary?,
    actions}`: one per tool call, `message` = the assistant item that made it. `preview` is the output's text tail (40 lines, 4 KB);
    the full result via `session.tool_output`. `truncated` is also set when the output has images. The core decides
    what each call shows (`cli/src/session/tool_call.rs`), and clients only draw it:
    - `started_at` (Unix ms) and `duration_ms`: when the view saw `tool_execution_start`, and `tool_execution_end`'s
      `durationMs`; rebuilt from entries, the persisted result's `timestamp` (taken at the call's end) less its
      `durationMs`. Without a `durationMs`, neither (a running call seen live has `started_at` alone).
    - `summary`: a finished call's result in a few words: `read`'s lines ("42 lines"), a failed `bash`'s exit code
      ("exit 2", from pi's "Command exited with code N"), an `edit`'s or a `write`'s lines added and removed ("+3 −1",
      from its arguments). None for other tools.
    - `actions`, each tagged by `type`: what the call does, as a tool block's collapsed line counts it: `read`, `ran` (a
      shell command), `edited {file}` (an `edit` or a `write`, by its file's name), `searched` (`web_search`),
      `fetched` (`fetch`), `called {server}` (an MCP tool, `mcp__<server>__<tool>`, by its server as people read it:
      "GitHub"), `reviewed {signoff}` (any call whose result declares a review view, by its signoff, whatever the tool's
      name: `review`, `review_task`, `review_epic`, `review_pull_request`), `used {tool}` (any other tool). One action
      for most calls; a `codemode` call is never one, but the calls its script made, each by its view or else its name.
    - `kind`, tagged by `type`: `read {path, lines?}` (the lines it returned, once done: pi's count when pi cut the
      file, else the text's, at most the `limit` asked for), `bash {command}`, `edit {path}`, `write {path}` (their
      diff via `session.tool_diff`), `codemode {code, calls}`, and `other {input?}` for every other tool (its first
      string argument among `url`, `path`, `file_path`, `query`, `command`, `cmd`, `pattern`, else its arguments as
      compact JSON). pi's arguments stay in the core.
    - `calls`: the calls a `codemode` script made, from pi's `details.calls` while it runs and in its persisted
      result: `{name, args, status, duration_ms?, error?, view?}`, `status` `running`, `done`, `error`, `cancelled`,
      `rejected`, or `aborted`. Those calls emit their own tool events with `parentToolCallId`; the view ignores them,
      so they're never items (as pi keeps them out of the transcript). pi never keeps a nested call's result, so the
      pi package's codemode wrapper (`extensions/permissions/codemode.ts`) carries each call's declared view in the
      script's own result, `details.views` keyed by the call's id (`<parent>/<n>`, the id `details.calls` lists), in
      its updates and its end; `view` is that, validated as a call's own is.
    - `view`: a view the tool declared in its result's `details.view`, tagged by `type`
      (`cli/src/session/tool_view.rs`; the pi package's convention is `extensions/__lib/tool-view.ts`). The core keys on
      what the result declares, never on the tool's name, and sends a view only when it's one the core knows and it
      matches exactly; otherwise there's none and the call draws by its kind. A later result without one keeps it.
      Today's one view is `review {findings: [{id, title, severity: blocking|note, problem, use_case, impact,
      resolution, user_decision?}], signoff: approved|blocked}`, which every review tool (`review`, `review_task`,
      `review_epic`, `review_pull_request`) declares from its validated report.
    - `status`: `pending`, `running`, `done`, `error`, `rejected`, `aborted`. A finished result whose text starts with
      `[accepted]`, `[rejected]`, or `[aborted]` (pi.nvim's convention, which the permissions extension follows) is
      `done`, `rejected`, or `aborted` whatever pi's error flag says, and the prefix is cut from the preview;
      otherwise the error flag decides. A finished call never goes back to running.
  - `summary {kind: compaction|branch, text, tokens?}`, `notice {level, text}` (retries, failures, extension errors),
    `other {role, message}` (roles the view doesn't model, passed through). A compaction's `tokens` is `{before,
    after?}` (`cli/src/session/compaction.rs`): `before` is pi's entry's `tokensBefore` (none for an extension's
    boundary draft, which has no count); `after` is pi's `estimatedTokensAfter`, which only `compaction_end` reports,
    so it's there only for compactions this view saw end. Like run lines, a rebuild of the same conversation keeps it,
    and a switch, new session, fork, or clone forgets it. A failed or aborted compaction is a `notice`.
  - `run {outcome: done|aborted|failed, text}`: a run's end (`cli/src/session/runs.rs`), from its first `agent_start`
    to its `agent_settled` (a retry's second `agent_start` is the same run): "Cooked in 1m 3s" with the done verb of the
    pair picked at its start (`[verbs]`, docs/daemon.md) and the duration in at most two units, or "Aborted" or
    "Failed" (the last agent message's error). Every run has one: under a second it reads in milliseconds ("Cooked in
    450ms"), and with no time to measure (a rebuilt turn whose messages share a timestamp) "in no time". pi doesn't
    record runs: a
    rebuild of the same conversation (a compaction) puts this view's lines and deliveries back, each line before the
    first message after its run's end, dropped when no message from before it is left; a switch, new session, fork, or
    clone forgets them. Every other turn a rebuild finds (a conversation loaded from pi's entries) gets its line
    rebuilt: from its user message to the start of its last message (pi records no end, so it reads a little short),
    with a done verb picked by the turn's start (`Verbs::pick_past`), so every rebuild and device shows the same; a
    steer delivered mid-run stays in its run, and the turn pi is still working on gets none.
  - System messages aren't shown.
- **Images:** no image data travels in items, changes, or `session.tool_output`. Each pi image block, at any depth,
  becomes `{type: "image", image: <id>, mime_type}`, and `session.image` returns one image's data. A pasted screenshot
  is about 1 MB of base64 (pi keeps prompt images up to about 4.5 MB): inline, a few of them would make every snapshot
  that large. Ids are per session and live until the next reset. The apps accept messages up to 16 MiB; URLSession's
  default, 1 MiB, failed the whole connection on one large `session.image` reply (2026-11-10).
- **Changes:** `append {item}`, `replace {item}`, `delta {item, index, field: text|thinking, text}` (streaming),
  `state {state}`, `reset` (conversation replaced; a new snapshot follows).
- **State:** `status` (`idle`, `working`, `needs_input`, `stopping`), workspace, mode, session id/file/name, `title`
  (name, else the first line of the first user message), `model` (`{provider, id, name, thinking}`: the levels it
  supports), `thinking_level`, `queue` (`{messages: [{id, lane: steer|follow_up, text, images: [{image, mime_type}],
  state: waiting|paused|editing|sending, sendable}]}`, `sendable` when Send Now applies (the agent idle, the message waiting or paused), see "The queue"; images come by `session.image`), `run` (`{verb, doing?}`, the active verb while a run works,
  the same on every client, and what it's doing now: `{type: thinking}`, `{type: writing}`, or `{type: tool, name}`,
  from the newest running call, else the streaming message's newest block), `compaction` (`{reason: manual|threshold|overflow}`, from pi's `compaction_start` until
  its `compaction_end`: the apps show it at the history's end, over the run's verb, since pi refuses a manual
  compaction's prompts), pending dialogs (pi's `extension_ui_request` records; a file review also carries `review {path, language?}`, see
  "Code highlighting"), and pending Piton questions (`questions`, typed; today the block question for a command,
  `kind: "command"`, see "The block question").
- **Window:** the items of the newest `limit` entries (default 50, max 200); `conversation.history` pages back the same
  way from `before`. An entry is what the apps draw as one unit (`cli/src/session/entries.rs`): a run of consecutive tool
  calls, with the silent agent messages among them (no non-empty text block, no error), is one; every other item is
  its own, and a silent message with no call after it stands alone. Counting items, a busy session's 50 newest were
  often one run, so it opened on a block and a message. A window never splits a run, except at its cap of 400 items
  (`MAX_ITEMS`): a run that would pass it is cut to the room left, its newest calls, and the app joins a run that
  continues across pages. 400 of the bench's items weigh about 0.87 MB. A `before` inside a run counts the rest of the
  run as one entry. The apps group by the same rule, checked against the core's through the `entries.json` fixture.
- **Resume:** every change has a `seq`, and every view an id (`view`, new whenever the session's pi starts: a launch, a
  resume, a daemon restart). A client coming back with a copy (a dropped connection, a session it watches again) sends
  `session.watch {from: {view, seq}}` and gets one `catch_up` line: the items changed after `seq` in their final form,
  in conversation order, and the state now. It isn't a replay of the changes: a busy session's thousands of streamed
  deltas become the few items they changed, applied in one update. The daemon keeps no change log, only each item's
  last change `seq`. A copy of another view, ahead of this one, from before a reset, or behind by more items than a
  window holds (400) gets a snapshot instead.

The same model drives the session list's titles and status; notifications next.

#### The queue

Messages sent while the agent works wait in a queue Piton holds, not pi's, so every client shows each one and can edit,
remove, or switch it until it's delivered. pi's RPC can only clear its whole queue, and a clear races its delivery
(`docs/pi-findings.md`, "Editing the queue"). The pi package's `queue` extension (`pi/extensions/queue/`) is the
hand-off: it takes each message pi would have queued (an `input` with a `streamingBehavior`, from any source but
`extension`) and sends it to the daemon (agent.sock `queue` `add`), and at each of pi's boundaries (`turn_end`,
`agent_end`, `agent_settled`) it asks for the one message to deliver there (`queue` `next`, with how the turn ended) and
gives it to pi with `sendUserMessage`, which pi delivers at that boundary. So a message is in one place at a time: the
daemon's until it's handed over, pi's after. The model is `cli/src/session/queue.rs`.

- **What's handed over:** at a turn's end, the steers waiting, merged into one message (texts joined by a blank line,
  images in order); a steer starting with `/` (a skill or prompt template, which pi expands only at a message's start)
  goes alone. When the run would stop, the steers, else one follow-up; when it settled, the same, starting a run. One
  message per hand-off, so pi's own queue modes never apply and Piton never writes pi's settings.
- **After an error pi may retry, or a cut-off reply,** nothing until the run settles: pi's retry or compaction first.
- **After an abort,** nothing: every waiting message is kept, `paused`, until the user sends something (`queue.send`
  or a new message), which resumes them all. Saving or cancelling an edit isn't a send. A hand-off pi never delivered
  (an abort right after it) runs with pi's next run.
- **Editing** (as pi-queue-steer does): `queue.edit` loads a message into the session's prompt box (its draft, so every
  device's box shows it), keeping what the box had. It stays in its place, and its lane is held from it on: the messages
  before it in its lane still go, it and those after it wait, so nothing overtakes it. A steer being edited holds the
  follow-ups too (steers go first); a follow-up being edited doesn't hold steers. Sending the box (`session.send`, ↩
  or ⌥↩ alike) saves it as edited in its place and lane (`queue.switch` changes the lane); `queue.cancel_edit` leaves
  it as it was. Either way the box gets back what it had, and when the agent is idle what's next goes at once, as it
  would have when the run ended. One message at a time per session.
- **Each message's state:** `waiting`, `paused`, `editing`, or `sending` (handed over, until its user message starts;
  that message's item says how it was queued, `delivery`). A change to one that's gone or with pi is refused with a
  code: `already_sent`, `sending`, `being_edited`, `other_editing`.
- **Attached clients (pi.nvim)** get the queue as pi's `queue_update` records, made by the daemon whenever it changes
  and kept in the replay; pi's own `queue_update`s are dropped. Their `clear_queue` is answered by the daemon with
  what it held.
- The queue lives in the session's task: it survives a client's reconnect, not a restart of pi or the daemon, as pi's
  own doesn't. An extension's queued custom messages (`sendMessage` with `deliverAs`) still go through pi's queue.

### The `view` protocol

One JSON object per line after the hello `{"protocol":"view","version":1,"client":"<name>","device":"mac"|"iphone"|"ipad"}`
(`device` required: it decides which client settings the connection sees). Requests carry an
`id` and get exactly one `{"type":"reply","id","ok":true,"data"}` or `{"type":"reply","id","ok":false,"error"}`.
Pushed lines have no id: `sessions {sessions}` (after `sessions.subscribe`, then on every change),
`snapshot {session, view, seq, items, has_more, state}`, `catch_up {session, view, seq, items, state}` (see
"Resume" above), `change {session, seq, change}`, `context {session, context}` (what a watched live session's widgets
show, see "Session widgets").

Requests are taken in the order they arrive: what one does to a session (a message queued for pi, a watch) happens
before the next is read, so a client's messages reach pi in the order it sent them. Replies come when each request's
outcome is known, so a slow one (a stop waiting for pi to exit) doesn't hold up the others; replies can therefore
arrive out of request order.

| Request | Data |
| --- | --- |
| `sessions.list` | `{sessions, drafts, groups}`: every session the host keeps but archived ones: `{key, project, checkout, workspace?, mode, title?, item?, state, ..., draft?, updated_at, message_at?}`; and the drafts of sessions not created yet (newest first). `checkout` is `{kind: "source"}`, `{kind: "new_worker"}` (a pending worker), or `{kind: "worker", name}`. `state` is `creating` (`run`, `step`), `live` (`status`, `active_at`: Unix ms of the status's last change or the launch, `clients`, `pid?`, `pi_id?`, `pi_file?`), `failed` (`run`, `step`, `error`, `message`), or `stopped` (resumes any time). `draft` is its prompt box's `{key, text, updated_at}`. `choice` is a first run's model and thinking level until it launches, absent when nothing was chosen. `workspace` is absent until a new worker is created. `item` is the session's current item: the latest it took up (`session_tracker_items`), else the one it was created for. `message_at` is Unix ms of its conversation's newest message, absent until it has one. `groups` is `[{parent: {id, reference?, title, kind: "epic" \| "task"}, session?, children}]`, each child `{kind: "session", session}` or `{kind: "group", group}` (a parent Task's group nested in its Epic's): sessions under their Epic or parent Task, each session once (see the session list). See "Sessions" |
| `sessions.subscribe` | `{}`; then pushes `sessions` and `daemon {state}` lines on change |
| `daemon.state` | `{state}`: `host_id`, `keep_awake` (enabled), `awake` (held now), `sessions` (live count), `logging` (`policy`, `default`), `credential_refresh` (`state`: `none`, `waiting` with `secrets` and `sessions` (`session`, `title?`, `status`), `restarting`, `ended` with `restarted` and `failed` (`session`, `message`), or `canceled`; see "Credential proxy"), `settings` (each with `key`, `scope` (`host`, `client`, `project`), `value` (a client setting's on this connection's device), `location` (`file` with `placement` `shared`, `local`, or null; or, for a client setting, `devices` with `sections`, the value of each section the file sets, and `section`, the one in effect on this device or null), `value_type` (`bool`, `text`, `text_list`, `integer`, `duration` with `never`, `choice` and `choice_list` with `options`, `map` with `values`), `applies` (`live`, or `restart` with `pending`), `editable`), `settings_error` |
| `settings.set {scope, key, value, local?, section?}` | `{state}`; the key in the global file of `scope`; `value: null` resets. `host`, `project`: `local` moves the key between the shared and `.local` file; `section` is refused. `client`: `section` (`default`, `mac`, `mobile`, `iphone`, `ipad`) is required and `local` refused; a value sets that section and removes the narrower sections that apply to this connection's device, so it's the one in effect there; `null` removes only that section |
| `daemon.logging {policy}` | `{state}`; until it expires or the daemon restarts |
| `workspaces.tree` | `{roots, truncated}`; see "Workspace roots" |
| `tracker.issues {workspace, list: "priority" \| "recent"}` | `{state: "workflows_off", path}`, `{state: "no_tracker", reason: "absent" \| "disabled", path?}`, or `{state: "ready", provider?, items, problems?}`, items (`id`, `reference?`, `title`, `url`, `kind` (`epic`, `task`, `pull_request`, `unclassified`), `status` (`{state: "set", name, lifecycle?}` or `{state: "unset"}`), `priority?`, `created_at`, `prompt`); see "Tracker issues" and "Projects". `workspace` is checked as for `session.create` |
| `tracker.search {workspace, query}` | The same reply: the item a reference (`#12`, `ENG-12`) or a link names (a GitHub issue or pull request, a GitHub Project item's pane: by `issue=owner|repo|n`, or by `itemId=`, which the daemon reads through GitHub's REST API, as the board's own links carry only the item, a Linear issue or Project), each with `worker` when the project has one for it; or a text search, which leaves those out. A link to another repository or team is refused, naming it |
| `projects.list`, `project.favorite {project, favorite}`, `project.open {project}`, `project.workers {project}`, `project.sessions {project, before?, limit?}` | See "Projects" |
| `draft.save {draft, target, text, at}` | `{draft?}`: the draft as kept (this one, or a newer one), absent once emptied (no text, no images). See "Sessions" |
| `draft.attach {draft, target, mime_type, data, at}` | `{draft}`: an image (base64) added to the draft, created for `target` when needed. Refused with the reason: a type pi doesn't take, over 20 MB, over 10 images. See "Images" |
| `draft.detach {draft, image}` | `{draft?}`: absent when the draft is gone (no text, no images left) |
| `draft.image {draft, image}` | `{mime_type, data}`: one image's base64 data |
| `draft.retarget {draft, target}` | `{draft}`; a new session's draft only |
| `session.create {draft}` or `{target, text, title?}` | `{session}` (its list entry, its steps started), or `{trust_needed: {source, grants, added, resources: {pi, mcp_servers}}}` when the repository needs the user's trust first (nothing created). `target` is a new session's (`project` a checkout under a root; a worker names its project and itself). See "Sessions" |
| `session.retry {session, approve?}` | `{}`; runs a failed session again from its failed step; `approve` is the commit a new worker's protected-files refusal named |
| `session.resume {session}` or `{project, file}` | `{session}`; a stopped session, or a pi session file of the project no record has (it becomes a session) |
| `session.discard {session}` | `{}`; a failed first run; a failed resume goes back to `stopped` |
| `session.rename {session, title}` | `{}`; any state |
| `models.list {session}` or `{target}` | `{models: [{provider, id, name, thinking}], default: {model?, thinking}}`: what a session can use and starts with; a live session's from its pi, otherwise its project's (see "Models"). The first list in a project takes seconds |
| `session.choose {session, model?, thinking?}` | `{}`; a failed first run's model and thinking level, for its retry. Refused in any other state |
| `session.set_model {session, model: {provider, id}}` | `{}`; a live session's model from its next turn. Refused with pi's message for a model pi doesn't have. The model is an object of its own: its `id` would be the request's |
| `session.set_thinking {session, level}` | `{}`; a live session's thinking level from its next turn, clamped to the model's |
| `session.delete {session}` or `{project, file}` | `{}`; a session for good, with pi's file, or an unrecorded file of the project's History. See "Sessions" |
| `worker.delete_check {path}` | `{worker: {name, path, label?}, sessions: [{key, title?, fate}], leftovers, seen}`: every session in the worker with what deleting does to it (`stops`, `archived`, `removed`), and its uncommitted changes and unpushed commits |
| `worker.delete {path, seen, delete_sessions?, update?}` | `{stopped, warning?}`, or `{refused, message}`: `changed` when the worker's sessions or leftovers differ from `seen` (check again), or a protected-files question about the source's update. Leftovers and live sessions don't refuse: the user confirmed them. See "Sessions" |
| `trust.decide {workspace, decision, grants}` | `{trust}`: `decision` is `trusted` or `declined`, for the `grants` the user was shown; refused when the repository's grants changed since |
| `session.stop {session}` | `{forced}` |
| `session.watch {session, from?, limit?}` | `{}`; then a `snapshot` (or, with `from: {view, seq}`, a `catch_up` when it can) and every change, and for a live session its `context` lines |
| `session.unwatch {session}` | `{}` |
| `conversation.history {session, before, limit?}` | `{items, has_more}`: items before item id `before` |
| `session.tool_output {session, call_id}` | pi's full tool result, images as references |
| `session.image {session, image}` | `{mime_type, data}`: one image's base64 data, by the id in its reference |
| `session.file_review {session, dialog}` | `{path, language?, diff}`: a pending file review's diff, highlighted. `diff` is `{kind: "files", lines}` (each `{kind: "same", old, new, runs}`, `{kind: "removed", old, runs}`, `{kind: "added", new, runs}`, or `{kind: "gap", lines}`) or `{kind: "hunks", hunks: [{removed, added}]}`, each side `{lines}`. Refused when the dialog isn't pending or isn't a file review. See "Code highlighting" |
| `session.tool_diff {session, call_id}` | `{path, language?, diff}`, as `session.file_review`: an `edit` or `write` call's diff, highlighted, against the file before the change. Refused for an unknown call or another tool. See "Code highlighting" |
| `code.highlight {language?, code}` | `{language?, lines}`: `code` as lines of runs `{text, meaning?}`; `language` is the one the name resolved to, absent when the code came back plain. See "Code highlighting" |
| `session.send {session, message_id, text, mode?}` | pi's response data. Always pi's `prompt` with a `streamingBehavior`, so pi, not the daemon's view of its status, decides whether a run is active: `prompt` (default) and `follow_up` start a run when idle and queue a follow-up during one; `steer` steers a run. pi gets one prompt at a time (see "pi version"). `message_id` is the client's id for the message: a repeat with the same id reaches pi once and gets the first reply (see "Lost replies"). `draft`: the box's draft, whose images go with the message (pi's `images`); the draft goes once pi accepts it. When the box holds a queued message (`queue.edit`), it's saved as edited instead: `{disposition: "edited", draft}`, in its place and lane whatever `mode` says (while idle, what's next goes at once), and the box gets back what it had (`draft`) |
| `session.abort {session}` | `{}` |
| `queue.remove {session, message}`, `queue.switch {session, message}`, `queue.send {session, message}` | `{}`, or `{refused: {code}, message}` when it can't (`already_sent`, `sending`, `being_edited`). Switch moves it to the other lane's end; send sends it now, only while the agent is idle (a run of its own, which releases what an abort kept); while it works it's refused (`agent_working`), since the message goes at its boundary anyway. See "The queue" |
| `queue.edit {session, message, draft}`, `queue.cancel_edit {session, draft}` | `{draft}`: the session's prompt box (its draft, under `draft`) with the message's text and images, or, on cancel, what the box had (and, while idle, what's next goes); `null` when empty. `{refused: {code}, message}` as above, or `other_editing` |
| `session.answer {session, request_id, answer}` | `{}`; `answer` has pi's `value`, `confirmed`, or `cancelled`. Refused when already answered |
| `credentials.list` | `{state: "fnox_off"}`, or `{state: "ready", secrets: [{secret, sessions}], sessions: [{session, title?, status}]}`: the secrets the live sessions' fnox proxies use. See "Credential proxy" |
| `credentials.refresh {secrets, wait?}` | `secrets` is `{kind: "all"}` or `{kind: "named", names}`. `{state: "busy", sessions}` (some are busy and `wait` is false: nothing changed), `{state: "waiting", sessions}` (the daemon state shows it), or `{state: "done", restarted, failed}`. Refused when no session runs behind the proxy, none uses those secrets, another refresh waits or restarts, or clearing fnox's daemon fails |
| `credentials.cancel` | `{}`; the waiting refresh is canceled. Refused when none waits |
| `session.decide {session, question, answer}` | `{}`; a typed answer to a pending Piton question. The block question takes `{"once": "sandbox" \| "host"}`, `"deny"`, or `{"always": {runtime, scope: "project" \| "global", pattern}}`. Refused when already answered, expired, or invalid |

A session's `project` is its source checkout, and its `checkout` is `{kind: "source"}`, `{kind: "new_worker"}` (not createdyet), or `{kind: "worker", name}` for a worker `<repo>.workers/<name>`. The daemon decides it the way it does for the
sandbox (the worker's `agent.source` git config, accepted only for the `<repo>.workers/<name>` layout next to
`<repo>`), so clients never parse folder names: a repository whose own name ends in `.workers` stays a project. The
apps group the session list by project, in an order that never follows state, so a row moves only when sessions are
added or removed: projects by name; under each, its drafts (sessions not created yet), then the project's own
checkout, then new workers, then its workers by name; within each, sessions newest first by creation (session keys
increase with creation time). Its stopped sessions fold under one row. Since the order doesn't show what needs the
user, each project's header has one pill per reason, each in its status dot's color and shown only above zero: the
sessions needing input (warning) and the failed ones (danger); then its session count and its menu (New Session,
History) under a `…`. An icon-only control (`PitonButton`'s `.glyph`) has the same hit room on all four sides of its
symbol; at a row's trailing end (`glyphEdge()`) that room reaches past the row's edge, so the symbol lines up with the
cards under it. Cards are tiles (`PitonTile`): solid fills without an outline; nothing lightens under the pointer, the
Mac's pointer becomes a hand over what's clickable (`pointingCursor`), a card or a panel link; selection
is the selected fill, square leading corners in every corner style (`PitonShape.squaredLeading`), and a straight
accent bar the card's full height at its leading edge, without the native Mac row highlight; the bar is as wide as the
project header's marker (`tile.selected.indicator.width` defaults to `{marker.width}`), so a top-level card's bar
continues the header's line. The list leaves room after its last row and shows no scroll bar, as the conversation
doesn't (below). A card's symbols (draft,
host, clients) take no height of their own and each line keeps its text's height, so a mark appearing never changes a
card's height (some symbols are taller than the text in some fonts). Their density is `[layout] session_cards` (per
device; Settings > Appearance > Layout):

- **Normal:** `SOURCE` or the worker's name, uppercase, at top left and the state at top right; the title; then the
  current item's reference (the latest item it took up; no other marks), a shield in the warning color when it runs on the host (sandbox, the default, shows nothing), and
  the devices symbol and the count of attached clients; at the trailing end, `square.and.pencil` when the session's
  prompt box holds an unsent draft (the host's, so every device shows it), then when the conversation last moved
  (`now`, `4m`, `2h`, `3d`, `5w`: `RelativeAge`): its newest message's time, the entry's `message_at`, kept in the session's record as its live
  pi reports it, so a restart or a stop doesn't change it. A session with no message yet shows none.
- **Compact:** one line: the state's dot, the title, and the draft mark.

There are no separate worker headers. The conversation's own cards (errors, dialogs, questions, tool calls) keep their
role outlines (`PitonCard`).

**Nesting.** Sessions whose work item is an Epic's Task or a parent Task's subtask sit under that parent: one larger
tile on a deeper fill (`tile.nested.background`, `ParentCard`) with the parent's kind, its own session's card on top
(its latest, live first) or, without one, a header with its reference and title that selects nothing, then its
children's cards, each selected on its own. Groups mirror the work as a tree: a parent Task under an Epic is its own
group nested in the Epic's tile (its session on top, its subtasks inside), so every session appears once. The daemon
decides the groups and sends them with the list (`groups`, `session/groups.rs`): from each project's work relations
(`State::parents`: started Epics and parent Tasks with their children's items in plan order, planned and started), a
session goes to its nearest parent (a subtask's parent Task, not that Task's
Epic), and a parent holding no other session isn't a group (a parent Task without subtask sessions is an ordinary child
of its Epic). The apps place a top-level group where its first session would be (`ProjectRow`, `GroupedSessions`) and
decide nothing else; a group is one list row, so a grouped card stops through its context menu (no swipe of its own on
touch); a project's stopped sessions fold inside groups too, and the next and previous session actions move through the cards in the order drawn.

Switch Session (⌘T, `switch_session`, also in the Go menu and the palette) opens a picker over the live sessions
and the drafts of sessions not created yet, where the order does follow state: needing input first, then drafts, then
working, then idle; within each, the latest activity first (a live session's `active_at`, a draft's last edit)
(`Store.switchable`). Stopping, creating, failed, and stopped sessions aren't offered. Each row is the session's title
(a draft's first line) over its project and, when it's for a tracker item, the item's reference (`app · #12`), with
its status (or Draft) on the right in the status's color; a search matches the title, then the project, the checkout,
and the reference. ↩ shows the session or opens the draft. The list is taken as the picker opens, so rows don't move
while choosing.

Four triggers start a new session, each with one flow, so a project row always says what ↩ does there (where a
project's own setup would lead is only known after opening it): New Session (⌘N, `new_session`) picks a project, then
opens an empty prompt in a new worker; New Session from Tracker (⌃N, `new_session_from_tracker`) picks a project, then
opens its tracker issues; New Session in Current Project (⇧⌘N, `new_session_in_current_project`) and New Session from
Tracker in Current Project (⌃⇧N, `new_session_from_tracker_in_current_project`) do the same for the project on screen
without the projects, and can't run with none on screen. ⌃N takes macOS's Emacs-style "move down a line" from text
fields (↓ does the same); ⌥N would have taken typing ˜ and ñ. The projects are a picker: favorites and recent projects
(the project on screen preselected), then every project under the roots (`workspaces.tree`) as a folder tree under On Disk,
its folders closed: ↩ or a click opens or closes a folder (`folder_toggle`), → opens it and ← closes it (`folder_open`,
`folder_close`), ← on a project selects its folder (`project_select_parent_folder`), a click on a chevron toggles it. The
arrows' actions give the keys back to the field's caret while a query is typed. A project listed above shows in the tree only inside an open folder. Every picker grows with its rows up
to `picker.height` of the window, then scrolls. A search lists projects only, each once, wherever they are in the tree: name matches first, then path matches (the path
under the home folder). Choosing a project asks its trust question first (`project.open`). On a project row (`projects` context), ↩
(`project_choose`, Choose Project) goes where the trigger goes, titled with it ("Empty Prompt in New Worker", "Pick
Tracker Issue…"); the other ways to start keep their keys, all but the one ↩ already is: ⌘↩
(`project_prompt_in_new_worker`), ⌥↩ (`project_prompt_in_source`), ⌃↩ (`project_pick_tracker_issue`), ⌥⌘↩
(`project_prompt_in_existing_worker`), and ⌘K lists them all. The flow's steps are a stack whose root is the step it opened on: Esc goes back one
step the user took, and on the root closes the flow, so a flow that skipped ahead never shows the projects on Esc
(cancelling the trust question there closes it too). Change Project (⌘O in the `picker` context, `change_project`,
also in a step's ⇧⌘K menu) shows the projects over the current step; Choose Project goes on with that step (its tracker issues, its workers), and Esc
returns to the step below. The tracker step has two tabs next to its field, Priority and Recent (with incoming
pull requests), both fetched at once: → and ← (`tracker_next_tab`, `tracker_previous_tab`) switch them while the field is empty. Its menu (⇧⌘K) offers an
empty prompt for the project in a new worker (`tracker_prompt_in_new_worker`), and an item's ⌘K its links: open or copy its page, and its board pane when it's on the
GitHub Project board. Typing hides the tabs and filters both lists' items at once, each once;
after a pause the
host's search (`tracker.search`) adds what they don't have, under them (the last results stay while the next search
runs). An item's ↩ (Start) creates its session at once from the item's `prompt`, in a new worker, as a submit would
(a failure leaves the text in the box with the error); ⌘↩ (Edit Prompt) opens the prompt to edit first. `#12`,
`ENG-12`, or a pasted link finds its item even when a worker is for it: such a row is a started item, whose ↩
(`item_switch_to_session`) switches to the worker's latest session and ⌘↩ (`item_prompt_in_its_worker`) opens a new
session in that worker; with no session there yet, ↩ does nothing and a click opens the new session. It lists items only: an empty
prompt is its menu's, or New Session's. A line under the picker's field sweeps while it waits on the
host (a list loading, a search, a project opening). The existing workers are a step too; Esc goes back one. Then the session view itself is the prompt: no conversation yet, the prompt box at
the bottom with where it runs and sandbox or host under it, prefilled from an item's `prompt`. Its text is a draft
once there's any; submitting creates the session from it.

Every session screen ends in the same prompt box (`PromptBox`): one surface drawing its images, the text, and every
control, the text above a buttons row. The text grows with its lines up to the theme's `prompt.lines.max`, then
scrolls. The draft's images show as thumbnails above the text, each with a remove button (`AttachmentsRow`); they're
added with + (on the Mac the system file picker, several at once; on iOS a menu first: Photo Library, the system's
photo picker, which needs no access to the library, or Files), by pasting, or by dropping image files on the box. Paste
(⌘V; on iOS also the edit menu's and the keyboard's paste suggestion) attaches the pasteboard's images only when it
holds no text: one with text pastes the text into the field, plain. On the Mac copied image files attach whatever else
the pasteboard holds. On iOS a paste delegate on the field's own text view takes images out of a paste
(`ImagePasteHandler`); the suggestion offers an image only to a text view that edits attributed text, so the field does
while the pasteboard holds images and no text. The prompt has no text view of its own yet, so this reaches into
SwiftUI's. An image's bytes decide its type (`AttachableImage.convert`): PNG, JPEG, GIF, and WebP go as they are, another format
(HEIC, TIFF) converts first, an opaque one to JPEG and one with transparency to PNG. An image over the host's 20 MB
limit (a large camera photo once converted) is scaled down until it fits; one within it goes at full size,
and pi resizes it as its settings say. Send takes images without text. A click on an attached image opens the box's
images in the same viewer as the conversation's (below), at that image; ← and → step through them there.
By keyboard, Select Images (⇧⌘I) selects the first image (an accent outline): ← and → move, ⇧← and ⇧→ extend the
selection, ⌘A selects all, d, ⌫, or ⌦ remove what's selected, and Space opens the cursor's image in the viewer
(`ImageSelection.press`). The viewer fetches a draft's images as it does a session's (`ImageLibrary`, by
`ImageSource`). While there's a selection
its keys come first: on the Mac a window key monitor (`ImageKeyMonitor`) takes them before the text field, which keeps
its focus. Esc, any other key, removing the last image, a click in the box, a menu or modal opening, or the box losing
focus ends the selection, and the keys are the text's (or whatever has them) again. The
keys are logged (`prompt` category) when app logging is on.

The box floats over the conversation's bottom (a bottom safe-area inset) with nothing behind it but the screen's canvas, so
the conversation shows through around it. A band behind it, tinted or frosted, never matched the canvas and its grid
lines. A new or failed session's box sits on its screen's canvas. The conversation's visible part ends at the box's top:
as the box grows or shrinks, it shrinks or grows. The conversation's cards and the box share one inset (`space.l`) and one
conversation column (`inConversationColumn`, below), so their edges line up. Every
surface's outline is drawn inside its edge (`pitonShape` uses `strokeBorder`): centered on the edge, the outer half of
a translucent outline sat outside the fill, and a card's outline showed through it under the box.
One state decides who moves the conversation (`ConversationScroll`), and the view applies its commands to one scroll position:

- **Opening:** a session opened for the first time is hidden while it settles at its end (the snapshot arriving, items
  measuring themselves), and shows once its geometry has rested 300 ms, already at the end: it no longer visibly
  scrolls there. In an AppKit probe switching between two sessions, 120 ms showed a couple of frames short of the end
  on every switch; 300 ms showed none. A session streaming faster than that never rests: it shows at most 1 s after
  its snapshot, following its end. Both waits are unstructured tasks, not view tasks: on the iPhone the split view
  cancels the detail's view tasks while it stays on screen, which left the conversation hidden for good. Until the
  snapshot arrives, a spinner shows over the hidden conversation.
  A change of mode is logged (`scroll` category, debug).
- **Switching back:** the app keeps the history (and images) of the last 5 sessions it stopped watching. Switching to
  one shows it at once, following its end (the scroll view's initial offset anchored at the bottom), with no hidden
  wait, and catches it up in one update ("Resume" under "Session view"). The bench's `switching` phase measures its
  first frame 0 pt short of where it settles. Stopping watching still happens on every switch: watching costs the host
  (streamed changes, the session widgets' Git, tracker, and forge work). A kept session that stops or ends is let go.
- **Where the user was reading:** a session left reading returns to the same line, on every device, for as long as the
  app runs (`Store.readingSpots`, dropped when the session ends). A spot is an entry and how far the visible top is into
  it (`ReadingSpot`), not a content y: a lazy stack estimates the heights of entries it hasn't drawn, differently in
  each view, and a probe restoring a spot by y landed about 400 pt off. It's kept with the view its item is of
  (`SavedSpot`): ids mean something only in one view. It's saved as the conversation changes (the user's scroll at
  rest, a keyboard move, a spot placed), never as the view goes away, which the iPhone's split view reports while the
  detail still shows. Coming back, the conversation opens hidden and:
  - **finds the spot:** the entry that holds its item now (`SessionModel.locate`: a run's id can change when its items
    are grouped anew, its calls' ids don't). An item older than what's loaded (the model was let go, and the snapshot
    doesn't reach back that far) loads earlier pages, hidden, one at a time, up to 10 (500 entries). The opening's waits
    don't run meanwhile. A spot of another view, not found, past the bound, or a failed page opens at the end.
  - **starts at its entry:** the scroll view's initial position is the entry's top, not the conversation's end, and once
    the entry is found after the scroll view started (the snapshot came, or a page loaded toward it), the hidden scroll
    view is made again starting there. Started at the end, the entry sat among heights the lazy stack only estimated for
    rows it hadn't drawn: the scroll to it landed where they put it, the entry never laid out, and the conversation
    opened at its end or far from the spot (#636: the bench's `restoring` phase showed 900 pt off, out of view; 0 after).
  - **scrolls to its entry,** and sends that scroll again every 30 ms until the entry reports a frame from within the
    view. iOS ignores the initial position while the split view pushes the conversation (a simulator probe: it opens at
    the top, also when the scroll view is made again after the push), so the iPhone reaches the entry this way. iOS drops a scroll sent while the compact split view pushes the conversation: in a probe on the iPhone
    simulator, one sent on appear, its first geometry, or its view task never landed, and the same scroll 30–40 ms
    later did. The iPhone's log showed every return falling back to the end this way. The iPad and the Mac took the
    first scroll.
  - **adds the offset, unclamped:** while the stack measures the entries below, the content's end is an estimate (a Mac
    log: a spot 2,300 pt into its entry, the end at 2,319, then 11,724 two seconds later). Clamping the spot to it took
    that end for the spot and followed. Short of the spot, it goes as far as the content reaches and places the spot as
    the content grows. When the opening settles first, it shows reading there, never following, and the next rest ends
    the wait: a spot that's really past the end (a tool block that reopened collapsed) reads from where the content
    ends.
  The `scroll` log (debug) records each step: `spot saved` (the entry, offset, its top, the content height), `spot seek`
  (each scroll to the entry, the first and every fifth resend, with the entry's frame or none), and `spot placed`.
  A session left following has no spot and opens following.
- **Following:** after that it follows, staying at its end as the conversation streams, items measure themselves
  after they show (markdown, images), and the box resizes.
- **Scrolling:** while the user scrolls (a wheel, a trackpad, a drag, its momentum: the scroll view's phase), nothing
  else moves it.
- **Reading:** the user left it away from its end. New content arrives below without moving it, and when the box
  resizes the conversation scrolls by as much, so its bottom edge's content stays where it was. (A bottom scroll anchor for
  size changes doesn't do this when the frame itself shrinks: checked in an AppKit probe.) A ↓ button above the box, as far
  above it as the send button is inside it (`prompt.padding`): in a regular-width window (the Mac, an iPad) its
  trailing edge in line with the send button's, in a compact one (the iPhone, a narrow iPad window) centered. It's on
  the box's own surface and outline (`PromptControl`'s
  `floatingIcon`), goes back to the end and follows again, as do scrolling back to the end and sending a message.
- **Older history** loads by itself: within one visible height of the top, with more above (`has_more`), the next
  `conversation.history` page is asked for, one at a time, with a spinner over the conversation's top meanwhile (an
  overlay, so nothing moves). It's asked for on a geometry change, and once as an opening conversation shows: one shorter
  than its frame (a run of more than 400 calls opens on its newest calls, one block) has no geometry change after to ask.
  A failed load waits for the user's next scroll. When the page goes in above, the spot at
  the visible top is placed again as a returning session's is: to its entry, then its offset once the entry reports a
  frame from within the view. A frame reported before the entry is in view is among estimated heights (a page of 50 put
  the reading entry about 10,000 pt short of where it laid out) and is ignored. The bench's `loading` phase measures
  each page landing 0 pt from what was shown (900, the whole view, with the earlier button).
- **Keyboard:** the conversation's actions scroll it by a line (the content font's line, measured) or 15, put the first
  or last agent response of the latest turn at the top, or go to the bottom. A move that ends at the end follows; any
  other reads. A revealed entry that isn't laid out is scrolled to, then placed as a spot.

Only the user's scroll and keyboard moves change the mode: the scroll view reports a phase for a wheel, a trackpad, a drag, the scroll
bar, and a page key alike (checked in an AppKit probe), and where that movement leaves the conversation decides. Geometry
alone never does: a lazy conversation shifts its own offset as items measure themselves, and content that grows under the
end as a scroll comes to rest would otherwise leave it short. The end is `content − containerSize`: SwiftUI's container
size is already without the toolbar's inset. A conversation shorter than its frame is never scrolled: scrolling it anyway
fed back into layout until AppKit gave up on the window. On touch with
no hardware keyboard, a tap on the box's controls doesn't raise the on-screen keyboard, and a short menu (+, a select)
doesn't take focus, so the keyboard stays as it was while it's open; with a hardware keyboard (an iPad's), menus take
the arrows and ↩ as on the Mac. Without a hardware keyboard, a tap anywhere on the history hides the on-screen
keyboard at once (a control tapped still does its own thing), and so does a drag that starts in the history once the
finger reaches the box or anything below it, the keyboard included (`KeyboardDismissal`: UIKit recognizers alongside
the history's own gestures; SwiftUI's tap waited out a possible double tap over selectable text, and the system's
interactive dismissal started only where the finger met the keyboard). Only focus goes; the box keeps its text. With a
hardware keyboard connected (`HardwareKeyboard`), neither takes focus from the box.
On the row's left are +, then the model and the thinking level (`ModelControls`: the model select searches the list,
each model with `provider/id` under its name; the thinking select, under the `ellipsis.bubble` that marks thinking in
the conversation, offers the levels the model supports, and is disabled for a model that doesn't reason), and for a new session where it runs and sandbox or host, all
`PitonSelect`s, each symbol muted like its chevron so the label reads first. On the right is Send, or while the agent works Abort and Steer: one solid button with two sides, the
symbol steering now and a caret opening its menu (Steer now, Follow up after), a rule between them. Every control in
the row is a `PromptControl`: one height (`prompt.control.height`), one padding and corner, neutral and muted
(`prompt.control.background`, `.text`); only Send and Steer are filled with the accent, Abort is in the danger color,
and Host in the warning color. A disabled control is neutral and muted whatever it is, its symbol in the tertiary text
color, so it reads (a faded accent didn't). The box's outline is neutral (`prompt.border.color`), focused or not; its
spacing is the theme's (`prompt.padding` inside, `prompt.gap` between images, text, and controls, thumbnails
`prompt.image.size`), and a conversation's box lines up with its cards in the conversation column. A
select opens the same `PitonMenuList` the picker's ⌘K opens, drawn over the whole window above the control
(`WindowMenu`), on its current value with a check at the row's end; its key (⇧⌘M, ⇧⌘T) opens it centered. When focus
comes back to the box (a menu closed), its caret is where it was, not all the text selected. Return (`steer`) sends, steering while the agent works; Option+Return (`follow_up`) sends, as a follow-up while it works; Shift+Return breaks the line. A queued message open in the box ("The queue") shows an "Editing a queued steer" or "follow-up" bar with Cancel above its text. A box is `enabled` or `disabled`: a disabled box keeps
its text, dimmed, and takes no input. On the Mac an enabled box holds keyboard focus whenever no modal is open: it
takes it as its screen appears (switching to a session, a new session with or without a prefilled prompt) and back
when the last modal (the palette, a picker, a sheet, a dialog) closes, when a click on the session list's empty
area moves focus to the list, and when its window becomes key again (back from another app or window), unless a menu
is open or another field (a question's pattern) is being edited; on iOS the keyboard comes up on a tap. A prompt
longer than the box's line limit scrolls with the trackpad and the mouse wheel while the pointer is over it, and a
scroll over a prompt that fits goes on to the conversation.

Window layout (`SessionLayout`): the session list is the split view's sidebar at the window's left edge. Beside it,
the conversation and the prompt box keep to one conversation column, at most `[layout] column_max_width` wide (the host's
`config.client.toml`, per device; unset 860 pt; Settings > Appearance > Layout), so a wide window leaves room around
it instead of stretching lines. The column is centered on the window, not on the area beside the sidebar, so the
sidebar never pushes it off center (`ConversationLayout` in PitonKit places it from the window's width and the
detail's, never the detail's position: a navigation transition slides the detail, and a column read from its moving
position re-wrapped its text on every point of a slow back swipe, so the conversation jumped under the finger): when the
area can't hold it centered, it moves only as far as it must, and only then narrows. The conversation's scroll
view still spans the whole area, so it scrolls with the pointer anywhere; only its content keeps to the column. It
shows no scroll bar (`.never`): with a mouse connected, the Mac's scroll bars are always shown and take room, a bar
down the middle of the window beside a centered column; the ↓ button above the box goes back to the end. A new
session's screen and a session that isn't live keep to the same column. The selected session's widgets (below,
"Session widgets") go with it in a side panel, its content starting at the very top of its column, where the
conversation's area starts under the toolbar:

- **Mac:** docked to the column's right edge, `layout.panel.width` wide; the column stays centered on the window and
  the panel hangs off its right. When the window can't hold both, the column moves left as far as it must, then
  narrows; when it would get narrower than `layout.column.min.width`, the panel isn't shown. It's shown only beside a
  conversation: a live session. A centered screen (a new session, a session being created, failed, or stopped) or no
  selection has none, on touch too.
- **Touch (iPhone, iPad):** the column is centered alone, and the panel slides in over it from the right edge, at
  most 85% of the width, over the scrim: a leftward swipe starting anywhere over the conversation pulls it in
  following the finger (past half or flicked, it opens), as a rightward one anywhere goes back to the list; a
  rightward swipe anywhere or a tap on the scrim puts it away. The swipe begins only once the finger moves mostly
  sideways that way, so the conversation's vertical scroll and the back swipe keep theirs (`PanelSwipe`, a UIKit pan); it
  never begins over something that scrolls sideways (tool output, an image strip), and while the panel is open its
  push comes before the back swipe, so closing it never also goes back to the list. The session's "…" menu has Context to open it (not the list rows' menu, which acts on
  sessions that may not be shown). Changing the selection puts it away. Esc and ⌘W close it as a modal.

#### Session widgets

What's around a live session, in widgets (`SessionWidgetsView`, `Widgets.swift`; `PitonWidget` tiles in the session
cards' style): the ones `[session] widgets` lists for the device, in that order (unset: all five), each Default or
Extended as its entry says (`{ name = "diff", extended = true }`; a name alone: Default). The list is one setting per
device section (`SessionWidgetList` in PitonKit); Settings > Appearance > Session Widgets (`WidgetChoice`) shows, hides,
moves, and extends widgets by writing the whole list of the section in effect, a widget with no option set by its
name, so switching one back leaves the file as it was. A widget's header button switches its mode in that session
alone, kept in the app's memory until it quits (`SessionWidgetModes`); the setting is never written from there. A
widget with nothing to show is left out.

- **Work:** what the session works on.
  - **Current item:** the latest item the session took up (`session_tracker_items`: the one it was created for, then each
    Task its workflow tools start or resume), until it takes up another; a shipped item stays current, Done with its
    PR merged. Its reference and Status (a click opens it), its Phase, and its own pull requests (one as a row,
    several as a sublist), each with its state. Extended adds the published plan and each PR's checks.
  - **A parent's children:** an Epic's or parent Task's Work lists its children in plan order, planned and started,
    each with its Status and its latest PR's number and state; the `Tasks` row counts them (`3/5 done`, canceled ones
    left out of both). The default shows the open ones; extended shows them all. A grandchild shows under its own
    parent Task, not the Epic.
  - **Branch row:** the checked-out branch flowing into its base (two badges, names as written), or `Base main` on the
    base itself (a worker back on `main` after shipping) or a detached HEAD; `Base` stays whole and a long base name
    (an Epic's umbrella branch) is cut with …. With no item, Work shows only the base;
    with no item and no base, there's no Work widget.
  - **History** (`WorkHistory`), last, only when the session took up more than one item: one flat list in the order it
    took them up, the first its main item, the last its current one (`Now` while it's open), each with its pull
    requests under it and their state. A finished one (Done or Canceled), the current one included, shows its Status
    and when it finished, from the change log (its latest PR's state change, else its Status's); an earlier open one
    its Status. A click opens the issue or the pull
    request. The default shows one row, `History  3 tasks / 4 PRs` (each item and pull request counted once; the core
    counts them); extended shows every item. History rows show what's kept; the live read doesn't cover them.
- **Diff:** the total diff of what would ship: against the merge base of `HEAD` and `origin/<base>` (a worker's
  recorded base, else the source's default branch), with uncommitted and untracked (not ignored) files counted in;
  `+added −removed` and the file count. Extended adds the biggest files, how many are uncommitted, and the branch's
  commits ahead and behind. With nothing to ship (no changed file, committed or not) the daemon sends no diff, so the
  widget is left out.
- **Context:** the context window's use (pi's `get_session_stats`). Extended adds the session's tokens, cost, and tool
  calls.
- **Limits:** the account's 5-hour and weekly use (below), with when the report came.
- **Zones:** a meter's bar is neutral (`meter.normal.color`) in its normal zone, yellow in warning, red in danger. The
  daemon decides each bar's zone from the host's `[zones]` (in percent, `warning` below `danger`) and sends it with
  the value; the apps only color it. The window defaults to 80 and 90, tuned for 1M-token windows where pi compacts
  at about 98% (16k reserve): yellow at 800k, red with about 84k left. The limits default to 70 and 90. A changed
  `[zones]` applies at once: live sessions re-zone their window, watched ones get their limits again. Zones by model
  or by tokens are for later.
- **Environment:** three tags, Sandbox (profile and presets on hover) or Host, the clients (each by the name its app
  sends, and attached RPC clients), and fnox (the secrets this session's proxy uses). Extended shows a named row per fact
  (the sandbox and its profile, the clients and their count, the proxy), each fact's items under it as a wrapping cloud
  of badges (`PitonFlow`): the presets, each client by name with its kind's symbol (the kind in its tooltip), each
  secret the proxy injects.

A click anywhere on a widget's header switches its mode; its mark is a flat chevron (about 41°, flatter than SF Symbols'
`chevron.down`) that bends into a flat line when Extended. A widget whose extended form would show nothing more (a Work widget without a plan,
checks, finished children, or History to add; a Diff widget without files or a footer; `SessionWidget.extends(in:)`) has no
chevron and its header switches nothing. Tooltips are Piton's, drawn over the window in the menus' colors and never
taking a click: on the Mac after the pointer rests briefly, gone when it leaves; a click on the view, or a tap on touch,
toggles it (on touch it also hides after a few seconds). Where the click is the container's (`TooltipTap`), the Mac
shows it on hover alone: a mode-switching header's age and warning mark (a tap on touch still toggles them), a link
row's cut label (on touch the tap opens the link). A text cut off with … shows in full in one, only while it's cut. The Work and Limits headers show their last update as an age (`2m ago`), the time in its tooltip
(`Updated 10:42`); the age ticks every minute, like a session card's time (`PitonWidgetNote`). On the Mac the pointer turns into a hand over a clickable row or header. A widget whose facts are old (the Work widget after a failed tracker or
forge read) shows a warning mark beside its title; its tooltip, a tap on touch, says what failed. The Context widget's
cost is in US dollars, `$104.53`, whatever the device's region. Clients name themselves in their hello (`client`),
which the Environment widget shows: the Mac app sends its computer name (System Settings > General > About), so two Macs read
differently. The iPhone app sends `UIDevice.current.name`, which iOS reports as the model's generic name ("iPhone")
unless the app has Apple's user-assigned device name entitlement, which it doesn't; there's no separate label
setting.

The daemon builds it (`session/context.rs`, `daemon/context.rs`) and sends `context` lines to the session's watchers
whenever it changes; a session nobody watches costs nothing. Facts come from where they live:

Every read follows an event, never a timer:

- a watcher comes, or a run settles;
- while some app watches, a change to the checkout's Git state (`HEAD` and the index in its Git directory, refs and
  `packed-refs` in the common one, from `git rev-parse`, so a linked worktree works). Git's lock files are ignored,
  and the daemon's read-only Git runs with `GIT_OPTIONAL_LOCKS=0`, so its own reads never set the watch off;
- a relation a session's workflow tools record (any relation request that writes, on any session of the project): the
  project's watched sessions read again, and the session list is sent again;
- a write through the project's tracker or forge MCP server: the pi package's MCP extension sends `changed` with the
  server's name on `agent.sock` after a call to a tool not marked `readOnlyHint` succeeds, and when that server is the
  tracker's or forge's (`tracker::role_servers`), the daemon drops their cached answer and reads again. Writes to other
  servers change nothing.

Reads are debounced 2 s per session and run off the session's task. Changes made elsewhere (CI checks finishing, a
merge on github.com) show at the next of these events.

- **Database first:** when a watcher comes and when a relation is recorded, the daemon first sends the context from
  what's kept (the relations and Git, no live read), then reads live after the debounce. Each build is numbered before
  it reads, and an older one is never sent over a newer one. The Work header's age (`checked_at`) is the newest live
  read that confirmed the current item's Status or Phase or its own PRs' state or checks; while only workflow tools
  reported them, there's none.
- **Local** (on every read): the session's items (`State::session_tracker_items`), and the work relations for its current item
  (`State::work`: the plan's page, its PRs in the order they were recorded, a Task's parts included, and a parent's
  children in plan order, each with its latest PR), with each item's and PR's kept state (see "Relations"), Git (`project/diff.rs`, with the daemon's read-only Git: no
  hooks or fsmonitor run), pi's stats, and the session's own state.
- **Live** (only while some app watches, with the tracker's and forge's MCP credentials as the creation route reads
  them, `tracker/live.rs`): the current item's and its children's Status and Phase (one query per tracker, an alias
  per item; a child the tracker answers as missing, deleted or transferred, is left out and logged, while the current
  item missing fails the read), the current item's own PRs' and each child's latest PR's state and checks, kept in the relations as a read
  (a Status or Phase name mapped to the workflow's lifecycle and Phase by the tracker's configuration; a Status it
  doesn't list is kept by name, a Phase it doesn't list as none). A value that differs from what's kept replaces it
  and is logged. With a GitHub tracker and forge, the forge's credential also reads each listed issue's part PRs, in
  one query beside the PRs' (also when no PR is listed): the PRs in the forge's repository whose body has the line
  `Part of #N` (`Part of owner/repo#N` from another repository) on the issue's timeline (its first 100
  cross-references), the rule restore uses. Each one the relations don't have becomes the next part of the item's Task,
  planned or started (finished ones in the order they closed, then open ones), so a part shipped from another checkout
  shows without a restore; one recorded for another entity stays there. An Epic's or parent Task's item records none.
  The workflow pairs its finished parts with these PRs by branch. A session's read is reused for a minute while it
  covered every item and PR listed (the part PRs it found included); a newly listed
  item or PR, or a write through the tracker or forge, reads again (a read already running when the write lands keeps nothing). A
  failed role writes nothing, so the kept values stay, and the Work widget shows the problem. The widgets show what's
  kept, named as the tracker names it.

**Limits** come only from the turns sessions already make: the pi package's status extension publishes
`status:limits` with the provider's windows, the provider, and `at` (when the report arrived, kept when it's re-sent on
a session start or model switch). The daemon keeps the newest report by `at` per account (`session/limits.rs`), so
spending in one session updates every Limits widget of that account, and an old report re-sent never replaces a newer one. A
window past its reset time shows as reset; a report older than 15 minutes is dimmed. Nothing asks a vendor for usage:
there's no usage request, and no credential is read.

An **account** is where the session's credential comes from (`session/scope.rs`), decided at launch: a fnox secret (its
name, type, and defining file, as `fnox list --sources` prints them; proxy rules copied into another file name the one
secret: one account), else a credential variable in pi's environment (its name and the file that set it), else the
provider's login directory (`claude-code`: `PI_CLAUDE_CODE_CONFIG_DIR`, `CLAUDE_CONFIG_DIR`, `~/.claude`;
`openai-codex`: pi's agent directory). Never a value: nothing reads, hashes, or stores a credential. When sources can't
tell two accounts are one they stay apart (less fresh, never wrong); with more than one account for a provider, the Limits
widget names which. Left out: an account re-logged in the same directory shares the old one's numbers until its next turn.

Creating a session keeps one layout from the submit until the session is live: centered where the conversation will be,
its project, checkout, its item's reference, and "host" when it runs outside the sandbox, on one line (`SessionHeader`;
sandbox, the default, isn't named; the window's title has the item's title),
then what's happening under them, and the prompt box at the bottom (`CreationProgress`, `SessionStateView`). A new
session's prompt shows the same header centered alone, so submitting only adds the status under it.
Submitting disables the box, keeping its text, and shows the progress at once, before the host answers: an
indeterminate `PitonProgressBar` under the running step's status, "Generating title…", "Preparing the worker…", then
"Starting the agent…" for both launching it and sending it the prompt (a step the session doesn't need isn't run, so
its text never shows). Once live, the conversation takes over with the same box in the same place. When a step fails,
the text is back in the box, enabled and focused, and the error shows where the progress was, with Discard; sending
from the box retries. A failure that asks something first (approving the protected files a new worker's update
writes, deciding the project's trust) asks it in a dialog (`PitonDialog`) over everything, its primary button focused,
and the retry runs after the answer. A failed resume has no box: its error comes with Retry and Cancel. A stopped
session shows Resume there. The trust question is that dialog wherever it's asked: choosing a project in the
new-session flow, a new session's submit, and a failed run's retry. Every prompt box (a new session's, a live one's, a failed run's) saves its draft after a pause in
typing. Text typed in a box and not saved yet (a save in flight, a failed one) is never replaced by the host's copy: the
box follows the host's copy (another device's text, the draft sent or deleted) only while it shows what was last saved,
and another device's later save wins only when this box's save reaches the host. A save the connection loses is kept
by the store and sent again after reconnecting, after the outbox, with when it was typed ("Lost replies"); a message
sent from the box drops its session's older kept saves, as the host drops the draft. A session has one draft on the host,
under the key of whichever box made it, and another key for it replaces it (images and all). A session's box that
opened before another device made its draft joins that draft when it shows up (`PromptDraft.follow(session:)`): it
takes its key, so its next save and image go to the same draft, and text typed here stays and saves into it. Before,
the box kept its own key: attaching an image on the iPad to a draft started on the Mac made a new draft that replaced
the Mac's, its text gone and the Mac's thumbnails asking for images no longer there. The session view's toolbar menu and the list's context menu offer what applies to the session: Rename; Stop,
Resume, Discard, or Cancel Resume; Delete Session (confirmed); and for a session in a worker, New Session in This
Worker and Delete Worker. That opens a confirmation from
`worker.delete_check`: plain when only the asking session is affected, otherwise naming the running sessions that will
stop, the ones that move to History, and the work that will be lost, with a "Delete all worker sessions" toggle. The
project's History resumes and deletes its entries; archived ones show as `archived · <worker>`.

#### Lost replies

A connection can drop without either end closing it. On a phone whose traffic goes through a VPN app's local proxy,
the app's leg to the proxy stays open when the proxy's leg to the Mac dies: the daemon sees the reset at once, the app
hears nothing. So the apps' `Connection` checks liveness itself (`Connection/Liveness.swift`): anything heard (a line,
or bytes of a long transfer moving) counts as life; after 5 s of silence, or a request 3 s without its reply and nothing
heard since, it pings, and a ping unanswered in 3 s ends the connection. A large message (an image) goes out whole and
a ping waits behind it, so each one holds the ping back for its size at 64 KiB/s, and an image reply for 20 s. A ping
still unanswered after 1 s makes the link `unresponsive` (the first ping after the phone wakes its radio often takes a
few hundred milliseconds, and a slow answer isn't shown). Coming back to the foreground, a ping unanswered after 300 ms
opens a replacement connection beside the old one, and whichever answers first is kept. Reconnect delays grow from 0.5 s to 15 s with
±20 % jitter, and start over on returning to the foreground or a network change.

The store's link (`Sessions/Link.swift`) is one state: `offline` (no network; no attempts), `connecting`, `connected`
(only once the session list and every watched session's catch-up or snapshot arrived), `unresponsive`, and `retrying`
(with when the next attempt is due). A request the connection loses is `notSent` (it was never written) or
`unconfirmed` (written, its reply lost), and each kind follows one rule, decided by the path the store sends it through:
draft saves and outbox messages are sent again once the link is connected again (the daemon settles a repeat by key and
time, or by message id); reads are retried once on the next connection; watches are redone by every reconnect; other
changes fail, saying which of the two happened. A prompt box shows the host's refusals (`DraftRefusal`), not a change
lost to a drop: that one is sent again, and the link says what happened.

The apps show the link over every screen (`Sessions/LinkNotice.swift`, drawn by `.linkNotice(store)` at each window's
root), floating, so nothing moves when it comes and goes: a 2 pt line along the window's top edge (under the status
bar), its color and motion the state (connecting, an accent sweep; not answering or waiting for the next try, a warning
pulse; a try running, a warning sweep; no network, steady danger), and under it a chip with the words, all one height.
Waiting for the next try reads "Reconnecting in 8 s", counting down, and "Reconnecting…" while a try runs; a wait
under 3 s (the first quick retries) shows no number, so a short outage shows one steady label.
Connected shows nothing; connecting shows only after 1 s, so a quick connection doesn't flash; an attempt while a
problem shows stays that outage. The chip stays as long as the problem; its ✕ closes it until another problem (or a
tap on the line), and "Connected" shows for 2 s after a problem. A tap on the chip opens the details: the host, the
attempt and its error, when the next try is, what waits on this device, and Reconnect now (`wake(.user)`). A Mac host's
words name its daemon ("Daemon not running · retrying in 8 s"), and it never shows no network.

A box shows its session's unsent messages (not the queue: those the host has) in a tray at its top, "Not sent" while
the link is down, "Sending" while it goes, or refused with the reason; once the host has one, it shows in the
conversation. Edit takes one back into the empty box, with its images (still in its draft), and Delete drops it with
them; both only for a message the host can't have: never written to a connection (recorded on the device before each
write), or refused. One whose send went out and whose reply was lost goes again. A box's refusals and "Updated from
another device" float just above it, over the conversation, instead of in its controls row.

What the host hasn't confirmed is one queue in the store (`Sessions/UnsentWork.swift`), in the order the user made it:
messages, images added to or removed from a box, and a box's text (the last save of each). It's delivered oldest
first, one at a time, whenever the link is connected: the host gets a box's images before the message that sends them,
and a message before the text typed after it in its box (sending ends the draft, so the box's earlier text saves go
with it). An image added to a box shows at once, waiting, and is uploaded under its own id, so a repeat after a lost
reply adds nothing; removing one that never left the device just drops it, and one whose upload went out is removed
from the host too. The queue is kept on the device ("Client storage"), so it outlives the app.

A connection can also drop after the daemon passed a message to pi but before the reply arrived (a phone losing signal),
so the client can't tell whether it was delivered. The apps keep every message in an outbox until it's confirmed and,
after reconnecting, send it again with the same `message_id`. The session remembers its last 256 message ids: a repeat
of one pi is still answering waits for that answer, a repeat of an accepted one gets the same reply without reaching
pi again, and a refused one is forgotten so a retry tries again. Abort and dialog answers need no id: aborting twice
is harmless and a second answer is already refused.

A view client counts as a session client (writer rule). Not yet: devices/presence.
An app opens the sessions it creates from its own reply; asking the apps to open a session something else created
(an agent, the CLI) is #427's.

#### Code highlighting

The daemon highlights code for the apps (`cli/src/code/`), so every client shows the same thing and the apps carry no
grammars. Tree-sitter's grammars parse it; each grammar's highlight captures map onto one fixed set of meanings:
`keyword`, `type`, `module`, `function`, `variable`, `property`, `constant`, `number`, `string`, `escape`, `comment`,
`operator`, `punctuation`, `tag`, `attribute`, `label`, `heading`, `link`. A run without a meaning is plain: prose
(Markdown paragraphs, HTML text) and Bash command arguments. Where a bundled query leaves identifiers, module paths,
operators, or punctuation uncaptured, or captures them too broadly, Piton adds its own patterns around it
(`code/highlight.rs`'s additions). The wire carries meanings, never colors: themes color them
(`color.syntax.<meaning>`), and PitonUI's code view draws them.

- **Languages:** Rust, Swift, TypeScript, TSX, JavaScript (with JSX), Lua, Python, Bash, JSON, TOML, YAML, Markdown,
  HTML, CSS, Go, C. A name resolves case-insensitively with common aliases (`rs`, `ts`, `js`, `py`, `sh`, `zsh`,
  `yml`, `md`, `h`, …); a file by its extension or shell startup name. Anything else comes back plain: there is no
  guessing. Markdown highlights its fenced code by the fence's name and its inline markup; HTML its scripts and styles.
  Adding a language is its grammar crate, a `Language` variant, and its queries (`cli/Cargo.toml` says where).
- **Lines:** code comes back as lines of runs `{text, meaning?}`, split on `\n`; a comment or string spanning lines is
  a run on each line, so every line can be drawn alone. Runs carry text, not offsets.
- **Bounds:** code over 2 MB, or that takes over 2 s, comes back plain. A grammar is loaded on first use (Swift's takes
  about 180 ms). All of it runs on blocking threads, never a session's task, and results are cached by content
  (16 MB of code). The apps cache replies too, and ask once per finished block.
- **File reviews:** a pending dialog in pi's file review format (pi's `write` and `edit` reviews, the daemon's
  protected writes) carries `review {path, language?}` in the session state, so the apps show it without parsing its
  title. `session.file_review` returns its diff:
  - `files` when both versions of the whole file are known: a protected write's `current`, or the file read from the
    session's workspace (resolving symlinks; nothing outside it is read) that a write replaces or an edit applies to
    exactly (each `oldText` found once in the LF-normalized file, none overlapping, as pi's edit tool matches). Each
    line keeps the meaning it has in its whole version, so a hunk never starts inside a comment or string. Unchanged
    lines more than 3 from a change fold into gaps. The line diff (Myers) has a 2 s deadline, past which it is coarser
    but still correct.
  - `hunks` otherwise (the file is outside the workspace or unreadable, an edit that only pi's fuzzy matching would
    apply, a file that changed since): each replacement's own text, highlighted by itself.
- **Tool diffs:** an `edit` or `write` call in the conversation shows its change through `session.tool_diff`, in the
  same shape and with the same reading rules (`cli/src/session/file_change.rs` owns both). Until the call made its
  change (pending, running, failed, rejected, aborted), the earlier version is the file now, as for a review. Once it
  did (`done`), an edit is taken back out of the file (each `newText` found once, none overlapping, replaced by its
  `oldText`), so the diff keeps the file's own line numbers; when that fails (the text changed since, or the edit
  deleted it), `hunks`. A finished write's earlier content is gone: every line shows as added.
- **The apps** draw every piece of code from the same text (`CodeText`): lines of runs in the code font in one native
  text view (TextKit 2), with optional line numbers (one, or a diff's old and new), diff markers and backgrounds drawn
  beside the text, folded gaps, and sideways scrolling. A selection spans the whole file or diff; numbers, markers, and
  gaps are never part of it or of a copy. Tool diffs and the file review card use PitonUI's `PitonCode`; a message's
  code block is drawn natively inside the message's text (`CodeBlockView`). PitonKit's `CodeRow` turns a `code.highlight` reply or a review's diff into its rows.
  The file review card shows the path at once and the diff when it arrives; Accept and Reject work while it loads or
  when it fails.

### Remote access (tailnet WebSocket)

The `view` protocol also runs over WebSocket on this Mac's tailnet addresses (`[integrations.tailscale] port`, default 7357), one
text frame per message, plain `ws://` (Tailscale encrypts the traffic). A message or frame may be up to twice the
image limit (40 MB): a 20 MB image's base64 fits, and one somewhat over reaches the daemon, which refuses it with the
reason; the library's default (16 MiB) dropped the connection on a photo of about 12 MB. A read error is logged with the
client's name. `cli/src/apps/tailnet.rs`,
`cli/src/apps/websocket.rs`.

- **Client transport:** the apps use the system proxy settings, as any app does (diagnostics log which proxy iOS
  picks; see `docs/logging.md`). Traffic still uses Tailscale's VPN routing/encryption; it isn't ordinary public web
  traffic. Every terminal path
  invalidates its URLSession (failure, deadline, cancellation, remote close, or explicit close), releasing the delegate
  before another reconnect can accumulate retained sessions.
- **Who gets in:** before the WebSocket handshake, `tailscale whois --json <peer>` identifies the device. Accepted only
  when it belongs to the same Tailscale user as this Mac, isn't tagged, isn't shared in from another tailnet, and
  isn't this Mac itself. Refusals are logged with the reason; the peer sees the connection close.
- **Why not this Mac:** sandboxed agents can open network connections, and through the tailnet address they'd look
  like the owner. Local clients use the Unix socket (`0600`; the sandbox denies connecting to it). Never add a localhost or
  token path to the WebSocket: the identity check is the only way in.
- **Only `view`:** an `rpc` or `control` hello over the WebSocket is closed (no remote `piton attach`).
- **Dead connections:** a phone that loses its network sends no close, and its TCP connection would linger for many
  minutes. The daemon pings every client (`[integrations.tailscale] heartbeat`, default 10 s) and drops one that answers none of
  three pings in a row. The apps ping too (every 15 s) and reconnect when a pong doesn't arrive within 10 s.
- **Unnoticed drops:** a connection can die while the phone is suspended in the background or when its network changes,
  and through a local proxy the phone's side stays open: writes seem to succeed and requests wait for the next pong
  timeout (up to 25 s). So the iPhone app checks the connection when it becomes active and when the network path
  changes: a ping with a 2 s deadline, reconnecting at once when it isn't answered. A store waiting to retry retries
  immediately.
- Without Tailscale (not installed, not running) the daemon logs it once and serves local clients only, trying again
  every `[integrations.tailscale] retry` (default 10 s): at login launchd can start it before Tailscale is up. Once listening, it
  checks every minute whether this Mac's tailnet addresses changed and listens on the new ones.
- Tests use a fake `tailscale` CLI (`cli/tests/fixtures/fake-tailscale.sh`) that puts the listener on loopback.
- macOS firewalls (Little Snitch) hold incoming connections until allowed. `mise run cli:install` signs
  `~/.cargo/bin/piton` with the team's Apple Development certificate (identifier `com.alex35mil.piton.daemon`), so its
  code identity stays the same across rebuilds and a rule for that path keeps matching. Allow incoming TCP on port
  7357 from the tailnet ranges (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`); the identity check (Tailscale `whois`) is
  Piton's own, the firewall rule only lets the connection reach it. Debug builds (`cli/target/debug/piton`, tests)
  aren't signed and don't need the rule (tests listen on loopback).

### Protocols

Both run over the Unix socket (local, `0600`); `view` also over the tailnet WebSocket (see "Remote access"). Framing
is one JSON object per message (JSONL on the socket, one per frame on the WebSocket).

Every connection starts with a hello declaring its protocol:

```json
{"type": "hello", "protocol": "rpc", "version": 1, "workspace": "/abs/path", "client": {"name": "nvim"}}
{"type": "hello", "protocol": "view", "version": 1, "client": {"name": "iPhone"}, "device": "iphone"}
```

- **`rpc`:** after the hello, raw pi RPC for one session. Used by `piton attach`. Possible later over the tailnet.
- **`view`:** Piton's control and view protocol (the full list is in "The `view` protocol"):
  - `sessions.list` (every session in any state), `sessions.subscribe` (list changes);
  - `projects.list`, `project.favorite`, `project.open`, `project.workers`, `project.sessions`; `draft.save`, `draft.retarget`;
    `session.create`, `session.retry`, `session.resume`, `session.discard`, `session.rename`, `session.stop {id}`;
  - `session.watch {id, from?}` → snapshot (or a catch-up) + changes, `session.unwatch`, `conversation.history {id, before, limit}`;
  - `session.send {id, message_id, text, images?, mode: prompt|steer|follow_up}`, `session.abort {id}`,
    `session.answer {id, requestId, value|confirmed|cancelled}`, `session.decide {id, question, answer}` (a Piton
    question's typed answer);
  - `workspaces.tree`; later `devices.register {apnsToken}`, `presence {id?, foreground}`.

  Commands map to pi RPC commands, so pi sees the same thing whichever client sent it.

Versioned from the start; schemas are defined in Rust and mirrored by hand in Swift. The daemon test `fixtures` writes
real protocol messages that PitonKit must decode, and fails when they're stale, so drift between the two shows up in
tests (see `docs/development.md`).

### Notifications

Attention is derived from the event stream:

| Trigger | Notification |
| --- | --- |
| `agent_settled` | finished, with the first line of the last reply |
| dialog `extension_ui_request` | needs input, with the dialog title |
| run failure, retries exhausted | failed |
| pi exited unexpectedly | exited |

- Channels are pluggable: APNs first (direct from the Mac, no relay; needs an Apple developer account), Telegram
  optional.
- iOS notifications offer an inline reply that sends a follow-up or answers a dialog without opening the app.
- A notification is skipped when the session has an active client: a `piton attach` connection that sent recently, or a
  Swift client in the foreground on that session.

### Keep-awake

- While keep-awake is on and any session is live (working or idle), the daemon holds a prevent-idle-sleep power
  assertion (`caffeinate -i`), so the phone can reach sessions it might want to steer; released when the last
  session ends. Idle sessions count: a Mac that slept with only idle sessions made the phone lose access
  (2026-11-08). The display may still sleep and the screen lock; the daemon and Tailscale keep running.
- On/off: `keep_awake` in `config.host.toml` (default on), or `config.host.local.toml` to keep frequent toggles out
  of a dotfiles diff; the apps toggle it (`settings.set` on `host` `keep_awake`, the macOS menu bar item and Settings >
  General on both platforms), and a hand edit applies at once.
- Lid closed on battery without an external display sleeps regardless. For that, `piton-sleepd` toggles
  `pmset disablesleep` while agents work: it accepts XPC only from the signed daemon, restores normal sleep when the
  connection drops, and enforces a maximum duration and a low-battery/thermal cutoff.
- The helper needs the app bundle; the bare daemon gets only the assertion.

### Logging and agent access

The Info level records essential events; opt-in Debug adds detailed traces and expires after an hour by default unless
explicitly kept on. The apps retain bounded files alongside Apple's unified logger. Host logging (the
Mac app, the daemon, and a separate paired-iPhone collector) follows the daemon: `[debugging] log_level` in `config.host.toml`
is the default, and `daemon.logging` (the Mac app) or `piton logging` switches it until it expires or the daemon restarts.
The policy is part of the pushed daemon state. The phone's capture setting is a device setting, local
to the phone, and works offline. No logging control changes pi's settings, uses its RPC channel, or restarts sessions.

Settings ownership: each setting lives in exactly one place; see "Configuration and state" below.

Settings UI: one view per section, shared by both apps; only the container differs. The Mac has a Settings window (⌘,,
also in the menu bar item) with a sidebar: General (keep-awake, daemon version), Appearance, Keyboard, Logging (host
level). It
follows System Settings' geometry: a fixed width (715 pt, sidebar 215 pt) and resizable height, and Esc closes it, after
anything inside that uses Esc first (a search field, an open select). The phone has a Settings tab next to Sessions:
General, Connection (the Mac's address), Appearance, Keyboard, Logging (the phone's capture). Before an address is set, the phone
opens on Connection. The tab bar shows only at the top level, not inside a conversation. The iPad, when its window is
wide enough for two columns, has no tab bar: one split view whose sidebar switches between the sessions and the
settings sections (the phone's) with a Sessions | Settings switcher at its bottom, and whose content is the selected
session or section. Each keeps its selection while the other is shown, and the session stays watched. A narrow iPad
window (Slide Over, a narrow Split View) gets the phone's tabs. Settings use the system's
type, and each row carries its description under its title, as System Settings does, instead of section footers.

Conversation: an assistant message shows its text, never its thinking. Its text renders as Markdown (`PitonMarkdown`)
in one native text view per message (TextKit 2: `NSTextView` on the Mac, `UITextView` on iOS), so the system's drag,
⌘A, and copy span the whole message and never cross into the next: SwiftUI selects within one `Text` only. Headings,
paragraphs, lists and task lists, quotes, rules, and tables that fit the message's width are its text; list markers,
task boxes, quote bars, rules, table lines (an outline, a line under each row, and lines between columns, each drawn
once), and inline code's rounded fill (`markdown.code.background`, room on its sides, a selection showing through) are
drawn around it, so a copy has only the text as written (table cells tab-separated). On the Mac, a message's text view
takes the keyboard only once some of its text is selected (a drag, a double-click), so a plain click leaves the prompt
box's focus and scroll alone; the prompt box keeps only its own field editor's caret, since a window's text views'
selection changes all reach it. Code blocks and tables too wide for the message keep their own views inside the text and scroll
sideways: a selection that crosses one takes it whole, and its copy has the block's code or rows. Code blocks are
highlighted by the core once they're complete (code still streaming stays plain), each with its language and a copy
button. A complete `mermaid` fence is drawn as a diagram (flowchart, state, sequence, class, ER, and XY chart) in the
code block's panel, in the theme's colors, type, and line width (node labels at the footnote size), laid out once per source and theme by the vendored renderer
(`apps/packages/Mermaid`, beautiful-mermaid-swift over ELK); it scrolls sideways when wider than the message, its copy
button and a selection's copy give its source, its header's toggle icon shows its source in place (as code, kept
while the message's view lives), and its expand button, or a click (a tap) on the drawing, opens it in the Inspector. A fence still streaming shows as code; one the renderer can't draw (an unsupported type, a
parse error) shows as code with a short note after its label. Neovim shows the source.

The Inspector: one part of a session looked into on its own, in a view that takes the whole window: the sidebar is
hidden and the conversation is under it, still watched (`SessionInspector`: the session and what it inspects, a
diagram now; code at the session's checkout and diffs are later kinds). It's pushed on the detail column's navigation
stack, so the system's back closes it (iPhone's button and edge swipe), as do its bar's back button, Esc, and ⌘W;
showing another session closes it too. Its bar has a quiet back button, the kind's view switch
centered (a diagram's Diagram | Source, ⇥), and its actions at the end, drawn as the back button is (copy, ⌘C). The diagram opens at its natural size, the message's, from its top-left
corner: centered while it fits, panned by dragging (on the Mac, with the mouse) or scrolling when it doesn't. A pinch
zooms it out to the whole diagram in view or in to 4×, and a redraw keeps the zoom and the pan. The bar's
controls never take keyboard focus: every one has its key. It isn't a modal, and has its own keymap context, so
a later kind can give Esc its own meaning. The prompt box gives up focus while it shows.

Blocks sit apart, more around lists, quotes, tables, code, and headings than between paragraphs. The agent
message that ends a turn (the last before the next user message) offers a copy of its whole
text, on the turn's footer: leading the run's line after it ("⧉ Cooked in 1m 3s"), else under the message
(`SessionModel.turnCopies`). On the Mac it shows while the pointer is over the footer or the message, the latest turn's
always; on touch, always. A user message's card has a copy of its text as typed in its top-right corner, revealed the
same way. The app parses a message when its
text changes, one top-level segment at a time, so a streaming delta parses only the last segment. A user message
renders as Markdown too, each newline a line break (CommonMark's hard break), where the agent's single newline is a
space; so does a queued message, dimmed while it waits. The agent's header is pi.nvim's robot (Material Design Icons' `robot`, Apache 2.0, its notice shipped beside it),
"Agent", and the time; nothing in it animates. The run's line at the conversation's end carries the one live
indicator: its spinner, the verb, and "· thinking", muted, while the model thinks ("Cooking spaghetti… · thinking");
text being written and a tool running show right above it, so it doesn't repeat them. Notices and an agent message's error are rows by level (`PitonBanner`'s `.row`): the level's icon, the
message in readable text, the level's tint and a full-height marker. Consecutive tool calls form one block: agent text
(or an agent error) between calls starts a new block, and an agent message that only calls tools adds no break. It
takes two lines: its header (the number of calls as a badge, and the number that failed as a red badge when any did),
then where it stands (`ToolRunProgress`). While a call runs, its tool and what it works on (a command, a path; for
`codemode`, its newest nested call) with its time ticking, and a light sweeping along the block's bottom edge
(`PitonEdgeLight`, Core Animation, as the spinner), the marker in the accent. Once every call ended, what its calls
did (`ToolRunSummary`, from their `actions`): a clause per kind of action in the order each first shows, edits and
other tools named (three, then "+N more"), reads, commands, searches, fetches, and each MCP server's calls counted, a
review by its signoff ("Read 4 files · Ran 3 commands · Called GitHub 5 times · Edited view.rs, runs.rs · Used
publish_plan · Review: approved"), in the dim color, the marker dim, and at the right edge, where the running time was,
the calls' times added up (`ToolRunSummary.duration`, as precise as a row's): failures show in the red badge, and each
call's time in its row. A
run stopped mid-call reads "Stopped · …" in the warning color. Expanded, in a container that scrolls past 60% of
the conversation's visible height, each call is a row: a status dot, the tool, what it works on, and its `summary`
and time, finer under 10 seconds ("exit 101 · 9.2s", "42 lines · 52ms", "+1 −1"); a row opens to the call's full view by kind, as pi.nvim does: `read`
its path; `bash` and other tools their input and output, collapsed to the first input line and the last output line
when longer; `codemode` its script (10 lines), its nested calls (status, name, arguments, duration, error, and under a
call the view it declared: a review's signoff, counts, and findings, as below, without a card), and its output (5
lines), likewise; `edit` and `write` their path and diff in `PitonCode` (the first 20 rows until expanded).
A call that declared a view draws it instead of its kind: a review shows its signoff as a badge with its findings'
counts and each finding with its severity badge, id, and title, opening to its problem, use case, impact, resolution,
and any decision it needs. One view (`ToolCallView`) picks the renderer: the declared view, else the call's kind. A
block keeps its expanded state while calls join it, including when an earlier history page continues it. PitonKit
groups the items (`ConversationEntry`) and works out a block's progress (`ToolRun.progress`) as they change; the views
only draw them. Durations read as the core words them (`Durations`, pinned to `runs::human` by the `durations.json`
fixture). The grouping rule is the core's
(`cli/src/session/entries.rs`, which counts windows by it; "Window" under "Session view"), and PitonKit's tests check
it against the core's `entries.json`. The composer is a multi-line field: on a hardware keyboard (Mac, iPad),
Return sends (steers while the session works), Option+Return sends (a follow-up while it works), and Shift+Return
breaks the line; ↑ in an empty box opens the queued message closest to it. The on-screen keyboard's Return breaks the
line and the send button sends. The queue ("The queue") shows after the conversation's items, drawn as pending: a
"Queued · N" divider ("Paused · N" in `queued.paused.color` after an abort), then each message with a dashed outline
(`queued.border.color`, `queued.border.dash`), no fill, its text in `queued.text.color`, and its Steer or Follow-up
badge with a short state (next turn, after this run, paused). Its menu has Edit, Send Now (only while the agent is
idle: the state's `sendable`), Switch, and Remove; the one open in the prompt box shows `bubble.and.pencil` in the
menu's place, a plain indicator. Images show as thumbnails under a count
(`photo.on.rectangle.angled`, "N images"); pi's notes for the model about resizing or converting an image (`[Image:
original WxH, displayed at …]`) are hidden. A clicked image opens at its natural size in points (pixels over the
screen's scale), fitted to 80% of the screen's visible area on the Mac and to the whole screen on the phone. Both show
it the same way: one viewer over a dimmed backdrop, holding the message's images, with a counter ("2 / 3") and a close
button on top. On the Mac the viewer covers the whole screen in a borderless window above everything, so stepping
swaps the image in place; the image is centered across and a little above center vertically, but never higher than a
full-size (80%) image, which sits exactly centered. ← and →, or the arrow buttons at the screen's edges (shown for more
than one image), step through the images; Esc, ⌘W, the close button, or a click
outside the image closes. On the phone the viewer covers the app: swipe across to page, pinch or double-tap to zoom,
tap to hide or show the controls (counter, close button, status bar), swipe down to close, as in Photos: the image follows
the finger and shrinks a little while the backdrop and controls fade in place; released far or fast enough, they vanish
where they are and the image carries on off the bottom. Images are shown as pi stored them: pi shrinks an image
larger than 2000 × 2000 px or 4.5 MB (base64) before the model sees it and keeps only that copy (`images.autoResize`,
a model's `inputLimits.images.resize`), so a Retina full-screen screenshot opens at about 40% of the Mac's screen.

Look: design tokens and themes (#497). Views take every color, font, size, spacing, and shape from the theme in their
environment (`PitonUI/Sources/Theme/Theme.swift`), never constants. A token is a named, typed value (color, length,
number, font family, font weight, keyword) with a default; most defaults derive from other tokens (`{font.body.size} * 0.25`,
`{color.ink} @ 0.58`, `lighten({color.surface.base}, 2.75%)`, `mix(...)`), so sizes follow the body size and colors
follow a few base colors. The token catalog is the daemon's (`cli/src/config/model/theme/tokens.rs`).

Names follow one scheme, shared with the author's other apps: `color.surface.base/raised/overlay` (three steps up
from the background), `color.text.primary/secondary/tertiary`, `color.border`, and a role per meaning,
`color.<role>.fg/fill/on-fill` for accent, success, info, warning, and danger (on regular surfaces; behind a filled
element; on that fill; `fill` follows `fg`). Type is `font.body.*` and `font.mono.*` plus a size per Dynamic Type
style, shared by every screen, and a size per role: a kind of text the user sees, named for where it is
(`session-list.card.title.size`, `session.widget.text.size`, `conversation.message.text.size`,
`conversation.code.text.size`; small uppercase labels everywhere are `font.label.size`), derived from `font.body.size`
so it can change alone; the built-in theme sets the Mac's session names and widget text a point smaller. A role's other texts (a widget's values, a message's headings, tool output) and the
icons beside them keep their proportion to it; spacing stays on `font.body.size`. The apps resolve every style and
role into `Typography` once per theme (`TextSize`). Spacing `space.*`, the corner style `shape.corner` (`chamfer` or `round`) with each style's sizes
`corner.chamfer.*` and `corner.round.*` and the sizes in effect `corner.*` (they follow the style and are never set),
and controls `control.<part or state>.<property>`
(`control.disabled.opacity`). Components add `<component>.<part>.<state>.<property>`.

- **A theme is the whole look:** a file in `~/.config/piton/themes/<id>.toml` that sets any tokens (fonts, sizes,
  shapes) and holds palettes, its light and dark colors. Only palettes set colors, so switching between light and dark
  changes only colors. A theme extends another (`extends`, else the built-in `piton`) and sets only what it changes; a
  token it skips comes from the chain, ending at the tokens' defaults. A value can be per device section.
- **The built-in `piton` theme** is Graphite (a dark gray canvas #272B30, panels #2D3238 and #34393F, neon cyan as
  the only accent, green for done, red for errors and stopping, yellow for needs-input and host mode) and Midnight
  (the original near-black #0B0C0E / #111316 / #171A1D), both dark, and Light: near-black ink #14171A on a cool gray
  canvas #E8EBEE with lighter panels, the accent and status colors deepened to about 5:1 against the canvas (cyan
  #006E86), white text on an accent fill, and no glow on status dots. With no choice the apps follow the system:
  Light, or Graphite. Its corners are rounded: 4 pt on controls, overlays, and panels (`chamfer` brings back
  the cut-corner look, cut 6, 8, and 9 pt).
- **Choosing** (`config.client.toml` `[appearance]`, each per device): `theme`, `mode` (`system`, `light`, `dark`),
  and `light_palette` / `dark_palette` (unset: the theme's default). A theme with palettes of one appearance only uses
  them for both, so a dark-only theme stays dark.
- **Overrides** in the same file: `[appearance.tokens]` for every theme (no colors), `[appearance.overrides.<theme>]`
  `tokens` and `palettes.<palette>` for one theme. The text and code fonts are the every-theme overrides of the two
  font family tokens, and Settings > Appearance's Shape section (corners chamfered or rounded, and each size: controls,
  overlays, panels) the every-theme overrides of `shape.corner` and the sizes of the style in effect
  (`corner.chamfer.*` or `corner.round.*`); switching style shows that style's sizes. Unset, the theme's apply.
- **Resolution** is the daemon's: per token, the user's override for the theme (or palette), the every-theme override,
  the theme's chain, the default; references, functions, types, and cycles checked. Each client gets its device's
  resolved theme (both palettes) in `daemon.state` and caches it for offline start; the app picks the palette for the
  system's appearance. A selection that can't be resolved is reported and the app keeps the last good theme. The
  apps' look before any host is the built-in theme as the daemon resolves it, bundled with PitonKit
  (`Resources/built-in-theme.json`, written by the daemon's tests).
- **Contrast:** every built-in palette keeps WCAG's ratios (a test over `theme/contrast.rs`'s pairs: text 4.5:1 on
  every surface; the accent 3:1; status colors 3:1, accepted below 4.5 since one color serves text, icons, and borders;
  text on fills 4.5:1; a field's resting outline 1.75:1 and focus ring 3:1; each code color 4.5:1 on the base, raised,
  and overlay surfaces). A user's theme that falls short is used, with a warning in Settings > Appearance.
- **Code colors:** one `color.syntax.<meaning>` token per meaning code is tagged with (see "Code highlighting"), in
  every palette. The colors are Draftist's code theme: the dark palettes share its dark set, Light uses its light
  set; variables are a warm beige and modules a teal, deepened in Light. Plain code is the primary text color.
- **Selection** in lists, menus, and pickers is a neutral wash of the ink (`row.selected.background`), inset from the
  list's edges (`row.inset`), with corners concentric with its overlay's when the gap allows (`row.radius`). Only the
  keys select; a click or tap runs the row. The pointer shows a fainter wash (`row.hover.*`), and only once it moves
  over a row: a still pointer where rows appear or shift (results arriving, a folder opening) hovers nothing.

Three type voices: small uppercase letter-spaced labels and data in the code font, content in the text font. The text
font as default and the roomier reading line spacing apply to the session list and conversations, not to Settings.
Liquid Glass stays on system chrome (bars, alerts, menus): iOS 27 has no opt-out.

Fonts (Settings > Appearance): a text font and a code font, each the system font or any family available to the app,
scaled with Dynamic Type; they apply over any theme. Each is set through the host (`config.client.toml`, for every
device or per device section, the value for this device cached for offline start) or kept on this device only; a theme
names families in order of preference, and a family a device lacks falls through to the next, then the system font. Settings > Host shows every host setting with where it comes from. The Mac lists its installed fonts. On the phone, fonts the user owns
(a paid one like Berkeley Mono can't be bundled) are imported from .otf/.ttf files: copied into the app's Application
Support and registered for the process at launch. Fonts installed system-wide through configuration-profile apps need
the "Use Installed Fonts" entitlement, which the app doesn't have.

Keyboard and actions (#218): every operation that has a shortcut is an action (`AppAction`, `PitonKit/Keyboard/`), and
menus, the command palette, buttons, and shortcuts all run it through the window's `ActionHandler`. An action declares
its title, the context it runs in, and its devices (a Mac-only one isn't offered, bound, or shown on iOS); every
decision about one is an exhaustive switch, so a new action needs all of them before it compiles. Keys aren't part of
an action: the keymap binds them. The model follows Zed's (and Kiddo's planned keymap).

- **Contexts follow focus.** `app` is the window; views inside it add theirs while keyboard focus is inside them:
  `session_list`, `conversation`, and `prompt` (a prompt box, under `conversation`: Change Model ⇧⌘M, Change Thinking
  Level ⇧⌘T, Attach Images ⇧⌘A open its selects and file picker as a click does; Select Images ⇧⌘I focuses its
  images), and `inspector` (the Inspector, active while it shows whatever focus says: Close Inspector on Esc, Toggle
  Inspector View on ⇥; ⌘W closes it, and on the Mac ⌘C copies what it shows unless text is selected (then the Edit
  menu copies the selection), both before the window and Edit menus), and `picker` (any picker: ⌘T's directly) with
  each picker's own inside it, from its page while it's the topmost modal: `projects`, `tracker`, `workers`,
  `command_palette`. The tree is fixed in code; a diff view or picker adds a case under the context it
  lives in. An action can be bound in its context or any context inside it (Stop Session on `x` in the list).
- **Row kinds:** a picker whose rows differ declares kinds (`PickerRowKind`: `projects` has `project` and `folder`,
  `tracker` has `new` and `started`), each row says its kind, and each row action says the kinds it acts on. A key
  there can run each kind's own action (↩ continues on a project and opens a folder), so every action is named for
  what it does. Resolution takes the selected row's kind (`Keymap.resolve(_:on:kind:)`); a binding for one kind and
  one for every row layer by the same precedence, per key and kind.
- **The keymap is blocks.** `Keymap.defaults` is one list of blocks in Swift; the user's `[[keyboard.shortcuts]]`
  blocks in `config.client.toml` (all devices', sent in `daemon.state`, cached for offline start) follow it. A block
  has an optional `context` (an array of names, matching when each is on the focus path in order; absent: the
  window), an optional `device` (`mac`, `mobile`, `iphone`, `ipad`), an optional `override = true`, and `bindings`
  from a key sequence to an action's name or `false` (off), or, where rows come in kinds, a table from kind to either.
  A plain name of a row action binds the kinds it has. Several keys may run one action. Conditions beyond
  context and device (Zed's expressions) will be block fields.
- **Precedence:** of the blocks matching the focus path and this device, the deepest context wins, then the more
  specific device (`ipad` over `mobile` over none), then the later block (the file's after the defaults).
  One resolution (`Keymap.resolve`) decides every key.
- **Defaults:** New Session ⌘N (it replaces the Mac's File > New Window), New Session from Tracker ⌃N, and in the
  current project ⇧⌘N and ⌃⇧N, Stop Session ⇧⌘⌫ (the active session: the
  one selected and shown, after a confirmation), Command Palette ⌘P, Switch Session ⌘T, in the window; Change Project ⌘O in the
  new-session flow (Refresh Credentials has none: it
  clears secrets and restarts sessions), Next and Previous Session ⌥↓ and ⌥↑, in the window (not the session list: on
  the Mac the prompt box keeps focus, and the list never takes it), through the rows the list shows: drafts and
  sessions, a project's stopped sessions only while they're unfolded. In `prompt`, Send or Steer ↩ (`steer`) and Send
  or Follow Up ⌥↩ (`follow_up`), and Edit Last Queued Message ↑ (`edit_queued`), which runs only in an empty box
  with a queued message to open: otherwise ↑ goes on to the box (the caret). Cancel Editing Queued Message Esc
  (`cancel_edit`) runs only while a queued message is open in the box, as its Cancel does: otherwise, or while an input
  method composes, Esc goes on to the box. These two are the actions whose keys do. Shift+Return breaks the line and
  isn't an action.
  In `conversation` (so from its prompt box too), scrolling the conversation on screen: 15 lines up and down ⌥⌘↑ and
  ⌥⌘↓, one line ⇧⌥⌘↑ and ⇧⌥⌘↓, the latest turn's first and last agent response ⌥⌘← and ⌥⌘→, the bottom ⌥⌘B. ⌘↑ and
  ⌘↓ stay the box's own (the text's start and end), ⌥↑ and ⌥↓ switch sessions, and ⌃ with an arrow is the Mac's.
  In `picker`, Show Actions ⌘K, Show Menu ⇧⌘K, Change Project ⌘O, and the session picker's ↩. In `projects`, a project's
  Choose Project ↩, Empty Prompt in New Worker ⌘↩, in Source ⌥↩, Pick Tracker Issue ⌃↩, Empty Prompt in
  Existing Worker ⌥⌘↩, and Select Parent Folder ←; a folder's Open or Close ↩, Open →, Close ←. In `tracker`, a new
  item's Start Session ↩ and Edit Prompt ⌘↩, a started item's Switch to Its Session ↩ and Empty Prompt in Its Worker
  ⌘↩, and the tabs on → and ←. ↩ in `workers` and `command_palette`. Toggle Favorite, the copy and link actions, and
  the tracker menu's Empty Prompt in New Worker have no key.
- **Keys:** a chord is modifiers and one key joined by `+` (any order and case when read, written control, option,
  shift, command); a sequence is chords separated by spaces (`command+j u`). Keys are US-layout positions (names in
  `cli/src/config/model/keyboard.rs`), `f1`–`f20` included. On the Mac a key is matched by key code and shown with the
  character the current layout types there (`UCKeyTranslate`), so ⌘P is the same key on any layout. iOS can't
  translate a layout: it uses the US character with the system's automatic remapping, and recording maps the typed
  character back to a US key.
- **Sequences:** a prefix waits without a timeout, with "⌘J …" at the bottom of the window; Esc, a key that matches
  nothing, or a focus change cancels, and that key is dropped (`SequenceMatcher`).
- **Dispatch:** on the Mac a key monitor per window asks the keymap first and lets only unbound keys through to the
  menus and the focused view, so a context's `false` or override always wins over a menu's shortcut. On iOS the
  window registers hidden shortcuts for the active first chords (a plain key only while its context has focus), and
  while a sequence is pending an invisible view takes first responder so typing can't reach the composer.
- **Issues,** shown in Settings: a binding outside its action's context or kinds, one whose first chord is reserved,
  a first key a focused field uses (`FieldUse`: one without ⌘, ⌃, or ⌥ that types, edits (⌫, ⌦, ⇧↩), moves (the
  arrows, Home, End, Page keys), or closes (Esc), in a context that holds text; ↩, ⇥, and function keys are free, and
  a key that moves, edits, or closes may go to an action that gives it back when it can't run), or a sequence that's
  both bound and the prefix of another active binding isn't bound. Settings says which of them it is. A user binding that takes a key an earlier layer gives another
  action still applies, with a warning unless its block says `override = true`.
- **Reserved chords:** the system's (⌘Tab, ⌘Space, screenshots, ⌃ + arrows on the Mac) and the standard app-menu and
  text-editing ones (⌘Q, ⌘H, ⌘W, ⌘M, ⌘,, the Find menu, ⌘Z, ⇧⌘Z, ⌘X, ⌘C, ⌘V, ⌘A). Shortcuts the user defined in
  System Settings aren't read.
- **Command palette** (⌘P; a toolbar button on iOS): a picker over what can run on the focus path it was opened
  from, each action a row with every shortcut it has there as keycaps; ↩ (`palette_run_command`) runs it.
- **Pickers** (`PitonPicker`, its state `PickerModel` in PitonKit): a search field over sectioned two-line rows,
  and a footer with the picker's own menu on the left (when it has one) and the selected row's primary action and
  its actions menu on the right. Every row and page-menu entry is a keymap action (`PickerAction.action`); a key runs
  what it's bound to on the page's context and the selected row's kind, and does nothing on a row without that action.
  A row action's place sets its default key only: first ↩, then ⌘↩, ⌥↩, ⌃↩, written out in `Keymap.defaults`. ↩ is a
  real binding: the field's submit runs it, and a click runs it too (the row's first action when nothing is on ↩); on
  the Mac ⌘-click and ⌥-click run the ⌘↩ and ⌥↩ actions (⌃-click is the right click). In ⌘K and the footer the
  actions bound to ↩, ⌘↩, ⌥↩, ⌃↩ come first, in that order, and every other keeps its declared place, bound or not.
  `picker_show_actions` (⌘K) lists them all, `picker_show_menu` (⇧⌘K) opens the picker's menu; both menus are as wide
  as their widest entry, between the theme's `menu.width.min` and `menu.width.max`, so entries read in full. Esc closes an open menu, else
  goes back a step (a step keeps its own query and selection), else closes; ⌘W closes. The topmost picker registers
  with the window's `ActionHandler`, which gives it keys before the modal stack, while it's the topmost modal; on iOS
  its chords are hidden shortcuts, a key whose action gives it back only while that action can run.
- **Modals close with Esc and ⌘W,** every one: the palette, pickers (new session), sheets, the window's dialog
  (`ActionHandler.dialog`: the trust question, a new worker's protected files), the stop confirmation, the image
  viewer. Each joins the window's modal stack where it's presented (`.modalDismissal`), and
  the keys close the topmost, before the keymap sees them; ⌘W closes the window only when none is open. A new modal
  joins the same way.
- **Menus** show each action's first single-chord shortcut on the focused path, recomputed as focus moves; on iPadOS
  they're what the ⌘-hold overlay lists. The palette and Settings show sequences too.
- **Settings > Keyboard:** each action with its shortcuts as fields, grouped by context, with their issues, and an
  empty field to add one. "Applies to" picks the devices edits target. Click a field and type: each key is a chord,
  and a short pause saves the sequence (Esc cancels, ⌫ removes); the app's shortcuts are suspended meanwhile. A new
  shortcut is checked for every device the target covers: a conflict (the same sequence, or a prefix of it either way,
  for another action in an overlapping context) is refused, naming the other action. Removing (×) deletes the key
  from Settings' own block, or writes `false` in the binding's own context for devices at least as specific as its
  block's, so the `false` wins. Reset (↺) removes the action's keys and `false`s from Settings' blocks. A row action's
  key is written for its kinds: Settings works out the key's whole new value (keeping the other kinds' entries, a
  plain name when that alone says it), and a shortcut bound for one of several kinds says which. Edits go through `keyboard.edit`, which changes
  the last block with exactly that context and device and no `override` (or appends one) and leaves the user's other
  blocks and comments as written.

The independent collector uses Apple's paired-device file service, not Piton's WebSocket: it can retrieve logs of a
failed Piton connection when CoreDevice can still reach the phone. At Info it makes no device calls. It
preserves the last good snapshot with explicit freshness metadata, and agents get read-only access to the log-only
directory, never the control socket or device tooling. See [logging.md](logging.md) for limits and setup.

### Configuration and state

Status: implemented in #206. Earlier layouts were converted once with a migration command that has since been
removed; files they left behind are simply not read.

**Hosts and clients.** A host runs the daemon: it runs pi, holds the projects, and owns the state database. A client
is an app connected to a host (the Mac app, the iPhone and iPad apps). A Mac can be a host, a client of another host,
or both; the Mac app asks on first launch and installs the daemon and the sleep helper only on a host. Each host has
a generated `host_id`, sent in `daemon.state` (pushed to every subscribed client).

Four stores, each with one job; every value has exactly one home.

| Store | Where | Owns | Written by |
| --- | --- | --- | --- |
| Config files | `.piton/` and `.agents/` in the repository and its parent folders; the global tier `$XDG_CONFIG_HOME/piton/` | what you decide, preferences included; travels through dotfiles and repositories | the user; the daemon for app edits to the global files and for approved protected writes |
| State database | `~/.local/state/piton/piton.db` | facts about this host and what happened on it: `host_id`, the user's trust decision per repository, sessions and their drafts, recent projects. No preferences | the daemon |
| Client storage | each app's container | hosts it connects to, a device's own preference values, imported fonts, log capture, unsent work | that app |
| Memory | the daemon | live pis, session views, temporary switches, pending protected writes | the daemon |

Piton never touches pi's own files (`<agent-dir>`: settings, auth, sessions, trust), except to write a change to one
that the user approved as a diff ("Protected files").

#### Config files

```
$XDG_CONFIG_HOME/piton/          # global tier (default ~/.config/piton/)
  config[.local].toml            # the chain's farthest level: defaults every project inherits
  config.host[.local].toml       # how the daemon runs on this host, this host's preferences, [debugging]
  config.client.toml             # the apps' preferences, per device section (no local file)
  mcp[.local].json               # MCP servers, in the format other harnesses read
  policies.md
  agents/rules/, agents/skills/  # global agent instructions
<ancestor>/.piton/, .agents/     # shared by every repository below
<repo>/
  .piton/
    config.toml                  # committed: [sandbox] [workers] [tools] [branches] [tracker] [forge] [rules]; grants gated by trust
    config.local.toml            # not committed: the same tables, plus [branches] username, [web_search] api_key, [trust]
    mcp[.local].json, policies.md
    .local/                      # workflow artifacts (gitignored); a worker links its source's
  .agents/rules/, skills/
  AGENTS.md
```

Three families of files, each read by its own consumer:

- **`config.toml` / `config.local.toml`, every level:** a project's settings, read along the chain by launches, pi,
  and workflows. The global pair is the chain's farthest level, appended from its fixed location. `.local` means "not
  committed": this machine's values, secrets, or anything you don't want in a diff (`/.piton/*.local.*` keeps it out
  of Git).
- **`config.host.toml` / `config.host.local.toml`, global only:** read by the daemon. Top-level keys: `socket`, `log`,
  `roots`, `favorites`, `approval_timeout`, `keep_awake`; tables
  `[pi]`, `[env]`, `[stop]`, `[integrations]` (above, with Tailscale's tailnet settings), and `[debugging]` (the host
  log level, and switches for a development install in [development.md](development.md), which the pi package reads
  through `piton config resolve --global` on whichever machine pi runs). Durations are strings: a whole number and
  one unit (`"500ms"`, `"10s"`, `"10m"`, `"1h"`); `approval_timeout` also takes `"never"`.
- **`config.client.toml`, global only:** the apps' preferences, grouped (`[appearance]`: the theme, light or dark,
  palettes, and token overrides, fonts included; `[[keyboard.shortcuts]]`, the keymap's blocks). Theme files are in
  `themes/` beside it. Each is one value for every device or a table of device sections (`default`, `mac`,
  `mobile` for iPhone and iPad, `iphone`, `ipad`); the most specific section that applies to a device wins, and the
  host serves each client the values for the device its hello names. Sections are named by device, never by OS. It
  has no local file: a device keeps a value of its own in its app.

Keys are snake_case. A project file's tables are each parsed on their own, so a bad value in `[tracker]` never stops
permission checks; a syntax error, or an unknown top-level key, fails every table of that file. Every error names the
line, and a table's error also names the dotted key at fault (`line 42, tracker.fields.status.values.in_progress:
...`). A host or client file has one schema and is read whole.

`[tracker]` and `[forge]` are typed like every other table (`model/tables/tracker/`, `forge.rs`): a sum type over
`provider` (`none`, `github`, `linear` for the tracker; `none`, `github` for the forge), with the rules the schema can't
express checked there too: distinct Status and Phase options, distinct Project fields, the reserved `kind` and `gate`
label groups, unique label names where an item sees them (the GitHub repository; each Linear catalog, Phase labels
included), Linear's reserved names, GitHub's 100-character label descriptions, and keep and retired lists that name
each unmanaged label once. Their rules have no other implementation: setup checks a table before changing anything at
a provider with `piton config validate tracker|forge <json>`, which reads one table's value with the same code, no
file or placement rules involved.

- **Chains.** `.piton/` is read from the source checkout (a worker's source; the checkout around a subfolder), then
  each ancestor strictly below the home folder, then the global tier. `.agents/` starts from the workspace's own
  checkout, as pi does, so instructions apply where they're edited, and ends at the global tier's `agents/`. The home
  folder itself is not a level. A level that exists but can't be read is an error. `.piton/.local/` is never
  configuration.
- **Locating the global tier** can't depend on the workspace, whose `mise.toml` can set `HOME` or `XDG_CONFIG_HOME`.
  The daemon resolves it once from its login-shell environment (or `--config-home`), and `piton` inside a session asks
  the daemon for it (`facts`); a pi started outside Piton uses `XDG_CONFIG_HOME`, then `~/.config`.
- **Where a key may be set** is fixed by Piton, declared next to each table's type, and enforced by the reader (a
  file that breaks it fails that table, naming the key):
  - `[tracker]`, `[forge]`: a project or parent folder only, never the global tier, where they'd become every
    repository's.
  - `web_search.api_key`: a `config.local.toml` only (a secret).
  - `branches.username` and `trust.reconfirm`: the user's own files, never a repository's committed `config.toml`
    (a personal value; a repository can't choose how its own grants are re-checked).
  - Everything else, every `[sandbox]` and `[tools.permissions]` key included: either file, any level. What a
    repository's committed file grants is decided by trust instead (below).
- **Repository trust** (#381). A repository's committed `config.toml` (the source checkout's `.piton/config.toml`;
  parent folders' files, the global tier, and every `config.local.toml` are the user's own) always restricts; what it
  grants applies only once the user trusts the repository:
  - Restrictions: `"deny"` in every sandbox map, `false` switches, `silence`; tool-permission `ask` and `deny`,
    `default_mode = "ask"`/`"deny"`, `skill_grants = false`.
  - Grants (`config::GrantEntry`, one canonical line each): `"read"`, `"write"`, `"allow"` entries, `true` switches,
    every preset, `profile`, `[[sandbox.commands]]`; tool-permission `allow`, `default_mode = "allow"`,
    `skill_grants = true`, in each of the three permission tables.
  - The decision is the user's, in the state database's `trust` table, keyed on the canonical source checkout (workers
    share it): `trusted` or `declined`, with the grants shown when it was given. `crate::trust` decides a repository's
    state from its grants, what pi would load (the checkout's `.pi/` resources pi's trust gates, `.agents/skills`, the
    repository's `.piton/mcp.json` servers), the record, and `[trust] reconfirm`, a sum type matched where it's used:
    `NothingToTrust` (no grants, no pi resources, no record: no question; grants committed later stay out),
    `Trusted`, `Declined`, or `Needed` (never asked; or, with `reconfirm = "on-change"`, grants the user didn't
    trust).
  - `reconfirm = "never"` (default): trusted stays trusted, every grant applies, until `piton trust deny|reset`.
    `"on-change"`: only the trusted grants apply; a launch that finds new ones asks again, showing them. Removing a
    grant or adding a restriction never asks. Only the grant entries are compared; `.pi/` and skills are listed in
    the question but never fingerprinted.
  - Every resolution takes a `GrantFilter` (`All`, `Only(grants)`, `None`) and leaves out, and lists as `untrusted`,
    the repository's grants it doesn't keep. A committed `"write"` still never reopens a credential or the user's own
    `"deny"`.
  - A session a person creates (`session.create`, `piton start`) is refused with `TrustNeeded` while the state is
    `Needed`; the apps ask when a project is chosen (`project.open`),
    before any prompt. The client asks,
    records the answer (`trust.decide`, `piton trust allow|deny`), and creates again. A decision is recorded only for
    the grants the user was shown. Every launch is a session's launch step, which checks again (a `trust_needed` step
    error a retry answers; a resume `piton attach` starts answers its `switch_session` with that message).
  - pi follows the same decision: the daemon passes `--approve` or `--no-approve` on every launch, so pi's own
    `trust.json` is never used or written. The launch's filter is a fact of the session (`facts`), so `piton config
    resolve` inside the session keeps exactly what the launch kept.
  - Worker Git and the source-update rule use the source's decision too.
- **Merging,** farthest to nearest; within a level the shared file, then the `.local` one.
  - `[sandbox]`: one map per resource (`filesystem`, `network.connections`, `network.unix_socket_connections`,
    `network.unix_socket_bindings`, `macos.services`); the nearest value wins per key, each entry keeping the file that
    set it and whether that file is the user's own (`Origin`); the nearest `profile` and `allow_*` switch win;
    presets add, a preset named at several levels taking each option from the nearest level that sets it. The daemon's `launch/sandbox` module, the only code that knows the backend, resolves
    them with the base policy and the profile's entries into each launch's rules ("Agent access").
  - `[tools.permissions]`, then the runtime's `[tools.permissions.host]` or `[tools.permissions.sandbox]`, per file:
    rules union, deny and ask beat allow; `default_mode` and `skill_grants` from the nearest table that sets them.
  - `mcp.json`: the nearer entry replaces the whole entry of the same server.
  - `[branches]`, `[web_search]`, the host file's keys: the nearer value per key.
  - `[rules]`: switches for the pi package's base rules, by name (`code-structure = false`); the nearer value per name.
    Only the pi package knows its rules, so the resolver doesn't check names; the rules extension reports one that
    matches none.
  - `[workflows]`: `enabled`, any file at any level, the nearest value wins. It resolves to `on` (no level sets it,
    or the nearest sets `true`) or `off` with the file whose `false` decided it. A launch loads the workflows only
    when it's on ("Launching pi"); `piton config check` prints it. It's independent of `[tracker]` and `[forge]`: on
    without either, the workflows load so `/project-setup` can add them.
  - `[tracker]` and `[forge]`: each the nearest table, whole. Both are optional; `provider = "none"` turns one off,
    including one a farther level sets. Each resolves to a role: `on` with its file and validated config, or `off`
    because no level has the table (`absent`) or the nearest says `provider = "none"` (`disabled`, with its file).
  - `policies.md` and rules: combined, farthest first. The pi package's base rules come before every level, and a
    file at the top of a level's rules folder with a base rule's name replaces it.
- **Writes.** The apps and `piton config set` change keys with `toml_edit`, keeping comments and layout
  (`--global` for the global `config.toml`, `--scope host|client` for the host and client files). The pi package
  writes through `piton config set --dry-run`, which returns the file's new text; a protected file then goes through
  the daemon's confirmation. Nothing else writes these files. An array Piton writes is inline with one item and one
  item per line (indented, with a trailing comma) with two or more; items it keeps keep their comments, and arrays
  it doesn't change keep their layout.
- Paths in every file accept `~` and `$HOME`.
- **When read.** The global files at daemon start and on every change (watched; keys that need a restart are
  reported as pending); the project chain at every launch and `worker create`; the pi package's files at pi start and
  `/reload`. `piton config check` validates the workspace's chain and the host and client files, lists the files
  read, and warns about what doesn't travel (below); `piton config get` serves one resolved part to other tools; `piton config validate` checks one table's value without
  a file.
- **One resolver.** The daemon crate's `config` module is the only implementation (layout below). The pi package and
  other tools call `piton config resolve` / `piton config get`, which read files and don't need the daemon
  running. The daemon passes the binary's path in `PITON_BIN` after the mise environment; the pi package caches the
  result and calls again only when a watched file changed. The result is per part: one per table of `config.toml`,
  named as the table, plus MCP, the global tier's MCP alone, policies, and rule and skill folders. Each is its value or
  its error, so a broken table fails only the tools that read it. `--global` returns the host file's `[debugging]`.
- **Code layout.** `cli/src/config/` is the only code that reads or writes these files. Its `mod.rs` is the API;
  the four layers are private:
  - `model/`: what configuration is, with no I/O: paths and scopes, levels and chains, one file per project table
    (its schema, where its keys may be set, checks, merge rule), the host and client files, and the daemon's options
    with defaults.
  - `read/`: one file into its parts, a chain into one value or error per part, the global tier's own files.
  - `write/`: key edits that keep comments and layout, and the one write path (which file, the change as a dotted key
    and a JSON value, checked before writing) for `piton config set` and the apps.
  - `check/`: read-only diagnostics such as the portability warnings.

  Outside it, and using its API: `commands/config.rs` (the `piton config` command), `apps/settings.rs` (the apps' settings
  list), `daemon/` (reloading the global files: the daemon's options from the host file alone, so a broken client
  file stops only the apps' list), `launch/sandbox/` (`[sandbox]` into a launch's rules), and `state/` (the state
  database).

#### Config and state together

- **Config or state.** Config is what you decide, preferences included: roots, favorites, appearance, keep-awake,
  the logging default, sandbox grants, permissions. State is facts and history on this host: its identity, trust
  decisions, sessions and their drafts, recent projects. The database holds no preferences.
- **Shared unless Local, or by device.** Each host preference has one Local checkbox where its file has a local one. Unchecked, a host
  preference lives in `config.host.toml` (every host through dotfiles); checked, in `config.host.local.toml` (this
  host). A client preference has a scope instead: a device section of `config.client.toml` (every device, every Mac,
  iPhone and iPad, every iPhone, every iPad; each client gets its device's value and caches it for offline start), or
  only this device, in that app. A client choice a client can't honor (a font it lacks) falls back there only.
- **The apps' settings list** (`daemon.state` `settings`) shows global config keys, each with `key` as written in its
  file, `scope` (`host`, `client`, or `project` for the global `config.toml`), its `location` (the file of the pair
  that sets it; for a client setting, every device section set and the one in effect on the asking device), its type,
  whether it applies live or after a restart, and whether the apps may change it. `settings.set {scope, key, value,
  local?, section?}` writes it (`section` for a client setting). The daemon edits with `toml_edit`, keeping
  comments and order, writes through a dotfiles symlink, and rereads before writing so a hand edit isn't lost. The
  apps edit the host file's keys (`socket` shown read-only), the client file, and the global `[sandbox]` and
  `[workers]`; `[debugging] session_analysis`, `[tools.permissions]`, `[branches]`, `[web_search]`, `[tracker]`, and `[forge]` are edited
  in the file. The apps never write repository or parent-folder files. A change is checked against the schema before
  it's written. The daemon watches the global folder (and a symlink's target folder): edits apply at once; `log`,
  `[env]`, and `[integrations]` wait for a restart and show as pending; a file that can't be used keeps its last good
  values and `settings_error` says why.

#### State database

SQLite (`rusqlite`, bundled), WAL, owned by the daemon alone, in its `0700` state folder. Tables, each added by the
work that needs it: `host` (`host_id`); `trust` (per canonical source checkout: `trusted` or `declined`, the grants it
was given for, when; see "Repository trust"); `sessions` (Piton's sessions: key, project, checkout, mode, title, tracker
item, placement and state as a JSON sum type, times; see "Sessions"); `drafts` (every prompt box's unsent text, at
most 256 KiB, its images' listing as JSON (`images`, migration 4; the files are in the state folder's `attachments/`),
its target as a JSON sum type, at most one per session); `projects` (canonical source path, last used, for the recent
list); and the work relations (migration 6, `relations/`): `tracker_items` (a tracker item's stable ID, its
reference, title, and URL as last seen, and its last-known Status and Phase, each with its source and time),
`workflow_entities` (an Epic, Task, or parent Task per source checkout: planned, with no directory, or started, with
its directory and branch contract as a JSON sum type; its tracker item, or a local Task's title; its parent; its plan's
page; and, from migration 7, its workflow state as opaque JSON and that state's revision), `pull_requests` (a workflow
entity's pull requests, a part's order and title, last-known state and checks), `state_changes` (every kept change,
with its source and time), `session_tracker_items` (the tracker items each session took up, in order; the last is its current one, which the Work
widget and the session list follow), and `workers` (each worker
the daemon created: path, source, item, base branch; the only record of a worker's item and base). Rows
decode into Rust sum types at the boundary; a value this binary doesn't know is an encoding error.

- `PRAGMA user_version` is the schema version; ordered migrations run at start in one transaction, after a
  `VACUUM INTO` backup of the previous version. A database newer than the binary refuses to start.
- Deleting it resets this Mac's state; configuration is unaffected.
- `piton state export <file>` and `piton state import <file>` move it to a replacement Mac (Migration Assistant
  copying `~/.local/state/piton/` does the same), keeping `host_id` so clients see the same host. Import refuses over a
  database that already has sessions unless forced. Sessions reopen where pi's own session files were copied too.

#### Client storage

The hosts it connects to and this device's own client preferences in `UserDefaults`; the cached host values for
this device;
imported fonts in Application Support; the phone's log capture in its `settings.json`; unsent work ("Lost replies") in
`Piton/Unsent/<hash of the endpoint>/` in Application Support (`Sessions/UnsentStorage.swift`), so the local socket
and each remote address keep their own: `queue.json` (versioned) and each waiting image's data in `images/`. Messages
and images are written when they're made, before they're sent; text only while the link isn't connected, and when the
app leaves the foreground (iOS, in a background task) or quits (the Mac app waits for the write). Writes happen off the
main thread, and the newest always wins. Answered entries leave the file, and an empty queue removes the folder. A
file that doesn't decode or has another version is moved aside with its images, and the app starts with none. There's
no host check: session keys are never reused, so a kept message for a session the host doesn't have is refused and
stays in its box's tray, not sent, for Retry or Delete.

#### A new or second Mac

A host: clone the dotfiles (the global tier) and repositories, then run `piton setup` (the Mac app runs it on first
launch). It's idempotent: it checks `pi` and reports `mise` and `tailscale` (optional) with their state; validates the global configuration and
that its `.local` files stay out of Git; installs the `piton` command and creates the database; and reports the
tailnet address for clients. Registering the daemon to run at login is the Mac app's step. A client needs only a host's address. What doesn't travel is by design: this host's
state (a replacement Mac imports it, above), `.local` files (secrets, per-host values, local preferences; recreated
by hand), and workflow artifacts, which resume from the tracker. `piton config check` warns about absolute paths
under another user's home and secrets in tracked files.

Several hosts in the clients are a later follow-up: a list of hosts keyed by `host_id`, with either a switch or one
session list grouped by host. Hosts stay independent; nothing syncs between them.

#### Agent access

The sandbox follows what Claude Code, Codex, and Gemini CLI converged on: read broadly, write narrowly, deny
credentials. Unlike them, Piton sandboxes the whole pi process, not each shell command: pi's file tools, every
extension and pi package, local MCP servers, and whatever they start are inside one OS boundary, where per-command
sandboxing would leave them all with the user's access behind application-level checks (OpenCode's experimental
whole-agent sandbox still trusts its plugins and MCP servers). The cost: pi's own credentials are readable in pi's process (the commands
the daemon runs, each in its own sandbox, can't read its `auth.json` and `mcp-auth.json`), and the network can be closed only to everything but pi's own destinations (the gate, below).

**The model.** The base is the floor: everything that can be closed is closed. `[sandbox]` is one map per resource,
Codex-style (#379): `filesystem` (a path to `"read"`, `"write"`, or `"deny"`), `network.connections` (a host,
`host:port`, `localhost:PORT`, `localhost:*`, `*:PORT`, or `*`), `network.unix_socket_connections` and
`network.unix_socket_bindings` (a path), and `macos.services` (a name, `name.*`, or `*`), each to `"allow"` or
`"deny"`; three switches cover what has nothing to list (`allow_tcp_listening`, `allow_git_control_files`,
`allow_launching_apps`). Keys are typed at parse time (`PathKey`, `NetworkTarget`, `ServiceKey`); paths have no
wildcards, so an entry is a path and everything below it, which a Linux sandbox (Landlock, bubblewrap) can enforce one
to one. A profile (`strict`, `standard` by default, `yolo`) and the presets are the base layer of the same maps
(`launch/sandbox/policy.rs`: `profile_entries`, `preset_grants`), all opening entries; the files come after, the
nearest value winning per key. Then the most specific matching entry decides, so any entry closes what a profile or a
broader entry opens. Every entry keeps where it came from (a profile, a preset, or the file that set it, as
`sandbox.<table>."<key>"`), carried in each rule's source (`Source::Config`, `Source::Preset` with a `Provenance`),
so `piton sandbox why` names it. Three states follow: an opening entry opens; nothing listed is closed and asked
about; the user's own `"deny"`, a `"read"` written to, or a `false` switch is closed and only logged
(`DeniedBy::UserDeny`).

**Permissions and the sandbox are separate layers.** `[tools.permissions]` decides whether the agent may make a call,
before it runs; the sandbox decides what a running process may touch. Neither feeds the other. Claude Code merges
`Read`/`Edit` denies into its sandbox, but its sandbox wraps only shell commands; Piton's wraps pi itself, its MCP
servers, and the daemon's `mise env`, so a permission deny made a sandbox deny would hide pi's own `auth.json` from
pi or a `mise.local.toml` from mise. A path no process may touch is a filesystem `"deny"`; secrets belong in a secret
manager behind fnox, never in plain files.

Each sandboxed launch gets an ordered list of rules (`launch/sandbox/`), the last matching one deciding, as Seatbelt
does; `piton sandbox show` prints them and `piton sandbox why` names the one that decides an access. The entry layer
(2 and 3) is one list sorted by path depth, least specific first, so the last match is the most specific entry; at
the same depth a base root comes first, then built-in denies, base-layer entries, the user's allows, and the user's
denies:

1. **Base:** everything is readable, nothing is writable, and no Unix socket can be connected to or created
   (`(deny network-outbound (subpath "/"))` and `(deny network-bind (subpath "/"))`, first in the network rules). A
   path filter on a network operation matches only Unix sockets. A running Neovim runs commands sent to its socket,
   Docker's controls the host, and the SSH and gpg agents sign with the user's keys, so every socket opens only
   through an entry. TCP and UDP are decided after the socket rules, by `Network`. `Direct` (`*` allowed, and no
   named-host entry Seatbelt can't enforce) emits only the port entries, least specific first, each its own effect,
   and no gate runs. `Filtered` (`*` denied or absent, or a named host denied, or allowed under a port deny) emits a
   tagged `(deny network-outbound (remote ip "*:*"))`, then the port entries (`localhost:PORT`, `localhost:*`,
   `*:PORT`, least specific first; with `*` allowed, `localhost:*` too unless an entry says otherwise), then the
   gate's port (`(remote tcp "localhost:<port>")`). nono's own `(allow network-outbound)` comes before Piton's
   platform rules, so the deny wins. Seatbelt refuses a named host ("host must be * or localhost"), so named hosts
   are the gate's. TCP listening (`Listen`) is decided last: closed (by the base, or `Denied` by the user's `false`)
   emits a tagged `(deny network-inbound (local tcp "*:*"))`, which refuses every `listen()`; open
   (`allow_tcp_listening`: `standard`, `yolo`, the `pi-claude-code` preset, the user's own `true`) emits nothing, so
   nono's `(allow network-inbound)` stays. Seatbelt can't limit listening to loopback or a port
   (docs/pi-findings.md), so it's every address or none; `tcp`, not `ip`, because an `ip` deny also refuses UDP
   replies (DNS). Inbound connections can't be filtered by peer, and a listener's replies pass a filtered network.
2. **Base roots:** the workspace, `<source>/.piton/.local/`, the temp folders and `/dev` (read and write), and DNS
   (`/var/run/mDNSResponder`). They sort by depth with the entries, so a user entry inside the workspace (a `"read"`
   folder, a `"deny"`) applies, and a broader `"deny"` above it doesn't close it. Not user caches (`~/.cache`, `~/Library/Caches`): host tools reuse what's in them without checking
   (the Go build cache is linked straight into host builds), so a writable cache would run sandbox-written code on
   the host. Each preset (`mise`, `rust`, `node`, `swift`) grants one toolchain's caches and state as an informed
   opt-in, documented as such. A preset is its name, or a table with its name and its options (`Preset` parses
   both; options merge per option across levels, nearest wins, and the preset's provenance is the file that set an
   option, else the first that lists it). No preset writes what the host executes or trusts (a unit test lists those
   paths): `mise` writes its cache and install bookkeeping, never its installed tools or trusted configs; an install
   that needs them is asked about ("Asking when the sandbox blocks"). A preset's entries (`policy::preset_grants`:
   `"write"` and `"read"` paths, `"allow"` connections, `allow_tcp_listening`) join the base layer, named after the
   preset. A repository's committed presets apply only once the user trusts the repository ("Repository trust").
   The `pi-claude-code` preset grants the pi-claude-code extension's `claude`: the folder `PI_CLAUDE_CODE_CONFIG_DIR`
   names and its `<folder>.lock`, decided like pi's agent directory (accepted from the daemon's environment or a
   file the agent can't write, else only inside the checkout; never overlapping a configuration level, the daemon's
   state, a denied path, pi's agent directory, or the interactive Claude Code's folder), its log cache
   `~/Library/Caches/claude-cli-nodejs` (which doesn't follow `CLAUDE_CONFIG_DIR`), `localhost:*` and listening for
   the extension's relay, and with `login = "keychain"` a `"read"` of `~/Library/Keychains`. A folder it won't open, or a
   token login with no `CLAUDE_CODE_OAUTH_TOKEN` in pi's environment or fnox's rules, starts the session with a
   warning (`LaunchWarning`) instead of refusing it; resolution builds the policy without the folder first and judges
   the setting file against that. It also opens `claude`'s socket folder for writing and binding, never connecting
   (`ClaudeCodeSockets`): the user's `XDG_RUNTIME_DIR` or `CLAUDE_CODE_TMPDIR`, judged the same way and never temp,
   a write root, home, or a folder directly in home (else a warning), or a session's own folder that
   `launch/claude_sockets.rs` picks, the daemon creates at launch and sets as `CLAUDE_CODE_TMPDIR`, and removes when
   the session ends. Its silence entries cover `claude`'s probes there and, with the token login, the keychain
   lookups of `claude` and `security`.
3. **The entry layer:** nono's deny groups (`deny_credentials`, keychains, browser data, macOS private data, shell
   history and rc files), vendored verbatim in `nono-deny-groups.json` at the `nono` version (`mise run
   cli:nono-policy-check` reports upstream changes, and a test fails when the crate is bumped without re-vendoring),
   then every filesystem, socket, and binding entry of the base layer and the files. A deny closes read, write, exec,
   and Unix connect and bind; metadata stays visible. A `"read"` inside a credential reopens it for reading (and
   closes writing there); a `"write"` for both; a socket `"allow"` at or inside one opens just that socket, for
   connecting: Docker Desktop's socket, gpg-agent, and 1Password's SSH agent open when named, while a broader entry
   (yolo's `/`) stays beneath the credential denies. A `"read"` covering `~/Library/Keychains` also reopens the
   keychain Mach services the library always closes. `standard`'s `"read"` entries include every `*.pub` under
   `~/.ssh`, listed when the launch is resolved (ssh with `IdentitiesOnly yes` matches the agent's key through it).
   A committed file's `"read"`/`"write"` at or below a credential deny, or below the user's own `"deny"`, is left out
   (`Resolution::ignored`): only the user's own files reopen what's closed.
4. **pi's agent directory:** read-only, except its runtime state (`sessions/`, `auth.json`, `models-store.json`,
   `mcp-auth.json`, `crashes.json`, `mcp.log` and its rotation, their locks, and MCP's per-server token-refresh
   locks: credentials, catalogs, and logs). Its settings, project trust (`trust.json`), MCP servers, extensions,
   skills, prompts, themes, managed binaries, and packages decide what a later pi loads, host sessions included, so
   they change only through a write the user approves ("Protected files").
   pi locks `settings.json` and `trust.json` even to read them, so their locks (`<file>.lock/`) are writable; the
   files aren't. `docs/pi-findings.md` lists every write pi makes there, from its source. A workspace's `mise.toml` can
   set `PI_CODING_AGENT_DIR`, so the launch is refused when it's the home folder or above it, inside the host's own
   agent directory (the daemon's environment names it) or a checkout's `.pi/`, or overlaps a configuration level,
   the state folder, or a denied path. The host's agent directory stays closed whichever one the launch uses.
   It also depends on the file that set it: from the daemon's environment, or a file the sandbox can't write (the
   global mise config, a client folder's `mise.toml` above the checkout), it may name any folder the checks above
   allow; from a file a sandboxed session could write (the launch's policy lets it, as written or at its real path,
   or it's in the checkout or source checkout), or when mise names no file, it must lead into the checkout, or the
   launch is refused naming the file. A relative value is the workspace's, as pi resolves it. Limit: whether a file
   is writable is judged by this launch's policy, so a session opened in a parent folder can edit that folder's
   `mise.toml` for later launches in projects below it, as with links planted from another workspace.
   pi's credentials there, `auth.json` and `mcp-auth.json` (`policy::PI_CREDENTIALS`), are runtime state only pi's
   own process reads. Every sandbox a command runs in is a command policy (`grant::PiCredentials::close`): this
   policy with a read and write deny of each, in both agent directories, as named and at the real path, appended
   last so nothing before it reopens them. That covers bash calls, `!` commands, runs from pi's process, the
   environment tools at launch (their bootstrap policy closes the host's agent directory, the only one known then),
   and Git on a source checkout (`launch/git.rs`, whose hooks the agent can write). The deny is floor
   (`FloorItem::PiCredentials`), so `all` and every narrowed grant keep it. Their locks stay writable: holding one
   reveals nothing. pi's own sandbox keeps the files open, so the read tool and MCP servers (pi's process) still
   reach them; a `[tools.permissions]` deny such as `read(*auth.json)` covers the read tool.
5. **The files fnox loads** (below) and, behind the proxy, fnox's daemon socket (its folders closed entirely, the
   folders on their way fixed in place, and its name anywhere; see "Credential proxy"), then each socket an entry
   allows and every folder entry on its way, fixed in place (a literal write deny, as for fnox's files). The macOS SSH agent's socket is under
   `/private/tmp`, a write root, so without it a session could move the real socket aside and link Neovim's in its
   place. What's inside a listed folder (`$TMPDIR`) stays writable, so such an entry reaches any socket moved there.
6. **Configuration:** every level of both chains, and what their entries and pi's agent directories' entries link to
   (a dotfiles repository), is write-denied; protected files (below) too. Every folder on the way to a level, an agent
   directory, or a link target is fixed in place (a literal write deny on the folder, not what's in it, as for the
   files fnox loads): Seatbelt checks a rename only against the paths it names, so otherwise an agent in a dotfiles
   workspace could move a linked folder aside and put its own in its place. These files change only through a write
   the user approves ("Protected files"). The workspace's own `.agents/` stays writable. So are Git's hooks and
   configuration (`agent/git.rs`), which Git on the host runs: in any `.git` folder of the checkout and its source,
   `hooks/`, `config`, `config.worktree`, and `commondir` (which points Git at another git directory); the
   checkout's own `.git`, which can't be removed or replaced; and, for a checkout whose `.git` is a file (a linked
   worktree, a submodule), that file and the shared git directory's same entries. The rest of `.git` stays writable:
   commits, branches, fetches, pushes, rebases, `git worktree add`, and `git submodule update` of initialized
   submodules work. What writes a `config` or `hooks/` in a `.git` folder fails, and the user runs it on the host or
   outside the checkout: `git config --local`, `git remote add`, `husky install`, `git submodule init` (so
   `git submodule update --init` too), and `git clone` or `git init` into the checkout; `push -u` pushes but can't
   record tracking. Not covered, as in Claude Code: a `.git` entry created below the checkout's top level (a `gitdir:`
   file or a symlink to a git directory the agent built elsewhere), which makes Git run in that folder use it; denying
   it would also break `git worktree add` and checking out initialized submodules, which create such `.git` files. Nor
   the git directories Git keeps inside `.git` for linked worktrees (`worktrees/`) and submodules (`modules/`).
   Hook logic in tracked files (husky, lefthook) runs wherever Git runs; the daemon's Git that runs hooks runs in the
   sandbox ("Workers"). `allow_git_control_files = true` (in `yolo`, or the user's own) drops these Git rules, for users
   who'd rather let agents set up hooks; it's accepted only in the user's own files ("Where a key may be set"), so a repository can't turn the protection off for
   whoever clones it.
7. **The daemon:** its state folder (the socket's folder: `~/.local/state/piton/`) is closed (read, write, connect)
   except `logs/` for reading and `agent.sock` for connecting; the control socket (`piton.sock`) is denied to connect
   wherever it is. Only a debug build moves the socket, and the state folder with it (`socket`, `--socket`,
   `PITON_SOCKET`, for tests): a moved socket closes its whole folder, so a release build ignores the key (the daemon
   log and `piton config check` say so) and refuses the flag.
   Without it, a socket entry covering the folder (yolo's `/`) would let a sandboxed agent connect to it and act as
   a client: approve its own protected writes, start host sessions.
8. **Mach services and apps** (`Policy::services`, `Policy::apps`, emitted after the path rules). nono allows every
   lookup but the keychain's, and any app's Mach service is a way to drive that app outside the sandbox (Hammerspoon's
   `hs`, Keyboard Maestro, Shortcuts). `Services::Listed` emits a tagged `(deny mach-lookup)` and then each entry,
   least specific first (`*`, a shorter prefix, a longer one, an exact name; a deny after an allow), so the most
   specific decides: the built-in list (`policy::BASE_SERVICES`, Claude Code's list plus TLS, proxy settings, DNS
   configuration, and preferences, which pi, MCP servers, and their tools need), launching apps' services, the
   profile's `*` (`standard`), and the user's entries (names are checked only for what a Seatbelt string needs, since
   real ones include `com.apple.distributed_notifications@Uv3` and plain words). `Services::Every` is only an approved
   command's (it emits nothing). The keychain's five services decide after both, allowed only with a keychain
   `"read"`, so no prefix reopens them. `Policy::decide_service` answers a lookup the same way, for
   `sandbox why --service` and the block question. nono's `(deny default)` never allows `lsopen` (Launch Services'
   launch requests: `open`, an app's own launches) or `appleevent-send` (`osascript` scripting another app), so they're
   closed until `Apps::Open`, from `allow_launching_apps = true` (in `yolo`, or the user's own files), emits both
   (`Apps::Denied`, the user's `false`, closes yolo's); its services (Apple Events, quarantine, and what `open` looks up, from the kernel's record) join the
   list. The host probe runs git, TLS (curl, python, node), `id`, and `defaults` in `strict` with only the built-in
   list, and `open` of a link in `strict` with launching apps open. Verified in #249: with both closed, `open` of
   a script, an app, or a link and AppleScript to Terminal fail with -54, and nothing runs on the host.

**Symlinks.** Seatbelt compares real paths, so each rule also gets its real-path form (`/var` is `/private/var`). A
deny follows every symlink: it closes what a link points to as well. A grant follows only links no sandboxed session
of the project could have made, since one it made would move the next launch's grant wherever it pointed (pi's
`crashes.json` replaced with a link to `~/.zshrc`). A grant never follows its own last component, and never a link
inside the launch's checkout or source checkout (a session in the whole checkout writes there, even when this
launch's workspace is a subfolder) or covered by another write grant, as written or resolved, computed to a fixed
point. Below a link it doesn't follow, it keeps the rest as written, which matches nothing while the link is there.
The daemon logs each such grant and `piton sandbox show` warns about it; a user who links a granted folder elsewhere
grants the real path. A link outside the checkout made by a session elsewhere whose `write` was wider is still
followed when this launch's grants don't cover it. A sandboxed launch is refused when the workspace path given goes
through a symlink inside a git checkout that leads out of it; the user's own links outside any checkout work.

`PITON_AGENT_SOCKET`, `PITON_AGENT_TOKEN`, and `PITON_BIN` are set by the daemon after the mise environment; the rest
of what a session needs to know it asks the daemon for (`facts`, "The channel to the daemon").

**The network gate** (`launch/sandbox/network/`, `session/network.rs`, `pi/catalog.rs`). A session whose network is filtered gets a gate:
an HTTP proxy on 127.0.0.1 in the daemon (`CONNECT` any port, plus absolute-form plain HTTP). `piton sandbox-exec`
sets the proxy variables to it after applying the sandbox, over whatever the environment had, with
`NODE_USE_ENV_PROXY=1` and the `ssh` wrapper (`launch/sandbox/network/ssh.rs`: a link to `piton` in `<state>/net/bin`, readable and not
writable from the sandbox, which runs the real `ssh` with `ProxyCommand=piton gate-connect %h %p`) first on `PATH`.

- **Who asks.** Each sandbox the session starts gets a proxy user and a random credential: pi's (`pi`) at launch, and
  each bash call's (its tag) when the daemon runs it (`Network::issue`), forgotten when the call ends. A connection
  without a known user and its credential gets `407`. Seatbelt's port allow alone isn't enough: a `standard`
  session's `*`, a `localhost:*` entry, or a `*:PORT` reaches any gate's port, and a gate chained to fnox would hand
  another session that session's secrets; per-sandbox credentials also keep pi's process from borrowing a call's
  narrowed grant.
- **When.** The gate runs when the network is `Filtered`: `*` denied or absent, or `*` allowed with a named-host entry
  Seatbelt can't enforce (a host denied, or a host allowed under a port deny). An open network with only port entries
  is `Direct` and has no gate, as Claude Code's and Codex's networks have none until a domain rule needs their proxy.
- **Deciding.** The gate sends the session `NetworkAsk`; `network::Network::decide` checks, in order, that sandbox's
  most specific matching entry when it names a host (`Policy::network_entry`), pi's trusted hosts
  (`pi::catalog::Catalog`), the hosts allowed for the session, and a generic entry (`*`, `*:PORT`, `localhost…`), so
  `"*" = "deny"` refuses without asking but never cuts pi off from its providers; otherwise the connection waits on a
  question in the session's questions ("Questions" under "The channel to the daemon"), connections to the same
  destination joining it. Answers: allow for
  the session; allow and save (`"host:port" = "allow"`, `grant::Lift::Network`), which also joins every live
  sandbox's policy so it applies at once (Seatbelt doesn't change, so no restart); not now. No answer saves a denial,
  as in Codex. No answer in `approval_timeout`, or no client, refuses it with `403`.
- **pi's trusted hosts** (`pi/catalog.rs`): the hosts of every provider built into the installed pi and the sign-in hosts
  in its OAuth code, read by running `builtin.mjs` with Node against pi's package folder (found from its launcher,
  npm's link or aube's shim), once per package folder; `baseUrl`s in the agent directory's `models.json`; and
  remote MCP `url`s in the user's own MCP files (the global tier's `mcp.json` and `mcp.local.json`, every level's
  `mcp.local.json`). Never `models-store.json`: pi rewrites that cache at startup, so the sandbox can write it, and pi
  uses its `baseUrl`s with the user's keys (#362). Files are re-read when their modification time changes. The same
  module lists discovered models (untrusted) for the provider selector.
- **Resolved addresses** (`launch/sandbox/network/addresses.rs`). An allowed name is resolved once and an address that's loopback,
  unspecified, link-local, multicast, broadcast, cloud metadata, or one of this Mac's interface addresses (IPv4 inside
  IPv6 forms judged as the IPv4) isn't dialed; an IP the user listed is exempt.
- **Refusals** answer `403` with the reason as the status phrase and are recorded on the call (`gate`'s
  `network-outbound host:port`), so a failed call lists them without asking again. A direct connection the sandbox
  refused (a program that ignores the proxy variables) is the kernel's `network-outbound <ip>:<port>` record: an
  approved rerun lifts it (`grant::all` opens the network).
- **fnox.** Behind fnox's proxy, `piton sandbox-exec` reports fnox's `HTTPS_PROXY` in its `launched` request ("The
  channel to the daemon") before applying the sandbox, and the gate then forwards each allowed tunnel as a `CONNECT` to
  fnox (`Route::Upstream`); connections wait up to 10 s for it. fnox 1.50 with
  permissive egress tunnels any port (checked: `CONNECT github.com:22` returns the SSH banner).
- **Git for workers** (`launch/git.rs`) gets a gate of its own while it runs, decided by the source's policy alone
  (nobody to ask), dialing directly.
- `piton sandbox gate` (hidden) starts a gate for a workspace's policy for the host probe.

Known limits: in `standard` and `yolo` the network is open, so anything readable can leave, and localhost TCP services are reachable; a trusted provider host is reachable by anything in pi's process; pi's own credentials are readable in pi's process
(its read tool, its MCP servers; commands can't read `auth.json` or `mcp-auth.json`, step 4), and provider keys in its
environment reach commands too, except keys behind the credential proxy ("Launching pi"); macOS only.

**Protected files** are everything a later pi loads from the workspace that could widen what an agent may do without
asking, or run code outside the sandbox: the source checkout's `.piton/` (except `.local/`); pi's project `.pi/`
folders (settings, MCP servers, extensions, skills, system prompts), which pi reads from the working folder; fnox's
config files (`fnox.toml`, `.fnox.toml`, `.config/fnox.toml`, and their `.local` and `fnox.<profile>.toml` forms),
which decide where secrets go and which commands fnox runs to fetch them. Both are protected at any depth in the
workspace's checkout, since a session (and fnox) can start in a subfolder. `AGENTS.md`, rules, and
`.agents/skills/` aren't protected: they change what the agent is told, not what it may do. A skill's `allowed-tools`
grants nothing unless the user opts in with `skill_grants = true` in `[tools.permissions]`; with it on, an agent that edits a
skill can grant itself the tools it lists. Without protection, a sandboxed agent in the source checkout could add `allow = ["bash(*)"]` to
`[tools.permissions.host]` in `.piton/config.toml`, and a host session in the same checkout would run any command without asking from its
next tool call.

Outside the checkout, every configuration file the user edits by hand is protected the same way, so an agent can help
set up a project or a dotfiles repository by proposing changes: the launch's configuration levels (the global tier
and its `agents/`, `.piton/` and `.agents/` in parent folders), pi's agent directories (the host's and a per-folder
one, except the runtime state the sandbox lets pi write: sessions, logins, catalogs, logs, locks), the files fnox
loads for the launch (`fnox config-files`), and the real targets of the symlinks in those levels and agent
directories (a global `config.toml` or pi's `settings.json` linked into dotfiles), shown and written at the real
path. Nothing else on the floor is ever proposable: the daemon's state folder and control socket, credentials, and
the folders on the way to these files. An agent directory or link target that holds the home folder or a checkout,
or overlaps the state folder, a credential deny, or a filesystem `"deny"`, is left out whole: a session in a
parent folder can edit that folder's `.agents/` (its own there), and a link it planted there to `~/.ssh` must not
make keys proposable from a session below. `agent/protected.rs` (`Protected`) is the one definition: the daemon builds
it at every launch, sandboxed or on the host, from the levels, the agent directories the launch resolved, and the
fnox files, and keeps it as a fact of the session, which `piton config protected` inside the session asks for and
answers from. Outside a session it answers from the workspace (levels and `PI_CODING_AGENT_DIR` or
`~/.pi/agent`, no fnox files). The answer only decides where pi sends a write: the sandbox still denies the direct
write, and the daemon checks the path itself. The sandbox closes these files as rules 4 and 6 of
"Agent access" say; no sandboxed command approval ("Allow once" in the sandbox, `grant = "all"`) opens them. A command
the user chose to run on the host has no sandbox, so they're open to it like any program the user runs.

Changes are gated where they're written:

1. **OS sandbox.** Each sandboxed launch carries raw Seatbelt rules: `(deny file-write* ...)` with regexes
   for `<source>/.piton` (excluding `<source>/.piton/.local`), `.pi` at any depth in the checkout (excluding
   the `.pi/settings.json.lock` folder itself, which pi creates to read the project's settings), and fnox's config
   file names at any depth. Every
   protected name matches in any case (`.PI`, `.PITON`), since APFS is case-insensitive by
   default; the daemon's own path check compares the same way. So every write by any process in the sandbox fails:
   shell commands, scripts, `git checkout`, MCP servers, pi itself. The library's typed grants can't express a
   read-only folder inside a writable one; its platform rules can, and it emits them after its allows so the deny
   wins. `agent/protected.rs` is the one definition; `piton sandbox show` prints the rules, and
   `cli/tests/probe/protected.sh` checks them on the host (writes, creates, deletes, renames, hard links, symlinks,
   other cases, and the rest of the policy).
2. **Writes through the daemon.** `write`, `edit`, and project setup write protected files through one operation in
   the pi package. In every session the daemon launched, sandboxed or on the host, it sends the path and contents
   as a `write` request ("The channel to the daemon"); the daemon checks the path, shows the confirmation with the diff in the apps
   and in pi.nvim (as an extension dialog it inserts), and writes only on approval. The agent can request but never
   approve: answers come only from clients. A request waits its turn in the session's questions ("Questions" under
   "The channel to the daemon"); it ends when the agent stops waiting, its run ends, or `approval_timeout` passes.
   Every protected write asks, and its diff is against the file as it is when the question shows. The dialog carries the file's current content, so the
   apps show a diff without reading the file. Its `prompt` says what the file controls, since the diff is the user's
   only check: "can loosen the sandbox" (the global `config.toml`, any `config.local.toml`), "runs code in every
   session" (an agent directory's `extensions/`, `npm/`, `git/`, `bin/`, `settings.json`, `trust.json`, `mcp.json`; a
   project `.pi/`'s extensions, settings, and MCP servers; `config.host.toml` and its local file; a level's
   `mcp.json` and `mcp.local.json`), "decides where secrets go" (fnox files), a linked file by the path it's reached
   through. On approval the daemon walks the path from the file's root (the checkout, the level, the agent directory,
   or a linked file's real folder) without following any symlink, so a folder the agent swapped for a link while the
   user decided can't redirect the write; the folders above a root outside the checkout are fixed in place by the
   sandbox.
   Only a pi running outside Piton (no channel) has the permissions extension ask itself and write directly,
   whatever `defaultMode` or auto-accept says.
3. **Deletes and renames through the daemon.** The permissions extension's `delete_protected_file {path}` and
   `rename_protected_file {from, to}` send `delete` and `rename` requests; they're registered only in a session the
   daemon launched, and no permission rule or session mode applies to them, so the daemon's question is the only one.
   They act only on protected files: the daemon refuses any other path (bash changes those). A delete removes one
   file or symlink (the link, not its target), never a folder, then the folders it leaves empty. A rename needs both
   ends protected and a destination that doesn't exist: it never replaces, creates the destination's missing folders,
   and removes the source's emptied ones. With only one end protected it's refused with the way out that works: into
   protection, write the destination and remove the source with bash; out of it, copy with bash and delete the source
   with `delete_protected_file`. Each walks its paths without following symlinks, as a write does. The dialog is a
   `select` that says what happens (`delete (protected): <path> (<what it controls>)` and the file's size or the
   link's target; `rename (protected): <from> → <to> (…)`, with the destination's label first, since it's what the
   file will control). When a sandboxed `rm` or `mv` is denied on a protected file, the hint names the tool for it.

A rejected change never reaches disk. Limits: shell writes in host sessions aren't gated (as in Claude Code without
its sandbox); the rule is macOS-only. Codex and Claude Code don't need step 2 because they sandbox each shell command and run their
edit tools unsandboxed; Piton sandboxes the whole pi process.

**Sandbox backend.** The `nono` Rust crate (Apache-2.0), linked into `piton`: the daemon starts a sandboxed pi as
`<piton> sandbox-exec -- pi ...`, which applies the policy with `Sandbox::apply_auto` and execs pi. There's no nono
CLI, PATH lookup, or profile file. Everything is readable through one typed grant of `/`; every other rule is a
platform rule. The library has no policy of its own (groups and profiles are nono's CLI's); Piton vendors only the
credential deny groups, since broad reads make the ~120 system-path allow entries unnecessary. A typed write-deny
with nested re-allow is requested upstream ([nono#2310](https://github.com/nolabs-ai/nono/issues/2310)). A custom
Seatbelt launcher is rejected: keeping the credential lists correct across macOS releases is security work nono
shares.

### The channel to the daemon

Everything a process in a session asks of the daemon is a typed request on one socket, `agent.sock` in the daemon's
state folder, with a typed answer (#395). The sandbox can connect to this one socket and never to the control socket.

**Principles.**

- **Every block has a way out.** The user can always choose a wider sandbox or the host for the operation, unless a
  floor item forbids it; each floor item states why (below).
- **One channel, one contract.** Requests, callers, answers, and liftability are sum types, matched exhaustively in
  the operation that needs the answer.
- **The daemon decides, and only the user approves.** A request can't approve itself; answers come only from clients.
- **Facts are asked, not inherited**: a session asks the daemon (`facts`) instead of reading launch snapshots.

**Callers** (`agent/channel.rs`, `Caller`). Every request names its caller with a token, and the daemon also checks
the process on the other end of the connection: on macOS its audit token (`LOCAL_PEERTOKEN`, whose pid is the
process's), elsewhere its credentials. A token presented by the wrong process is refused.

| Caller | Token | Accepted from |
| --- | --- | --- |
| pi's process | the session token, issued at launch, forgotten when the session ends | pi's process |
| a process pi started | pi's session token | a descendant of pi's process, by its chain of parent processes |
| a bash call | a call token, issued when the daemon starts a sandboxed call, forgotten when it ends | the call's process group |
| the launch helper | the one-time launch token, behind fnox only | any process (spent once) |

- `PITON_AGENT_TOKEN` carries the process's own token: pi gets the session token, a sandboxed call its call token.
  The daemon puts the call token in place of pi's in every call's environment, and the extension leaves pi's token out
  of the environment it sends, so a call never holds pi's. A host run gets no socket and no token: it has no sandbox.
- pi's process is the one the daemon started (the sandbox helper and pi's launcher `exec`, keeping the pid). Behind
  fnox, pi is fnox's child: the helper (`sandbox-exec` or `launch-exec`) sends `launched` with the launch token
  (`PITON_LAUNCH_TOKEN`, its own variable) just before it becomes pi, and the daemon records that connection's
  process as pi's. Until then, the session token is refused.
- A process pi starts (a `piton config` call, an MCP server, the reviewer pi, and in a host session the agent's bash)
  inherits pi's token and is a caller of its own: the daemon follows the peer's parent processes (`proc_pidinfo` on
  macOS, `/proc` elsewhere) and finds pi's. It may read facts and nothing else. A process that leaves pi's tree (a new
  parent) is refused. A sandboxed bash call isn't pi's child: the daemon starts it, with a call token.

**Requests.** One request per connection, `{"token": "…", "request": {"type": "…", …}}` on one line, every field
strict. Each has its own answer, line by line; a request refused before it's handled gets one line,
`{"type": "refused", "why": "invalid" | "unidentified" | "token" | "not_allowed" | "ended", "message"}` (`token`
adds `reason`: `unknown_token`, `wrong_process`, or `not_yet`; `not_allowed` adds the `caller` and the request).

| Request | Callers | Asks the user | Narrowest answer |
| --- | --- | --- | --- |
| `facts` | pi, a process pi started, a bash call | no | — |
| `write` | pi | yes (diff) | once |
| `delete`, `rename` | pi | yes (what it does) | once |
| `run` | pi | for a rerun, or a widened or host run from pi's process | once |
| `launched` | launch helper | no | — |
| `lift` | pi | unless a session approval covers it | once |
| `lifts` | pi | no (a stream) | — |
| `worker_create`, `worker_delete` | pi | as `[workers.permissions]` says | once |
| `worker_list` | pi | no | — |
| `changed` | pi | no | — |
| `workflow_entity_started`, `workflow_entity_changed`, `workflow_entity_workflow`, `plan_published`, `children_planned`, `pull_request_recorded`, `pull_request_forgotten`, `tracker_item_status`, `tracker_item_phase`, `pull_request_state`, `relations`, `workflow_entities` | pi | no | — |

The socket server (`agent/socket.rs`) only reads the peer, parses, accepts the token, authorizes the request for its
caller (`channel::authorize`, exhaustive), and dispatches to the request's handler (`facts.rs`, `write.rs`, `run.rs`,
`lift.rs`, `workers.rs`, `relations.rs`, the launch). `lift` and `lifts` are described under "Lifts for pi's live sandbox" below, and
`run` from pi's process under "Runs from pi's process".

**Relations** (`agent/relations.rs`, the model in `relations/`, kept in the state database). The workflow tools
record the work relations as they make them, and read them back, so the daemon knows each one the moment it's made.
The database is the only store of a workflow entity's record: the tools keep no `metadata.json` or `resource-ids.json`, and
outside a Piton session they refuse.

- `workflow_entity_started {directory, owner, shape, parent?, workflow, revision?}` records an Epic, Task, or parent
  Task started in the session's project (a planned child of `parent` becomes started), and the session takes its
  tracker item up; `workflow_entity_changed` (the same fields, plus `from`) updates a recorded one (its branch, kind, parent, directory, or
  workflow state). `from` names the entity's current directory for a change that moves it and replaces its item at
  once (a Linear Task converted to an Epic on a new Project); the sessions that took the old item up follow it.
  `workflow_entity_workflow {directory, revision, workflow}` replaces only the workflow state. An entity is one row for its
  life: updates keep it, so its pull requests and children stay linked. `owner` is `{kind: "tracked", item}` or
  `{kind: "local", title}` (a Task only); `shape` is `{kind: "task", branch: {name, start, target}}`, or `{kind:
  "epic" | "parent_task", branches: {base, umbrella?, relation}}`.
- `workflow` is the rest of the entity's record as the workflow tools define it (Kind, design, PR intent or parts,
  publication state, provider IDs), opaque to the daemon and validated by the pi package's schema. Every write of an
  entity already started names the `revision` it read, and the daemon bumps it; a write over another revision is
  refused as `stale_state {revision}`, so two steps never overwrite each other. A new entity, or a planned one being
  started, names none.
- `pull_request_forgotten {directory, repository, number}` drops a PR the forge proved isn't the entity's;
  `workflow_entities {}` lists the source's started workflow entities (directory, shape, item, reference).
- `plan_published {directory, url}`; `children_planned {parent, children}` (a parent's planned Tasks, in plan order;
  every child planned before must stay listed, a canceled one included); `pull_request_recorded {directory,
  repository, number, url, head, target, part?}` (a part's PR takes the next part order).
- `tracker_item_status {item, status}`, `tracker_item_phase {item, phase}`, `pull_request_state {repository, number,
  state}`: the state a tool just set, kept at once as the tool's intent with the session and time; a live read later confirms or corrects
  it, and every change is logged (`state_changes`). The tracker and forge stay the truth. A tool reports as it prepares
  its write, so a read in the next minute that differs (one that ran before the write landed) leaves the intent; past
  that minute a read that differs wins. A watched session whose read was held reads again just after the minute ends,
  without reusing the held answer, so a report whose write never landed is corrected then.
- `relations {by: {kind: "directory", directory} | {kind: "tracker_item", item}}` reads a workflow entity with its
  tracker item's kept state, its parent, its children in plan order, its pull requests, and the sessions that took it up.

Directories are absolute and must be under the session's source's `.piton/.local/epics/` or `tasks/` (a worker's
link included); tracker items are stable IDs. Workflow entity requests answer `{type: "relations", workflow_entity}`
(its pull requests under `pull_requests`), state requests `{type: "tracker_item", tracker_item}` or `{type:
"pull_request", pull_request}`, and a request that breaks the relations' rules `{type: "refused_relation", refusal:
{why, …}, message}` with nothing changed (`outside_shared`, `workflow_entity_conflict`, `unknown_workflow_entity`,
`unknown_tracker_item`, `unknown_pull_request`, `unknown_parent`, `parent_is_not_a_parent`, `local_not_task`,
`tracker_item_elsewhere`, `child_missing`, `not_a_part_task`, `pull_request_elsewhere`, `stale_state`).
`workflow_entities` answers `{type: "workflow_entities", workflow_entities}`. A request that writes has the project's watched sessions' widgets and the session list read again. The session
widgets, worker bases, and the session list's groups read the relations; the live read keeps what it finds in them
(`Source::Read`), and records a Task's part PRs it finds on the forge (see the session widgets' live read).

**Facts** (`agent/facts.rs`). `facts` answers the session's view in one line, `{"type": "facts", …}`, decided once at
launch and kept on the session's handle:

- `runtime`: `host` or `sandbox`, which permission tables apply;
- `grants`: which of the repository's committed grants the session keeps (`{"kind": "all" | "only" | "none"}`), the
  launch's by design, so a commit or a trust decision during the session doesn't widen it;
- `protected`: the session's protected files, the definition the daemon checks a protected write against;
- `global`: the global tier;
- `workspace`: the folder pi runs in, its checkout, and the checkout's relation (`{"kind": "source"}` or
  `{"kind": "worker", "source", "name"}`). The worker root and project slug join it with the data folder for workers
  (#340).

Every `piton` command that reads configuration asks for it when it runs in a session (`PITON_AGENT_SOCKET` and
`PITON_AGENT_TOKEN` set), so the workspace's environment can't move what it reads: all of them take the session's
global tier (unless `--config-home` names one); `piton config` also its runtime (unless `--runtime` does), its kept
grants, and its protected files; `piton sandbox show` and `why` its kept grants. The daemon and the launch helpers
(`sandbox-exec`, `launch-exec`, `gate-connect`) never ask. A refused or unreachable channel is an error, never a
fallback to this process's own reads. Outside a session they read
the configuration and the state database directly. The pi package asks for the runtime through its client
(`pi/extensions/__lib/runtime.ts`), once per process; the rest comes from `piton config resolve`, which asks itself.
`piton sandbox inside` answers a different question with no daemon: whether this process runs inside a sandbox, as
the kernel says (`sandbox_check`), for mise tasks and host-only commands. The only variables a session's pi gets
from Piton are the socket path, its token, and `PITON_BIN`. The pi package's one client is
`pi/extensions/__lib/agent.ts` (outside a session, `{kind: "noSession"}`); the Rust one is `agent/client.rs`.

**Answers** (`agent/answer.rs`). Every approval-gated request shares one shape; a kind fills in what each carries, and
one it doesn't offer can't be built.

- **Narrowest:** "once" when the daemon can bound the operation (one rerun of a bash call, one write, one lift for one
  action), or "until the run settles" when it can't (a block in pi's own process), ending at pi's `agent_settled`,
  not `agent_end` (retries, compaction, steering, and follow-ups continue after it). A kind offers one, never both.
- **For this session:** until the session ends; nothing saved.
- **Always:** saved where the kind says, only for kinds that have a saved form.
- **Deny.**

**Questions** (`session/questions.rs`, #416). Every question a session asks the user is one value of one sum type:
a protected write, delete, or rename, a block question (the agent's rerun or Piton's own), a process question, a network question, a
worker question, or a lift. The session holds one showing and the rest in one queue, in arrival order across kinds,
with one path to show, answer, show again, settle, and expire; nothing is refused because another question is open.

- **Per kind**, a question supplies only its dialog, how its answer is read, its timeout, what it does when it ends
  unanswered, and whether its asker stopped waiting (its connection closed). Approvals (writes, block questions,
  network questions, worker questions, lifts) end after `approval_timeout`, counted from when they're first shown and
  kept when they show again (a next stage, "Choose an answer below"); the action doesn't happen and the asker is told.
  Process questions are notices: nothing waits on them, so they never time out.
- **pi's dialogs take the slot too.** A question waits while a dialog of pi's own is pending (a file review, an
  extension's prompt), and shows once it's answered or expires. The replay records whose each pending dialog is, pi's
  or the session's (`replay::Owner`). A dialog pi opens while a question shows still appears; pi can't be held back.
- **Ending unanswered.** A waiting question whose asker stops waiting is dropped without showing; the showing one ends
  and its dialog closes in every client (`SessionCmd::Settle`, sent when the asker's wait ends). When its dialog
  leaves with the run (pi's `agent_settled`), an approval is refused and the agent told; a process or network question
  goes back to the front, to show again.
- **Network questions** gather every held connection to the same destination, showing or waiting; one answer settles
  them all. A connection the gate let go is dropped from its question.
- Typed answers from `view` clients (`session.decide`) take the showing block question by its typed id; answering
  either rendering closes both.

**The floor** (`launch/sandbox/grant.rs`, `Liftability`): what no approval lifts from a sandbox, each with its reason.
Liftability is one typed classification of each deny, read both by the widened sandbox (`all` keeps exactly the floor)
and by block reports; the daemon checks it again before granting anything.

| Item | Why | Way out |
| --- | --- | --- |
| The control socket | A sandbox that reached it could approve its own requests and start host sessions | None; the daemon's operations go through the channel |
| The state folder, for writing | It holds trust decisions and the agent socket | None; reads go through fact requests |
| Configuration levels, pi's agent directory, protected files, fnox's files, and the folders on their way | They decide what later sessions may do | An approved write (diff), delete, or rename through the channel |
| A socket an entry allows, and the folders on its way | Moved aside, another socket could take its place | None |
| The user's own `"deny"`, `"read"`, and `false` switches | The user's explicit choice | None; the user edits the entry |
| Credentials while fnox is on | The sandbox could run `fnox get` | A host run the user approves |
| fnox's daemon socket, while fnox's proxy runs: its folders and its name anywhere | The daemon hands cached secrets to anyone running as the user | A host run the user approves |
| pi's credentials (`auth.json`, `mcp-auth.json`), for a command | Only pi's own process needs them | A host run the user approves |

Everything else is liftable once the user approves it: Git's control files, credentials while fnox is off, sockets,
services, TCP listens, and paths outside every grant.

**Lifts for pi's live sandbox** (#408, `agent/lift.rs`, `session/lifts.rs`, macOS only). pi's running sandbox is
widened with Seatbelt extension tokens, so a block in pi's own process needs no restart.

- **Profile.** pi's policy carries `lifts: Pi` (`rules::Lifts`); a bash call's never does, so a call never consumes a
  token. Every liftable deny is followed by its companion, `(allow <op> (require-all <its filter> (require-not <each
  floor deny's filter for that operation>)… (extension "com.piton.lift.<kind>")))`, in Piton's own classes: `read`
  (credential reads while fnox is off), `write` (writes, and Unix-socket connects and binds), `mach`, and `listen`. Floor
  denies get no companion; a floor deny after a companion wins by order, and one before it is excluded by
  `require-not`, so a token reopens only what a liftable deny closed. The liftable denies are those
  `grant::liftability` calls liftable, plus the base's: writes outside every grant, the socket base, the closed Mach
  list, the keychain's services while fnox is off, and closed listening. The user's own service deny and `false` for
  listening are floor.
- **Tokens.** The daemon issues each with `sandbox_extension_issue_{file,mach,generic}_to_process` for the audit token
  of pi's connection, so only pi's process can consume it; a resolved path (Seatbelt matches resolved paths; a missing
  file's folder must exist). Before issuing it checks the target again (`grant::check_live`): refused when any deny that
  covers the path is floor or the user's own, not only the deciding one, and for a folder when such a deny covers
  anything below it; for a write token, connect and bind denies count too (its class reopens them).
- **The addon.** `cli/native/lift.c`, a Node-API module (`consume(token)`, `release(handle)`), is compiled by
  `cli/build.rs` with clang (the Node-API functions it calls are resolved by Node at load, so no Node headers) and
  embedded in `piton`. The daemon writes it to `<state>/native/lift.node` at start, a folder every sandbox may read
  (`PitonArea::Native`); the pi package loads it from next to `PITON_AGENT_SOCKET`. Every install carries the build
  matching its daemon.
- **`lift {targets, reason}`**: code in pi's process asks to widen its sandbox for one action (`__lib/lift.ts`,
  `lift(targets, reason, action)`). The user answers once, for this session, or deny; the client consumes the tokens,
  runs the action, and releases them in `finally`. A floor target is `not_granted` without asking; otherwise the
  question waits its turn ("Questions" above), and no answer in `approval_timeout`, or the run ending, is
  `not_granted` too. Off macOS, `unsupported`; outside a session, the action runs directly.
- **`lifts`**: the permissions extension holds this stream open from `session_start`. The daemon sends
  `{type: "grant", id, token, lift, for_child}` and `{type: "revoke", id}`; pi answers each grant with `consumed` or
  `failed`. `for_child` says the block was in a process pi started (a refusal whose pid isn't pi's), not pi's own.
  When it closes, every grant ends. Without a stream (the addon didn't load), blocks offer no live answers.
- **Lifecycle** (`session/lifts.rs`, one state machine): a grant is offered, then active once consumed; an "until the
  run settles" grant is revoked at `agent_settled`, a session grant when the session ends, every grant when the
  stream closes. A grant that ends forgets that its block was asked about, so the same block in a later run is asked
  again.
- **MCP servers.** A stdio server is pi's child and keeps the sandbox it started with. When a grant for a child's
  block is consumed, the MCP extension registers each stdio server it owns again (pi connects it again at once), so
  it inherits the grant; servers other extensions registered are named in a notice pointing to `/mcp reconnect`. A
  grant for pi's own process restarts nothing.
- **Limits.** While a path is open, every part of pi's process can use it, the agent's write and edit tools included
  (the question says so); bash calls can't, since each runs in a sandbox of its own. A file opened during a lift stays
  writable after release: the sandbox checks at `open`.

**Runs from pi's process** (#407, `agent/run.rs`, `session/commands.rs`). Code in pi's process (an extension, a
workflow tool) asks the daemon to run a program where it needs to, and the daemon decides as it does for bash calls.

- **The request.** `run {origin, cwd, timeout?, reason?}`, one request for every run. `origin` is a sum type:
  `{kind: "bash_call", call_id, command, env, rerun?}` (the agent's bash tool call), `{kind: "typed", command, env}`
  (a `!` command), or `{kind: "pi", program, runtime}`. A pi run's `program` is `{kind: "shell", command}` (pi's shell
  and `shellCommandPrefix`) or `{kind: "exec", argv}` (no shell); its `runtime` is `{kind: "sandbox"}`, `{kind:
  "widened", grants}` (`[sandbox]` keys, exactly what a narrowed `[[sandbox.commands]]` grant takes), or `{kind:
  "host"}`. Only pi's process sends `run`.
- **The decision**, in order: `cwd` must be inside the checkout or its source; a saved `[[sandbox.commands]]` entry
  matching the program's text (an `argv` as shell words) decides; a session approval for that text and widening
  decides; the session's own sandbox runs without asking; a widened or host run asks the user, the block question with
  an asker of `pi` ("An extension asks to run this…"), whose sandbox side lists the entries it adds.
- **The user's own entries hold.** Before asking, a widening is checked against the launch's `[sandbox]` chain
  (`grant::check_widening`): a switch any level sets to `false`, a path at or inside one set to `"deny"` (or `"read"`,
  for a write), sockets included, and a connection or service set to `"deny"` refuse it without asking (`not_run`,
  naming the entry and its file). The widening is then resolved as a narrowed grant in the project's own file
  (`Resolver::with`), so the floor holds too.
- **Answers:** once, for this session, always (a `[[sandbox.commands]]` entry: `runtime = "host"`, or `runtime =
  "sandbox"` with the entries asked for as its `grant`; the session also approves the exact text until it ends, since
  saved entries are read at launch), or deny.
- **Where it runs.** Its sandbox carries the pi-run tag (`<session tag>-p`), so its refusals are never taken for pi's
  own (no notice, no lift question). It gets the session's launch environment, or `host_env` on the host; a pi run
  sends none. It isn't asked about after it fails: its caller reads the exit and the output.
- **The client** is `pi/extensions/__lib/run.ts`, `runProgram(program, {cwd, where, reason})`, returning `exited`
  (code and output), `timedOut`, or `notRun`. Outside a session, or in a host session, it runs the program itself.
  The workflow deletes branches (after shipping and after a failed initialization) without it: `git update-ref -d
  refs/heads/<branch> <commit>` in pi's own sandbox deletes only the ref, never asks, and refuses a branch that moved
  off the commit the caller verified. Only when `.git/config` still has settings for the branch does it remove them
  through a run widened by `allow_git_control_files`, which asks; a declined removal leaves them, and the branch is
  still deleted.

### Asking when the sandbox blocks

When the sandbox blocks something a sandboxed agent needs, the user is asked (#241), and nothing runs fully
unsandboxed unless the user chooses the host for a command (#335). Permissions decide whether the agent may make a
call; the sandbox decides what a running process may touch; when the sandbox blocks something, the user decides.

**The floor** is what no approval lifts: protected files, every configuration level and pi's agent directory (and
the folders on the way to them), pi's credentials for a command, the daemon's state and control socket, the user's
own `"deny"` and `"read"` entries and `false` switches, the files
fnox loads, and, while fnox is on, the credential denies (the sandbox could run `fnox get`) and fnox's daemon socket
(the daemon hands cached secrets to anyone running as the user). The configuration in it
changes only through a write the user approves ("Protected files"); the rest never. Only a command the user chose to
run on the host passes it, since a host run has no sandbox at all. `all` is the launch's policy with everything else open: writes
below every entry of `/` (nono refuses a write grant on `/` itself), every socket connect and bind allowed first, and
TCP listening open, then the launch's
rules with every liftable deny left out, so the floor still decides last
(`grant::liftability`, from each deny's source and target, matched exhaustively). Git's
control files and the credential denies (fnox off) aren't floor: `husky install` and Git's keychain sign-in work once
approved.

**Every bash call runs through the daemon.** A sandboxed process can't apply a new sandbox (pi-findings: "Sandboxes
don't nest"), and a refusal can't be traced to the command that caused it afterwards: macOS reports the refused
process's pid, which is usually gone, and hides another process's environment from a non-root reader. So in a
sandboxed session the daemon, outside any sandbox, starts every bash call and `!` command itself, through
`piton sandbox-exec` (`agent/run.rs`), each in its own sandbox: the session's policy, unless a grant or an approval
widens it, tagged with the call. pi, its extensions, and MCP servers stay in pi's sandbox, which carries the session's
tag; a process can't leave or widen its sandbox, so only the daemon can start one with more. Where a call runs is one
sum type the daemon decides and the runner matches (`Runtime`: the session's sandbox, a widened one with what widened
it, or the host with what put it there), so nothing runs on the host by default: a host run starts the shell itself,
with no helper and no policy, and only a saved `runtime = "host"` entry or the user's answer makes one.

- The permissions extension registers pi's own bash tool definition (rendering, truncation, session environment) with
  operations that send `run {origin: {kind: "bash_call", call_id, command, env, rerun?}, cwd, timeout, reason?}` on the
  channel and stream the answer (output chunks, then the exit, a timeout, or why it didn't run), and handles
  `user_bash` the same way (`origin: {kind: "typed", command, env}`). Outside a daemon-launched sandboxed session pi's
  own bash stays.
- The daemon accepts a request only for a bash call pi reported running (`tool_execution_start`) with exactly that
  command, once per call; a rerun only when that call's arguments asked for it (`rerun: {runtime}`). A typed
  command always runs at the session's policy. The daemon picks the shell and `shellCommandPrefix` from pi's settings
  files (the agent directory's and the workspace's `.pi/`, neither writable from the sandbox).
- At the session's own policy the command gets the environment the extension sends (pi's shell environment); widened,
  the session's launch environment, so a request can't point a granted command at its own `PATH`. Either reaches only
  the command: `piton sandbox-exec` runs outside any sandbox until it applies one, and the dynamic loader reads `DYLD_*`
  before `main`, so every sandboxed start (pi, environment tools, Git for workers, these commands) gives the helper only
  its own variables and carries the command's environment in `PITON_LAUNCH_ENV`, which it unpacks after applying the
  sandbox. On the host, the command gets the session's launch environment, the workspace's environment tools'
  values included (as Claude Code passes its own environment to an unsandboxed command), without `PITON_AGENT_TOKEN`
  and `PITON_AGENT_SOCKET`, so it isn't taken for the session's pi. A sandboxed call gets its own
  call token instead of pi's ("The channel to the daemon"). At launch the daemon
  records which of those values came from a file the launch's sandbox can write (`launch/env.rs`,
  `SandboxEnv::agent_writable`; a tool that names no file counts as writable), and the block question shows them on its
  host side.
- When a call runs anywhere but the session's own sandbox, the daemon sends `{type: "ran", runtime: "sandbox" |
  "host", by: "grant" | "approval" | "session"}` before its output, and the extension adds a line saying where to the result. A
  sandbox run by a saved entry only says the entry widened it (its grant may be narrowed); an approved rerun says
  everything but the floor was open.
- As in pi's bash, the call ends when the shell exits and its background jobs keep running; the agent's stop (the
  connection closes) or the timeout kills the call's process group.
- Limit: commands the daemon runs don't go through fnox's proxy. And pi reports a call running before its permission
  gate decides, so another command could ask the daemon to run a call that's still waiting for an `ask` answer; only a
  command a per-command grant covers runs widened that way, and a rerun always asks the user.

**Per-command entries** (`[[sandbox.commands]]`, `match = "bash(...)"`, a required `runtime`: `"sandbox"` with
`grant = "all"` or a table of the `[sandbox]` grant lists, or `"host"` with no grant; in a repository's committed
file, only once the user trusts it;
`CommandRuntime` in the model, so a host entry with a grant can't be represented): a matching call runs where its
entry says from the start, never failing first. The
daemon matches with a Rust port of the permissions extension's Bash analysis and glob (`agent/command.rs`), held
identical by one fixture file run by both test suites (`pi/tests/fixtures/bash-matching.json`): every command node must
match the same entry, and a command that writes a file through a redirect gets no grant. One exception, only the
daemon's (`agent/filter.rs`): a safe filter at the end of a pipe, right after a command that matches, needn't match
itself (`mise run test 2>&1 | rg fail`). Agents filter noisy output, and a grant lost to the filter asks the user
again on every run. The grant widens the whole shell, so a filter qualifies only when it can't use the widening:
`head`, `tail`, `wc`, `sort`, `uniq`, `cut`, `tr`, `grep`, or `rg`, with literal arguments, options from that
filter's allowlist (so nothing that runs a program or opens a file, named or not), no file operand, and only output
redirects, so it reads nothing but the pipe. A filter before the command, joined with `;`, `&&`, or `||`, or in a
subshell gets no exception. Widening only the granted stage was rejected: a macOS sandbox only narrows inside a
process, so the daemon would have to start the shell widened and rewrite the command to narrow every other stage. A narrowed grant's policy is
the launch's resolved again with the grant's lists added, so it never reaches the floor either.

**Who asks.** Piton asks when it sees the block: when a call run in the session's own sandbox exits non-zero, the
socket asks the session (`SessionCmd::RunFailed`, decided by `Commands::after_failure`) whether the call has a
recorded block an approved rerun lifts (`grant::command_block` against `all`). The kernel's record usually arrives
within ~5 ms, so the socket looks every 10 ms for at most 50 ms, and stops at the first look that finds a block. A
success never waits. Credential reads (ssh's key probe on every SSH Git command), blocks the floor decides, and
silenced blocks are reported, not asked; the question for any other waits its turn ("Questions" above). Every operation's
refusal reaches its call, since the default deny is tagged (below): a preferences write (`user-preference-write`, which
`all` lifts), a blocked `open` (`lsopen`, which `all` lifts), `osascript` scripting another app
(`file-issue-extension`, refused even with apps open), a signal to another process or a `sysctl` write (floor: only a
host run passes them). Refusals programs hit and recover from
(`grant::INCIDENTAL`: `open`'s and `osascript`'s `sysctl-write kern.grade_cputype` and connect to syslog's socket) never
ask, and are listed only when nothing else was recorded. For `open` and `osascript`, the target check below then
decides. Two refusals never reach a call: `job-creation` (`launchctl submit`, `at`) and `forbidden-exec-sugid` (a
setuid program: `ps`, `top`, `sudo`) aren't decided by the profile's default, so their records carry no message; the
agent's `rerun` covers them. When asked, the socket sends `blocks` and `blocked`; an approved rerun's output and exit become
the call's result, and a denial or no answer sends `not_rerun` and the first run's exit. A failed call's result ends
with the blocks recorded for it (`operation target`, with why one isn't asked about), even when nothing is asked. After
the user denies a block question (Piton's or the agent's), an agent `rerun` of the same command is refused for the rest
of that run. Records
later than 50 ms (node's first refusals can take seconds) aren't chased: they stay on the call, and the sandboxed bash
tool's system-prompt guideline tells the agent that such a failure is likely a block and to ask with `rerun`.

**The block question.** The agent asks for a rerun with `rerun: {runtime: "sandbox" | "host"}` (and a `reason`) after
a command failed in the sandbox and Piton didn't ask; `runtime` is only a hint for the side the question opens on, and
anything else in `rerun`, such as a grant, is refused. The question is Piton's own, a typed value the daemon holds
(`agent/question.rs`): the command, who asked (`Asker`: the agent with its reason, or Piton, which opens in the
sandbox), the refusals the kernel recorded for the call's last run, what `open` would do, the session's
agent-writable variables, and the runtime it opens on (the hint: sandbox at `all`, or the host; both are always
offered). Answers, each in the chosen runtime: once; this command for the session, after which later calls of exactly
that command run there without failing or asking until the session ends (after a saved entry that matches, nothing
saved, `by: "session"`); deny; or always for this command or an edited pattern, in this project (its source
checkout's `.piton/config.local.toml`) or everywhere (the global `config.toml`). Always appends one
`[[sandbox.commands]]` entry, `runtime = "sandbox"` with `grant = "all"` or `runtime = "host"`, and new sessions use
it. `session.decide` takes `{"once": runtime}`, `{"session": runtime}`, `"deny"`, or
`{"always": {runtime, scope, pattern}}`. The daemon renders the
question per connection, by the protocol its hello chose, so the view protocol isn't shaped by pi's dialogs:

- `view` clients (the apps) get it typed in the session state (`questions`) and answer with `session.decide`. The apps
  draw the runtime as a switch (left and right arrows with a keyboard), the pattern inline, and on the host side the
  agent-writable variables in a disclosure folded by default.
- `rpc` clients (`piton attach`, so pi.nvim) get pi's dialog record (`select`), inserted like the protected-write
  dialog and kept out of the `view` state's `dialogs`. Its first option, "Choose an answer below", decides nothing and
  shows the question again (clients highlight the first option, and pi's `select` has no unselected state), so Enter
  alone never answers; its last switches the runtime and shows it again; a pattern is a second dialog, an `input`
  prefilled with the command and subcommand plus ` *`. On the host side the title lists the agent-writable variables,
  ten per file. A label of the other runtime's dialog denies.
- Both map to the same typed answer, and answering either closes both. This is the first Piton question; protected
  writes and process questions are still pi dialogs (#338 generalizes it).

Only a client answers. It waits its turn in the session's questions ("Questions" above); no answer within `approval_timeout` (host
configuration, 10 minutes by default, or `"never"`), a dismissal, or the run ending means it doesn't run, and the agent is told which. `open` and `osascript` are decided by their target first
(`agent/open/`): `osascript` is refused; `open` of an `https://` link says it opens in the browser; another URL
scheme names the app Launch Services hands it to (`LSCopyDefaultApplicationURLForURL`, asked by the daemon) and is
refused when none does or the app is one the sandbox could have written; a file or app the sandbox could have written,
as a path or a `file:` URL (decoded to its path), is refused, since macOS would run it unsandboxed. These checks
guard both runtimes. A sandboxed rerun opens every Mach service and launching apps (`grant::all`), so an approved
`open` opens.

**Blocks with nothing to rerun** (an MCP server, an extension, pi itself). Every deny Piton emits carries
`(with message "piton-<tag>")`: `<session>-<random>` for pi's sandbox, `<session>-<random>-<n>` for a call's. A
leading tagged `(deny default)` replaces nono's untagged one (a profile has one default action, and the last wins), so
every refusal no rule decides carries the tag; a leading tagged `(deny file-write*)` labels writes outside every grant
(Piton asks nono for no write grants, so every later grant still wins); and the keychain's Mach denies are repeated
tagged. A blocked process's refusal an entry can't lift (a signal, a preferences write) is a notice; an incidental one
(`grant::INCIDENTAL`) is only logged.
The daemon runs one `log stream` (outside any sandbox; `log` refuses inside one) for the Sandbox kernel extension's
tagged reports and routes each to its session by tag (`daemon/refusals.rs`). A call's tag: kept for that call (shown
when it's rerun); a typed command's (`<session>-<random>-u`): the user saw it fail. The session's tag, or a call
forgotten since (its background job): a blocked process, every one brought to the user, in order, and each process,
operation, and target once (again after a live grant that answered it ends). Its question waits its turn in the
session's questions ("Questions" above), never times out, and is asked again when its dialog leaves unanswered with the
run it showed in.

The answers depend on whose block it is (`agent/block.rs`, `Live`). In pi's own sandbox (the session's tag), with its
`lifts` stream open and the live check passing (`grant::live_lift`), it's lifted while pi runs ("Lifts for pi's live
sandbox" above): **Allow until the end of this turn** (until `agent_settled`), **Allow for this session**, **Always** in this project or
everywhere when a saved form exists (the entry is saved and lifted now, and the session's later bash calls get it too,
no restart), or **Not now**. Git's control files and the keychain while fnox is off have no saved form, so only the
live answers; the question says that while a path is open the agent's write and edit tools can change it too. A call's background
job can't take pi's token, and without a stream nothing is lifted live: then only **Always** (for new sessions and
commands) and **Not now**, with why. The saved form is the `[sandbox]` entry that lifts it
(`grant::lift_for`), one key set in its table through the config writer's dotted keys (`KeyPath`, a path quoted):
`"<path>" = "write"` in `filesystem` for a write (a file or a folder alike), `"allow"` in
`network.unix_socket_connections` for a socket it connects to (one in a credential folder too, which that entry opens
for connecting) or in `network.unix_socket_bindings` for one it creates, `"<name>" = "allow"` in `macos.services`,
`allow_tcp_listening = true` for a TCP listen (`network-inbound local:*:<port>`). An entry is offered only when the
launch's configuration, resolved again with it as the nearest file's, allows the refused access. "Everywhere" saves the folder above the path's first component
that names the source or checkout as pi and Claude Code name per-folder state (the path with `/` made `-`), unless that
folder is `/`, home, directly in home, or holds a project. The question names each Always's exact entry; a dismissal
is Not now. It saves no denial, as Codex's prompt doesn't: a block the user never wants is a `"deny"` they write, and a
block an entry of theirs decides (`DeniedBy::UserDeny`: a `"deny"`, a `"read"` written to, a `false` switch, a
service deny) is only logged, never asked or noticed. A path with the refusing process's pid as a whole
number in a component is never offered as that path: the folder above it is, when it isn't under a temp folder, the
home folder or directly in it, and lifts the block; otherwise `NoLift::PerProcess` makes it a notice. A process's
credential read (nono's deny groups) is never asked about: it's a probe programs recover from, so a warning notice
(`session/notice.rs`), once per process and path. A keychain block (`DeniedBy::Keychain`: `Readable` with fnox off,
`ClosedForFnox` with it on, matched exhaustively) and a write to Git's control files are asked about when pi's sandbox
can be lifted live, and are notices otherwise. Refusals by the floor, fnox's files, and operations nothing lifts are
notices too. Every notice that can be quieted
ends with the entry that makes it the user's own (`session/notice.rs`, `Quiet`): a `"deny"` in the block's own table
for a path or a host (the folder, unless that's too broad; it closes it to approved commands too, and the notice says
so), `allow_git_control_files = false` for Git's files, and a `silence` entry for what has no path or host (a Mach
service or a TCP listen, matched by target and optionally the process name). Presets add `silence` entries of their
own (`SilenceSource::Preset`), a path among them for `claude`'s socket probes. Notices go to the session view
and, as a `notify` record, to attached pi.nvim clients. macOS reports
only a process's first refusal and folds repeats; refusals inside commands that still succeeded aren't surfaced.

Every request and its outcome is logged in the daemon log, never a command's output.

### Deploying from a sandbox

Status: planned. Today installs are host-only (`mise run cli:install`, `apps:mac`, `apps:iphone`, `apps:ipad`).

An agent in a sandboxed session may deploy what it built: the daemon, the Mac app, or the iOS app on the iPhone or
iPad. This doesn't widen what the agent can do: the code it wrote runs on the host once deployed, whoever runs the
deploy, so a person approving each one adds no safety. What deploying must not do is disrupt work in progress, and
that's what gates it: the daemon decides when a deploy may take effect, and an agent can't skip that check.

The sandbox keeps every restriction it has. A deploy is a request, and the host does the work:

- **Deploy socket.** The daemon listens on a second Unix socket (`~/.local/state/piton/deploy.sock`, `0600`). The
  sandbox closes the state folder, so this feature adds an allow for it, making it the only Piton socket the sandbox
  allows besides `agent.sock`. It speaks one request, `{deploy: daemon | mac | iphone | ipad,
  checkout}`, and nothing else: no session control, no host-mode launches, no paths or arguments to run. The control
  socket stays out of the sandbox.
- **Checkout.** The daemon builds from the checkout the request names, accepted only when it's a source or a worker
  that resolves under a known project (as for launches, "Workers"). It runs the existing `mise` task there, on the
  host, with the user's environment: signing, `/Applications`, `launchctl`, and `devicectl` happen in the daemon's
  context.
- **One at a time.** Deploys run in order: they share build folders and devices. Build output goes to
  `logs/deploy/`, which the sandbox can read.
- **CLI.** `piton deploy daemon|mac|iphone|ipad [--from <checkout>]` sends the request (over the deploy socket in a
  sandbox, over the control socket on the host) and prints the outcome; `piton deploy status` shows a pending one.
  Refusals are typed and exit 4, like `piton worker`.

#### Gates

A deploy builds and installs at once when that disrupts nothing, and otherwise waits for a safe moment or is refused,
per target:

- **Daemon.** Replacing the daemon restarts it, and a restart ends every pi (see "Deferred": sessions don't survive
  restarts; they continue from their files, and an in-progress turn is lost). So the daemon is swapped only when no
  session is busy: `working` (a run or a compaction), `needs_input` (a pending dialog), or `stopping`. Idle sessions
  don't hold it back; their clients reconnect (pi.nvim reattaches, the apps resume from their sessions' files).
  - The request builds and signs the new binary right away and stages it next to the installed one. A build failure
    is reported and nothing changes.
  - The swap then waits until every session is idle. That includes the requesting agent's own session: its turn ends
    before the restart, so the agent never cuts itself off mid-turn. The reply says the daemon is staged and which
    sessions it waits for.
  - While a swap waits, the daemon state carries it (`deploy: {target, from, waiting_for: [sessions]}`), the apps
    show it, and the user can restart now (Mac app, or `piton deploy daemon --now` on the host). `--now` isn't
    accepted on the deploy socket. A newer request replaces a staged one.
  - Swap: the old daemon stops every pi as on shutdown, moves the staged binary into place, keeps the previous one,
    and asks launchd to restart it. Before exiting it starts the previous binary as a watchdog: if the new daemon
    doesn't answer on its socket within 30 s, the watchdog restores the previous binary and restarts it, and the
    failure is logged. A broken daemon can't be fixed by a deploy through itself, so it must never stay installed.
- **Mac app.** Replacing it quits and relaunches Piton.app. That ends no session: the app reconnects and resumes
  every watched session from its last `seq`. Not gated by sessions. Gated by the app's outbox: a message not yet
  confirmed is kept on the device but waits until the relaunched app reconnects, so the app is replaced only when its
  outbox is empty (it reports this in its hello and on change; an app that doesn't report it is replaced at once).
- **iPhone, iPad.** Installing relaunches the app on the device, which ends nothing on the Mac. The device must be
  paired and reachable; otherwise the request is refused (`device_unavailable`). Gated like the Mac app when that
  device is connected to the daemon.

The gates apply to every deploy, the user's included: on the host, `mise run cli:install` goes through the same
request while a daemon is running (and installs directly when none is). `--now` is the user's override, never an
agent's.

## Scope

### v1

1. Daemon: launching pi with the mise environment, registry, Unix socket, `piton attach` joining sessions with its exit codes,
   id multiplexing, `switch_session` and the move sequence, replay, writer, `piton stop`, `piton ls`.
2. Keep-awake assertion.
3. Session view model and the `view` protocol over the tailnet WebSocket.
4. Piton.app: session list, session view, send/steer/follow-up/abort, dialogs, start/open sessions.
5. APNs notifications with inline reply.
6. LaunchAgent registration, sleep helper.
7. Deploying from a sandbox, with its gates.

Order: 1–2 first, verified with a scripted client against real pi and then with pi.nvim; 3–6 after. Progress is
tracked in the tracker, not here.

### Deferred

- Sessions surviving daemon restarts (a shim process per session owning pi's stdio). v1 keeps per-session state
  self-contained so moving it into a shim is mechanical. Until then, restarting Piton ends every pi; the daemon resumes
  its live sessions from their files when it starts (an in-progress turn is lost).
- A "dialog resolved" record so other clients close a dialog answered elsewhere.
- Diff review on the phone (needs workspace file access, cf. pi.nvim #29).
- Creating sessions from Neovim: pi.nvim only joins sessions; creating needs a Neovim client of the `view` protocol
  (#339).

## Upstream watch

Upstream pi has been building multi-client support: a "server mode" (badlogic in pi#4737) and PR pi#7409 (merged
2026-07-31, `packages/client`/`packages/server` with shared/exclusive session leases; those packages are no longer on
`main`). None of it is in pi 1.5.2. Keep Piton's pi-facing side behind one adapter so a future server mode replaces it
rather than the daemon.

`pi-durable` (experimental, in the same repository) is a library for building your own agent harness in your own
process, with its own storage; it doesn't use the pi coding agent's sessions, settings, extensions, or RPC. Piton
stays on the pi coding agent for now (2026-11-13), but a later switch to a pi-durable runner is a real option: it
would bring restart-durable runs, Piton-owned provider login, and a Piton-owned Neovim client. So Piton's interfaces
are designed for the runtime to be replaced:

- **Clients never see pi.** The `view` protocol, `settings.set`, and `daemon.state` speak Piton's own model
  (sessions, items, dialogs, settings); no pi RPC record, pi setting name, or pi file path crosses to a client.
  `piton attach` (pi.nvim's raw RPC) is the one pi-shaped surface, and it's kept separate.
- **One runtime boundary in the daemon.** Launching, the session task's pi I/O, and the RPC-to-view translation
  stay together behind one adapter; nothing else in the daemon reads pi records.
- **Configuration is Piton's.** The resolver's parts (permissions, MCP, rules, skills, policies, workflows,
  settings) are runtime-neutral; only their delivery is pi-specific (a pi extension today, hooks and sections in a
  pi-durable runner). Which of Piton's parts a session gets is Piton's decision at launch too: the daemon passes
  the pi package's enabled parts on pi's command line (workflows only where `[workflows]` is on). Turning each
  area of Piton on or off, and how cleanly each is isolated, is #482. Settings Piton adds (daemon, sandbox, host and client preferences, and what Piton's
  extensions read) live in Piton's files, never in pi's `settings.json`. pi's own configuration (its
  `settings.json`: default model, theme, packages; `auth.json`, keybindings, sessions, a project's `.pi/`) stays
  pi's, and Piton doesn't write it. If the apps ever change something pi owns (the default model, say), it's a
  Piton setting the adapter applies to pi.
- **pi-specific pieces are named as such:** the protected `.pi/` folder, skill discovery through
  `resources_discover`, `PI_CODING_AGENT_DIR`, and pi's session files. They're the parts a switch removes.

## Open questions

1. A collision caused by a `switch_session` Piton can't see (extension, pi's `/resume`): can Piton detect it, and
   should it report only or also stop one side? Researched in #210.
