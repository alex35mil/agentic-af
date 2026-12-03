import * as fs from "node:fs"
import * as path from "node:path"

import { withFileMutationQueue, type ExtensionAPI } from "@earendil-works/pi-coding-agent"
import { type Static, Type } from "typebox"
import { compile, parse } from "../../../extensions/__lib/schema.js"
import { workflowTools } from "../__lib/tools.js"

import { MCP_TOOL_CATALOG_EVENT, type McpToolCatalog } from "../../../extensions/__lib/mcp.js"
import {
    PITON_DIR,
    projectConfigPath,
    repositoryConfigFile,
    resolveSettings,
    settingsErrors,
} from "../../../extensions/__lib/settings.js"
import { EPIC_ROOT, TASK_ROOT } from "../__lib/domain.js"
import * as Git from "../../../extensions/__lib/git.js"
import {
    globalConfigPaths,
    LOCAL_SETTINGS_EXCLUDE,
    prepareArtifactPersistence,
    PROJECT_LOCAL_IGNORE,
} from "../__lib/project-config.js"
import { inspectProjectMcp } from "../integrations/mcp.js"
import { setupRoot } from "./root.js"
import {
    inspectLinearWorkspace,
    LinearWorkspaceInspectionToolSchema,
} from "../integrations/tracker/linear/workspace.js"
import {
    GitHubProjectSetupToolSchema,
    GitHubProjectSetupToolValidator,
    runGitHubProjectSetup,
} from "./github-project.js"
import {
    ApplyLabelSetupSchema,
    InspectLabelSetupSchema,
    parseLabelSetupInput,
    PreviewLabelSetupSchema,
    runLabelSetup,
} from "./label-setup.js"
import {
    ApplyLinearStatusSetupSchema,
    applyLinearStatusSetup,
    PreviewLinearStatusSetupSchema,
    previewLinearStatusSetup,
} from "./linear-statuses.js"
import { configureProjectMcp, ProjectMcpConfigurationSchema } from "./mcp.js"
import { configureProject, ProjectConfigurationSchema } from "./configuration.js"
import { INCOMING_PR_WORKFLOW_PATH, IncomingPrIntakeSchema, renderIncomingPrIntake } from "./incoming-pr-intake.js"
import {
    configureProjectPermissions,
    inspectProjectPermissions,
    PermissionInspectionSchema,
    ProjectPermissionConfigurationSchema,
    ProjectPermissionConfigurationValidator,
} from "./permissions.js"

const EmptySchema = Type.Object({}, { additionalProperties: false })
const EmptyValidator = compile(EmptySchema)

