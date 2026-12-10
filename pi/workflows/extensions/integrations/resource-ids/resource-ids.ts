import * as path from "node:path"
import { isDeepStrictEqual } from "node:util"

import { type Static, type TSchema, Type } from "typebox"

import { compile } from "../../../../extensions/__lib/schema.js"
import { type Entity, readEntity, saveEntity } from "../../__lib/entity.js"
import { entityRelations } from "../../__lib/entity-record.js"

// Provider IDs an entity recorded from evidence, under exact scopes: a GitHub Project item and Linear IDs in the
// entity's workflow state, and a pull request as one of the entity's PRs. `__lib/entity-ids.ts` stores and reads them.

const OneLine = Type.String({ minLength: 1, pattern: "^[^\\r\\n]+$" })
const PositiveInteger = Type.Integer({ minimum: 1, maximum: Number.MAX_SAFE_INTEGER })
const Repository = Type.Object({ owner: OneLine, repo: OneLine }, { additionalProperties: false })
const Project = Type.Object(
    { owner: OneLine, ownerType: Type.Union([Type.Literal("user"), Type.Literal("org")]), number: PositiveInteger },
    { additionalProperties: false },
)
const commonScope = { entity: OneLine, mcpServer: OneLine }
const githubIssueScope = { ...commonScope, repository: Repository, issueNumber: PositiveInteger }

export const GitHubProjectItemResourceIdsScopeSchema = Type.Object(
    { ...githubIssueScope, kind: Type.Literal("github-project-item"), project: Project },
    { additionalProperties: false },
)
export const LinearProjectResourceIdsScopeSchema = Type.Object(
    { ...commonScope, kind: Type.Literal("linear-project"), team: OneLine, projectId: OneLine },
    { additionalProperties: false },
)
export const LinearIssueResourceIdsScopeSchema = Type.Object(
    {
        ...commonScope,
        kind: Type.Literal("linear-issue"),
        team: OneLine,
        issueId: OneLine,
        // What the issue hangs from: nothing (a standalone Task), its Epic's Project, or its parent Task's issue (a
        // subtask, by the parent's identifier; Linear also puts it in that issue's Project, if any).
        relationship: Type.Union([
            Type.Object({ kind: Type.Literal("projectless") }, { additionalProperties: false }),
            Type.Object({ kind: Type.Literal("project"), projectId: OneLine }, { additionalProperties: false }),
            Type.Object({ kind: Type.Literal("parent"), parentId: OneLine }, { additionalProperties: false }),
        ]),
    },
    { additionalProperties: false },
)
export const GitHubPullRequestResourceIdsScopeSchema = Type.Object(
    {
        ...commonScope,
        kind: Type.Literal("github-pull-request"),
        repository: Repository,
        head: OneLine,
        target: OneLine,
    },
    { additionalProperties: false },
)
export const ProviderResourceIdsScopeSchema = Type.Union([
    GitHubProjectItemResourceIdsScopeSchema,
    LinearProjectResourceIdsScopeSchema,
    LinearIssueResourceIdsScopeSchema,
    GitHubPullRequestResourceIdsScopeSchema,
])
export const ProviderResourceIdsScopeValidator = compile(ProviderResourceIdsScopeSchema)
export type ResourceIdsScope = Static<typeof ProviderResourceIdsScopeSchema>

function entry<S extends TSchema, V extends TSchema>(scope: S, value: V) {
    return Type.Object({ scope, value }, { additionalProperties: false })
}

export const ResourceIdsSchema = Type.Union([
    entry(
        GitHubProjectItemResourceIdsScopeSchema,
        Type.Object({ itemId: PositiveInteger }, { additionalProperties: false }),
    ),
    entry(LinearProjectResourceIdsScopeSchema, Type.Object({ url: OneLine }, { additionalProperties: false })),
    entry(
        LinearIssueResourceIdsScopeSchema,
        Type.Object({ identifier: OneLine, url: OneLine }, { additionalProperties: false }),
    ),
    entry(
        GitHubPullRequestResourceIdsScopeSchema,
        Type.Object({ number: PositiveInteger, url: OneLine }, { additionalProperties: false }),
    ),
])
export const ResourceIdsValidator = compile(ResourceIdsSchema)
export type ResourceIds = Static<typeof ResourceIdsSchema>

export function isResourceIdsKind<K extends ResourceIdsScope["kind"]>(
    ids: ResourceIds,
    kind: K,
): ids is Extract<ResourceIds, { scope: { kind: K } }> {
    return ids.scope.kind === kind
}

