# Workflow artifacts

The map of workflow directories, what each file means, and how it's persisted. Paths are repository-relative.

## Terminology

- **Tracker:** an external work system, GitHub Projects or Linear. A **tracker item** is its native record for an entity: a GitHub issue for every entity; a Linear Project for an Epic, and a Linear issue for a Task.
- **In Git** or **outside Git:** general Git membership. Use **staged**, **unstaged**, **gitignored**, and **committed** for those specific states.
- **Local:** files that always stay outside Git: everything under `.piton/.local/` and every `.piton/*.local.*` settings file. Every workflow entity is local.
- **Tracker reference:** an entity's identity on the tracker: `#12` for a GitHub issue, `ENG-12` for a Linear issue. A Linear Project has no number, so its Epic is dated by the Project's UTC creation date to keep Epics chronological.

## Initialization inputs

### Resume

1. Resume only an explicitly identified entity: a path, a tracker reference, or a uniquely identifiable existing entity of the requested type. Never initialize replacement work during resume.
2. Call `resume_integration` with its `entityDir` before reading or editing its artifacts. It validates persistence and entity compatibility.
3. Stop on invalid configuration or unsafe Git membership. For setup or a reported missing preparation step, call `prepare_artifacts` and retry. It doesn't repair membership of files already in Git.

### Intake values

Before initialization, settle:

- the title and a standalone Request;
- Priority: a configured value or `not set`;
- new tracker work, or adoption of one explicitly selected Backlog or Todo object;
- for a Task, the Deliverable kind and its parent: an Epic and its plan Task, or none.

**New work:**

1. Build the Request from the user's input and agreed clarifications. The `/epic` and `/task` commands wrap their argument in a generated label (`Epic:`, `Task:`) and a routing line such as `Use the task skill.`. Only the argument is user input.
2. Clean the title and Request (below). Pick the entity type, Kind, labels, and Priority from the request and Project Policies.
3. Ask only when the entity type, Kind, or a required label value can't be derived. Otherwise run preflight and create the tracker item without an approval step ([initialize from the tracker object](./integrations/shared.md#initialize-from-the-tracker-object)).
4. Report the created item in one line: its reference, URL, Kind, labels, and Priority. The user can correct any of them afterward.

**Adopted work:**

- Explicit selection of a Backlog or Todo object approves adoption. Use its title or name as the title, and its title or name plus description as the Request, with agreed clarifications and the cleanup below. Reuse its Priority and any available workflow Kind.
- Run the selected provider's read-only preflight, then call the matching init tool with the selected object, without a separate confirmation.
- Ask only for missing or conflicting information, such as Kind or the Task relationship. Ask before changing meaning, scope, Priority, or Kind.
- Never infer adoption from vague discussion. Never rename an adopted tracker item without separate approval.

**Cleaning the title and Request:**

- Correct spelling, capitalization, punctuation, sentence boundaries, and accidental formatting.
- Keep the user's meaning, intent, scope, emphasis, uncertainty, and level of detail.
- Keep code, commands, identifiers, paths, URLs, API names, product names, and quotes unchanged.
- Don't add requirements, facts, rationale, acceptance criteria, or technical decisions.
- When a correction could change meaning, keep the original and ask.

The initialization tool stores the title in `metadata.json` and the Request in `brief.md`. A new tracker item is created with the same title and Request.

### Tracker items and plan publication

