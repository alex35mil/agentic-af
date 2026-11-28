import type { LinearTracker } from "./config.js"
import { registeredCredentialEnvironment } from "./mcp.js"
import { linearClientFor } from "./tracker/linear.js"
import {
    type BlockerOptions,
    type BlockerProvider,
    BlockerRelationError,
    configuredLifecycle,
    type ItemProgress,
    type RelatedItem,
    type WorkItem,
} from "./blockers.js"

interface LinearIssueNode {
    id: string
    identifier: string
    title: string
    url: string
    state: { name: string; type: string }
}
interface IssueRelationNode {
    id: string
    type: string
    issue: LinearIssueNode
    relatedIssue: LinearIssueNode
}
interface LinearProjectNode {
    id: string
    name: string
    url: string
    status: { name: string; type: string }
}
interface ProjectRelationNode {
    id: string
    type: string
    anchorType: string
    relatedAnchorType: string
    project: LinearProjectNode
    relatedProject: LinearProjectNode
}
interface Page<T> {
    nodes: T[]
    pageInfo: { hasNextPage: boolean; endCursor: string | null }
}

const ISSUE = "id identifier title url state { name type }"
const PROJECT = "id name url status { name type }"
const ISSUE_RELATION = `id type issue { ${ISSUE} } relatedIssue { ${ISSUE} }`
const PROJECT_RELATION = `id type anchorType relatedAnchorType project { ${PROJECT} } relatedProject { ${PROJECT} }`

/** A Project dependency, oriented: the Project whose `end` comes first blocks the one whose `start` waits. */
function projectEdge(relation: ProjectRelationNode): { blocker: LinearProjectNode; blocked: LinearProjectNode } | null {
    if (relation.type !== "dependency") return null
    if (relation.anchorType === "end" && relation.relatedAnchorType === "start")
        return { blocker: relation.project, blocked: relation.relatedProject }
    if (relation.anchorType === "start" && relation.relatedAnchorType === "end")
        return { blocker: relation.relatedProject, blocked: relation.project }
    // Start-to-start, end-to-end, and milestone anchors schedule; they don't block.
    return null
}

/**
 * Blocked-by relations as Linear `blocks` issue relations and Project `dependency` relations, through Linear's GraphQL
 * API with the registered Linear server's credential: the official MCP server can't write them. Linear relates issues
 * to issues and Projects to Projects only.
 */
