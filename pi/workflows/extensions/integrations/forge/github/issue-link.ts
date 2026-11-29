import { type EntityStatus, prDelivery } from "../../../__lib/entity.js"
import { loadIntegrationRoles, type IntegrationRoles } from "../../config.js"
import { githubApi, type GitHubApiOptions } from "../../github-api.js"
import { sameRepository } from "../../policy.js"

/** The closing link between a recorded PR and its tracker issue, after a best-effort link. */
export type IssueLink =
    | { state: "linked"; issueNumber: number }
    | { state: "unconfirmed"; issueNumber: number }
    | { state: "not-applicable" }
    | { state: "failed"; reason: string }

interface LinkRead {
    repository: {
        issue: { id: string }
        pullRequest: {
            id: string
            closingIssuesReferences: { nodes: Array<{ number: number; repository: { nameWithOwner: string } }> }
        }
    }
}

/**
 * How a delivery's PR refers to its tracker issue, the one place that decides it:
 * - a whole Task's or an umbrella's PR closes its same-repository GitHub issue (`Closes #N`), and has no reference
 *   otherwise;
 * - a part's PR never closes the issue: it says `Part of #N` (`owner/repo#N` from another repository) or
 *   `Part of ENG-N`, which both trackers record as a link that doesn't close on merge.
 * A local Task, or a tracker that's off, has no issue to refer to.
 */
export type PullRequestIssueReference =
    | { kind: "closes"; issueNumber: number }
    | { kind: "partOf"; reference: string }
    | { kind: "none" }

export function pullRequestIssueReference(roles: IntegrationRoles, status: EntityStatus): PullRequestIssueReference {
    const tracker = status.tracker
    if (roles.forge.state !== "on" || roles.tracker.state !== "on") return { kind: "none" }
    const forgeRepository = roles.forge.config.repository
    const delivery = { kind: prDelivery(status) }
    switch (tracker.provider) {
        case "local":
            return { kind: "none" }
        case "github": {
            if (roles.tracker.config.provider !== "github") return { kind: "none" }
            const same = sameRepository(tracker.repository, forgeRepository)
            switch (delivery.kind) {
                case "whole":
                    return same ? { kind: "closes", issueNumber: tracker.external.issueNumber } : { kind: "none" }
                case "part":
                    return {
                        kind: "partOf",
                        reference: same
                            ? `#${tracker.external.issueNumber}`
                            : `${tracker.repository.owner}/${tracker.repository.repo}#${tracker.external.issueNumber}`,
                    }
            }
        }
        // A Linear Epic's Project has no PR wording; only an issue does.
        case "linear":
            if (roles.tracker.config.provider !== "linear") return { kind: "none" }
            switch (delivery.kind) {
                case "whole":
                    return { kind: "none" }
                case "part":
                    return tracker.resource === "issue"
                        ? { kind: "partOf", reference: tracker.external.identifier }
                        : { kind: "none" }
            }
    }
}

/** The entity's GitHub issue in the forge's repository that its PR closes, when it closes one. */
export function closingIssueNumber(roles: IntegrationRoles, status: EntityStatus): number | undefined {
    const reference = pullRequestIssueReference(roles, status)
    switch (reference.kind) {
        case "closes":
            return reference.issueNumber
        case "partOf":
        case "none":
            return undefined
    }
}

/**
 * A safety net under the PR body's `Closes #N`, which GitHub occasionally doesn't turn into a closing link. Links the
 * PR to the entity's same-repository GitHub issue with `addCloseIssueReferences` (the official MCP server has no tool
 * for it), then confirms the link from the PR's closing references. Idempotent, and never throws: recording the PR
 * must not depend on it.
 */
export async function linkPullRequestIssue(
    cwd: string,
    status: EntityStatus,
    pullRequestNumber: number,
    options: GitHubApiOptions,
): Promise<IssueLink> {
    try {
        const roles = loadIntegrationRoles(cwd)
        const issueNumber = closingIssueNumber(roles, status)
        if (issueNumber === undefined || roles.forge.state !== "on") return { state: "not-applicable" }
        const { repository, mcpServer } = roles.forge.config
        const { graphql } = githubApi(cwd, mcpServer, options)
        // A workflow PR closes one issue; 50 closing references is ample.
        const read = async () => {
            const { repository: found } = await graphql<LinkRead>(
                `
                    query ($owner: String!, $repo: String!, $issue: Int!, $pr: Int!) {
                        repository(owner: $owner, name: $repo) {
                            issue(number: $issue) {
                                id
                            }
                            pullRequest(number: $pr) {
                                id
                                closingIssuesReferences(first: 50) {
                                    nodes {
                                        number
                                        repository {
                                            nameWithOwner
                                        }
                                    }
                                }
                            }
                        }
                    }
                `,
                { ...repository, issue: issueNumber, pr: pullRequestNumber },
            )
            const name = `${repository.owner}/${repository.repo}`.toLowerCase()
            return {
                issueId: found.issue.id,
                pullRequestId: found.pullRequest.id,
                linked: found.pullRequest.closingIssuesReferences.nodes.some(
                    (node) => node.number === issueNumber && node.repository.nameWithOwner.toLowerCase() === name,
                ),
            }
        }

        const before = await read()
        if (before.linked) return { state: "linked", issueNumber }
        // A failed request may still have applied; the read-back decides.
        await graphql(
            `
                mutation ($issue: ID!, $pr: ID!) {
                    addCloseIssueReferences(input: { issueId: $issue, pullRequestIds: [$pr] }) {
                        clientMutationId
                    }
                }
            `,
            { issue: before.issueId, pr: before.pullRequestId },
        ).catch(() => undefined)
        return (await read()).linked ? { state: "linked", issueNumber } : { state: "unconfirmed", issueNumber }
    } catch (error) {
        return { state: "failed", reason: error instanceof Error ? error.message : String(error) }
    }
}
