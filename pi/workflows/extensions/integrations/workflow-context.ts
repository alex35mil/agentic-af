import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"

import { type Contribution, contributeToPitonContext } from "../../../extensions/__lib/piton-context.js"
import { resolveSettings, section, type ResolvedWorkflows } from "../../../extensions/__lib/settings.js"
import { loadProjectPolicies, PROJECT_POLICY_PRECEDENCE } from "../__lib/project-config.js"

export const WORKFLOW_CONTEXT =
    "This repository uses workflows. Every repository change happens inside a workflow entity: a Task (`/task`), standalone or planned in an Epic. Before implementing anything, start or resume one, and follow its lifecycle through planning, review, delivery, and shipping. Never edit, commit, or ship repository changes outside it unless the user explicitly approves. Questions, design discussion, and standalone tools such as `review` need no entity. A first prompt of only a tracker reference and a title (`#12 Fix login`, `ENG-12 Fix login`) asks to start work on that item: read it and start the workflow it fits (`/task`, `/epic`, or `/pr` for a pull request), and ask the user when you can't tell."

/** Where the workflows' parts render in the Piton section: the rule, then the policies that adapt it. */
const WORKFLOWS_ORDER = 300
const POLICIES_ORDER = 310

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
// rule and the Project Policies in Piton's system-prompt section (`extensions/piton-context`). pi puts repository
// context files such as AGENTS.md in the system prompt too; policies read only as tool output would lose to them.
// Checked per run, so turning the switch off or changing the policies takes effect on the next run (the workflows'
// tools stay until the session restarts). When either can't be read, its part stays, with the reason, so a broken
// file never silently drops it.
export function registerWorkflowContext(pi: ExtensionAPI): void {
    contributeToPitonContext(pi, ({ cwd }) => workflowContribution(workflowsSwitch(cwd)))
    contributeToPitonContext(pi, ({ cwd }) => {
        switch (workflowsSwitch(cwd).kind) {
            case "on":
            case "unreadable":
                return policiesContribution(cwd)
            case "off":
                return undefined
        }
    })
}

function workflowContribution(workflows: WorkflowsSwitch): Contribution | undefined {
    const part = (text: string): Contribution => ({
        id: "workflows",
        order: WORKFLOWS_ORDER,
        title: "Workflows",
        content: { kind: "note", text },
    })
    switch (workflows.kind) {
        case "on":
            return part(WORKFLOW_CONTEXT)
        case "unreadable":
            return part(
                `${WORKFLOW_CONTEXT}\n\npiton's workflows setting can't be read; tell the user before starting work: ${workflows.error}`,
            )
        case "off":
            return undefined
    }
}

function policiesContribution(cwd: string): Contribution | undefined {
    const part = (text: string): Contribution => ({
        id: "project-policies",
        order: POLICIES_ORDER,
        title: "Project Policies",
        content: { kind: "userContent", text: `${PROJECT_POLICY_PRECEDENCE}\n\n${text}` },
    })
    const policies = loadProjectPolicies(cwd)
    switch (policies.kind) {
        case "present":
            return part(policies.text.trim())
        case "unreadable":
            return part(`Project Policies can't be read; tell the user before starting work: ${policies.error}`)
        case "absent":
            return undefined
    }
}
