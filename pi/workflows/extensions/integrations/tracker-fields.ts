import { type EntityType, type LifecycleState, PRIORITY_NOT_SET } from "../__lib/domain.js"
import type { EntityStatus } from "../__lib/entity.js"
import { assertConfiguredPriority, type GitHubTracker, type TrackerConfig } from "./config.js"
import { linearPriorityNumber, requireTrackerItem, type TrackerRecord } from "./records.js"

/** Resolves a configured server's operation to its registered MCP tool name; throws when it isn't registered. */
export type McpToolResolver = (server: string, operation: string) => string

/** A registered provider call a prepare tool returns for the agent to run unchanged. */
export interface ProviderMutation {
    tool: string
    arguments: Record<string, unknown>
}

/** The tracker item a native field write applies to. */
export interface TrackerItem {
    entity: EntityType
    tracker: TrackerRecord
}

export function trackerItem(status: EntityStatus, operation: string): TrackerItem {
    return { entity: status.entity, tracker: requireTrackerItem(status.tracker, operation) }
}

/** The GitHub issue a Project or issue field write is addressed by. */
export interface GitHubIssue {
    repository: { owner: string; repo: string }
    issueNumber: number
}

/** A Project field write addressed by the issue; a `null` value clears the field. */
export function githubProjectFieldWrite(
    tracker: GitHubTracker,
    issue: GitHubIssue,
    field: string,
    value: string | null,
    resolveTool: McpToolResolver,
): ProviderMutation {
    return {
        tool: resolveTool(tracker.mcpServer, "projects_write"),
        arguments: {
            method: "update_project_item",
            owner: tracker.project.owner,
            owner_type: tracker.project.ownerType,
            project_number: tracker.project.number,
            item_owner: issue.repository.owner,
            item_repo: issue.repository.repo,
            issue_number: issue.issueNumber,
            updated_field: { name: field, value },
        },
    }
}

/** The configured Priority, or `not set` to clear it, in the scope the GitHub tracker keeps it. */
export function githubPriorityWrite(
    tracker: GitHubTracker,
    issue: GitHubIssue,
    priority: string,
    resolveTool: McpToolResolver,
): ProviderMutation {
    const field = tracker.fields.priority
    const value = priority === PRIORITY_NOT_SET ? null : priority
    switch (field.scope) {
        case "project":
            return githubProjectFieldWrite(tracker, issue, field.field, value, resolveTool)
        case "issue":
            return {
                tool: resolveTool(tracker.mcpServer, "issue_write"),
                arguments: {
                    method: "update",
                    owner: issue.repository.owner,
                    repo: issue.repository.repo,
                    issue_number: issue.issueNumber,
                    issue_fields: [
                        value === null
                            ? { field_name: field.field, delete: true }
                            : { field_name: field.field, field_option_name: value },
                    ],
                },
            }
    }
}

/** The one write that sets an item's native Status to the configured name for `lifecycle`. */
export function planLifecycleMutation(
    tracker: TrackerConfig,
    item: TrackerItem,
    lifecycle: LifecycleState,
    resolveTool: McpToolResolver,
): ProviderMutation {
    const record = item.tracker
    switch (tracker.provider) {
        case "github": {
            if (record.provider !== "github") throw mismatch()
            const status = tracker.fields.status
            return githubProjectFieldWrite(
                tracker,
                { repository: record.repository, issueNumber: record.external.issueNumber },
                status.field,
                status.values[lifecycle],
                resolveTool,
            )
        }
        case "linear": {
            if (record.provider !== "linear") throw mismatch()
            switch (record.resource) {
                case "project":
                    return linearSave(tracker.mcpServer, "save_project", record.external.projectId, resolveTool, {
                        state: tracker.statuses.projects[lifecycle],
                    })
                case "issue":
                    return linearSave(tracker.mcpServer, "save_issue", record.external.issueId, resolveTool, {
                        state: tracker.statuses.issues[lifecycle],
                    })
            }
        }
    }
}

/** The one write that sets an item's native Priority to a configured value, or clears it for `not set`. */
export function planPriorityMutation(
    tracker: TrackerConfig,
    item: TrackerItem,
    priority: string,
    resolveTool: McpToolResolver,
): ProviderMutation {
    assertConfiguredPriority(tracker, priority)
    const record = item.tracker
    switch (tracker.provider) {
        case "github":
            if (record.provider !== "github") throw mismatch()
            return githubPriorityWrite(
                tracker,
                { repository: record.repository, issueNumber: record.external.issueNumber },
                priority,
                resolveTool,
            )
        case "linear": {
            if (record.provider !== "linear") throw mismatch()
            const fields = { priority: linearPriorityNumber(priority) }
            switch (record.resource) {
                case "project":
                    return linearSave(tracker.mcpServer, "save_project", record.external.projectId, resolveTool, fields)
                case "issue":
                    return linearSave(tracker.mcpServer, "save_issue", record.external.issueId, resolveTool, fields)
            }
        }
    }
}

/** A Linear save by the bound UUID that changes only the given fields. */
function linearSave(
    server: string,
    operation: "save_issue" | "save_project",
    id: string,
    resolveTool: McpToolResolver,
    fields: Record<string, unknown>,
): ProviderMutation {
    return { tool: resolveTool(server, operation), arguments: { id, ...fields } }
}

function mismatch(): Error {
    return new Error("the entity's tracker item doesn't match the configured tracker provider")
}
