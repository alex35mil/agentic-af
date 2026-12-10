/**
 * An in-memory piton daemon for the work relations, so workflow tests run without a socket (the unit group can't open
 * one in a sandbox). It answers `pi/extensions/__lib/agent.ts`'s relation requests with the rules the real one keeps
 * (`cli/src/state/relations.rs`): one record per entity through its life, revisions every workflow write compares,
 * planned children that keep their place, PRs that belong to one entity, and the items each session took up.
 * `host-runtime.ts` installs it for every test; `pi/tests/sockets/relations.test.ts` checks the real client over a
 * socket against the same requests.
 */

import * as fs from "node:fs"
import * as path from "node:path"

import {
    type WorkflowEntityOwner,
    type WorkflowEntityShape,
    type WorkflowEntityView,
    type TrackerItemView,
    type Kept,
    type PullState,
    type PullRequestView,
    type RelationLine,
    type RelationRefusal,
    type RelationRequest,
    setRelationTransport,
    type TrackerItem,
    type WorkflowState,
} from "../extensions/__lib/agent.ts"
import {
    decomposeStatus,
    type Entity,
    type EntityStatus,
    readEntity,
    saveEntity,
    startEntity,
} from "../workflows/extensions/__lib/entity.ts"
import { entityRelations, sourceOf } from "../workflows/extensions/__lib/entity-record.ts"

const LOCAL = path.join(".piton", ".local")

interface EntityRow {
    id: number
    directory?: string
    item?: string
    title?: string
    parent?: number
    position?: number
    shape?: WorkflowEntityShape
    workflow?: WorkflowState
    revision: number
    plan?: string
}

interface PullRow {
    repository: string
    number: number
    entity: number
    url: string
    head: string
    target: string
    part?: { order: number; title: string }
    state?: Kept<PullState>
    recorded: number
}

class Refusal extends Error {
    constructor(readonly refusal: RelationRefusal) {
        super(refusal.why)
    }
}

function refuse(value: RelationRefusal): Refusal {
    return new Refusal(value)
}

function safeRealpath(directory: string): string {
    try {
        return fs.realpathSync(directory)
    } catch {
        return directory
    }
}

/** `directory` with its nearest existing ancestor's symlinks resolved. */
function realAncestor(directory: string): string {
    let existing = directory
    const rest: string[] = []
    while (!fs.existsSync(existing) && path.dirname(existing) !== existing) {
        rest.unshift(path.basename(existing))
        existing = path.dirname(existing)
    }
    return path.join(safeRealpath(existing), ...rest)
}

/** One source checkout's relations, and the session that sends requests. */
export class FakeSource {
    readonly items = new Map<string, TrackerItemView>()
    readonly entities: EntityRow[] = []
    readonly pullRequests: PullRow[] = []
    /** The items this session took up, in order. */
    readonly sessionItems: string[] = []
    /** Every request, in order, for tests that check what a tool reported. */
    readonly requests: RelationRequest[] = []
    private next = 1
    private clock = 0

    constructor(
        readonly root: string,
        readonly session = 1,
    ) {}

    /** `directory` relative to `.piton/.local`, or why it isn't an entity's. Symlinked paths (`/var` on macOS) match. */
    local(directory: string): string {
        const resolved = path.resolve(directory)
        // The directory may not exist yet (a new entity's): resolve its nearest existing ancestor.
        const real = realAncestor(resolved)
        // A worker's `.piton/.local` is a symlink to its source's: either path names the same shared directory.
        const roots = [path.join(this.root, LOCAL), realAncestor(path.join(this.root, LOCAL))].map((r) => r + path.sep)
        const relative = [resolved, real]
            .flatMap((candidate) =>
                roots.filter((root) => candidate.startsWith(root)).map((root) => candidate.slice(root.length)),
            )
            .at(0)
        const [top, name] = relative?.split(path.sep) ?? []
        if (!relative || !name || (top !== "epics" && top !== "tasks"))
            throw refuse({ why: "outside_shared", directory: resolved })
        return relative.split(path.sep).join("/")
    }