export default function (pi: ExtensionAPI): void {
    const tools = workflowTools(pi, "setup")
    let mcpCatalog: McpToolCatalog = new Map()
    const disposeCatalog = pi.events.on(MCP_TOOL_CATALOG_EVENT, (data) => {
        mcpCatalog = data instanceof Map ? new Map(data as McpToolCatalog) : new Map()
    })
    pi.on("session_shutdown", () => {
        disposeCatalog()
        mcpCatalog = new Map()
    })

    pi.registerCommand("project-setup", {
        description: "Interactively configure project workflows for this repository",
        handler: async (args, ctx) => {
            pi.sendUserMessage(
                projectSetupKickoffPrompt(args.trim(), inspectProjectSetup(ctx.cwd, ctx.isProjectTrusted())),
            )
        },
    })

    tools.registerTool({
        name: "inspect_project_setup",
        label: "inspect_project_setup",
        description:
            "Read credential-safe GitHub repository identity, project setup files, Git safety facts, tracker bindings, and credential-redacted MCP registrations without modifying files or requiring valid workflow configuration.",
        parameters: EmptySchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            parse(EmptyValidator, params)
            const snapshot = inspectProjectSetup(ctx.cwd, ctx.isProjectTrusted())
            return {
                content: [{ type: "text" as const, text: JSON.stringify(snapshot, null, 2) }],
                details: snapshot,
            }
        },
    })

    tools.registerTool({
        name: "prepare_artifacts",
        label: "prepare_artifacts",
        description:
            "Validate that .piton/.local/ is ignored and untracked, and prepare the local settings exclusion, without changing the Git index.",
        parameters: EmptySchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            parse(EmptyValidator, params)
            const prepared = prepareArtifactPersistence(ctx.cwd)
            return {
                content: [
                    {
                        type: "text" as const,
                        text: "Workflow artifact persistence is ready.",
                    },
                ],
                details: prepared,
            }
        },
    })

    tools.registerTool({
        name: "configure_mcp",
        label: "configure_mcp",
        description:
            "Add approved official Linear/GitHub MCP registrations to committed or local project settings without storing credentials or changing the Git index.",
        parameters: ProjectMcpConfigurationSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            if (!ctx.isProjectTrusted())
                throw new Error("Trust this project before configuring project MCP registrations")
            const configured = await configureProjectMcp(ctx.cwd, params)
            return {
                content: [
                    {
                        type: "text" as const,
                        text:
                            configured.files.length > 0
                                ? `Configured MCP servers in ${configured.files.join(", ")}. Restart Pi to load them.`
                                : "The requested MCP servers are already configured.",
                    },
                ],
                details: configured,
            }
        },
    })

    tools.registerTool({
        name: "configure_project",
        label: "configure_project",
        description:
            "Write the approved branch format, tracker, and forge to .piton/config.toml, and a username to .piton/config.local.toml (kept outside Git). Pass the tracker and forge objects exactly as the setup tools returned them. Keeps the files' other settings, comments, and layout.",
        parameters: ProjectConfigurationSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const configured = await configureProject(ctx.cwd, params)
            return {
                content: [{ type: "text" as const, text: JSON.stringify(configured, null, 2) }],
                details: configured,
            }
        },
    })

    tools.registerTool({
        name: "inspect_permissions",
        label: "inspect_permissions",
        description:
            "Inspect candidate MCP allow rules against persistent global/project/local permissions and live MCP annotations. Report coverage, unavailable tools, and ask/deny conflicts without changing settings or calling providers.",
        parameters: PermissionInspectionSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const inspected = inspectProjectPermissions(ctx.cwd, params, mcpCatalog)
            return {
                content: [{ type: "text" as const, text: JSON.stringify(inspected, null, 2) }],
                details: inspected,
            }
        },
    })

    tools.registerTool({
        name: "configure_permissions",
        label: "configure_permissions",
        description:
            "Merge approved MCP allow and ask rules into project or local permission settings. Skip covered or blocked allows, preserve ask/deny and unrelated settings, and keep local settings outside Git.",
        parameters: ProjectPermissionConfigurationSchema,
        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const parsed = parse(ProjectPermissionConfigurationValidator, params)
            const file = projectConfigPath(resolveSettings(ctx.cwd), parsed.target === "local" ? "local" : "shared")
            const configured = await withFileMutationQueue(file, async () =>
                configureProjectPermissions(ctx.cwd, parsed, mcpCatalog),
            )
            return {
                content: [{ type: "text" as const, text: JSON.stringify(configured, null, 2) }],
                details: configured,
            }
        },
    })

    tools.registerTool({
        name: "inspect_linear_workspace",
        label: "inspect_linear_workspace",
        description:
            "Read Linear workspace identity, viewer Full Name/Username, teams, issue statuses, and Project statuses through the public GraphQL API without exposing credentials or performing mutations. Returns the status defaults and, per team, a proposed status mapping for the user to confirm.",
        parameters: LinearWorkspaceInspectionToolSchema,
        async execute(_toolCallId, params, signal) {
            const result = await inspectLinearWorkspace(params, { signal })
            return {
                content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }],
                details: result,
            }
        },
    })

    tools.registerTool({
        name: "preview_linear_status_setup",
        label: "preview_linear_status_setup",
        description:
            "Plan the Linear issue statuses (in the team) and workspace Project statuses to create so each lifecycle key maps to one status. Validates existing choices, computes positions, warns when the viewer isn't a workspace admin, and returns a planHash; changes nothing.",
        parameters: PreviewLinearStatusSetupSchema,
        async execute(_toolCallId, params, signal) {
            const result = await previewLinearStatusSetup(params, { signal })
            return {
                content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }],
                details: result,
            }
        },
    })

    tools.registerTool({
        name: "apply_linear_status_setup",
        label: "apply_linear_status_setup",
        description:
            "Create the approved Linear statuses by exact planHash: Project statuses first, then issue statuses. Never renames, reorders, archives, or deletes existing statuses. Confirms a failed create by reading again, verifies every mapping, and returns the statuses configuration to save.",
        parameters: ApplyLinearStatusSetupSchema,
        async execute(_toolCallId, params, signal) {
            const result = await applyLinearStatusSetup(params, { signal })
            return {
                content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }],
                details: result,
            }
        },
    })

    tools.registerTool({
        name: "render_incoming_pr_intake",
        label: "render_incoming_pr_intake",
        description:
            "Render an opt-in fork-only Project membership workflow from approved GitHub forge/tracker configuration and an Actions secret name. Returns an exact local file candidate and activation prerequisites; no writes, credentials, provider calls or deployment. Uses native Backlog defaults and never changes existing item Status.",
        parameters: IncomingPrIntakeSchema,
        async execute(_toolCallId, params) {
            const result = renderIncomingPrIntake(params)
            return {
                content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }],
                details: result,
            }
        },
    })

    const labelOperations = [
        [
            "inspect_label_setup",
            "inspect",
            InspectLabelSetupSchema,
            "Read the tracker's label catalog (GitHub repository labels, or Linear issue and Project labels with groups), each label's usage, and the managed set setup last applied. Changes nothing.",
        ],
        [
            "preview_label_setup",
            "preview",
            PreviewLabelSetupSchema,
            "Plan label catalog changes for the desired labels: creates, updates, renames, restores, and removals (delete when unused, retire when used), plus every decision the user must answer. Returns a planHash; changes nothing.",
        ],
        [
            "apply_label_setup",
            "apply",
            ApplyLabelSetupSchema,
            "Apply an approved label setup preview by its exact planHash, verify the catalog afterwards, and return the configuration to save. Refuses a changed plan or unanswered decisions.",
        ],
    ] as const
    for (const [name, operation, parameters, description] of labelOperations) {
        tools.registerTool({
            name,
            label: name,
            description,
            parameters,
            // Runs before Pi validates the loose union parameters, so errors name only the target provider's schema.
            prepareArguments(args) {
                parseLabelSetupInput(operation, args)
                return args as Static<typeof parameters>
            },
            async execute(_toolCallId, params, signal, _onUpdate, ctx) {
                const input = parseLabelSetupInput(operation, params)
                const result = await runLabelSetup(input, { cwd: ctx.cwd, signal })
                return {
                    content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }],
                    details: result,
                }
            },
        })
    }

    const [repository, inspect, project, preview, apply] = GitHubProjectSetupToolSchema.anyOf
    const operations = [
        ["inspect_github_repository_setup", "inspectRepository", repository],
        ["inspect_github_project_setup", "inspect", inspect],
        ["inspect_github_project", "inspectProject", project],
        ["preview_github_project_setup", "preview", preview],
        ["apply_github_project_setup", "apply", apply],
    ] as const
    for (const [name, operation, schema] of operations) {
        const parameters = Type.Omit(schema, ["operation"])
        const validator = compile(parameters)
        tools.registerTool({
            name,
            label: name,
            description:
                "Inspect Projects and views, preview or apply explicitly approved fields, repository association, and view presentation through GitHub's documented APIs. Return guided UI steps for unsupported settings; never claim manual completion or expose credentials.",
            parameters,
            async execute(_toolCallId, params, signal) {
                const input = parse(GitHubProjectSetupToolValidator, {
                    ...parse(validator, params),
                    operation,
                })
                const result = await runGitHubProjectSetup(input, { signal })
                return {
                    content: [{ type: "text" as const, text: JSON.stringify(result, null, 2) }],
                    details: result,
                }
            },
        })
    }
}

