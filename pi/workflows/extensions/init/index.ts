import * as path from "node:path"

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"
import * as project from "../../../extensions/__lib/project.js"
import { Type } from "typebox"

import { compile, parse } from "../../../extensions/__lib/schema.js"
import {
    EntityInitializationValidator,
    EpicInitializationPropertiesSchema,
    EpicPreflightSchema,
    initializeEntity,
    initializeLocalTask,
    type InitializedEntity,
    LocalTaskInitializationSchema,
    LocalTaskInitializationValidator,
    preflightEntity,
    PreflightValidator,
    TaskInitializationPropertiesSchema,
    TaskPreflightSchema,
} from "./entity.js"
import {
    restoreEpic,
    restoreEpicPlanSource,
    RestoreEpicPlanSourceSchema,
    RestoreEpicPlanSourceValidator,
    RestoreEpicSchema,
    RestoreEpicValidator,
} from "./restore.js"
import { workflowTools } from "../__lib/tools.js"
import { observeMcpTools } from "../../../extensions/__lib/mcp.js"
import { GitHubTrackerObjectSchema, LinearProjectObjectSchema } from "../integrations/records.js"
import { seedInitializedEntityResourceIds } from "./resource-ids.js"
import {
    checkTaskParent,
    CheckTaskParentSchema,
    CheckTaskParentValidator,
    routeTask,
    RouteTaskSchema,
    RouteTaskValidator,
} from "./route.js"
import { restoreTask, RestoreTaskSchema, RestoreTaskValidator } from "./restore-task.js"
import { parseStartTask, startTask, StartTaskSchema, StartTaskValidator } from "./start.js"
import { parseStartEpic, startEpic, StartEpicSchema, StartEpicValidator } from "./start-epic.js"
import { loadIntegrationRoles } from "../integrations/config.js"
import { readTaskPartPullRequests } from "../integrations/forge/github/task-parts.js"
import type { TrackerRecord } from "../integrations/records.js"
import { recordResourceIds } from "../integrations/resource-ids/resource-ids.js"
import {
    convertGitHubTask,
    convertLinearIssue,
    convertLinearTask,
    GitHubTaskConversionSchema,
    GitHubTaskConversionValidator,
    IssueConversionPreflightSchema,
    IssueConversionPreflightValidator,
    LinearIssueConversionSchema,
    LinearIssueConversionValidator,
    LinearTaskConversionSchema,
    LinearTaskConversionValidator,
    preflightIssueConversion,
    preflightTaskConversion,
    TaskConversionPreflightSchema,
    TaskConversionPreflightValidator,
} from "./convert.js"