    handle(request: RelationRequest): RelationLine {
        this.requests.push(request)
        try {
            return this.answer(request)
        } catch (error) {
            if (error instanceof Refusal)
                return { type: "refused_relation", refusal: error.refusal, message: error.refusal.why }
            throw error
        }
    }

    /** The entity at `directory` (absolute, or relative to `.piton/.local`), or undefined. */
    entity(directory: string): EntityRow | undefined {
        const local = path.isAbsolute(directory) ? this.local(directory) : directory
        return this.entities.find((e) => e.directory === local)
    }

    private answer(request: RelationRequest): RelationLine {
        switch (request.type) {
            case "workflow_entity_started":
            case "workflow_entity_changed": {
                const directory = this.local(request.directory)
                const byDirectory = this.entities.find((e) => e.directory === directory)
                const item = request.owner.kind === "tracked" ? request.owner.item : undefined
                const byItem = item ? this.entities.find((e) => e.item === item.id) : undefined
                if (byDirectory && byItem && byDirectory !== byItem)
                    throw refuse({ why: "workflow_entity_conflict", directory, item: item!.id })
                // A change that moves the entity and replaces its item names where it is now.
                const moved =
                    request.type === "workflow_entity_changed" && request.from
                        ? this.entities.find((e) => e.directory === this.local(request.from!))
                        : undefined
                if (request.type === "workflow_entity_changed" && request.from && !moved)
                    throw refuse({ why: "unknown_workflow_entity" })
                if (moved && (byItem ?? byDirectory) && (byItem ?? byDirectory) !== moved)
                    throw refuse({ why: "workflow_entity_conflict", directory, item: item!.id })
                const existing = moved ?? byItem ?? byDirectory
                // Sessions that took the old item up worked on this entity: they follow it to the new one.
                if (existing?.item && item && existing.item !== item.id)
                    for (const [index, taken] of this.sessionItems.entries())
                        if (taken === existing.item) this.sessionItems[index] = item.id
                if (request.type === "workflow_entity_changed" && !existing?.shape)
                    throw refuse({ why: "unknown_workflow_entity" })
                this.checkRevision(existing, request.revision)
                const parent = request.parent === undefined ? undefined : this.parentRow(request.parent)
                if (request.type === "workflow_entity_started" && existing && item && existing.parent !== parent?.id)
                    throw refuse({ why: "tracker_item_elsewhere", item: item.id })
                if (request.owner.kind === "local" && request.shape.kind !== "task")
                    throw refuse({ why: "local_not_task" })
                if (item) this.putItem(item)
                const row = existing ?? this.newRow()
                Object.assign(row, {
                    directory,
                    item: item?.id,
                    title: request.owner.kind === "local" ? request.owner.title : undefined,
                    parent: parent?.id,
                    shape: structuredClone(request.shape),
                    workflow: structuredClone(request.workflow),
                    revision: row.revision + 1,
                })
                if (request.type === "workflow_entity_started" && item) this.takeUp(item.id)
                return this.relations(row)
            }
            case "workflow_entity_workflow": {
                const row = this.byDirectory(request.directory)
                if (!row.shape) throw refuse({ why: "unknown_workflow_entity" })
                this.checkRevision(row, request.revision)
                row.workflow = structuredClone(request.workflow)
                row.revision += 1
                return this.relations(row)
            }
            case "plan_published": {
                const row = this.byDirectory(request.directory)
                row.plan = request.url
                return this.relations(row)
            }
            case "children_planned": {
                const parent = this.parentRow(request.parent)
                for (const child of this.entities.filter((e) => e.parent === parent.id && e.position !== undefined))
                    if (!request.children.some((c) => c.id === child.item))
                        throw refuse({ why: "child_missing", item: child.item! })
                request.children.forEach((child, position) => {
                    this.putItem(child)
                    const row = this.entities.find((e) => e.item === child.id)
                    if (row && row.parent !== parent.id) throw refuse({ why: "tracker_item_elsewhere", item: child.id })
                    Object.assign(row ?? this.newRow(), { item: child.id, parent: parent.id, position })
                })
                return this.relations(parent)
            }
            case "pull_request_recorded": {
                const row = this.byDirectory(request.directory)
                const repository = request.repository.toLowerCase()
                const existing = this.pullRequests.find(
                    (p) => p.repository === repository && p.number === request.number,
                )
                if (existing && existing.entity !== row.id)
                    throw refuse({ why: "pull_request_elsewhere", repository, number: request.number })
                if (!existing) {
                    if (request.part && row.shape?.kind !== "task") throw refuse({ why: "not_a_part_task" })
                    const orders = this.pullRequests.filter((p) => p.entity === row.id).map((p) => p.part?.order ?? 0)
                    this.pullRequests.push({
                        repository,
                        number: request.number,
                        entity: row.id,
                        url: request.url,
                        head: request.head,
                        target: request.target,
                        ...(request.part
                            ? { part: { order: Math.max(0, ...orders) + 1, title: request.part.title } }
                            : {}),
                        recorded: this.clock++,
                    })
                }
                return this.relations(row)
            }
            case "pull_request_forgotten": {
                const row = this.byDirectory(request.directory)
                const repository = request.repository.toLowerCase()
                const at = this.pullRequests.findIndex(
                    (p) => p.repository === repository && p.number === request.number && p.entity === row.id,
                )
                if (at < 0) throw refuse({ why: "unknown_pull_request", repository, number: request.number })
                this.pullRequests.splice(at, 1)
                return this.relations(row)
            }
            case "tracker_item_status": {
                const item = this.knownItem(request.item)
                item.status = this.kept({ kind: "lifecycle" as const, lifecycle: request.status })
                return { type: "tracker_item", tracker_item: structuredClone(item) }
            }
            case "tracker_item_phase": {
                const item = this.knownItem(request.item)
                item.phase = this.kept(request.phase)
                return { type: "tracker_item", tracker_item: structuredClone(item) }
            }
            case "pull_request_state": {
                const repository = request.repository.toLowerCase()
                const pull = this.pullRequests.find((p) => p.repository === repository && p.number === request.number)
                if (!pull) throw refuse({ why: "unknown_pull_request", repository, number: request.number })
                pull.state = this.kept(request.state)
                return { type: "pull_request", pull_request: this.pullView(pull) }
            }
            case "relations": {
                const by = request.by
                const row =
                    by.kind === "directory"
                        ? this.byDirectory(by.directory)
                        : this.entities.find((e) => e.item === by.item)
                if (!row) throw refuse({ why: "unknown_workflow_entity" })
                return this.relations(row)
            }
            case "workflow_entities":
                return {
                    type: "workflow_entities",
                    workflow_entities: this.entities
                        .filter((e) => e.shape && e.directory)
                        .sort((a, b) => a.directory!.localeCompare(b.directory!))
                        .map((e) => {
                            const reference = e.item ? this.items.get(e.item)?.reference : undefined
                            return {
                                directory: e.directory!,
                                shape: structuredClone(e.shape!),
                                ...(e.item ? { item: e.item } : {}),
                                ...(reference ? { reference } : {}),
                            }
                        }),
                }
        }
    }