const PROJECT_SETUP_FILES = [
    repositoryConfigFile("shared"),
    repositoryConfigFile("local"),
    `${PITON_DIR}/policies.md`,
    ".gitignore",
    INCOMING_PR_WORKFLOW_PATH,
] as const

export function inspectProjectSetup(cwd: string, projectTrusted: boolean) {
    const root = setupRoot(cwd)
    const excludePath = path.resolve(root, Git.run(root, ["rev-parse", "--git-path", "info/exclude"]))
    const configuration = inspectConfiguration(cwd)
    return {
        repositoryRoot: root,
        repositoryIdentity: inspectRepositoryIdentity(root),
        files: PROJECT_SETUP_FILES.map((file) => snapshotFile(root, file)),
        // Where parent folders' and the global tier's configuration comes from, or why it can't be read.
        configuration,
        // Where a global username can come from (`[branches] username` in the global config.toml or config.local.toml).
        globalConfig: Object.fromEntries(
            Object.entries(globalConfigPaths(cwd)).map(([name, file]) => [name, snapshotAbsoluteFile(root, file)]),
        ),
        localExclude: snapshotAbsoluteFile(root, excludePath),
        localSettingsExclusion: LOCAL_SETTINGS_EXCLUDE,
        mcp: inspectProjectMcp(cwd, projectTrusted),
        boundEntityTrackers: inspectBoundEntityTrackers(root),
        projectLocalIgnore: inspectProjectLocalIgnore(root),
        projectPathsInGit: splitLines(Git.run(root, ["ls-files", "--cached", "--", PITON_DIR])),
        stagedProjectPaths: splitLines(Git.run(root, ["diff", "--cached", "--name-only", "--", PITON_DIR])),
    }
}

