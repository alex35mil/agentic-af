import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"

import { resolveSettings, section, type ResolvedWorkflows } from "../../../extensions/__lib/settings.js"
import { loadProjectPolicies, PROJECT_POLICY_PRECEDENCE } from "../__lib/project-config.js"

export const WORKFLOW_CONTEXT_SECTION = "workflows"
export const PROJECT_POLICIES_SECTION = "project_policies"

export const WORKFLOW_CONTEXT =
    "This repository uses workflows. Every repository change happens inside a workflow entity: a Task (`/task`), standalone or planned in an Epic. Before implementing anything, start or resume one, and follow its lifecycle through planning, review, delivery, and shipping. Never edit, commit, or ship repository changes outside it unless the user explicitly approves. Questions, design discussion, and standalone tools such as `review` need no entity. A first prompt of only a tracker reference and a title (`#12 Fix login`, `ENG-12 Fix login`) asks to start work on that item: read it and start the workflow it fits (`/task`, `/epic`, or `/pr` for a pull request), and ask the user when you can't tell."

type Sections = Record<string, string>

/** Whether the workspace uses workflows (`[workflows] enabled`), or why that can't be told. */
type WorkflowsSwitch = { kind: "on" } | { kind: "off" } | { kind: "unreadable"; error: string }

function workflowsSwitch(cwd: string): WorkflowsSwitch {
    let workflows: ResolvedWorkflows
    try {
        workflows = section(resolveSettings(cwd).workflows)
    } catch (error) {
        return { kind: "unreadable", error: error instanceof Error ? error.message : String(error) }
    }
    switch (workflows.state) {
        case "on":
            return { kind: "on" }
        case "off":
            return { kind: "off" }
    }
}

// piton's daemon loads the workflows only in a workspace that uses them, and every agent run there gets the workflow
// rule and the Project Policies in its system prompt. pi puts repository context files such as AGENTS.md there too;
// policies read only as tool output would lose to them. Checked per run, so turning the switch off or changing the
// policies takes effect on the next run (the workflows' tools stay until the session restarts). When either can't be
// read, its section stays, with the reason, so a broken file never silently drops it.
export function registerWorkflowContext(pi: ExtensionAPI): void {
    pi.on("before_agent_start", async (event, ctx) => {
        const sections: Sections = event.systemPromptOptions.sections
        const workflows = workflowsSwitch(ctx.cwd)
        switch (workflows.kind) {
            case "on":
                sections[WORKFLOW_CONTEXT_SECTION] = WORKFLOW_CONTEXT
                setProjectPolicies(sections, ctx.cwd)
                break
            case "unreadable":
                sections[WORKFLOW_CONTEXT_SECTION] =
                    `${WORKFLOW_CONTEXT}\n\npiton's workflows setting can't be read; tell the user before starting work: ${workflows.error}`
                setProjectPolicies(sections, ctx.cwd)
                break
            case "off":
                delete sections[WORKFLOW_CONTEXT_SECTION]
                delete sections[PROJECT_POLICIES_SECTION]
                break
        }
    })
}

function setProjectPolicies(sections: Sections, cwd: string): void {
    const policies = loadProjectPolicies(cwd)
    switch (policies.kind) {
        case "present":
            sections[PROJECT_POLICIES_SECTION] = `${PROJECT_POLICY_PRECEDENCE}\n\n${policies.text.trim()}`
            break
        case "unreadable":
            sections[PROJECT_POLICIES_SECTION] =
                `${PROJECT_POLICY_PRECEDENCE}\n\nProject Policies can't be read; tell the user before starting work: ${policies.error}`
            break
        case "absent":
            delete sections[PROJECT_POLICIES_SECTION]
            break
    }
}