    private newRow(): EntityRow {
        const row: EntityRow = { id: this.next++, revision: 0 }
        this.entities.push(row)
        return row
    }

    private checkRevision(row: EntityRow | undefined, revision: number | undefined): void {
        const stored = row?.shape ? row.revision : undefined
        if (stored !== revision) throw refuse({ why: "stale_state", revision: stored ?? null })
    }

    private parentRow(item: string): EntityRow {
        const row = this.entities.find((e) => e.item === item)
        if (!row) throw refuse({ why: "unknown_parent", item })
        if (row.shape?.kind !== "epic" && row.shape?.kind !== "parent_task")
            throw refuse({ why: "parent_is_not_a_parent", item })
        return row
    }

    private byDirectory(directory: string): EntityRow {
        const row = this.entity(directory)
        if (!row) throw refuse({ why: "unknown_workflow_entity" })
        return row
    }

    private putItem(item: TrackerItem): void {
        const kept = this.items.get(item.id)
        const url = item.url ?? kept?.url
        this.items.set(item.id, {
            ...kept,
            id: item.id,
            title: item.title,
            ...(item.reference ? { reference: item.reference } : {}),
            ...(url ? { url } : {}),
        })
    }

    private knownItem(id: string): TrackerItemView {
        const item = this.items.get(id)
        if (!item) throw refuse({ why: "unknown_tracker_item", item: id })
        return item
    }