export function parseResourceIdsScope(raw: unknown): ResourceIdsScope {
    if (!ProviderResourceIdsScopeValidator.check(raw)) throw new Error("invalid resource IDs scope")
    return normalizeScope(raw)
}

export function parseResourceIds(raw: unknown): ResourceIds {
    if (!ResourceIdsValidator.check(raw)) throw new Error("invalid resource IDs")
    const result = { ...structuredClone(raw), scope: normalizeScope(raw.scope) } as ResourceIds
    if (isResourceIdsKind(result, "github-pull-request")) {
        assertGitHubResourceUrl(result.value.url, result.scope.repository, "pull", result.value.number)
    } else if (isResourceIdsKind(result, "linear-project") || isResourceIdsKind(result, "linear-issue")) {
        const url = new URL(result.value.url)
        if (
            url.protocol !== "https:" ||
            url.hostname !== "linear.app" ||
            url.username ||
            url.password ||
            url.search ||
            url.hash
        ) {
            throw new Error("resource IDs requires a Linear resource URL")
        }
        const resource = result.scope.kind === "linear-project" ? "project" : "issue"
        if (!new RegExp(`^/[^/]+/${resource}/[^/]+(?:/[^/]+)?$`).test(url.pathname)) {
            throw new Error("resource IDs has the wrong Linear resource URL")
        }
    }
    return result
}

export function gitHubResourceNumber(
    url: string,
    repository: Static<typeof Repository>,
    resource: "issues" | "pull",
): number {
    const parsed = new URL(url)
    const match = /\/(\d+)$/.exec(parsed.pathname)
    if (!match) throw new Error("provider response has no GitHub resource number")
    const number = Number(match[1])
    if (!Number.isSafeInteger(number) || number < 1) throw new Error("invalid GitHub resource number")
    assertGitHubResourceUrl(url, repository, resource, number)
    return number
}

function assertGitHubResourceUrl(
    url: string,
    repository: Static<typeof Repository>,
    resource: "issues" | "pull",
    number: number,
): void {
    const parsed = new URL(url)
    const expected = `/${repository.owner}/${repository.repo}/${resource}/${number}`.toLowerCase()
    if (
        parsed.protocol !== "https:" ||
        parsed.hostname !== "github.com" ||
        parsed.username ||
        parsed.password ||
        parsed.search ||
        parsed.hash ||
        parsed.pathname.toLowerCase() !== expected
    ) {
        throw new Error("resource IDs URL does not match the exact GitHub resource")
    }
}

function normalizeScope(scope: ResourceIdsScope): ResourceIdsScope {
    const result = structuredClone(scope)
    if ("repository" in result) {
        result.repository.owner = result.repository.owner.toLowerCase()
        result.repository.repo = result.repository.repo.toLowerCase()
    }
    if ("project" in result) result.project.owner = result.project.owner.toLowerCase()
    return result
}

/**
 * Every provider ID the entity at `entityDirectory` recorded: its stored ones (a Project item, Linear IDs), and the PR
 * a delivery scope names, from the entity's PRs. A PR scope matches the PR with its head and target.
 */
async function entityIds(entityDirectory: string): Promise<{ entity: Entity; stored: ResourceIds[] }> {
    const entity = await readEntity(entityDirectory)
    return { entity, stored: entity.resourceIds.map(parseResourceIds) }
}

function pullIds(
    entity: Entity,
    scope: Extract<ResourceIdsScope, { kind: "github-pull-request" }>,
): ResourceIds | undefined {
    const repository = `${scope.repository.owner}/${scope.repository.repo}`.toLowerCase()
    const pull = [...entity.pullRequests]
        .reverse()
        .find((p) => p.repository === repository && p.head === scope.head && p.target === scope.target)
    return pull ? parseResourceIds({ scope, value: { number: pull.number, url: pull.url } }) : undefined
}

function owned(scope: ResourceIdsScope, entityDirectory: string): void {
    if (scope.entity !== path.basename(entityDirectory))
        throw new Error(`resource IDs for ${scope.entity} can't be recorded on ${path.basename(entityDirectory)}`)
}

export async function readCachedResourceIds(
    entityDirectory: string,
    rawScope: unknown,
): Promise<ResourceIds | undefined> {
    const scope = parseResourceIdsScope(rawScope)
    const { entity, stored } = await entityIds(entityDirectory)
    if (scope.kind === "github-pull-request") return pullIds(entity, scope)
    const ids = stored.find((entry) => isDeepStrictEqual(entry.scope, scope))
    return ids ? structuredClone(ids) : undefined
}

/**
 * Records IDs established from evidence: a PR as the entity's PR (`pull_request_recorded`, with its part's title when
 * the entity ships in parts), anything else in its stored IDs, replacing the same kind.
 */
