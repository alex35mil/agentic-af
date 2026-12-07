# Rules Extension

Discovers rule files and delivers them to the agent. Rules are Markdown files that guide the agent's behavior for specific files or the entire project.

## Rule Locations

| Level      | Directory                                                           |
| ---------- | ------------------------------------------------------------------- |
| Base       | the pi package's `rules/`                                           |
| Global     | `$XDG_CONFIG_HOME/piton/agents/rules/` (default `~/.config/piton/`) |
| Parent     | `<ancestor>/.agents/rules/`, each folder strictly below home        |
| Repository | `<repo-root>/.agents/rules/`                                        |

`piton config resolve` supplies the folders after the base level. All `.md` files in them (including subdirectories) are discovered, farthest first. Parent and global `skills/` folders are added to pi's skill discovery the same way. If the configuration can't be resolved, only the base rules load, each on, and `/rules` and the startup widget show why.

`__lib/rules.ts` owns the inventory (discovery, levels, base-rule switches and replacement, glob matching), so the workflows ask it whether a base rule is active and get the extension's answer. This extension owns delivery: the system prompt, reminders, edit blocking, and visibility state.

## Base Rules

The package ships general-purpose rules: `code-structure`, `coherent-design`, `domain-modeling`, `claims`, `file-editing`, `bash-working-directory`, `file-references`, and `skill-path-conventions`. A base rule's name is its file name without `.md`.

Workflows read `code-structure` too: while it's active, a Task plan that adds or reshapes a concept has a code layout, and Task plan and final reviews check it ([planning](../../workflows/references/planning.md#code-layout)). Turning the rule off turns those checks off.

- **Turn one off** with `[rules]` in any `config.toml` or `config.local.toml`: `code-structure = false`. Each name merges on its own, the nearest level winning, so a repository can turn back on a rule the global tier turned off. An absent name is on.
- **Replace one** with a file of the same name at the top of a user rules folder (`agents/rules/claims.md`, not `agents/rules/api/claims.md`). The replacement shows as `(replaces base: claims)` and obeys the same switch.
- **Problems** don't stop the rest from loading: a `[rules]` name that matches no base rule is reported, and a `[rules]` table that can't be used (a value that isn't `true` or `false`) leaves every base rule on and reports why.

## Rule Types

### Always-on Rules

No frontmatter `paths` field. Body injected into the system prompt on every turn.

```markdown
# coding-style.md

Use 2-space indentation. Prefer const over let.
```

### Path-Scoped Rules

Have a `paths` glob list in YAML frontmatter. Delivered via read tool results when the agent reads a matching file.

```markdown
---
paths:
    - "src/components/**"
    - "*.test.ts"
---

# component-rules.md

Always use functional components with hooks.
```

### Glob Syntax

Supports `*`, `**`, `?`, and brace expansion (`{a,b}`). Paths are matched relative to the repo root.

## How It Works

### System Prompt

- Always-on rules enter the system prompt with their full body, in a `project_rules` section. The extension sets that one section instead of replacing the whole prompt, so other extensions' sections still reach the model.
- Path-scoped rules stay lazy. Guidance tells the model to read relevant files before composing an editing script; unrelated rule bodies are not injected at startup.

### Queued and Model-Visible Rules

A successful matching read appends the complete rule body and patterns and queues delivery. Only the first read of a queued rule carries its full text: later matching reads before the model confirms it, including others in the same tool batch or script, add nothing. Reading a rule file itself also supplies its complete reminder, including when the requested file range is only its header.

A nested read reaches only its script. When the script returns, missing reminders are added to the branch's model context after the tool batch, even when the script discarded its read result. These messages persist so the rules remain available in later requests.

The extension checks the actual projected model context, then confirms visibility only after a successful assistant response. A failed or aborted model response does not establish visibility. Already-visible scopes receive compact reminders; another file in the same scope needs no additional rule-loading round trip.

### Edit Blocking

Edit/write calls are blocked before editor review or mutation while an applicable rule is unseen. A read earlier in the same pre-authored tool batch or script does not unlock the edit. The script must return to the model, which receives the rules before composing further work.

A blocked edit stops the rest of its turn: every later call in the same batch, or later in the same script, is blocked too, except `read`, which is what the refusal asks for. Otherwise a command after the edit (a build, a test, a benchmark) would run on code the edit was meant to change. A call that started before the blocked edit is already running. The next turn starts clean.

Rule versions include the source path, patterns, and body. Changed rules require fresh delivery rather than inheriting an older version's visibility, unless the model made the change: a rule file it wrote is seen in its new version, and so is one it edited from a version it had seen. An edit of a version it hadn't seen leaves the new version unseen, since it changed text it didn't know.

### Compaction

Compaction clears queued, prepared, and visible rule state and persists the reset. The edit blocker re-engages and the next matching read supplies a full reminder. Pre-compaction read metadata cannot restore visibility, even when its text remains in the retained transcript tail.

### Branches and Session Replay

Confirmed visibility is stored in branch-local `rules-state` entries. Direct-read and reminder-message metadata retain pending delivery without treating it as authorization. Tree navigation and a fresh session runtime restore only the selected branch's current rule versions; abandoned branches do not grant access. `/rules` reports pending delivery separately from active rules.

## Commands

| Command  | Description                                        |
| -------- | -------------------------------------------------- |
| `/rules` | Show discovered rules and current activation state |