    private takeUp(item: string): void {
        if (this.sessionItems.at(-1) !== item) this.sessionItems.push(item)
    }

    private kept<T>(value: T): Kept<T> {
        return { value, source: { kind: "intent", session: this.session }, at: this.clock++ }
    }

    private pullView(pull: PullRow): PullRequestView {
        const { entity: _entity, recorded: _recorded, ...view } = pull
        return structuredClone(view)
    }

    private relations(row: EntityRow): RelationLine {
        const started =
            row.shape && row.directory && row.workflow
                ? {
                      state: "started" as const,
                      directory: row.directory,
                      shape: structuredClone(row.shape),
                      workflow: structuredClone(row.workflow),
                      revision: row.revision,
                  }
                : { state: "planned" as const }
        const owner = row.item
            ? { kind: "tracked" as const, item: structuredClone(this.knownItem(row.item)) }
            : { kind: "local" as const, title: row.title! }
        const parentRow = row.parent === undefined ? undefined : this.entities.find((e) => e.id === row.parent)
        const parentReference = parentRow?.item ? this.items.get(parentRow.item)?.reference : undefined
        const parent = parentRow
            ? {
                  item: parentRow.item!,
                  kind: parentRow.shape!.kind === "epic" ? ("epic" as const) : ("parent_task" as const),
                  ...(parentReference ? { reference: parentReference } : {}),
                  ...(parentRow.directory ? { directory: parentRow.directory } : {}),
              }
            : undefined
        const children = this.entities
            .filter((e) => e.parent === row.id && e.item)
            .sort((a, b) => (a.position ?? Infinity) - (b.position ?? Infinity) || a.id - b.id)
            .map((e) => ({
                ...structuredClone(this.knownItem(e.item!)),
                ...(e.directory ? { directory: e.directory } : {}),
            }))
        const view: WorkflowEntityView = {
            ...started,
            owner,
            ...(row.plan ? { plan: row.plan } : {}),
            ...(parent ? { parent } : {}),
            children,
            pull_requests: this.pullRequests
                .filter((p) => p.entity === row.id)
                .sort((a, b) => a.recorded - b.recorded)
                .map((p) => this.pullView(p)),
            sessions: row.item && this.sessionItems.includes(row.item) ? [this.session] : [],
        }
        return { type: "relations", workflow_entity: view }
    }
}

/**
 * A test fixture's write of an entity's status, as a workflow tool would leave it: a new entity starts (this session
 * takes it up), an existing one changes over its current revision. Its parent, when it has one, must be recorded.
 * An existing Task's finished parts the daemon doesn't have yet are recorded as their PRs first, as the parts tools do.
 */
export async function writeEntityStatus(directory: string, status: EntityStatus): Promise<void> {
    const current = await readEntity(directory).catch(() => undefined)
    if (!current) return void (await startEntity(directory, status))
    const shipped = status.entity === "task" ? (status.parts?.shipped ?? []) : []
    const client = entityRelations(directory)
    for (const part of shipped) {
        if (current.pullRequests.some((pull) => pull.url === part.pullRequest.url)) continue
        const repository = /github\.com\/([^/]+\/[^/]+)\/pull\//.exec(part.pullRequest.url)?.[1]
        if (!repository || status.entity !== "task") throw new Error(`not a GitHub part PR: ${part.pullRequest.url}`)
        await client.pullRequestRecorded({
            directory,
            repository,
            number: part.pullRequest.number,
            url: part.pullRequest.url,
            head: part.branch,
            target: status.branch.target,
            part: { title: part.title },
        })
        await client.pullRequestState(
            repository,
            part.pullRequest.number,
            part.outcome === "merged" ? "merged" : "closed",
        )
    }
    const read = shipped.length ? await readEntityLenient(directory, current) : current
    await saveEntity(read, status)
}

/** The entity re-read after its PRs changed: its revision and PRs, over the status it had before. */
async function readEntityLenient(directory: string, before: Entity): Promise<Entity> {
    const view = await entityRelations(directory).byDirectory(directory)
    if (view.state !== "started") throw new Error(`no started entity at ${directory}`)
    return { ...before, revision: view.revision, pullRequests: view.pull_requests }
}