function inspectConfiguration(cwd: string) {
    try {
        const settings = resolveSettings(cwd)
        const errors = settingsErrors(settings)
        return { global: settings.global, files: settings.files, ...(errors.length > 0 ? { errors } : {}) }
    } catch (error) {
        return { error: error instanceof Error ? error.message : String(error) }
    }
}

export function projectSetupKickoffPrompt(request: string, context: ReturnType<typeof inspectProjectSetup>): string {
    return [
        "Project workflow setup:",
        ...(request ? ["", request] : []),
        "",
        "Read-only setup context:",
        JSON.stringify(context, null, 2),
        "",
        "Use the project-setup skill. Use this snapshot instead of running Git or shell discovery. Ask only the required configuration questions; do not initialize work. Mutate providers only through exact approved previews: GitHub Project provisioning, Linear status setup, and label setup.",
    ].join("\n")
}

function inspectRepositoryIdentity(root: string) {
    const candidates = new Map<string, { owner: string; repo: string; remotes: string[] }>()
    for (const remote of splitLines(Git.run(root, ["remote"]))) {
        // Never expose remote URLs or Git diagnostics: both can contain credentials.
        for (const url of splitLines(Git.tryRun(root, ["remote", "get-url", "--all", remote]))) {
            const identity = githubRemoteIdentity(url)
            if (!identity) continue
            const key = `${identity.owner}/${identity.repo}`.toLowerCase()
            const candidate = candidates.get(key)
            if (candidate) {
                if (!candidate.remotes.includes(remote)) candidate.remotes.push(remote)
            } else candidates.set(key, { ...identity, remotes: [remote] })
        }
    }
    return { githubCandidates: [...candidates.values()] }
}

