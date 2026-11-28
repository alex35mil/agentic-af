import type { GitHubTracker } from "./config.js"
import { githubApi } from "./github-api.js"
import {
    type BlockerOptions,
    type BlockerProvider,
    configuredLifecycle,
    type ItemProgress,
    type RelatedItem,
    type WorkItem,
} from "./blockers.js"

interface IssueNode {
    id: string
    number: number
    title: string
    url: string
    state: "OPEN" | "CLOSED"
    stateReason: "COMPLETED" | "NOT_PLANNED" | "DUPLICATE" | "REOPENED" | null
    repository: { nameWithOwner: string }
    projectItems: {
        nodes: Array<{
            project: { number: number; owner: { login: string } }
            fieldValueByName: { name?: string } | null
        }>
    }
}

interface Connection {
    nodes: IssueNode[]
    pageInfo: { hasNextPage: boolean; endCursor: string | null }
}

const ISSUE_FIELDS = `
    id number title url state stateReason
    repository { nameWithOwner }
    projectItems(first: 50) {
        nodes {
            project { number owner { ... on User { login } ... on Organization { login } } }
            fieldValueByName(name: $statusField) { ... on ProjectV2ItemFieldSingleSelectValue { name } }
        }
    }
`

/**
 * Blocked-by relations as GitHub issue dependencies, through GitHub's GraphQL API with the registered GitHub server's
 * token: the official MCP server has no dependency methods. One query returns each relation with the related issue's
 * Project Status, which the REST dependency endpoints can't.
 */
export function githubBlockers(cwd: string, tracker: GitHubTracker, options: BlockerOptions): BlockerProvider {
    const { graphql } = githubApi(cwd, tracker.mcpServer, options)
    const repository = `${tracker.repository.owner}/${tracker.repository.repo}`
    const issueNumber = (item: WorkItem) => {
        if (item.provider !== "github") throw new Error("a GitHub tracker addresses only GitHub issues")
        return item.issueNumber
    }

    const progress = (node: IssueNode): ItemProgress => {
        const board = node.projectItems.nodes.find(
            (entry) =>
                entry.project.number === tracker.project.number &&
                entry.project.owner.login.toLowerCase() === tracker.project.owner.toLowerCase(),
        )
        const status = board?.fieldValueByName?.name ?? null
        const lifecycle = status === null ? undefined : configuredLifecycle(tracker.fields.status.values, status)
        if (lifecycle) return { kind: "board", lifecycle }
        if (node.state === "OPEN") return { kind: "native", status, resolution: "open" }
        switch (node.stateReason) {
            case "NOT_PLANNED":
            case "DUPLICATE":
                return { kind: "native", status, resolution: "canceled" }
            case "COMPLETED":
            case "REOPENED":
            case null:
                return { kind: "native", status, resolution: "completed" }
        }
    }
    const related = (node: IssueNode): RelatedItem => {
        const local = node.repository.nameWithOwner.toLowerCase() === repository.toLowerCase()
        return {
            item: local ? { issue: `#${node.number}` } : null,
            reference: local ? `#${node.number}` : `${node.repository.nameWithOwner}#${node.number}`,
            title: node.title,
            url: node.url,
            progress: progress(node),
        }
    }

    // Every issue on one side of the relation, paged to the end.
    const relation = async (item: WorkItem, side: "blockedBy" | "blocking"): Promise<IssueNode[]> => {
        const nodes: IssueNode[] = []
        let after: string | null = null
        do {
            const data: { repository: { issue: Record<typeof side, Connection> | null } } = await graphql(
                `query ($owner: String!, $repo: String!, $number: Int!, $after: String, $statusField: String!) {
                    repository(owner: $owner, name: $repo) {
                        issue(number: $number) {
                            ${side}(first: 50, after: $after) {
                                nodes { ${ISSUE_FIELDS} }
                                pageInfo { hasNextPage endCursor }
                            }
                        }
                    }
                }`,
                {
                    ...tracker.repository,
                    number: issueNumber(item),
                    after,
                    statusField: tracker.fields.status.field,
                },
            )
            const issue = data.repository.issue
            if (!issue) throw new Error(`issue #${issueNumber(item)} doesn't exist in ${repository}`)
            nodes.push(...issue[side].nodes)
            after = issue[side].pageInfo.hasNextPage ? issue[side].pageInfo.endCursor : null
        } while (after)
        return nodes
    }
    const nodeId = async (item: WorkItem): Promise<string> => {
        const data: { repository: { issue: { id: string } | null } } = await graphql(
            `
                query ($owner: String!, $repo: String!, $number: Int!) {
                    repository(owner: $owner, name: $repo) {
                        issue(number: $number) {
                            id
                        }
                    }
                }
            `,
            { ...tracker.repository, number: issueNumber(item) },
        )
        if (!data.repository.issue) throw new Error(`issue #${issueNumber(item)} doesn't exist in ${repository}`)
        return data.repository.issue.id
    }
    const blockedByIt = async (item: WorkItem, blocker: WorkItem) =>
        (await relation(item, "blockedBy")).some(
            (node) =>
                node.repository.nameWithOwner.toLowerCase() === repository.toLowerCase() &&
                node.number === issueNumber(blocker),
        )
    const write = async (mutation: "addBlockedBy" | "removeBlockedBy", item: WorkItem, blocker: WorkItem) => {
        const [issueId, blockingIssueId] = await Promise.all([nodeId(item), nodeId(blocker)])
        await graphql(
            `mutation ($issueId: ID!, $blockingIssueId: ID!) {
                ${mutation}(input: { issueId: $issueId, blockingIssueId: $blockingIssueId }) { issue { id } }
            }`,
            { issueId, blockingIssueId },
        )
    }

    return {
        blockers: async (item) => (await relation(item, "blockedBy")).map(related),
        blocked: async (item) => (await relation(item, "blocking")).map(related),
        async add(item, blocker) {
            if (await blockedByIt(item, blocker)) return "exists"
            await write("addBlockedBy", item, blocker)
            return "added"
        },
        async remove(item, blocker) {
            if (!(await blockedByIt(item, blocker))) return "absent"
            await write("removeBlockedBy", item, blocker)
            return "removed"
        },
    }
}