export default function (pi: ExtensionAPI): void {
    const tools = workflowTools(pi, "initialization")
    const mcpTools = observeMcpTools(pi)
    const entities = [
        // Rebuild as strict objects; Omit alone doesn't keep additionalProperties: false.
        {
            entity: "epic",
            preflight: Type.Object(Type.Omit(EpicPreflightSchema, ["entity"]).properties, {
                additionalProperties: false,
            }),
        },
        {
            entity: "task",
            // New work is always a standalone Task: an Epic Task adopts the issue its Epic created.
            preflight: Type.Object(Type.Omit(TaskPreflightSchema, ["entity"]).properties, {
                additionalProperties: false,
            }),
        },
    ] as const
    for (const variant of entities) {
        const preflight = variant.preflight
        const preflightValidator = compile(preflight)
        tools.registerTool({
            name: `preflight_${variant.entity}`,
            label: `preflight_${variant.entity}`,
            description:
                variant.entity === "task"
                    ? "Run every local check for an approved new standalone Task before its tracker issue is created, and return the labels to create it with. Changes nothing; a failure means nothing should be created on the tracker."
                    : "Run every local check for an approved new Epic before its tracker object is created, and return the labels to create it with. Changes nothing; a failure means nothing should be created on the tracker.",
            parameters: preflight,
            async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
                const input = parse(PreflightValidator, {
                    ...parse(preflightValidator, params),
                    entity: variant.entity,
                })
                const result = await preflightEntity(input, { cwd: ctx.cwd, tools: mcpTools })
                return {
                    content: [{ type: "text" as const, text: JSON.stringify(result) }],
                    details: result,
                }
            },
        })
    }

    // An Epic's init takes its tracker object; one tool per provider, since the objects differ.
    const initialization = [
        ...(
            [
                ["github", GitHubTrackerObjectSchema],
                ["linear", LinearProjectObjectSchema],
            ] as const
        ).map(([provider, object]) => ({
            entity: "epic" as const,
            name: `init_${provider}_epic`,
            parameters: Type.Object(
                { ...EpicInitializationPropertiesSchema.properties, object },
                { additionalProperties: false },
            ),
            description: `Initialize an approved Epic from its existing ${provider === "github" ? "GitHub issue" : "Linear Project"}, newly created or explicitly selected. Names the directory and branch from the tracker object and records its Resource IDs.`,
        })),
        // A Task's init takes the issue's reads, which decide its tracker object and parent on either tracker.
        {
            entity: "task" as const,
            name: "init_task",
            parameters: TaskInitializationPropertiesSchema,
            description:
                "Start a Task from its tracker issue's reads, newly created or selected: the issue read (GitHub issue_read get, Linear get_issue) and, on GitHub, its get_parent read, plus the parent and parentPlan reads when route_task asked for them. The reads decide the parent; nothing else can. A planned Task (an Epic's Task or a parent Task's subtask) adopts its parent's queued issue: the marker selects the plan Task, whose Kind must match; an Epic's routing, or a parent Task's base, sets the branch base. A standalone Task starts from and targets the repository default. A parent this clone doesn't have refuses. Names the directory and branch from the issue and records its Resource IDs.",
        },
    ]
    for (const { entity, name, parameters, description } of initialization) {
        const validator = compile(parameters)
        tools.registerTool({
            name,
            label: name,
            description,
            parameters,
            async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
                const input = parse(EntityInitializationValidator, { ...parse(validator, params), entity })
                const initialized = await initializeEntity(input, { cwd: ctx.cwd, tools: mcpTools })
                await seedInitializedEntityResourceIds(initialized, ctx.cwd)
                return {
                    content: [{ type: "text" as const, text: formatInitializedEntity(initialized) }],
                    details: initialized,
                }
            },
        })
    }

    // Listed in the Codemode description, so a start needs no schema lookup.
    tools.registerTool(
        {
            name: "start_task",
            label: "start_task",
            description:
                "Start a Task from its tracker issue read (GitHub issue_read get, Linear get_issue) as reads.issue; with intake, it initializes the Task.",
            parameters: StartTaskSchema,
            async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
                const result = await startTask(ctx.cwd, parseStartTask(parse(StartTaskValidator, params)), mcpTools)
                return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
            },
        },
        { listed: true },
    )
    tools.registerTool(
        {
            name: "start_epic",
            label: "start_epic",
            description:
                "Start an Epic from its item read (GitHub issue_read get, Linear get_project) as reads.item; new work adds reads.created.",
            parameters: StartEpicSchema,
            async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
                const result = await startEpic(ctx.cwd, parseStartEpic(parse(StartEpicValidator, params)), mcpTools)
                return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
            },
        },
        { listed: true },
    )

    tools.registerTool({
        name: "route_task",
        label: "route_task",
        description:
            "Decide how a /task request starts: resume an existing Task, start a planned Task (an Epic's Task or a parent Task's subtask, with its parent, marker, plan Kind, and start), restore a missing Epic or parent Task first, start a standalone Task, start new standalone work, ask for one more read, or stop with a reason. Takes a Task path, a tracker issue's reads, or new work. Reads local artifacts and the given evidence only; never calls providers or writes.",
        parameters: RouteTaskSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const result = await routeTask(ctx.cwd, parse(RouteTaskValidator, params), mcpTools)
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })

    tools.registerTool({
        name: "check_task_parent",
        label: "check_task_parent",
        description:
            "On every Task resume with a tracker item: compare the parent the Task recorded at start with the one its fresh issue reads give (GitHub get and get_parent; Linear get_issue). Returns `unchanged`, `readRequired` with the read to run, or `changed` with what moved; a changed parent stops the Task for the user. Writes nothing.",
        parameters: CheckTaskParentSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const result = await checkTaskParent(ctx.cwd, parse(CheckTaskParentValidator, params), mcpTools)
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })

    tools.registerTool({
        name: "restore_task",
        label: "restore_task",
        description:
            "Recreate a Task that started in another clone, when route_task returns restoreTask or restoreParentTask: from the issue's reads (they decide its parent and Kind), its published plan as plan.md when it has one, and its pushed branch on origin, found by its reference, not a guessed slug. A published plan that lists `## Subtasks` restores a parent Task from the tracker alone, with no branch (`restoredParent`). A Task whose issue has part PRs (they say Part of the issue) restores as a Task that ships in parts (`restoredParts`): finished parts become its shipped list, one open part its current branch, none open puts it between parts. Returns `fetchRequired` with the git fetch to run first. Never runs over an existing Task, folder, or local branch; writes no review rounds.",
        parameters: RestoreTaskSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const root = project.resolveRootDir(ctx.cwd)
            const roles = loadIntegrationRoles(root)
            // Part PRs live on the forge; with it off, a Task can only restore from one pushed branch.
            const readParts = (() => {
                if (roles.tracker.state !== "on" || roles.forge.state !== "on") return undefined
                const tracker = roles.tracker.config
                const forge = roles.forge.config
                return (record: TrackerRecord) =>
                    readTaskPartPullRequests(root, tracker, record, forge, { projectTrusted: ctx.isProjectTrusted() })
            })()
            const result = await restoreTask(ctx.cwd, parse(RestoreTaskValidator, params), mcpTools, readParts)
            if (
                (result.state === "restored" ||
                    result.state === "restoredParent" ||
                    result.state === "restoredParts") &&
                result.resourceIds
            )
                await recordResourceIds(
                    path.join(project.resolveRootDir(ctx.cwd), result.directory),
                    result.resourceIds,
                )
            const { resourceIds: _ids, ...details } = result
            return { content: [{ type: "text" as const, text: JSON.stringify(details) }], details }
        },
    })

    tools.registerTool({
        name: "init_local_task",
        label: "init_local_task",
        description:
            "Initialize an approved standalone Task with no tracker item, for a project without a tracker or work the user keeps off it. Names the directory and branch from today's date and the slug (<YYYYMMDD>-<slug>), starting from and targeting the repository default branch. A local Task has no Phase, lifecycle, Priority, labels, or plan publication; every tracker step refuses for it.",
        parameters: LocalTaskInitializationSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const initialized = await initializeLocalTask(parse(LocalTaskInitializationValidator, params), {
                cwd: ctx.cwd,
            })
            return {
                content: [{ type: "text" as const, text: formatInitializedEntity(initialized) }],
                details: initialized,
            }
        },
    })

    tools.registerTool({
        name: "preflight_task_conversion",
        label: "preflight_task_conversion",
        description:
            "Check that a started standalone Task can become an Epic (a tracker item, no commits on its branch, no PR intent, no publication in flight) and list what moves and what's removed, for the user's one confirmation. Changes nothing.",
        parameters: TaskConversionPreflightSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const result = await preflightTaskConversion(
                ctx.cwd,
                parse(TaskConversionPreflightValidator, params).entityDir,
            )
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })

    tools.registerTool({
        name: "convert_github_task_to_epic",
        label: "convert_github_task_to_epic",
        description:
            "Turn a confirmed started standalone GitHub Task into the Epic on the same issue: same directory name, branch, and plan comment. Builds the Epic from copies, then removes the Task; brief, notes, and scratch carry over, the plan, pending list, and designs move into scratch, review rounds and Resource IDs go. Changes nothing on the tracker.",
        parameters: GitHubTaskConversionSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const result = await convertGitHubTask(parse(GitHubTaskConversionValidator, params).entityDir, {
                cwd: ctx.cwd,
            })
            const { resourceIds: _ids, ...details } = result
            return { content: [{ type: "text" as const, text: JSON.stringify(details) }], details }
        },
    })

    tools.registerTool({
        name: "convert_linear_task_to_epic",
        label: "convert_linear_task_to_epic",
        description:
            "Turn a confirmed started standalone Linear Task into an Epic on the Project created from its issue: a dated directory and a new branch, recording the issue it came from. Builds the Epic from copies, then removes the Task and deletes its empty branch. The issue is retired with prepare_linear_issue_retirement.",
        parameters: LinearTaskConversionSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const result = await convertLinearTask(parse(LinearTaskConversionValidator, params), {
                cwd: ctx.cwd,
                tools: mcpTools,
            })
            await recordResourceIds(path.join(project.resolveRootDir(ctx.cwd), result.directory), result.resourceIds)
            const { resourceIds: _ids, ...details } = result
            return { content: [{ type: "text" as const, text: JSON.stringify(details) }], details }
        },
    })

    tools.registerTool({
        name: "preflight_issue_conversion",
        label: "preflight_issue_conversion",
        description:
            "Before a queued standalone issue becomes an Epic, and before anything is created: check it isn't an Epic's Task, already an Epic, or started, and that it's in Backlog or Todo. Takes the issue's reads, as route_task does, and its native Status. Changes nothing.",
        parameters: IssueConversionPreflightSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const result = await preflightIssueConversion(
                ctx.cwd,
                parse(IssueConversionPreflightValidator, params),
                mcpTools,
            )
            return { content: [{ type: "text" as const, text: JSON.stringify(result) }], details: result }
        },
    })

    tools.registerTool({
        name: "convert_linear_issue_to_epic",
        label: "convert_linear_issue_to_epic",
        description:
            "Initialize an Epic from the Linear Project created from a queued standalone issue, as init_linear_epic does, and record the issue it replaced. Repeats the issue conversion checks. The issue is retired with prepare_linear_issue_retirement.",
        parameters: LinearIssueConversionSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const initialized = await convertLinearIssue(parse(LinearIssueConversionValidator, params), {
                cwd: ctx.cwd,
                tools: mcpTools,
            })
            await seedInitializedEntityResourceIds(initialized, ctx.cwd)
            return {
                content: [{ type: "text" as const, text: formatInitializedEntity(initialized) }],
                details: initialized,
            }
        },
    })

    tools.registerTool({
        name: "restore_epic",
        label: "restore_epic",
        description:
            "Recreate a missing local Epic from its tracker read and its single published plan: directory, metadata, brief, and epic.md. Never runs over an existing local Epic for the same tracker item, and creates no branch.",
        parameters: RestoreEpicSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const result = await restoreEpic(ctx.cwd, parse(RestoreEpicValidator, params), mcpTools)
            return {
                content: [{ type: "text" as const, text: `Restored ${result.directory}.` }],
                details: result,
            }
        },
    })

    tools.registerTool({
        name: "restore_epic_plan_source",
        label: "restore_epic_plan_source",
        description:
            "Return an existing local Epic's published plan as epic.md source, for comparing with the local copy. Writes nothing.",
        parameters: RestoreEpicPlanSourceSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const result = await restoreEpicPlanSource(ctx.cwd, parse(RestoreEpicPlanSourceValidator, params), mcpTools)
            return { content: [{ type: "text" as const, text: result.source }], details: result }
        },
    })
}

export function formatInitializedEntity(initialized: Pick<InitializedEntity, "directory" | "status">): string {
    const status = initialized.status
    const board =
        status.tracker.provider === "local"
            ? "This Task is local: skip board setup and every tracker step."
            : "Next: set up the board (Project membership, Status, Priority, Assignee, and Phase and labels when configured), then run the blocker check initialize_integration returns."
    switch (status.entity) {
        case "epic":
            return [
                `Initialized ${initialized.directory}.`,
                `Base: ${status.base}. An Epic has no branch until a plan with the umbrella relation is accepted.`,
                board,
            ].join("\n")
        case "task":
            return [
                `Initialized ${initialized.directory}.`,
                `Branch: ${status.branch.name} (created; switch to it with \`git switch ${status.branch.name}\`, never \`-c\`)`,
                `Start/target: ${status.branch.start}`,
                `${board} Switch to the branch before implementation. Do not push it automatically.`,
            ].join("\n")
    }
}
