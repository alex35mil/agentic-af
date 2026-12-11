# Development

## Requirements

- macOS 27, Xcode 27 (Swift 6.4), Rust 1.99 (installed by mise).
- rustfmt from a pinned nightly, for formatting only: `rustup toolchain install nightly-2026-11-13 --profile minimal
  --component rustfmt`. The import rules in `cli/rustfmt.toml` (one `use` per crate; std, external crates, then this
  crate) are unstable options. Builds, tests, and clippy stay on stable; `cli:lint` and `cli:format` name the date.
- [mise](https://mise.jdx.dev): installs Rust and XcodeGen from `mise.toml` and runs every task.
- pi on the `PATH` (the user's global mise config pins it; this repository doesn't).
- Node (for the daemon's e2e tests and probes).

```sh
mise trust && mise install
```

## Layout

```
pi/                pi package (TypeScript): extensions, skills, workflows; tests in pi/tests
cli/               Rust crate: the `piton` binary (daemon + CLI)
  src/
  tests/e2e/       daemon + attach against real pi (faux model)
  tests/fixtures/  faux-extension.ts: credential-free scripted model for pi
  tests/probe/     pi RPC probes (docs/pi-findings.md)
apps/              Swift side
  Package.swift    all library code (PitonKit, PitonUI, Mermaid, ElkSwift)
  project.yml      XcodeGen spec for the app targets; Piton.xcodeproj and Info.plist are generated, not committed
  packages/        PitonKit (protocol, connection, session store; no UI), PitonUI (shared SwiftUI); both grouped by
                   the same feature folders. Mermaid (the diagram renderer, vendored from beautiful-mermaid-swift and
                   owned here) and ElkSwift (its layout engine, vendored unmodified, EPL-2.0) keep their upstream
                   style: format and lint skip them. Each ships its LICENSE and NOTICES.md
  ios/             iOS/iPadOS app target (thin)
  macos/           macOS menu bar app target (thin)
nvim/              Neovim plugin (Lua): lua/piton/; public API and hooks in nvim/README.md, headless tests in tests/
docs/              confirmed documentation
```

Each area's module layout and naming are recorded as path-scoped rules in `.agents/rules/` (`cli-structure.md`,
`pi-extensions-structure.md`, `pi-workflows-structure.md`, `apps-structure.md`, `nvim-structure.md`), which agents
load when they read the area's files.

## Tasks

| Command | What it does |
| --- | --- |
| `mise run cli:build` | Build the daemon and CLI (debug) |
| `mise run cli:test` | Every CLI test group this environment can run (below) |
| `mise run cli:test:unit` | Rust unit tests and the e2e suites that need no daemon socket |
| `mise run cli:test:sockets` | The e2e suites against the debug daemon over its socket (pi in host mode) |
| `mise run cli:test:host` | The e2e suites that run pi in the real sandbox (host only) |
| `mise run cli:lint` | Formatting (pinned nightly rustfmt), then clippy with warnings as errors |
| `mise run cli:format` | Format the Rust sources (pinned nightly rustfmt) |
| `mise run cli:install` | Install the stable binary and (re)load its launchd agent (host only; ends all sessions) |
| `mise run apps:generate` | Generate `apps/Piton.xcodeproj` from `apps/project.yml` |
| `mise run apps:build` | Build the iOS (simulator) and macOS apps into `apps/.build/xcode` |
| `mise run apps:test` | Every Swift package test group this environment can run: `apps:test:unit`, `apps:test:e2e` |
| `mise run apps:test:unit` | Swift package unit tests (protocol fixtures; no daemon or pi) |
| `mise run apps:test:e2e` | PitonKit's `Connection` against this checkout's debug daemon and real pi (faux model, host mode) |
| `mise run nvim:test` | Clean headless module-load and editor-integration checks (mocked dependencies) |
| `mise run pi:test` | Every pi package test group this environment can run |
| `mise run pi:test:unit` | pi package tests in `pi/tests/` (mocked providers, the debug piton) |
| `mise run pi:test:sockets` | pi package tests against a fake daemon on a local Unix socket (`pi/tests/sockets/`) |
| `mise run logs:install` | Install the independent paired-iPhone log collector (host only) |
| `mise run workflows:measure -- <sessions>` | What workflows cost and whether they ran their steps, from pi session files ([below](#measuring-workflows)) |
| `mise run build` / `test` / `lint` / `format` | Aggregate project tasks |

- `mise run test` runs the groups one after another: the e2e suites stream real pi and flake when they share the CPU.

### Test groups

Every suite belongs to one group by what it needs, and each group is a task. `scripts/tests.mjs` holds the list.

| Need | Groups | Met when |
| --- | --- | --- |
| nothing | `cli:test:unit`, `apps:test:unit`, `nvim:test`, `pi:test:unit` | always |
| local Unix sockets | `cli:test:sockets`, `apps:test:e2e`, `pi:test:sockets` | a test can connect to a socket it creates in `$TMPDIR` |
| the host | `cli:test:host` | not inside a sandbox (`cli/target/debug/piton sandbox inside`) |

- A group task whose need isn't met fails at once with one line: what it needs, why it isn't met here, and where to run
  it. For a socket group, that's the exact command in a sandbox with the entry below, or on the host; for
  `cli:test:host`, the host. It never skips silently or hangs.
- The aggregates (`test`, `cli:test`, `apps:test`, `pi:test`) run every group whose need is met, skip the rest, and
  end with a summary: the groups that failed, and each skipped group with its command. Skipping alone isn't a failure.
- In a sandboxed worker, Unix-socket connections are refused unless a grant opens them, so only the groups that need
  nothing run. To run the socket groups there too, grant them `$TMPDIR` sockets in the source checkout's
  `.piton/config.local.toml` (your own file, never committed). A grant covers only the command it matches, not the
  `mise run <group>` an aggregate starts inside it, so the aggregates need entries too:

  ```toml
  [[sandbox.commands]]
  match = "bash(mise run pi:test:sockets)"   # and cli:test:sockets, apps:test:e2e, test, pi:test, cli:test, apps:test
  runtime = "sandbox"
  grant = { network = { unix_socket_connections = { "$TMPDIR" = "allow" } } }
  ```

  The command must be exactly that, alone in its own call, though it may be piped into safe filters
  (`mise run test 2>&1 | rg fail`, the list in `docs/daemon.md`). Chaining (`git stash && mise run …`,
  `cargo test; mise run …`), a wrapper (`time mise run …`), a pipe into anything else (`mise run test | sh`), or a
  redirect (`mise run test > log`) matches no entry. The session reads its entries when it starts: after an edit, restart it
  (stop it, then resume it, which keeps the conversation).
- `cli:test:host` runs only on the host, and gets no entry: a `runtime = "host"` entry would run, unsandboxed and
  without a question, whatever an agent wrote into the suites or the task. When a change needs it (the sandbox,
  launching, workers, the block, rerun, and network questions, or the host suites themselves), the agent asks you to
  approve a host run of `mise run cli:test:host` before shipping.
- The pi test tasks print only failures and totals (`pi/tests/reporter.ts`): each failed test with its suite path,
  location, and error, the output of each file that failed, then the `ℹ` counts. `PITON_TEST_REPORTER=spec mise run
  pi:test:unit` prints every test, as Node's default reporter does.
- The pi test tasks fail a test that runs over 180 s. A test that needs a socket goes in `pi/tests/sockets/` and
  imports `../host-runtime.ts` first; `settings.test.ts` checks both folders.
- Protocol fixtures (`apps/packages/PitonKit/Tests/Fixtures`) are written by the daemon test `fixtures`
  (`cli/src/session/view.rs`), which fails when they're stale. After a protocol change, run
  `PITON_WRITE_FIXTURES=1 cargo test fixtures` in `cli/`, then fix PitonKit until `mise run apps:test` passes.
- Every tool the pi package registers works with every model: one tool per operation, a plain object root, string
  enums (`.agents/rules/tool-schemas.md`, #81). `pi/tests/tool-schemas.test.ts` checks every registered tool, including
  against Claude Code's schema normalization.
- The app integration tests always run this checkout's debug build (`cli/target/debug/piton`), never the installed
  `piton` the daemon names in a session's `PITON_BIN`: `apps:test` and `apps:test:e2e` build it first, and a bare
  `swift test` fails them when it's missing.

## Apps

- Minimum OS: iOS 27, macOS 27.
- One app per platform, "Piton": `com.alex35mil.piton.ios`, `com.alex35mil.piton.macos`, in every build configuration.
  Conversation state lives in the daemon; the apps keep local address/logging preferences, bounded logs, and their
  unsent work (messages, images, and text the host hasn't confirmed) in Application Support. A separate dev variant protects no saved conversations. Shared IDs use the bare prefix:
  `group.com.alex35mil.piton`.
- Signing: Apple Development, team `Q62V4YP545`, automatic. Push (APNs), TestFlight, and the privileged
  helper need an active Apple Developer Program membership.
- If the macOS app later registers the daemon itself, a test build would replace the daemon your sessions run on;
  revisit a dev variant for macOS then.
- Apple-side conventions (project setup, signing, app structure, theming) follow the author's Kiddo app (private):
  align with its patterns, but don't copy its code or internals into this public repository.

### Measuring the conversation

`mise run apps:bench` measures what showing a long conversation costs the Mac app. `piton-bench`
(`apps/packages/PitonBench/`) opens the app's real window (`RootView`) on one session, through the app's own `Store`
and WebSocket transport, to a fake daemon on loopback that serves a fixed conversation (`LongConversation`: 200 items,
Markdown, code blocks, tool calls with output, and 1,000 older items `conversation.history` pages through), a short
second session, and a busy one (300 items of turns, then one run of 300 tool calls). The fake daemon keeps each
session's items and change lines, so it resumes a reconnecting client as the daemon does, and cuts pages by entries as
the daemon does (`--paging items` cuts them by raw items, as before #624, for before numbers). It needs no daemon or pi
and runs in a sandboxed worker, but needs a logged-in, unlocked session that can show windows. It takes the window
through ten phases, each settled for 2 s, then measured:

- `idle`: nothing changes.
- `thinking`: the last agent message thinks, so only the run line's spinner animates, saying "· thinking".
- `working`: a tool runs, with nothing arriving, so only the run line's spinner, the tool block's edge light, and its
  timer (once a second) move.
- `streaming`: text deltas at 30 a second, then a tool's output preview 10 times a second, with the conversation following
  its end.
- `scrolling`: wheel events scroll the conversation 6,000 points up and back at 60 Hz, as the user's scroll.
- `returning`: the connection drops, and while the app is away the conversation goes on for about 2,000 changes (20
  turns of streamed text and four tool calls each). The app reconnects on its own and resumes; measured until it has
  every change, and 1 s after.
- `switching`: ⌥↑ to the short session and ⌥↓ back to the conversation, five times.
- `loading`: the wheel scrolls to the conversation's top, where four pages of older items load, one after another.
  The fake daemon holds each page until the conversation is at rest, then lets it land. A conversation that doesn't
  load by itself gets the request a "Load earlier" button would make, once it's at the top.
- `opening`: ⌥↑ twice, to the busy session, opened for the first time. It prints how long from the second key until the
  conversation shows, and how many `conversation.history` pages it asked for by 3 s after (auto-load filling the
  screen).
- `restoring`: four sessions of the same conversation, each opened fresh and scrolled up by the wheel (800, 3,000, 8,000,
  20,000 points), then ⌥↓ away and ⌥↑ back. It prints how far what showed on return moved from what showed when left,
  the largest of the four (a session the earlier phases scrolled through has its rows measured, so a return to it would
  land whatever the opening did).

For each phase it prints the process's CPU and the main thread's busy time, as a percentage of one core, and the
instructions the process retired per second, each the median of `--runs` runs (3 by default), each run in its own
process. CPU time swings by half between runs of the same code (clock speed, efficiency or performance cores);
instructions vary about 1%, so compare those. The display must be awake: the bench keeps it awake while it runs, refuses
to start when it's asleep, and fails a run whose window stopped drawing or whose wheel didn't scroll. `--json PATH` also writes them, `--screenshots DIR` saves the
window as each phase starts and ends measuring, and `--items N` changes the conversation's length. `--phase NAME`
(repeatable) measures only the named phases, running the phases each builds on first, unmeasured (`streaming` needs
`thinking` and `working` before it; `restoring` starts from `opening`'s session). `--draft` puts a few lines of text in
the conversation's prompt box, as a user mid-message has it: a box that redraws with the conversation shows there.

**The bench takes over the screen.** Its window stays in front and receives the scroll and key events it sends, so the
Mac can't be used while it runs, and it needs a logged-in, unlocked session with a lit display. A full run of every
phase takes about 3 minutes; `--runs 5` about 16. Run it only for a Task's before and after measurement, never to debug
a change or a phase: debug with the model's unit tests and with probes that don't take the screen, then measure once.

For the two return phases it also prints how long a return took to show the conversation current, the instructions
retired meanwhile, and how many points short of where it settled the conversation first showed (`returning`: from the
resume reaching the fake daemon until the app's model has the last change; `switching`: from the key back until the
conversation is drawn, the median of the five). SwiftUI's opacity, which hides an opening conversation, shows on no
AppKit view or layer, so "drawn" is read from the window's pixels: light text on the dark canvas.

For `loading` it also prints how far what was shown moved as a page landed, the largest of every page and run: the
window's pixel rows before and after, matched at the offset where they agree best. A move out of view counts as the
view's height.

PitonKit's `ConversationPerformanceTests` (run with `apps:test:unit`) time the model's share over the same
conversation: applying a streaming turn, and working out what each item shows (`ItemDisplay`). They print averages
and enforce no thresholds.

**Every Task that changes the conversation's views** measures before and after its change, once each, and records both
in its result. It measures only the phases its change can affect (`--phase`), and its result says which and why; a
change that adds no drawing work (a request, a scroll command) needs no measurement, and says so. Each measurement is
`mise run apps:bench --runs 5` with those phases, run without asking or waiting for the user: the agent says in one
line that it's taking the screen and for how long, then runs it. A phase whose
instructions per second grew more than 10% over its own before numbers blocks shipping, unless the user accepts it.
Finding such a regression (bisecting the Task's commits) and confirming its fix are runs with a reason too, on the
phases that regressed; a run with no reason (just in case, to explore) isn't.

**Baseline** (#577, Apple M5 Max (Mac17,7), 18 cores, release, median of 5 runs):

| Phase | CPU % | Main thread % | M instructions/s |
| --- | --- | --- | --- |
| idle | 0.0 | 0.0 | 0 |
| thinking | 12.2 | 11.9 | 241 |
| working | 0.0 | 0.0 | 0 |
| streaming | 26.2 | 24.3 | 1,328 |
| scrolling | 55.1 | 54.8 | 7,496 |

What these show:

- **The spinners cost nothing** (`working` equals `idle`). `PitonSpinner` (#578) keeps it so: Core Animation runs its
  bars, so the main thread does no work per frame.
- **The thinking indicator's repeating symbol effect** costs about 11%. It's the same with 40 items or 200 and with the
  indicator in a fixed frame and its own geometry group, and about half of it remains in an empty window: it's the
  effect's own drawing, not the conversation laying out again.
- **Streaming and scrolling** are SwiftUI laying out the conversation. Working out a message's text and Markdown once per
  change (`ItemDisplay`) instead of in `body` took 4% off streaming's instructions; the rest is layout.

**Returning to a session** (#496, same machine, median of 5 runs). Before, a return replayed every missed change, each
applied and drawn on its own, and a switch back reopened the session from a snapshot, hidden until it settled. After,
the daemon catches the app up in one line and the app keeps the last 5 sessions it showed:

| Return | Before: seconds | Before: M instructions | After: seconds | After: M instructions | Points short |
| --- | --- | --- | --- | --- | --- |
| returning (2,000 changes away) | 6.80 | 95,740 | 0.06 | 1,283 | 0 |
| switching (⌥↑, ⌥↓ back) | 1.05 | 27,662 | 0.26 | 5,409 | 0 |

The other phases stayed within 2% of their instructions per second.

**Markdown as blocks** (#580, same machine; before: main at `c8cc9da`, median of 5; after: median of 10). Agent text
renders as Markdown blocks with highlighted code (`PitonMarkdown`), parsed by top-level segment so a delta parses only
the last one. The fake daemon answers `code.highlight` (comments, keywords, strings), so code blocks draw highlighted.
The conversation is taller (lists and code blocks take room raw text didn't: 34,875 to 63,247 points of scrolling).

| Phase | Before: M instructions/s | After: M instructions/s |
| --- | --- | --- |
| thinking | 241 | 249 |
| streaming | 1,230 | 1,027 |
| scrolling | 7,568 | 7,863 |
| returning | 781 | 795 |
| switching | 3,975 | 3,966 |

Scrolling varies about 5% between sets of runs of the same code. Drawing paragraphs with a TextKit 2 `NSTextView` in
place of `Text` (a probe, not kept) cost more: streaming 1,560 and scrolling 9,365.

**Reading position, older history, and keyboard scrolling** (#582, same machine, median of 5; before: main at `9b1498c`
with this Task's bench). Older history loads by itself near the top, with what's shown kept in place as each page lands;
the conversation reports each entry's frame, so a spot can be kept and placed.

| Phase | Before: M instructions/s | After: M instructions/s |
| --- | --- | --- |
| thinking | 266 | 265 |
| streaming | 1,044 | 1,082 |
| scrolling | 7,534 | 7,095 |
| returning | 834 | 830 |
| switching | 4,049 | 4,004 |
| loading | 8,948 | 8,996 |

A page landing moved what was shown by 900 points before (out of view: the view's height), and 0 after.

**Paging by entries and restoring the reading spot** (#624, same machine, median of 5; before: this branch with
`--paging items`, the daemon's paging before). Windows and pages count entries, and an opening spot is looked for, sought
again until its entry reports, and placed without clamping.

| Phase | Before: M instructions/s | After: M instructions/s |
| --- | --- | --- |
| thinking | 296 | 297 |
| streaming | 1,062 | 1,071 |
| scrolling | 7,668 | 7,713 |
| returning | 851 | 858 |
| switching | 4,376 | 4,379 |
| loading | 9,642 | 9,250 |
| opening | 6,744 | 6,461 |

The busy session showed 1.27 s after the key before and 1.21 s after, with no history page asked for either way.
Before, it opened on one collapsed block (50 items of its run) with empty space below, and asked for nothing more. After,
it opens with 50 entries: the turns before the run, and the whole run.

**Opening at the reading spot's entry** (#636, same machine, median of 5; before: main at `52138e8` with this Task's
bench). A returning conversation's scroll view starts at the spot's entry instead of its end.

| Phase | Before: M instructions/s | After: M instructions/s |
| --- | --- | --- |
| thinking | 296 | 297 |
| streaming | 1,068 | 1,090 |
| scrolling | 7,647 | 7,386 |
| returning | 865 | 846 |
| switching | 4,500 | 4,501 |
| loading | 9,221 | 9,094 |
| opening | 6,603 | 6,568 |
| restoring | 8,585 | 8,673 |

A return to a spot moved what was shown by 900 points before (out of view) and 0 after.

**Each message one native text view** (#651, same machine, median of 5; before: main at `3e53763`). Every message's
Markdown is one TextKit 2 text view, inline code's fill drawn by it (before: a SwiftUI text renderer, #620); code
blocks are native views inside it, made only once they come near the screen.

| Phase | Before: M instructions/s | After: M instructions/s |
| --- | --- | --- |
| thinking | 0 | 0 |
| streaming | 2,352 | 696 |
| scrolling | 5,301 | 5,287 |
| returning | 1,492 | 758 |
| switching | 4,708 | 4,283 |
| loading | 9,229 | 9,649 |
| opening | 6,747 | 6,575 |
| restoring | 7,823 | 7,967 |

The code blocks were first hosted SwiftUI views (`NSHostingView`) inside the text: loading cost 13,002, and still
10,602 with the views made only near the screen. Drawn natively, 9,436 (9,649 in the final run, with table column
lines and the fixes from review). A TextKit 2 attachment's own view provider
loads its view but doesn't show it in a read-only text view (macOS 27), so the text view places its blocks' views
itself.

## Getting the app on the iPhone and iPad

Two ways to install the same app, both host-only (signing uses the login keychain; installs and uploads need the
network):

| | `mise run apps:iphone` | `mise run apps:testflight` |
| --- | --- | --- |
| Reaches the phone | directly, cable or same Wi-Fi | TestFlight, from anywhere |
| Time | ~1 min | ~1 min upload + 5-15 min Apple processing |
| Lasts | 1 year (paid team) | 90 days per build |

Both install Piton (Release). `apps:iphone` is the normal way; TestFlight is only for updating away from the Mac.

### One-time setup

1. Active Apple Developer Program membership (team `Q62V4YP545`); Xcode → Settings → Accounts shows it as a paid
   team, not "Personal Team".
2. iPhone: connect it to the Mac once by cable and trust the Mac; then Settings → Privacy & Security → Developer Mode
   on (restart). After that, installs also work over Wi-Fi.
3. `xcrun devicectl list devices` → put the phone's name or identifier in `mise.local.toml`:

   ```toml
   [env]
   PITON_IPHONE = "Alex's iPhone"
   PITON_IPAD = "Alex's iPad"   # optional, the same steps as the phone
   ```

   Developer Mode appears in Settings only after Xcode has seen the device: if it's missing, open Xcode → Window →
   Devices and Simulators with the device connected and unlocked, or run the install once and let it fail.

4. For TestFlight:
   - App Store Connect → Apps → + → New App: iOS, name "Piton", bundle ID `com.alex35mil.piton.ios`, SKU
     `piton-ios`.
   - App Store Connect → TestFlight → Internal Testing: a group with yourself. Internal builds need no Apple review.
   - App Store Connect → Users and Access → Integrations → App Store Connect API → generate a key (role App Manager).
     Save the `.p8` outside the repo (it downloads once), e.g. `~/.appstoreconnect/AuthKey_<KEY_ID>.p8`, and add to
     `mise.local.toml`:

     ```toml
     [env]
     ASC_KEY_ID = "<KEY_ID>"
     ASC_ISSUER_ID = "<issuer id shown above the keys>"
     ASC_KEY_PATH = "~/.appstoreconnect/AuthKey_<KEY_ID>.p8"
     ```

   - Install the TestFlight app on the phone.

### Each update

- iPhone: `mise run apps:iphone` builds, installs, and launches Piton. iPad: `mise run apps:ipad`, the same (both run
  `apps/scripts/install-device.sh`).
- Away from the Mac: commit, then `mise run apps:testflight`. The build number is the commit count (always
  increasing, maps back to a commit); the marketing version (`MARKETING_VERSION` in `apps/project.yml`) changes only
  when you want it to. TestFlight notifies the phone when the build is ready; with automatic updates on in the
  TestFlight app, it installs by itself.
- macOS: `mise run apps:mac` builds Piton (Release), quits the running one, installs it in `/Applications`, and opens
  it.
- All: `mise run apps` runs `apps:mac`, `apps:iphone`, then `apps:ipad` when `PITON_IPAD` is set.

### Crashes

`mise run apps:crashes` copies Piton's crash logs (`Piton-<date>.ips`) from the phone into `apps/.build/crashes`. The
log's stack frames point into Piton's code once symbolicated against the build's dSYM
(`apps/.build/xcode/Build/Products/Release-iphoneos/Piton.app.dSYM`, kept until the next `apps:iphone`); Xcode's
Devices window (Window → Devices and Simulators → View Device Logs) symbolicates them automatically. On macOS the
logs are in `~/Library/Logs/DiagnosticReports`.

### Logging and diagnostics

The Info and Debug levels, local app controls, storage limits, and automatic paired-iPhone
collection are documented in [logging.md](logging.md). Agents read `~/.local/state/piton/logs/`; routine debugging does
not require manually copying Console output. A timeout alone doesn't prove Little Snitch or Tailscale is responsible:
use the attempt stages, error codes, event timestamps, and collector freshness as evidence.

## Sandboxed agent workers

- Tasks ask this checkout's build whether they run inside a sandbox (`cli/target/debug/piton sandbox inside`, which
  asks the kernel; each such task depends on `cli:build`), never the installed `piton`, which may predate the code.
  Inside one, the Swift tasks turn off SwiftPM's and the compiler's own sandboxes (`--disable-sandbox`,
  `OTHER_SWIFT_FLAGS=-disable-sandbox`), since macOS doesn't nest sandboxes, and host-only tasks refuse.
- `[sandbox]` in `.piton/config.toml` turns on the `swift` and `rust` presets: SwiftPM's and clang's caches, Xcode's
  DerivedData, and cargo's registry and locks. Everything else this project needs (Xcode's preferences, Piton's logs)
  is readable by default; the daemon's sockets and database stay closed. It's read from the source checkout, so an
  agent can't widen its own sandbox. Without the `swift` preset, `mise run apps:build` fails at package resolution
  ("ManifestLoading couldn't be saved"). `piton sandbox why <path> [--write]` names the rule that decides.
- `.piton/config.local.toml` (ignored through `/.piton/*.local.*`) holds this machine's grants, for example a
  neighbouring checkout to write (`[sandbox.filesystem]` `"~/Projects/personal/tooling/pi.nvim" = "write"`). The
  nearer file's value wins per entry. Applied to sessions started after a change.
- The hidden Xcode preference `IDEPackageSupportDisableManifestSandbox` must be set on the host, once per machine:
  `defaults write com.apple.dt.Xcode IDEPackageSupportDisableManifestSandbox -bool YES`.
- Sandboxes don't nest, so a sandboxed worker can't start a sandboxed pi: the e2e tests run pi in host mode and check
  a sandboxed launch's policy through `piton sandbox show`; `sh cli/tests/probe/protected.sh` checks the applied
  sandbox from a host shell.
- Installing the daemon and launching apps are host-only.

## Loading the checkout's pi package

The daemon passes the pi package to every pi it launches ([daemon docs](daemon.md#the-pi-package-and-workflows)). A
development install has no bundled copy, so point the daemon at the checkout in the global `config.host.toml`, and
keep the package out of pi's own `packages` setting:

```toml
[pi]
package = "~/Projects/piton/pi"   # this checkout's pi/
```

## Workflow reports and session analysis

The pi package knows it's a development install when it runs from a git checkout of Piton (its folder is the
checkout's `pi/`, next to `cli/`). Then:

- "Report this workflow issue" files Todo work in this checkout's tracker (`[tracker]` of `.piton/config.toml`)
  instead of handing the user a pre-filled GitHub issue.
- Every shipped Task, completed Epic, and shipped incoming PR ends with an in-chat analysis of the session for
  workflow problems. It costs tokens; turn it off in the global `config.host.toml`:

  ```toml
  [debugging]
  session_analysis = false
  ```

  The setting has no effect in an app install.

## Measuring workflows

A change to workflow guidance or tools shows up as more or fewer turns, loaded text, and failed or skipped steps, not
as failing tests. `mise run workflows:measure` measures that from pi's session files (`sessions/` in pi's agent
directory: `~/.pi/agent/` by default, or where `PI_CODING_AGENT_DIR` points):

```sh
mise run workflows:measure -- <session.jsonl | folder | @list>... [--json] [--compare <baseline.json>]
```

- **Per session:** each lifecycle stage (before the start, start through board setup, resume, plan, implement, final
  review, submit, ship) with its turns, seconds, largest context, tool output, workflow guidance read, schema lookups
  (`describeTool`, `searchTools`), and failed calls; then the required steps it missed.
- **Across sessions:** medians per stage, the start and the whole lifecycle, which guidance files sessions read, reply
  sizes per workflow tool, failures per tool, and how many sessions passed or missed each step.
- **Inputs:** session files, folders of them, or `@list`, a file naming one session file per line (`#` comments).
- **Before and after:** `--compare pi/workflows/metrics/baseline.json` prints each number's change against the
  baseline from Reduce what workflows load into context (#448); `--save <file> --note <text>` writes the numbers of the
  sessions given, for a later comparison. Baselines hold numbers only; session lists stay local, since they're paths
  on one machine.

Codemode records only the first 200 characters of each call a script makes, so the step checks also read the
script's source for arguments the record cut, such as the target Phase after a long Project item read.