export async function recordResourceIds(entityDirectory: string, raw: readonly unknown[]): Promise<ResourceIds[]> {
    const resourceIds = raw.map(parseResourceIds)
    if (resourceIds.length === 0) return []
    const kinds = new Set<ResourceIdsScope["kind"]>()
    for (const ids of resourceIds) {
        owned(ids.scope, entityDirectory)
        if (kinds.has(ids.scope.kind)) throw new Error(`duplicate ${ids.scope.kind} update`)
        kinds.add(ids.scope.kind)
    }
    let { entity } = await entityIds(entityDirectory)
    for (const ids of resourceIds) {
        if (!isResourceIdsKind(ids, "github-pull-request")) continue
        const part = partTitle(entity, ids.scope.head)
        await entityRelations(entityDirectory).pullRequestRecorded({
            directory: entityDirectory,
            repository: `${ids.scope.repository.owner}/${ids.scope.repository.repo}`,
            number: ids.value.number,
            url: ids.value.url,
            head: ids.scope.head,
            target: ids.scope.target,
            ...(part ? { part: { title: part } } : {}),
        })
        entity = await readEntity(entityDirectory)
    }
    const stored = resourceIds.filter((ids) => !isResourceIdsKind(ids, "github-pull-request"))
    if (stored.length) {
        const next = [...entity.resourceIds.filter((ids) => !kinds.has(ids.scope.kind)), ...stored]
        if (!isDeepStrictEqual(entity.resourceIds, next)) await saveEntity(entity, entity.status, next)
    }
    return structuredClone(resourceIds)
}

/** A part's PR title, when the entity ships in parts and `head` is its current part's branch. */
function partTitle(entity: Entity, head: string): string | undefined {
    const status = entity.status
    if (status.entity !== "task" || !status.parts) return undefined
    const current = status.parts.current
    switch (current.state) {
        case "working":
            if (current.branch !== head || !current.forge) return undefined
            return current.forge.title
        case "between":
            return undefined
    }
}

/** The IDs `scope` names, when they're recorded; a stored entry of the same kind under another scope is dropped. */
export async function resolveCachedResourceIds(
    entityDirectory: string,
    rawScope: unknown,
): Promise<ResourceIds | undefined> {
    const scope = parseResourceIdsScope(rawScope)
    const { entity, stored } = await entityIds(entityDirectory)
    if (scope.kind === "github-pull-request") return pullIds(entity, scope)
    const ids = stored.find((candidate) => candidate.scope.kind === scope.kind)
    if (!ids) return undefined
    if (isDeepStrictEqual(ids.scope, scope)) return structuredClone(ids)
    await saveEntity(
        entity,
        entity.status,
        entity.resourceIds.filter((candidate) => candidate.scope.kind !== scope.kind),
    )
    return undefined
}

// Call only after the provider establishes that these exact resource IDs are stale.
export async function invalidateResourceIds(entityDirectory: string, rawScope: unknown): Promise<void> {
    const scope = parseResourceIdsScope(rawScope)
    const { entity, stored } = await entityIds(entityDirectory)
    if (scope.kind === "github-pull-request") {
        const ids = pullIds(entity, scope)
        if (ids && isResourceIdsKind(ids, "github-pull-request"))
            await entityRelations(entityDirectory).pullRequestForgotten(
                entityDirectory,
                `${scope.repository.owner}/${scope.repository.repo}`,
                ids.value.number,
            )
        return
    }
    const remaining = stored.filter((ids) => !isDeepStrictEqual(ids.scope, scope))
    if (remaining.length !== stored.length) await saveEntity(entity, entity.status, remaining)
}

// Memoize only validated addressing facts recorded from actual evidence.
export class OperationResourceIdsMemo {
    private resourceIds = new Map<ResourceIdsScope["kind"], ResourceIds>()

    reset(): void {
        this.resourceIds.clear()
    }

    record(raw: unknown): ResourceIds {
        const ids = parseResourceIds(raw)
        this.resourceIds.set(ids.scope.kind, ids)
        return structuredClone(ids)
    }

    resolve(rawScope: unknown): ResourceIds | undefined {
        const scope = parseResourceIdsScope(rawScope)
        const ids = this.resourceIds.get(scope.kind)
        return ids && isDeepStrictEqual(ids.scope, scope) ? structuredClone(ids) : undefined
    }

    invalidate(rawScope: unknown): void {
        const scope = parseResourceIdsScope(rawScope)
        const ids = this.resourceIds.get(scope.kind)
        if (ids && isDeepStrictEqual(ids.scope, scope)) this.resourceIds.delete(scope.kind)
    }
}