/**
 * A test fixture's write of an entity's status as it is, without the writers' checks, to test what reading a damaged
 * record does: its relations and workflow state, as a tool's write would have stored them.
 */
export async function writeRawStatus(directory: string, status: unknown): Promise<void> {
    const source = fakeDaemon.source(sourceOf(directory))
    // The stored record may already be damaged, so it isn't read through the checks.
    const current = source.entity(path.resolve(directory))
    if (!current?.shape) throw new Error(`no started entity at ${directory}`)
    const answer = source.handle({
        type: "workflow_entity_changed",
        directory: path.resolve(directory),
        ...decomposeStatus(status as EntityStatus, (current.workflow?.resourceIds ?? []) as never),
        revision: current.revision,
    })
    if (answer.type !== "relations")
        throw new Error(`the fake daemon refused the raw status: ${JSON.stringify(answer)}`)
}

/**
 * Whether a damaged status is refused: a write that can't store it (its relations or workflow state don't encode it),
 * or a read that rejects it once stored. Resolves with the error either way; rejects when nothing refused it.
 */
export async function refusedStatus(directory: string, status: unknown): Promise<Error> {
    try {
        await writeRawStatus(directory, status)
    } catch (error) {
        return error as Error
    }
    try {
        await readEntity(directory)
    } catch (error) {
        return error as Error
    }
    throw new Error(`the damaged status was stored and read back: ${directory}`)
}

/**
 * A test fixture's raw entity: its relations, and a workflow state as given, unchecked, to test what reading a damaged
 * record does.
 */
export function writeRawEntity(
    directory: string,
    record: { owner: WorkflowEntityOwner; shape: WorkflowEntityShape; parent?: string; workflow: WorkflowState },
): void {
    const source = fakeDaemon.source(sourceOf(directory))
    const existing = source.entity(path.resolve(directory))
    const answer = source.handle({
        type: "workflow_entity_started",
        directory: path.resolve(directory),
        ...record,
        ...(existing?.shape ? { revision: existing.revision } : {}),
    })
    if (answer.type !== "relations")
        throw new Error(`the fake daemon refused the raw entity: ${JSON.stringify(answer)}`)
}

/**
 * Every provider ID an entity holds, as a test compares them: its stored IDs, and each of its PRs under its head and
 * target. Undefined before anything is recorded, as an absent cache was.
 */
export async function cachedIds(
    directory: string,
    pullScope: { mcpServer: string } = { mcpServer: "github" },
): Promise<{ resourceIds: Array<{ scope: { kind: string }; value: unknown }> } | undefined> {
    const entity = await readEntity(directory)
    const pulls = entity.pullRequests.map((pull) => {
        const [owner, repo] = pull.repository.split("/")
        return {
            scope: {
                entity: path.basename(directory),
                kind: "github-pull-request",
                mcpServer: pullScope.mcpServer,
                repository: { owner, repo },
                head: pull.head,
                target: pull.target,
            },
            value: { number: pull.number, url: pull.url },
        }
    })
    const resourceIds = [...entity.resourceIds, ...pulls]
    return resourceIds.length ? { resourceIds } : undefined
}

/** Every source checkout a test touched, by its root. */
export class FakeDaemon {
    readonly sources = new Map<string, FakeSource>()

    source(root: string): FakeSource {
        const key = safeRealpath(path.resolve(root))
        let source = this.sources.get(key)
        if (!source) {
            source = new FakeSource(key)
            this.sources.set(key, source)
        }
        return source
    }

    /**
     * Forgets everything about `root`: another machine's daemon, which has none of its entities, for a test of
     * restoring them from the tracker and forge.
     */
    forget(root: string): void {
        this.sources.delete(safeRealpath(path.resolve(root)))
    }
}

/** The fake daemon every test shares; `host-runtime.ts` installs it. */
export const fakeDaemon = new FakeDaemon()

/** Sends this process's relation requests to `daemon`. */
export function installFakeDaemon(daemon: FakeDaemon = fakeDaemon): void {
    setRelationTransport((source) => async (request) => daemon.source(source).handle(structuredClone(request)))
}
