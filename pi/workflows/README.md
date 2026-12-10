# Workflows

Reusable Epic and Task planning and delivery for pi.

Optional, per project: Piton's daemon loads this folder (`--extension <package>/workflows`) only where `[workflows] enabled` isn't `false` in the configuration chain; unset, it's on. Set it in the global `config.toml` for a default, and in a project's `config.toml` or `config.local.toml` to override it. Off, a session has no workflow commands, skills, tools, rule, or Project Policies. A change applies to the next session; a running one drops the rule and policies on its next run.

- **Epic**: an initiative and ordered plan of Tasks; accepting it creates a queued tracker issue per Task, so Epic progress reflects the whole plan. It does not implement them.
- **Task**: a Deliverable whose parent is an Epic or nothing (standalone).
- **Deliverable**: the shared Task lifecycle, with Feature, Bugfix, Refactor, Research, Audit, and Chore strategies.
- **Tracker**: optional GitHub or Linear work tracking. The tracker object (`#12`, `ENG-12`, or a Linear Project) is the entity's identity and holds native lifecycle, Phase, and Priority. Without one, standalone Tasks run locally (`<YYYYMMDD>-<slug>`); Epics and their Tasks need it.
- **Forge**: optional GitHub pull requests. With one, every Deliverable ships through a merged PR; without one, work stops after local commits.
- **Standalone tools**: general tools such as `review` ([review extension](../extensions/review/)) work in any session, with or without workflows. Workflow reviews use the same reviewer engine.
- **Artifacts**: plans, notes, and reviews live under `.piton/.local/` and never enter Git.

## Commands

```text
/project-setup [preferences]
/epic <idea or existing Epic>
/task <details, tracker issue, or existing Task>
/backlog <potential work>
/todo <queued work>
/pr <GitHub PR URL or #NN>
```

