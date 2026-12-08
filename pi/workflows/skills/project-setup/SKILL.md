---
name: project-setup
description: "Use to interactively initialize or reconfigure Epic and Task workflows for a repository, including branch naming, tracker and forge integrations, and Project Policies."
allowed-tools:
    - "inspect_project_setup"
    - "prepare_artifacts"
    - "configure_mcp"
    - "configure_project"
    - "inspect_permissions"
    - "configure_permissions"
    - "inspect_linear_workspace"
    - "preview_linear_status_setup"
    - "apply_linear_status_setup"
    - "inspect_github_repository_setup"
    - "inspect_github_project_setup"
    - "inspect_github_project"
    - "preview_github_project_setup"
    - "apply_github_project_setup"
    - "inspect_label_setup"
    - "preview_label_setup"
    - "apply_label_setup"
    - "render_incoming_pr_intake"
    - "inspect_integrations"
    - "read(.piton/*)"
    - "write(.piton/*)"
    - "edit(.piton/*)"
    - "read(.gitignore)"
    - "read(.git/info/exclude)"
    - "edit(.git/info/exclude)"
---

# Project setup

Interactively configure the repository for Epic and Task workflows.

**Allowed:**

- inspect Linear read-only, through `inspect_linear_workspace`;
- inspect GitHub;
- change providers only through a separately approved preview: GitHub Project provisioning, Linear status setup, or label setup.

**Never:** initialize an entity, mutate Linear or GitHub outside those previews, mutate work items or pull requests, stage files, alter the Git index, commit, or push.

## Read first

- [Core rules](../../references/core.md)
- [Setup configuration contract](../../references/setup.md)

When integrations are requested, read [integration roles](../../references/integrations/shared.md) and the provider reference: [GitHub tracker](../../references/integrations/tracker/github.md), [Linear tracker](../../references/integrations/tracker/linear.md), or [GitHub forge](../../references/integrations/forge/github.md).

## Inspect first

**The snapshot:**