- Every tracker item keeps its original request title or name and description. New items use the intake title and Request; adopted items keep their existing content.
- `epic.md` or `plan.md` publishes separately, as described in [provider bodies](./integrations/shared.md#provider-bodies): one issue comment on GitHub, one document attached to the issue or Project on Linear.
- GitHub records hold `planComment`: `unpublished`, `pending` with a token, or `published` with it plus native ID and URL. Linear `planDocument` keeps a plan fingerprint when pending, and ID and URL when published. Both are authoritative identity, not Resource IDs.

### Slugs

Use concise lowercase kebab-case, with a soft cap around 48 characters; shorten at word boundaries. The tool normalizes the slug before creating the directory and rendering the branch name.

## Reviewed document shape

`epic.md`, `plan.md`, `result.md`, and `report.md` use plain, provider-neutral Markdown:

1. a root H1 title;
2. a nonempty `## Overview` as the first section;
3. one or more nonempty level-two sections with the full supporting contract or evidence, under subject-specific headings.

| Source | Overview contains |
| --- | --- |
| `epic.md`, `plan.md` | the brief and why the work matters, then a few settled scope and behavior bullets under `### Plan highlights`; keeps the Request's meaning without repeating the tracker title |
| `result.md` | delivered behavior and material limitations |
| `report.md` | the question or scope, the key conclusion, and material uncertainty |

- Overview and details are one document, reviewed together. Keep them in sync when the source changes. `brief.md` stays unchanged.
- Sources contain no provider-specific folding. The [renderer](./integrations/shared.md#provider-bodies) keeps Overview visible and folds the rest without summarizing or dropping text.

## Names and initial branches

- An entity's directory is `<reference>-<slug>`: `12-<slug>` for a GitHub issue, `ENG-12-<slug>` for a Linear issue, and `<YYYYMMDD>-<slug>` for a Linear Epic or a local Task, dated by its creation.
- The `identifier-title` branch format uses that name in lowercase; `username/identifier-title` prefixes it with `<username>/`. A local Task's dated name is used as is under `tracker`.
- An Epic and a standalone Task start from the repository default branch. It's resolved, in order, from `origin/HEAD`, an existing workflow contract, the current attached local branch, or the sole local branch. A remote is optional.
- A planned Task copies its parent's current [child base](./plan-tasks.md#branch-relation). The Task skill owns its prerequisites and parent relation.
- Code renders the one configured `branches.format` for every branch. Formats starting with `username` read the username from `.piton/config.local.toml` or the global `config.local.toml`; never infer it. The Linear `tracker` format uses exact issue branch names for a Task (see [Linear tracker](./integrations/tracker/linear.md)). When configuring formats, read [setup](./setup.md#project-configuration).
- Approved repository operations remain lifecycle gates.

## Brief and local working state

Entity files sit directly in the entity directory.

- **`brief.md`:** only `# Brief`, a blank line, and the Request. Change the Request only with explicit user approval or a Task's [design change](./plan-tasks.md#task-designs). Never add decisions, findings, questions, paths, provider data, checkpoints, or history.
- **`notes.md`:** free-form agent notes for transient context that doesn't belong in metadata, the plan, or a review round. Keep resume context here, and refresh it before compaction when possible. No lifecycle or completion gate.
- **`pending.md`** (Task): Markdown task-list entries for current-scope work found during execution.
  - An unchecked entry is active; checked entries may stay.
  - Independently schedulable or out-of-scope work goes to the queue as separate work.
  - Final review requires zero active entries.
  - A missing file, for example after a fresh checkout, counts as empty.
- **`scratch/`:** temporary research, probes, scripts, and data.
- **`designs/`:** design sketches and iterations.
- Initialization creates the entity directory, `brief.md`, `metadata.json`, `notes.md`, `reviews/`, and `scratch/`. A Task also gets `pending.md` and `designs/`. Later gates create the rest.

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

### Incoming PR evidence

[Incoming PRs](./pr/incoming.md) keep private evidence under `.piton/.local/pull-requests/<number>/`, including the review record for the checkout it runs in and review rounds under `reviews/<base-sha>-<head-sha>/review-NNN/inputs/`. The `/.piton/.local/` ignore rule covers the whole area. These records are evidence, not approvals, and create no entity, lifecycle, or branch contract. Never stage, commit, or publish them. The file inventory is in the [PR extension README](../extensions/pr/README.md#private-evidence-layout).

## Project Policy precedence

Precedence is in [core approvals](./core.md#approvals).

- Apply Project Policies unless the user explicitly overrides one in chat. Keep an active override for this work in `notes.md` until the plan or metadata reflects it.
- Change `.piton/policies.md` only with the user's approval, when they want a permanent change for this repository.
- Use Project Policies to adapt the workflow for this repository, never by editing the reusable workflow files.

## Entity layouts

### Epic

```text
.piton/.local/epics/<reference>-<slug>/   # <YYYYMMDD>-<slug> for a Linear Project
  brief.md             # Approved Request.
  metadata.json        # Tracker identity, base, umbrella branch, accepted plan.
  epic.md              # The initiative's current state and its `## Tasks` sections.
  resource-ids.json    # Scoped Resource IDs; disposable, never lifecycle authority.
  notes.md
  scratch/
  reviews/plan-NNN/    # Review round files, below.
  tasks/
    <reference>-<slug>/
```

- `epic.md` and review rounds appear only when their steps create them.
- Each Task is a `### ` section in `epic.md`. Metadata keeps the Task list the user last accepted ([accepted Task list](./plan-tasks.md#accepted-task-list)). Task issue processing tags it with its issue's stable marker, `[#N]` or `[ENG-N]`; starting the Task adds its child directory ([parents and their Tasks](./plan-tasks.md)).
- Metadata holds the Epic's base and umbrella branch; `epic.md` publishes both lines ([branch relation](./plan-tasks.md#branch-relation)).
- An Epic converted from a Task ([Epic conversion](./deliverable/epic-conversion.md)) keeps the Task's brief, notes, and scratch; the Task's plan, pending list, and designs sit in `scratch/` as `task-*` files. A Linear one records the issue its Project replaced as `convertedFrom`.
- Every Epic file here is a per-checkout copy, shared only when a worker links `.piton/.local` to its source checkout. A checkout without it [restores](./epic.md#restore-an-epic) the Epic from the tracker.

### Task (Deliverable)

```text
.piton/.local/epics/<epic>/tasks/<reference>-<slug>/
.piton/.local/tasks/<reference>-<slug>/
  brief.md             # Approved Request.
  metadata.json        # Kind, parent, tracker identity, branch contract, PR intent or parts.
  plan.md              # Work plan; absent on the direct path.
  result.md            # Feature, Bugfix, Refactor, Chore: delivered outcome and actual verification.
  report.md            # Research, Audit: the result; kept when the work continues into implementation.
  resource-ids.json    # Scoped Resource IDs; disposable.
  notes.md
  pending.md
  designs/
  scratch/
  reviews/<phase>-NNN/ # Review round files, below.
  parts/<NN>-<slug>/   # A Task in parts: each finished part's result and review rounds.
```

- Every Task shares the Deliverable lifecycle and these meanings. The tracker decides its parent (an Epic, a parent Task, or none); metadata records it, the directory mirrors it (the parent's `tasks/`, or the `tasks/` root), and resume re-checks it. Only a planned Task may update its parent's artifacts; its parent identity is the containing directory plus its exact marker.
- `metadata.branch` records the branch name, start, target, and whether the name was generated or tracker-provided.
- A Task that [ships in parts](./deliverable/parts.md) records `parts` instead of PR intent: its finished parts, and the current part's branch and PR intent, or none between parts. The forge's PRs are the shared copy.
- An Epic Task's stored start and target never change when its Epic's routing later changes.
- `metadata.json` is authoritative for kind.
- Completion artifacts follow the [Deliverable lifecycle](./deliverable.md#completion-artifact). Kind-only updates leave plans, results, and reports unchanged.

### Review round files

Each `reviews/<phase>-NNN/` directory holds:

| File | Contents |
| --- | --- |
| `candidate.md` | Plan and final rounds only: a copy of the plan, result, or report as reviewed. |
| `pass.json` | Whether the round was a review or the verification of an earlier round. |
| `review.md` | Rendered reviewer findings and signoff. |
| `report.json` | Validated structured report used by the renderer. |
| `response.json` | Rejected findings and ones needing a decision, written by `record_review_response`. |
| `request.md` | Exact context sent to the reviewer, followed by any report-correction message. |
| `transcript.md` | Readable reviewer activity. |
| `agent.jsonl` | Raw Pi event stream. |
| `outcome.json` | Exit code and validated signoff, used for pass choice and the failed-review pause. |
| `stderr.txt` | Present only when non-empty. |
| `invalid-report.md` | Failed rounds only: the reviewer's unvalidated final output. |

### Provider records and Resource IDs

- Durable provider records keep semantic identity, relationships, and PR intent.
- PR repository, head, and target intent is saved in `metadata.json` before the PR is created (see [submission](./deliverable/submission.md#open-the-pr)).
- Returned or explicitly selected PR numbers and URLs go straight into the Resource IDs file `resource-ids.json`. Recording a PR never changes `metadata.json`.
- The full inventory is in [integration roles](./integrations/shared.md#operations-and-resource-ids). Reads use strict current schemas and never rewrite saved data.

## Persistence and authority

The shared guard validates the branch configuration and persistence safety, reusing a successful check while the relevant local inputs are unchanged. `prepare_artifacts` forces a full check during setup or repair, adds only the permitted exclusions below, and, in a source checkout, creates an empty `.piton/.local` when it's missing. Neither changes the Git index.

- **In Git:** only `.piton/config.toml`, `mcp.json`, and `policies.md`; nothing in a private setup.
- **Kept out by:** the `/.piton/.local` rule in `.gitignore`, which setup writes, and `/.piton/*.local.*` in `.git/info/exclude`. A private setup instead puts `/.piton` in `.git/info/exclude`. Without a trailing slash, either rule also covers a worker's `.piton/.local` symlink to its source checkout.
- **Preparation stops when** no repository rule (not the global excludes file) ignores `.piton/.local`, or any path under `.piton/.local/` or any `.piton/*.local.*` file is in Git or staged.
- **A source checkout** keeps a real `.piton/.local`, in the sandbox runtime too.
- **In a worker** (a clone Piton made, with `agent.source` and the `<repo>.workers/<name>` layout), in either runtime, `.piton/.local` must be a symlink to its source checkout's folder; otherwise the artifacts would be lost with the worker. `prepare_artifacts`, starting or resuming an entity, and recording incoming-PR evidence stop without it. Run setup in the source checkout and recreate the worker. Project inspection and queue intake create no artifacts, so they aren't guarded.
- Never stage, commit, or push a path under `.piton/.local/`, or link to one from published text.
- Removing a path from Git needs separate user approval and is never automatic.

**Authority:**

- Artifacts, tracker identity, relationships, branch contracts, and review rounds are authoritative.
- Lifecycle, Priority, and Phase are native tracker values, read fresh; nothing local stores them. When changing Phase, read [Phase](./phase.md).
- Keep machine data valid and transient context in `notes.md`. Never store credentials in `.piton/config.toml`.

**Ownership:**

- The review tool writes each round's report, `review.md`, and diagnostics. `record_review_response` writes `response.json`. The main agent owns adjudication and source changes.
- Reflect every change directly in the current artifact.
- Don't add unrelated files to entity roots.