New work creates the tracker object first; the local entity is named after it (`12-<slug>`, `ENG-12-<slug>`, or `<YYYYMMDD>-<slug>` for a Linear Epic, dated by the Project's creation). Planned Tasks and queued Backlog/Todo objects get a local entity only when explicitly started. `/todo` and `/backlog` queue only Epics and standalone Tasks; a new Epic Task comes from replanning its Epic. `/task` decides through `route_task` whether an issue is an Epic's Task, a parent Task's subtask, or standalone; you never say which.

A local Task, started without a tracker or kept off it, is named from its creation date (`<YYYYMMDD>-<slug>`) and skips every tracker step.

A Task whose plan splits the work into a `## Subtasks` list becomes a parent Task once you accept the list, the same way an Epic's Task list is accepted. The subtasks become sub-issues with their blocked-by graph, and each starts as its own Task from the parent's base. A parent Task has no branch or PR; complete it once every subtask is done. Subtasks can't have subtasks. See [parent Tasks](references/deliverable/parent-task.md).

A standalone Task that turns out too big can become an Epic before it's implemented (no commits, no PR). Ask for it and confirm once. On GitHub it keeps the issue, its discussion, board state, and plan comment. On Linear a new Project replaces the issue, which is canceled with a link to it. See [Epic conversion](references/deliverable/epic-conversion.md).

Ask for a review of any change (uncommitted work, a commit, a range, a branch, or files) and the agent runs the general `review` tool: the same independent reviewer, findings in chat, nothing saved. It doesn't read Project Policies; the agent passes the ones that apply.

`/pr` reviews an existing contribution privately. It uses the configured GitHub forge and needs no initialized entity or tracker.

- **Before checkout:** you get a 1–5 malicious-code safety score with evidence and limitations. Every score needs your explicit approval before anything is checked out.
- **Checkout:** registered tools review the PR in the current checkout, normally a worker the Neovim picker created for it. HEAD sits at the merge base with the PR staged, so the editor shows the contribution as a staged diff. Tool and agent configuration (mise, direnv, Nix, `AGENTS.md`, `.agents`, `.pi`, editor project files) stays at the checkout's starting version on disk unless you approve releasing the PR's. Preparation refuses existing work and never stashes; restore returns the checkout to where it started. The agent never reconstructs that Git work in Bash.
- **Separate approvals:** review text and verdict, fixes, commits, pushes, publication, and merging each need their own approval. Existing permission prompts can enforce per-call confirmation.
- **Rebase:** an approved standard rebase moves the contribution onto the observed target and immediately updates the same contributor branch with a SHA-pinned `--force-with-lease`, before any later fixes or testing.
- **Running contributor code:** needs separate command and environment approval. Checks that can't run are reported as not run.
- **Fork heads** keep their own repository identity. The PR title, body, and branches stay intact.
- **Editor:** editors and language servers can run project code when files open (build scripts, proc macros, linter config); the tools can't prevent that. The safety assessment calls such changes out.

See [incoming PR handling](references/pr/incoming.md).

## Setup

Run `/project-setup`, invoke `/skill:project-setup`, or ask the agent to help set up project workflows. Guided setup previews changes and asks for approval; it never stages files. It supports:

- one branch format for every entity: `identifier-title`, `username/identifier-title`, or Linear's own naming;
- the tracker and forge, each optional, with official MCP registration (`provider = "none"` turns one off);
- read-only Linear workspace discovery, plus separately approved creation of missing Linear statuses;
- separately approved label catalog setup for both trackers, including Linear Phase groups;
- separately approved GitHub Project/field provisioning and recovery;
- a read-only check of GitHub's automatic head-branch deletion, with manual steps to turn it on (setup never changes it);
- optional Project Policies.

See the [configuration reference](references/setup.md) for exact schemas, examples, credential handling, and manual setup. The [artifact reference](references/artifacts.md) owns directory layout, persistence, and authority.

## Report a workflow problem

Say **“Report this workflow issue.”** The Todo skill prepares a minimal sanitized report. After you approve it, the agent gives you a link to a pre-filled GitHub issue on Piton; you open it and submit. Nothing is sent without you, and unsafe project details stay local. See [report preparation](references/queue.md#report-a-workflow-problem).

In a development install (the pi package running from a git checkout of Piton), reports go to that checkout's tracker as Todo work instead, and every shipped Task, completed Epic, and shipped incoming PR ends with an analysis of the session for workflow problems. See [docs/development.md](../../docs/development.md#workflow-reports-and-session-analysis).

## Working lifecycle

```text
Queue:       backlog | todo
Local work:  inProgress/planning → inProgress/execution → inProgress/selfReview
Submitted:   inReview (external human review; native Phase cleared)
Completed:   done (native Phase cleared)
Canceled:    terminal unsuccessful status for queued or initialized work
```

The workflow asks you only for clarifications and decisions. It reports everything else in a line and keeps going.

**Intake:** new tracker items are created from your words. The agent picks the Kind, labels, and Priority and reports the created item; it asks only when it can't tell.

**Planning:**

- Backlog and Todo are independent queues of unstarted work; either can move straight to In Progress.
- The agent says which path it takes. A request that already decides the change (docs, version bumps, configuration, a fix with an evident cause) takes the direct path with no plan. Anything else gets a plan, reviewed once, published, and summarized in one message; work continues unless there's a question. "plan it" and "just do it" override the choice.
- A decision you make in chat is final: the plan is updated and republished with a short note, without asking again.
- When a change adds or reshapes a concept, the plan says where its code goes, following the pattern the area already uses, or proposing one when it has none. Reviews check the plan's layout and then the code against it. Turn this off with `[rules] code-structure = false`. See [code layout](references/planning.md#code-layout).
- Bugfix investigates its cause before planning the fix. Research and Audit produce reports without changing product behavior.
- Kind can change at any time without restarting.

**Reviews:** an independent reviewer blocks only on a defect that would ship or a broken stated requirement; everything else is a note. Each stage gets one review and, when it blocked, one pass that verifies the fixes. Anything still open comes to you as a one-line concern, not another round.

**Phase and Status:**

- Planning, Execution, and Self-Review show where the work is. Phase is for visibility only; nothing waits on it.
- Status stays In Progress through all of these.
- Phase is optional. When configured, it shows as a GitHub Project field or a Linear label group. See [Phase](references/phase.md).

**Submitting and shipping:**

- After the final review, the agent stops once: it shows the result's overview and any open concerns, with nothing pushed.
- Say "submit" to commit, push, open the PR for team review, and stop. Say "ship it" to do the same, then merge, mark the work Done, and clean up the local branch.
- A Deliverable may have several commits within its scope. When the plan defines commit steps, each is committed locally once its checks pass; nothing is pushed before you ask.
- A Task can ship in several PRs from one issue, one after another, when its plan says so or you ask before its first PR. Each part has its own branch, title, review, and result, and its PR says `Part of` the issue instead of closing it. After each merge the agent asks whether there's another part or the Task is done; "done" closes the issue. See [parts](references/deliverable/parts.md).
- Work with no repository changes gets one empty commit so the PR can open.

See [Deliverable guidance](references/deliverable.md) for the full flow and [Epic guidance](skills/epic/SKILL.md) for Epic completion.

## Epic Task delivery strategy

An Epic's `epic.md` is the initiative's current state: its goal and its Task list, each Task with a one-paragraph outcome. Each Task can name the sibling Tasks that block it; Tasks with no relation can run in parallel. Accepting the Task list creates the Task issues and writes that graph as blocked-by relations; adding, removing, or reordering Tasks, or changing what blocks them, needs another review and your acceptance. When a Task's decision makes part of the Epic wrong, the Task rewrites it in place, republishes it with a note, and mentions the edit in its result.

Every parent (an Epic, or a Task with subtasks) has one branch relation, and planning asks for approval of it before the first child starts. Under `none`, the default, each child starts from and ships to the parent's base, usually the default branch. Under `umbrella`, children integrate on the parent's own branch, which merges into its base at the end.

- The plan records the relation as a public `**Branch relation:**` line, and acceptance adds the `**Umbrella branch:**` name when it creates the branch, so every clone reads the same choice.
- Accepting an `umbrella` plan also approves pushing the branch it creates, so the agent pushes it right away. `sync_umbrella_branch` keeps each clone's copy current with `origin`, and creates it in a clone that lacks it, before a child starts and when the parent resumes.
- With your approval, the parent merges its base into its branch, and may commit small fixes straight to it.
- Once every child is Done or Canceled, the parent ships its branch like a Task: verification and a final review over the whole branch, a `result.md` for the initiative, then "submit" or "ship it" opens the PR into the base and squash-merges it.
- Changing the relation affects future children only.
- A clone without the Epic's local files restores them from the tracker.

See [branch relation](references/plan-tasks.md#branch-relation), [umbrella branches](references/umbrella.md), and [Epic restore](references/epic.md).

## Readable tracker and PR bodies

**Plan publication:**

- Tracker items keep their original request title and description.
- On GitHub, new and adopted issues publish the plan as one managed comment, updated in place afterward. Each update posts a short plan-update note with the diff folded.
- On Linear, the plan is one document attached to the issue or Project.
- Local artifacts stay authoritative.

Plans and completion artifacts start with a concise `## Overview`, followed by the full supporting sections in the same reviewed document.

| Destination | Shown |
| --- | --- |
| GitHub plan comment | `# Plan`, the overview, and `## Highlights` above a folded Full plan |
| Linear plan document | native title Plan, the overview, and `## Highlights` above a native folded Full plan |
| GitHub PR | the delivered outcome or report conclusion, then a divider and one fold per supporting section; Not run stays inside Verification |

GitHub folds use `<details>`; Linear uses native `>>>` sections, so a Linear plan can't have a line starting with `>>>`. Nothing is summarized or dropped.

- Published text never points at files under `.piton/.local/`, since readers can't open them.
- Local tests check the generated Markdown, not live Linear rendering.

 See the [document shape](references/planning.md#document-shape) and [provider-body contract](references/integrations/shared.md#provider-bodies).

## Contract ownership

Skills own entry routing, workflow sequence, and entity-specific decisions. References own shared operational contracts; [core](references/core.md) owns the rules every workflow shares. When editing guidance, follow the [instruction style guide](STYLE.md). Extension READMEs describe registered interfaces and implementation boundaries. This README is a user guide, not an additional operational specification.

| Contract                                                      | Canonical guidance                                                                                                                                                                |
| ------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Shared rules: tools, MCP boundary, recovery, approvals       | [Core](references/core.md)                                                                                                                                                        |
| Intake values and Request cleanup                             | [Intake](references/intake.md)                                                                                                                                                    |
| Artifacts, persistence, authority, policy precedence          | [Artifacts](references/artifacts.md)                                                                                                                                              |
| Workflow activity and native Phase projection                 | [Phase](references/phase.md)                                                                                                                                                      |
| Configuration files and permissions                           | [Setup](references/setup.md)                                                                                                                                                      |
| Inquiry, direct path, and plans                               | [Planning](references/planning.md)                                                                                                                                                |
| Review passes and finding adjudication                        | [Review](references/review.md)                                                                                                                                                    |
| Task execution, delivery, cleanup                         | [Deliverable](references/deliverable.md), [submission](references/deliverable/submission.md), [shipping](references/deliverable/shipping.md), [planned Tasks](references/deliverable/planned-task.md) |
| Backlog and Todo                                              | [Queue](references/queue.md)                                                                                                                                                      |
| Provider-body and integration rules                           | [Integration roles](references/integrations/shared.md)                                                                                                                            |
| Provider operations                                           | [GitHub tracker](references/integrations/tracker/github.md), [Linear tracker](references/integrations/tracker/linear.md), [GitHub forge](references/integrations/forge/github.md) |
| Human-facing prose                                            | [Communication](references/communication.md)                                                                                                                                      |

## Dependencies

What the workflows use from the rest of Piton, and what happens when it's off or missing. Input to evaluating isolation before making each area opt-in or opt-out (#482).

| Depends on | What the workflows use it for | When it's off or missing |
| --- | --- | --- |
| `piton config resolve` (`extensions/__lib/settings.ts`) | the `[workflows]` switch, the `[tracker]` and `[forge]` roles, Project Policies, MCP server settings | every workflow tool and the Workflows section fail with piton's error (binary missing, invalid table); the Workflows section stays, with the reason |
| MCP extension (`extensions/mcp`) | the provider tools the agent calls, their catalog (`observeMcpTools`), registered credentials for the GitHub and Linear GraphQL calls, and the publication signature (`mcp:tool-decorators` event) | steps that need a provider refuse naming the missing server and operation (`start_task`'s "isn't connected"); nothing falls back to HTTP or `gh`. The signature rides on the provider tools the extension registers, so a provider tool from elsewhere would publish unsigned |
| Codemode | discovery of deferred tools, the listed step tools' declarations, and scripts that run a step's `next` | `__lib/tools.ts` reports that workflow tools need `--tools +codemode`; no workflow tool is exposed directly |
| Permissions extension (`extensions/permissions`) | skill `allowed-tools` as allow rules (`skill_grants = true`); project setup's permission inspection and writes | without skill grants, workflow tools prompt under the user's permission mode; setup offers no permission step |
| Review engine (`extensions/review/engine`) | plan, final, conflict, and incoming-PR reviews: the reviewer subprocess, prompt, findings, diffs | the review tools fail; nothing is reviewed or approved in its place |
| Rules extension (`extensions/__lib/rules.ts`) | whether the `code-structure` rule is active, which adds code-layout checks to Task reviews | the checks are left out; reviews run without them |
| Piton context (`extensions/piton-context`) | the Workflows and Project Policies parts of the `<piton>` system-prompt section | the parts aren't shown; the skills still load on `/task`, `/epic`, and the others, but the agent isn't told to use them |
| Protected files (`extensions/__lib/protected.ts`) | project setup's writes to `.piton/` configuration, shown to the user as diffs | setup can't write configuration |
| piton's daemon (`extensions/__lib/agent.ts`, `Relations`) | every entity's record: Kind, parent, tracker identity, branch, PR intent or parts, provider IDs, its PRs and planned children, compared by revision on every write; the items' kept Status, Phase, and PR state | outside a Piton session the workflow tools refuse, naming it (`piton start`, or one of the apps); nothing falls back to files |
