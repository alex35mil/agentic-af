# Workflow artifacts

The map of workflow directories, what each file means, and how it's kept out of Git. Read it when a step touches a file it doesn't describe itself, or when persistence stops a step. Paths are repository-relative.

## Terminology

- **Tracker item:** the tracker's native record for an entity: a GitHub issue for every entity; a Linear Project for an Epic, and a Linear issue for a Task.
- **Local:** files that always stay outside Git: everything under `.piton/.local/` and every `.piton/*.local.*` settings file. Every workflow entity is local.
- **Tracker reference:** `#12` for a GitHub issue, `ENG-12` for a Linear issue. A Linear Project has no number, so its Epic is dated by the Project's UTC creation date.

## Names and branches

- An entity's directory is `<reference>-<slug>`: `12-<slug>`, `ENG-12-<slug>`, or `<YYYYMMDD>-<slug>` for a Linear Epic or a local Task.
- Code renders the one configured `branches.format` for every branch. Formats starting with `username` read the username from `.piton/config.local.toml` or the global `config.local.toml`; never infer it. Linear's `tracker` format uses the issue's exact `gitBranchName` for a Task. When configuring formats, read [setup](./setup.md#project-configuration).
- An Epic and a standalone Task start from the repository default branch; a planned Task from its parent's [child base](./plan-tasks.md#branch-relation). Never invent or rewrite a branch name or base.

## Project

```text
.piton/
  config.toml          # Required: branch format; optional tracker and forge; non-secret; committed; never entity state.
  config.local.toml    # Optional personal values, such as the username; always local.
  policies.md          # Optional repository-specific workflow additions or overrides; committed.
  .local/              # All workflow work; never committed.
    epics/             # Initialized Epics and their Tasks.
    tasks/             # Initialized standalone Tasks.
    pull-requests/     # Incoming PR evidence; no initialized entities.
```

[Incoming PRs](./pr/incoming.md) keep private evidence under `.piton/.local/pull-requests/<number>/`. These records are evidence, not approvals; never stage, commit, or publish them. The inventory is in the [PR extension README](../extensions/pr/README.md#private-evidence-layout).

## Project Policy precedence

Precedence is in [core approvals](./core.md#approvals).

- Apply Project Policies unless the user explicitly overrides one in chat. Keep an active override in `notes.md` until the plan reflects it.
- Change `.piton/policies.md` only with the user's approval, when they want a permanent change for this repository. Never adapt the workflow by editing the reusable workflow files.

## Entity layouts

```text
.piton/.local/epics/<reference>-<slug>/
  brief.md  epic.md  notes.md  scratch/  reviews/
  tasks/<reference>-<slug>/          # its Tasks

.piton/.local/tasks/<reference>-<slug>/
  brief.md             # The approved Request.
  plan.md              # Absent on the direct path.
  result.md, report.md # The completion artifact.
  notes.md  pending.md  designs/  scratch/
  reviews/<phase>-NNN/ # Review rounds, below.
  parts/<NN>-<slug>/   # A Task in parts: each finished part's result and review rounds.
  tasks/               # A parent Task's subtasks.
```

- An entity's record (Kind, parent, tracker identity, branch contract, PR intent or parts, provider IDs) is no file: piton's daemon keeps it, so the workflow tools need a Piton session. Resume reads it from `resume_integration`.
- The tracker decides a Task's parent; the directory mirrors it, and resume re-checks it. Only a planned Task updates its parent's files.
- A Task that ships in parts records `parts` instead of PR intent ([parts](./deliverable/parts.md)).
- An Epic converted from a Task keeps the Task's brief, notes, and scratch; the Task's plan, pending list, and designs sit in `scratch/` as `task-*` files.
- Entity files are a per-checkout copy, shared only when a worker links `.piton/.local` to its source checkout. A checkout without them [restores](./epic.md#restore-an-epic) an Epic, or a Task with `restore_task`, from the tracker.

### Review round files

Each `reviews/<phase>-NNN/` holds `candidate.md` (plan and final rounds: the document as reviewed), `pass.json` (review or verification), `review.md` (the rendered findings), `report.json`, `response.json` (from `record_review_response`), `request.md`, `transcript.md`, `agent.jsonl`, `outcome.json` (exit code and signoff), `stderr.txt` when non-empty, and `invalid-report.md` for failed rounds. The review tool writes all but `response.json`; never ask the user to read them.

## Persistence and authority

`prepare_artifacts` checks the branch configuration and persistence safety, adds only the exclusions below, and in a source checkout creates an empty `.piton/.local` when it's missing. It never changes the Git index.

- **In Git:** only `.piton/config.toml`, `mcp.json`, and `policies.md`; nothing in a private setup.
- **Kept out by:** the `/.piton/.local` rule in `.gitignore`, which setup writes, and `/.piton/*.local.*` in `.git/info/exclude`. A private setup puts `/.piton` in `.git/info/exclude` instead.
- **Preparation stops when** no repository rule ignores `.piton/.local`, or anything under it or any `.piton/*.local.*` file is in Git or staged. Removing a path from Git needs separate user approval.
- **In a worker** (a clone Piton made), `.piton/.local` must be a symlink to its source checkout's folder, or its artifacts would be lost with the worker. Starting or resuming an entity stops without it: run setup in the source checkout and recreate the worker.
- Artifacts, tracker identity, relationships, branch contracts, and review rounds are authoritative. Lifecycle, Priority, and Phase are tracker values, read fresh. Never store credentials in `.piton/config.toml`.