export function linearBlockers(cwd: string, tracker: LinearTracker, options: BlockerOptions): BlockerProvider {
    const credential = registeredCredentialEnvironment(cwd, tracker.mcpServer, "linear", options.projectTrusted)
    const client = linearClientFor(credential, options)

    const progress = (
        values: LinearTracker["statuses"]["issues"],
        state: { name: string; type: string },
    ): ItemProgress => {
        const lifecycle = configuredLifecycle(values, state.name)
        if (lifecycle) return { kind: "board", lifecycle }
        switch (state.type) {
            case "completed":
                return { kind: "native", status: state.name, resolution: "completed" }
            case "canceled":
                return { kind: "native", status: state.name, resolution: "canceled" }
            default:
                // backlog, unstarted, started, triage, planned, paused, and any type Linear adds later.
                return { kind: "native", status: state.name, resolution: "open" }
        }
    }
    const relatedIssue = (node: LinearIssueNode): RelatedItem => ({
        item: { issue: node.identifier },
        reference: node.identifier,
        title: node.title,
        url: node.url,
        progress: progress(tracker.statuses.issues, node.state),
    })
    const relatedProject = (node: LinearProjectNode): RelatedItem => ({
        item: { project: node.id },
        reference: node.name,
        title: node.name,
        url: node.url,
        progress: progress(tracker.statuses.projects, node.status),
    })

    // Every relation in one connection of one object, paged to the end.
    const pages = async <T>(
        root: "issue" | "project",
        id: string,
        connection: "relations" | "inverseRelations",
        fields: string,
    ): Promise<T[]> => {
        const nodes: T[] = []
        let after: string | null = null
        do {
            const data = await client.graphql(
                `query ($id: String!, $after: String) {
                    ${root}(id: $id) { ${connection}(first: 100, after: $after) { nodes { ${fields} } pageInfo { hasNextPage endCursor } } }
                }`,
                { id, after },
            )
            const page = (data[root] as Record<string, Page<T>> | null)?.[connection]
            if (!page) throw new Error(`Linear ${root} ${id} doesn't exist or has no ${connection}`)
            nodes.push(...page.nodes)
            after = page.pageInfo.hasNextPage ? page.pageInfo.endCursor : null
        } while (after)
        return nodes
    }
    const issueRelations = async (identifier: string) => [
        ...(await pages<IssueRelationNode>("issue", identifier, "relations", ISSUE_RELATION)),
        ...(await pages<IssueRelationNode>("issue", identifier, "inverseRelations", ISSUE_RELATION)),
    ]
    const projectEdges = async (projectId: string) =>
        [
            ...(await pages<ProjectRelationNode>("project", projectId, "relations", PROJECT_RELATION)),
            ...(await pages<ProjectRelationNode>("project", projectId, "inverseRelations", PROJECT_RELATION)),
        ].flatMap((relation) => {
            const edge = projectEdge(relation)
            return edge ? [{ id: relation.id, ...edge }] : []
        })

    const linear = (item: WorkItem) => {
        if (item.provider !== "linear") throw new Error("a Linear tracker addresses only Linear issues and Projects")
        return item
    }
    // The issue relations between two issues, either direction.
    const between = async (item: string, blocker: string) =>
        (await issueRelations(item)).filter(
            (relation) =>
                (relation.issue.identifier === blocker && relation.relatedIssue.identifier === item) ||
                (relation.issue.identifier === item && relation.relatedIssue.identifier === blocker),
        )
    const blocking = (relation: IssueRelationNode, item: string, blocker: string) =>
        relation.type === "blocks" && relation.issue.identifier === blocker && relation.relatedIssue.identifier === item

    return {
        async blockers(raw) {
            const item = linear(raw)
            switch (item.kind) {
                case "issue":
                    return (await issueRelations(item.identifier))
                        .filter(
                            (relation) =>
                                relation.type === "blocks" && relation.relatedIssue.identifier === item.identifier,
                        )
                        .map((relation) => relatedIssue(relation.issue))
                case "project":
                    return (await projectEdges(item.projectId))
                        .filter((edge) => edge.blocked.id === item.projectId)
                        .map((edge) => relatedProject(edge.blocker))
            }
        },
        async blocked(raw) {
            const item = linear(raw)
            switch (item.kind) {
                case "issue":
                    return (await issueRelations(item.identifier))
                        .filter(
                            (relation) => relation.type === "blocks" && relation.issue.identifier === item.identifier,
                        )
                        .map((relation) => relatedIssue(relation.relatedIssue))
                case "project":
                    return (await projectEdges(item.projectId))
                        .filter((edge) => edge.blocker.id === item.projectId)
                        .map((edge) => relatedProject(edge.blocked))
            }
        },
        async add(rawItem, rawBlocker) {
            const [item, blocker] = [linear(rawItem), linear(rawBlocker)]
            if (item.kind === "issue" && blocker.kind === "issue") {
                const existing = await between(item.identifier, blocker.identifier)
                if (existing.some((relation) => blocking(relation, item.identifier, blocker.identifier)))
                    return "exists"
                // Linear replaces any other relation between the pair; only `related` may become `blocks`.
                const conflict = existing.find((relation) => relation.type !== "related")
                if (conflict)
                    throw new BlockerRelationError(
                        "conflict",
                        `${blocker.identifier} and ${item.identifier} already have a ${conflict.type} relation${conflict.type === "blocks" ? ` the other way (${conflict.issue.identifier} blocks ${conflict.relatedIssue.identifier})` : ""}; creating one would replace it`,
                    )
                await client.graphql(
                    `mutation ($input: IssueRelationCreateInput!) { issueRelationCreate(input: $input) { success } }`,
                    { input: { issueId: blocker.identifier, relatedIssueId: item.identifier, type: "blocks" } },
                )
                return "added"
            }
            if (item.kind === "project" && blocker.kind === "project") {
                const edges = await projectEdges(item.projectId)
                if (edges.some((edge) => edge.blocker.id === blocker.projectId && edge.blocked.id === item.projectId))
                    return "exists"
                await client.graphql(
                    `mutation ($input: ProjectRelationCreateInput!) { projectRelationCreate(input: $input) { success } }`,
                    {
                        input: {
                            type: "dependency",
                            projectId: blocker.projectId,
                            anchorType: "end",
                            relatedProjectId: item.projectId,
                            relatedAnchorType: "start",
                        },
                    },
                )
                return "added"
            }
            throw new Error("unreachable: mixed Linear pairs are refused before the provider")
        },
        async remove(rawItem, rawBlocker) {
            const [item, blocker] = [linear(rawItem), linear(rawBlocker)]
            if (item.kind === "issue" && blocker.kind === "issue") {
                const relation = (await between(item.identifier, blocker.identifier)).find((candidate) =>
                    blocking(candidate, item.identifier, blocker.identifier),
                )
                if (!relation) return "absent"
                await client.graphql(`mutation ($id: String!) { issueRelationDelete(id: $id) { success } }`, {
                    id: relation.id,
                })
                return "removed"
            }
            if (item.kind === "project" && blocker.kind === "project") {
                const edge = (await projectEdges(item.projectId)).find(
                    (candidate) =>
                        candidate.blocker.id === blocker.projectId && candidate.blocked.id === item.projectId,
                )
                if (!edge) return "absent"
                await client.graphql(`mutation ($id: String!) { projectRelationDelete(id: $id) { success } }`, {
                    id: edge.id,
                })
                return "removed"
            }
            throw new Error("unreachable: mixed Linear pairs are refused before the provider")
        },
    }
}