function githubRemoteIdentity(value: string): { owner: string; repo: string } | undefined {
    let pathname: string
    const scp = /^(?:[^@/\s]+@)?github\.com:([^?#]+)(?:[?#].*)?$/i.exec(value)
    if (scp) pathname = scp[1]
    else {
        try {
            const url = new URL(value)
            if (url.hostname !== "github.com" || !["https:", "ssh:"].includes(url.protocol)) return
            pathname = url.pathname.replace(/^\//, "")
        } catch {
            return
        }
    }
    const match = /^([A-Za-z0-9-]+)\/([A-Za-z0-9_.-]+?)\/?$/.exec(pathname)
    if (!match) return
    const repo = match[2].replace(/\.git$/, "")
    if (!repo || repo === "." || repo === "..") return
    return { owner: match[1], repo }
}

function snapshotFile(root: string, file: string) {
    const absolute = path.join(root, file)
    return { path: file, ...fileContent(absolute) }
}

function snapshotAbsoluteFile(root: string, absolute: string) {
    const relative = path.relative(root, absolute)
    const displayPath = relative && !relative.startsWith("..") ? relative : absolute
    return { path: displayPath, ...fileContent(absolute) }
}

function fileContent(file: string): { exists: false } | { exists: true; content: string } {
    return fs.existsSync(file) ? { exists: true, content: fs.readFileSync(file, "utf-8") } : { exists: false }
}

// What setup must do to .gitignore: nothing, or append the rule.
function inspectProjectLocalIgnore(root: string) {
    const file = path.join(root, ".gitignore")
    const lines = fs.existsSync(file) ? fs.readFileSync(file, "utf-8").split(/\r?\n/) : []
    if (lines.includes(PROJECT_LOCAL_IGNORE)) return { state: "present" as const, rule: PROJECT_LOCAL_IGNORE }
    return { state: "append" as const, rule: PROJECT_LOCAL_IGNORE }
}

function splitLines(value: string): string[] {
    return value ? value.split(/\r?\n/).filter(Boolean) : []
}

// Lists entities whose tracker record is bound to a provider object, so setup never
// replaces a tracker that existing work is linked to.
function inspectBoundEntityTrackers(root: string) {
    const results: Array<{ path: string; entity: string; provider: string; reference: string }> = []
    const visit = (directory: string): void => {
        if (!fs.existsSync(directory)) return
        for (const entry of fs.readdirSync(directory, { withFileTypes: true })) {
            const absolute = path.join(directory, entry.name)
            if (entry.isDirectory()) {
                // Review rounds and scratch hold copies and probes, never entity metadata.
                if (entry.name !== "reviews" && entry.name !== "scratch") visit(absolute)
                continue
            }
            if (entry.name !== "metadata.json") continue
            const entity = path.basename(directory)
            try {
                const metadata = JSON.parse(fs.readFileSync(absolute, "utf-8")) as Record<string, unknown>
                const tracker = metadata.tracker as Record<string, unknown> | undefined
                const external = tracker?.external as Record<string, unknown> | undefined
                if (!tracker || typeof tracker.provider !== "string" || !external) continue
                const reference =
                    typeof external.issueNumber === "number"
                        ? `#${external.issueNumber}`
                        : typeof external.identifier === "string"
                          ? external.identifier
                          : typeof external.projectId === "string"
                            ? `project ${external.projectId}`
                            : "unknown"
                results.push({ path: path.relative(root, absolute), entity, provider: tracker.provider, reference })
            } catch {
                results.push({ path: path.relative(root, absolute), entity, provider: "unknown", reference: "invalid" })
            }
        }
    }
    visit(path.join(root, EPIC_ROOT))
    visit(path.join(root, TASK_ROOT))
    return results.sort((left, right) => left.path.localeCompare(right.path))
}
