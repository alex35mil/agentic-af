# Session analysis

Read this when a finished workflow's `inspect_session_analysis` returns `enabled`: find this session's workflow problems Piton should fix, check whether they're reported, and present them.

## Scope

- Use only this session's conversation as it is in your context. Don't read session files, other sessions, or logs.
- Call `inspect_integrations` with `target: "workflow"` for the workflow tracker; on an error, report it and end the analysis. Call providers only to read that tracker.

## Look for

Workflow tool errors and validation failures, rejected evidence, permission denials, retries and corrected re-calls, unclear, contradictory, or missing instructions, workarounds, and avoidable round trips or redundant reads.

## Triage

1. Keep a candidate only when Piton's workflow instructions or tools contributed to it. Exclude user choices, project code, provider outages, and one-off agent mistakes nothing invited. A result with a `safeguard` field is designed behavior; keep it only when instructions told the agent to make that call.
2. When it helps, confirm the cause in the workflow files this session loaded.
3. Keep only findings that are addressable and worth a tracker item.
4. List the workflow tracker's open issues once, numbers and titles only, with complete pagination, and compare each finding against them. On GitHub, use `list_issues`, not `search_issues`, whose text matching can miss existing issues. Read an issue only when its title looks related. When the list can't be read completely, mark the findings as not checked for duplicates.
5. When the finished work's item is in the workflow tracker, also look for open issues the work resolves.

## Present

Two groups; omit an empty one:

- **Already reported:** one line per finding, with a short title and the issue link.
- **Needs attention:** each new finding (what happened, the likely cause, a suggested fix); each partial overlap, with a suggestion to comment there instead; each open issue the work resolves, with the reason.

When nothing qualifies, say so in one line. Presenting findings authorizes nothing: when the user picks findings to report, read [workflow report preparation](./queue.md#prepare-a-workflow-report).