- `/project-setup` supplies a read-only snapshot ([setup context](../../references/setup.md#read-only-setup-context)). Use it directly.
- For a natural-language request without one, call `inspect_project_setup` before asking anything. It returns the same context, including missing or invalid setup files. Reuse a supplied snapshot rather than inspecting twice.

**Using it:**

- Take MCP servers and recognized credential variable names from its inventory instead of asking. Ask only for genuinely missing information.
- Don't run Git or shell discovery at all: the snapshot supplies the Git facts setup needs, and `prepare_artifacts` validates that workflow work stays outside Git. In particular, don't repeat its Git checks with Bash, and don't inspect the default branch; it's irrelevant to setup.
- `prepare_artifacts` performs setup's persistence validation and permitted exclusions. Routine workflow tools use the shared guard.

**Before asking questions:**

1. **Existing setup:** summarize it and ask which parts to change. Keep every unmentioned value. When `boundEntityTrackers` lists GitHub work, never replace its configured Project; explain that the user must direct a separate migration. When it's `unknown`, say why and never replace a configured tracker.
2. **Files:** never overwrite or silently replace existing setup files.
3. **One decision at a time:** ask only the current decision, and don't preview later optional ones. Bring up Project Policies only at their own final question, and don't inspect the repository for policy ideas unless the user accepts that help.

## Asking questions

Ask small, coherent batches, and explain consequences before asking for a choice. For every finite choice:

- show options as a numbered list, never bullets;
- accept the number or the exact label or config value;
- confirm the interpreted choice as muted context, as a blockquote such as `> ✓ Tracker: Linear (\`linear\`)`, followed by a blank line before the next question;
- ask separately when reusing numbers in one message could make a reply ambiguous.

For example:

1. GitHub (`github`)
2. Linear (`linear`)

**Order of decisions:**

1. Tracker and forge roles, and their providers.
2. Reuse or add MCP registrations; restart and resume when new ones are added.
3. For Linear, the workspace inspection and status setup.
4. Branch naming, filtered by tracker.
5. Provider configuration for the selected roles. Once GitHub forge and Project are both known, offer fork-only incoming PR intake.
6. Project Policies, then convenience permissions.

Workflow work always stays local under `.piton/.local/`. When the user asks for a private setup (no tracked file changes), and `projectPathsInGit` and `stagedProjectPaths` are empty, append `/.piton` (no trailing slash) to `.git/info/exclude` before any other `.piton/` write, skip the `.gitignore` change, and don't offer fork-only intake, whose workflow file must be committed. When applying the ignore rule, read [artifacts](../../references/artifacts.md#persistence-and-authority). Removing files from Git needs separate approval and is outside setup.

## Decisions

### 1. Integration roles

| Role | Choices | Owns |
| --- | --- | --- |
| tracker | GitHub, Linear | work items, Backlog and Todo, lifecycle, Priority, hierarchy, plan publication |
| forge | GitHub | pull requests |

- Both roles are optional. Ask which ones the user wants; recommend both for team work. Without a tracker, standalone Tasks run locally and Epics are unavailable; without a forge, work stops after local commits.
- To turn off a role a parent folder configures, save `{ "provider": "none" }` for it. Never create placeholder or secret-bearing configuration.
- Choose the tracker before branch naming; the forge doesn't affect branch options.

### 2. MCP registrations

**Choosing servers:**

- Use the snapshot's MCP inventory to pick servers and reuse their credential variable names. The inventory describes configuration, not active tools; confirm availability through the provider's registered tools.
- Reuse a suitable active server for each provider; ask when several fit.
- A configured but inactive server isn't usable. Report it and stop for the user to fix authentication or configuration; never silently replace it.

**Adding missing servers:**

1. Offer to add the official servers. First ask one shared persistence question for every new registration in this setup:
   1. Private local checkout configuration (`local`) — `.piton/mcp.local.json`
   2. Committed project configuration (`project`) — `.piton/mcp.json`

   Never infer this choice or ask it per provider. Project trust is required for either.
2. Then ask for each missing server's name and credential variable name, never the value. Defaults are `LINEAR_API_KEY` and `GITHUB_PERSONAL_ACCESS_TOKEN`.
3. Preview the exact server entries, the target file, and, for local, the `/.piton/*.local.*` exclude append. Get approval, then call `configure_mcp`. Merge order, name conflicts, and toolsets are in [MCP registrations](../../references/setup.md#mcp-registrations).

**Restarting:**

- New registrations aren't available to the running session. When `configure_mcp` reports `restartRequired`:
  - make no `.piton` writes;
  - tell the user which variables to export;
  - ask them to reload or restart Pi and restore this session. Not an empty session, and not `/project-setup` again; the restored conversation holds the approved answers.
- After restoring, refresh with `inspect_project_setup`, continue from the next unanswered decision, and proceed only once the provider's registered tools are available.

### 3. Linear workspace inspection and statuses

1. **Call `inspect_linear_workspace`** after the MCP server is active and before branch naming. Use the credential variable from the recognized registration, or ask for the variable's name only.
2. **On a missing variable, denied access, or API failure,** report the exact error and ask whether to fix access or continue with manual team and status values. Never fall back silently.
3. **Team and statuses:**
   - Show teams as numbered choices.
   - For the selected team, show its `statusProposal` as one table: a row per lifecycle key, with the issue status and the Project status side by side. Mark each status to create, and each conflict as needing a choice.
   - Ask the user to confirm it, or to change single entries to another existing status or a new one, using `statusDefaults` as editable definitions. They must resolve every conflict.
   - Propose only the tool's mapping; never build one yourself. Native Priority needs no configuration.
4. **Creating statuses:** read [status setup](../../references/setup/linear-tracker.md#status-setup).
   - Call `preview_linear_status_setup`. A blocked preview changes nothing; resolve its problems with the user.
   - Present every create (scope, name, type, color, position), the mappings, and any `permissionWarning`. Say created statuses can only be archived, never deleted.
   - Require approval of that exact `planHash`, call `apply_linear_status_setup`, and save only its returned `statuses`.
   - With nothing to create, save the confirmed names without applying.
5. **Phase groups:** read [Phase](../../references/phase.md#setup) and the [Linear tracker shape](../../references/setup/linear-tracker.md). Ask whether to track Phase; when declined, save no `phase`. Otherwise the user picks the group and child names, scope, and colors for Projects and for issues. The label step creates or checks them.

### 4. Branch naming

| Tracker and choice | Format |
| --- | --- |
| GitHub | one static format the user selects |
| Linear, Linear naming | `tracker` for Epic and Task |
| Linear, workflow naming | one static format the user selects |

**Static formats:**

- Offer `identifier-title` as the default, with `username/identifier-title` as the alternative ([setup contract](../../references/setup.md#project-configuration)). Save the choice once as the branch format.
- For Linear, first ask: 1. Use Linear branch naming (`tracker`), or 2. Use one static workflow format (`static`).

**`tracker`:**

- Save the branch format `tracker`.
- Explain that a Task uses the issue's `gitBranchName`, and an Epic uses `<YYYYMMDD>-<slug>`, dated by the Linear Project's creation.
- Don't ask for or read username settings.

**Username (`username/identifier-title`):**

- Use the username in `.piton/config.local.toml` when it has one, otherwise the global `config.local.toml` (the snapshot's `globalConfig`).
- When neither has one, ask for it and save it in `.piton/config.local.toml`, which stays outside Git.
- Never store it in `.piton/config.toml`, infer it from Git or provider identity, or ask for it otherwise.

### 5. Provider configuration

#### GitHub tracker

**Repository and credential:**

- Reuse the selected active MCP server and existing repository configuration.
- For new configuration, take the identity from `repositoryIdentity.githubCandidates`: one candidate is used directly, several need a numbered choice, and none means asking. State the reused identity rather than asking again. Never choose between fork and upstream remotes, infer from the directory name, or guess SSH aliases.
- Direct setup APIs also need an environment-backed GitHub token. Reuse the known credential variable name, or ask for the name only.

**Discovery and choices:** read [GitHub Project setup](../../references/setup/github-project.md) before discovery, then:

1. **Repository.** Call `inspect_github_repository_setup` to verify the canonical repository and owner type. Stop on failure; never guess ownership.
2. **Project owner.** Explain that the Project owner contains the Project and controls access. Offer the verified repository owner, showing its login and type, or another explicit owner. Ask only for a missing login or type, and never infer the type from a name.
3. **Owner-level discovery.** Call `inspect_github_project_setup` with `includeOrganizationMetadata: false` and show existing Projects, without preferring ones that have organization metadata. For an organization repository, when the user wants organization-native or custom scope, call it again with `includeOrganizationMetadata: true` and show the Issue Fields.
4. **Adopt or create.**
   - For creation, offer `suggestedProjectTitle` with an override, and ask `private` or `public`.
   - Offer repository association and default repository as separate choices, both enabled by default.
   - Before removing an existing association, the user checks the default repository in Settings first.
5. **Existing or `resume-created` Project.** Call `inspect_github_project`, show its views, and require selection of one exact view ID.
6. **Field scope.**
   - Personal repositories: explain that organization Issue Fields are unavailable, and use Project-contained Priority without asking.
   - Organization repositories: ask one of: 1. Project-contained, 2. Organization-native, 3. Custom (each field separately).
   - For organization-native or custom scope, ask whether missing Issue Fields should be created (this needs an organization repository and admin token permissions) or switched to Project scope.
7. **Defaults.** Offer the editable `defaults`: six Status options, the Phase field and its options, and Priority options. Ask whether to track Phase; when declined, drop the Phase field and its visible field.
   - All Project field names, Phase included, stay distinct.
   - Option colors, descriptions, visual order, and extra options aren't runtime inputs; configured names are.
8. **Presentation.** Offer the Board defaults ([presentation](../../references/setup/github-project.md#presentation)).
   - Name, layout, and visible fields are editable.
   - For a Board, visible fields are a selection, not a card order.
   - List Status, Priority, and Phase as semantic `{ kind: workflow, field }` references, never by literal name, so custom-named fields resolve.
   - A requested issue-scoped field not exposed on the Project needs explicit correction or a changed selection, never silent omission or a duplicate field.

**Field rules:**

- Status and Phase are always Project fields. Phase is optional and has Planning, Execution, and Self-Review and projects In Progress activity.
- Labels come from the label step, not from Project setup.
- Native issue Type stays unmanaged. Never use labels for lifecycle or Priority, or Custom Properties for anything.
- A personal Project may use organization issue metadata when its repository belongs to that organization, but availability never selects the scope. Project-contained configuration ignores organization metadata.

**Preview, apply, and confirm:**

1. **Preview.** Build the strict specification and call `preview_github_project_setup`.
   - A blocked preview changes nothing. Resolve incompatible fields without deleting native fields, or select an exact-title Project as `resume-created`. Resolve Priority order mismatches as [described](../../references/setup/github-project.md#priority-order).
   - A new or confirmed `resume-created` empty Project updates the native Status field in place, keeping matching option IDs. An ordinary existing Project's incompatible Status is never changed.
2. **Present every effect** in plain terms:
   - owner, resolved title, visibility, and the short-description replacement;
   - repository association and default repository (setting the default also links it);
   - the native Status update, fields, options, and scopes;
   - Issue Field visibility and organization-level creation;
   - exact view changes (for a fresh Board, everything listed in [preview and approval](../../references/setup/github-project.md#preview-and-approval));
   - every returned manual step.
3. **Approve and apply.** Require explicit approval of that exact `planHash`, then call `apply_github_project_setup` with the unchanged specification and hash. A general approval of the later file proposal never counts.
4. **Failures and recovery** follow [diagnostics](../../references/setup/github-project.md#diagnostics) and [recovery](../../references/setup/github-project.md#recovery). Resume from GitHub state: continue from one confirmed Project, retry only after confirmed absence, and never blindly recreate.
5. **Manual steps.** `state: provisioned` verifies API configuration only.
   - Present the returned [manual steps](../../references/setup/github-project.md#guided-ui-steps) and links, guide the user through them, and verify readable settings with `inspect_github_project`.
   - Always present the `defaultStatus` note: available MCP tools and public APIs don't expose a setter, so the user sets Project Settings → the Status field → Default value → the configured Backlog option, then saves and reloads.
   - Require confirmation or a screenshot of that saved default, and of any other unreadable setting, before claiming full setup. That applies with or without a default repository; opting out of the default repository adds no requirement.
   - Leave built-in automations and existing item values unchanged.
6. **Configuration.** Save only the returned `trackerConfig` as the tracker. Presentation and manual confirmation stay out of runtime configuration.

When initialized entities are already bound to another GitHub Project, stop. Replacing the Project needs a separate, user-directed migration.

#### Labels

For either tracker, after its configuration, read [label groups](../../references/setup.md#label-groups), then:

1. **Choose groups.** Ask whether to use Kind labels, and offer the default `kind` group. The tracker decides which items it covers ([label groups](../../references/setup.md#label-groups)); don't ask. Offer the `gate` group with its `plan` value, default label `Gate: Plan`, for issues whose plan the user wants to approve first. Then ask for other groups: key, `appliesTo`, cardinality, and values, plus scope and native backing on Linear. On Linear, include the Phase groups when tracked.
2. **Inspect and preview.** Call `inspect_label_setup` and show the existing labels. Ask whether any should become configured values, and pass those as `remap`. Then call `preview_label_setup`.
3. **Decisions.** Ask the user about each returned decision, exactly as listed, and preview again with the answers until none remain. Present each conflict with its `resolution`.
4. **Approve and apply.** Present every action, with removals and their usage called out separately. Require approval of that exact `planHash`, then call `apply_label_setup`.
5. **Save.** Save only the returned `configuration` as the tracker.

A rerun can change only labels. Reuse the saved groups and lists as the desired starting point.

#### GitHub forge

Reuse the known repository and selected server. Use the same candidate rules and ask only for missing or ambiguous identity. When tracker and forge share a repository and server, say so rather than asking twice.

Then check automatic head-branch deletion: read [head-branch deletion](../../references/setup/head-branch-deletion.md). It's optional and never stops setup.

#### Fork-only incoming PR intake

When GitHub forge and Project configuration are both known, read [incoming PR intake](../../references/setup/incoming-pr-intake.md) and offer it as a numbered enable or decline choice.

### 6. Project Policies and permissions

**Project Policies:**

- Briefly explain the boundary ([setup](../../references/setup.md#project-policies)) and precedence ([artifacts](../../references/artifacts.md#project-policy-precedence)), then ask whether the user wants help.
- If not, omit `.piton/policies.md` without inspecting the repository.
- If yes, ask which behavior to add or override, inspect only the relevant workflow and repository guidance, and propose evidence-backed policies naming the stage or behavior, each for acceptance. Generic repository instructions stay where the harness keeps them.

**Permissions:** read [setup permissions](../../references/setup/permissions.md).

- Offer convenience permissions only for selected active integration providers, deduplicating shared servers.
- Call `inspect_permissions` before presenting choices, and follow its result table.
- Never remove or weaken existing `ask` and `deny` rules, and never revoke existing allows. Never recommend whole-server write wildcards, PR merge allows, or unrelated writes.
- Present numbered, independently selectable options, including decline-all. Explain each grant: a write-tool allow covers the entire tool across the credential's resources, and the submit and ship requests still apply.
- Declining everything changes no permission file or exclusion.
- Once rules are selected, ask once where to store them, `local` (`.piton/config.local.toml`) or `project` (`.piton/config.toml`). Never infer this from the MCP choice.
- `configure_permissions` does the merging; never edit permission settings by hand.

## Preview and approval

GitHub provisioning has its own preview and hash approval and must finish first. Apart from that and the MCP bootstrap, show one bounded proposal before any write:

- **Configuration** for `configure_project`: the branch format, the tracker and forge exactly as the tools returned them, and a local username when one is needed (otherwise the existing username source, or none). The project file never holds a username.
- **`.piton/policies.md`**, exactly, or that it will be absent.
- **Fork-only intake**, when opted in: the rendered `.github/workflows/incoming-pr-project.yml` diff, the Project and repository, the secret name, and the prerequisites. Otherwise the path stays unchanged.
- **Head-branch deletion**, with a GitHub forge: an explicit no-op when it's on, otherwise the optional manual step.
- **`.gitignore`:** follow the setup context's `projectLocalIgnore`: an explicit no-op for `present`, or this exact append for `append`:

    ```gitignore
    /.piton/.local
    ```

  Mention the `/.piton/*.local.*` exclusion only when a local settings file exists or is proposed, either as an existing no-op or as the exact append.

- **Permissions**, when selected: the target, the exact `allow` and `ask` additions, skipped rules, and conflicts. For local additions, note that `configure_permissions` keeps `.piton/config.local.toml` outside Git and ensures its exclude entry; unchanged permissions add no exclusion.

Require explicit approval. Configuration contains no credentials. Never infer missing product rules, field scopes, provider identities, or policy text.

The configuration files are protected: under Piton, each write shows the user its diff to approve again. Never edit `.piton/config.toml` or `.piton/config.local.toml` by hand; the tools write them.

## Write and validate

After approval:

1. Call `configure_project` once with the approved configuration. It keeps the files' other settings.
2. Write the approved `.piton/policies.md`, and apply the approved `.gitignore` change: append `/.piton/.local` when it isn't present.
3. When permissions are selected, call `configure_permissions` once with the approved `target`, `allow`, and `ask` (use `[]` for an unselected list). Report actual additions, skips, and conflicts; a skipped rule grants nothing. A changed conflict needing a different grant needs approval again.
4. Call `prepare_artifacts`. Stop on any Git-membership or exclusion conflict; never fix it by changing the index.
5. With integrations, call `inspect_integrations` with `target: "current"`.
   - Validate each role independently, reusing facts already verified during setup and reading only missing ones through read-only tools.
   - Configured roles don't prove availability. Report an unavailable role without changing another valid one.
6. Confirm the configuration loads: `inspect_project_setup` reports no `errors`. Trust tool results for Git safety; no shell Git checks.
7. Report:
   - branch formats and the username source;
   - roles, policy status, and permission scope;
   - with a GitHub forge, head-branch deletion: on, confirmed, declined, or unknown;
   - changed files and validation results.

   Don't label anything `Next` or imply another action is required. End with `Available workflow commands when you want to start work:` and briefly define `/epic <initiative>`, `/task <request, issue, or existing Task>`, `/backlog <potential work>`, and `/todo <queued work>`.

Never claim success until these checks pass. When one fails, keep approved files and any partially provisioned GitHub Project unless reverting is separately approved, explain the exact fix, and make no unapproved provider change.
