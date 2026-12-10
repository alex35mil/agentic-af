/**
 * The channel to piton's daemon (`agent.sock`), the one way code in pi's process asks the daemon for anything. Every
 * extension and workflow tool uses this module; none opens the socket itself.
 *
 * Each request goes on its own connection as one line, `{"token", "request": {"type", ...}}`, and the daemon answers
 * with lines of that request's own kind, or one `refused` line that says why (an unknown token, a token from the wrong
 * process, a request this caller may not send). The token is this process's own (`PITON_AGENT_TOKEN`): pi's session
 * token, which the daemon accepts only from pi's process. Bash calls get tokens of their own; pi's never reaches them.
 *
 * Outside a session the daemon launched there's no channel ([`noSession`]): a caller does the work itself, so an
 * extension is written once.
 */

import * as net from "node:net"
import * as path from "node:path"

/** The variable this process's own token is in. */
export const TOKEN_ENV = "PITON_AGENT_TOKEN"
/** The variable the socket path is in. */
export const SOCKET_ENV = "PITON_AGENT_SOCKET"

/** Whether this pi runs under piton's daemon, with the socket and its own token. */
export type Channel = { kind: "session"; socket: string; token: string } | { kind: "noSession" }

/** The channel for this process. */
export function channel(env: NodeJS.ProcessEnv = process.env): Channel {
    const socket = env[SOCKET_ENV]
    const token = env[TOKEN_ENV]
    return socket && token ? { kind: "session", socket, token } : { kind: "noSession" }
}

/** A session's channel. */
export type SessionChannel = Extract<Channel, { kind: "session" }>

/** The refusal every request kind shares: the daemon didn't handle the request. */
export interface RefusedLine {
    type: "refused"
    why: "invalid" | "unidentified" | "token" | "not_allowed" | "ended"
    message: string
}

/** The daemon refused a request before handling it. */
export class Refused extends Error {
    constructor(
        readonly why: RefusedLine["why"],
        message: string,
    ) {
        super(`piton's daemon refused: ${message}`)
    }
}

/**
 * Sends `request` and hands each answer line to `onLine` until it returns a result (`{ done }`). Rejects on a refusal,
 * an unreadable line, a closed connection, or when `signal` aborts (the connection closes, which tells the daemon the
 * caller stopped waiting).
 */
export function send<Line extends { type: string }, T>(
    session: SessionChannel,
    request: { type: string } & Record<string, unknown>,
    onLine: (line: Line) => { done: T } | undefined,
    signal?: AbortSignal,
): Promise<T> {
    return new Promise((resolve, reject) => {
        const sock = net.connect(session.socket)
        let buf = ""
        let finished = false
        const finish = (settle: () => void) => {
            if (finished) return
            finished = true
            signal?.removeEventListener("abort", abort)
            sock.destroy()
            settle()
        }
        const abort = () => finish(() => reject(signal?.reason ?? new Error("aborted")))
        if (signal?.aborted) return abort()
        signal?.addEventListener("abort", abort, { once: true })
        sock.setEncoding("utf-8")
        const handle = (text: string) => {
            let parsed: Line | RefusedLine
            try {
                parsed = JSON.parse(text) as Line | RefusedLine
            } catch {
                return finish(() => reject(new Error("piton's daemon sent an unreadable answer")))
            }
            if (parsed.type === "refused") {
                const refused = parsed as RefusedLine
                return finish(() => reject(new Refused(refused.why, refused.message)))
            }
            let result: { done: T } | undefined
            try {
                result = onLine(parsed as Line)
            } catch (error) {
                return finish(() => reject(error))
            }
            if (result) {
                const { done } = result
                finish(() => resolve(done))
            }
        }
        sock.on("data", (chunk: string) => {
            buf += chunk
            let newline: number
            while (!finished && (newline = buf.indexOf("\n")) >= 0) {
                const text = buf.slice(0, newline)
                buf = buf.slice(newline + 1)
                if (text) handle(text)
            }
        })
        sock.on("error", (error) =>
            finish(() => reject(new Error(`can't reach piton's daemon at ${session.socket}: ${error.message}`))),
        )
        sock.on("end", () => finish(() => reject(new Error("piton's daemon closed the connection without an answer"))))
        sock.write(`${JSON.stringify({ token: session.token, request })}\n`)
    })
}

/** Where a session's pi runs. */
export type Runtime = "host" | "sandbox"

/** A checkout's relation: a source checkout, or a worker cloned from one. */
export type FactRelation = { kind: "source" } | { kind: "worker"; source: string; name: string }

/**
 * The session's view, as the daemon decided it at launch: its runtime, the repository grants it keeps (the launch's, by
 * design), its protected files, the global configuration folder, and its workspace.
 */
export interface Facts {
    runtime: Runtime
    grants: { kind: "all" } | { kind: "none" } | { kind: "only"; grants: string[] }
    protected: unknown
    global: string
    workspace: { path: string; checkout: string; relation: FactRelation }
}

type FactsLine = ({ type: "facts" } & Facts) | { type: "ended" }

/** Asks the daemon for the session's facts. */
export function facts(session: SessionChannel, signal?: AbortSignal): Promise<Facts> {
    return send<FactsLine, Facts>(
        session,
        { type: "facts" },
        (line) => {
            switch (line.type) {
                case "facts": {
                    const { type: _, ...facts } = line
                    return { done: facts }
                }
                case "ended":
                    throw new Error("the session ended")
            }
        },
        signal,
    )
}

let cached: Promise<Facts> | undefined

/** This session's facts, asked once per process: they don't change while the session runs. */
export function sessionFacts(session: SessionChannel): Promise<Facts> {
    cached ??= facts(session).catch((error: unknown) => {
        cached = undefined
        throw error
    })
    return cached
}

/** Forgets the cached facts, for tests. */
export function clearFactsCache(): void {
    cached = undefined
}

/**
 * Tells the daemon that a call through MCP server `server` that may have changed something succeeded. When it's the
 * project's tracker or forge server, the session's context panel reads its facts again. The daemon answers `ok`
 * whether or not it reads anything.
 */
export function reportChanged(session: SessionChannel, server: string, signal?: AbortSignal): Promise<void> {
    return send<{ type: "ok" }, void>(session, { type: "changed", server }, () => ({ done: undefined }), signal)
}

/** What the daemon did with a protected write. */
export type ProtectedOutcome =
    | { outcome: "approved"; modified: boolean; content: string; notes: unknown[] }
    | { outcome: "rejected"; notes: unknown[] }
    | { outcome: "refused"; reason: string }

type WriteLine = ({ type: "write" } & ProtectedOutcome) | { type: "ended" }

/**
 * Asks the daemon to write `content` to `file` (absolute): it asks the user in every client and writes on approval.
 * Waits as long as the user takes; `signal` stops waiting (the dialog closes).
 */
export function requestWrite(
    session: SessionChannel,
    file: string,
    content: string,
    signal?: AbortSignal,
): Promise<ProtectedOutcome> {
    return send<WriteLine, ProtectedOutcome>(
        session,
        { type: "write", path: path.resolve(file), content },
        (line) => {
            switch (line.type) {
                case "write": {
                    const { type: _, ...outcome } = line
                    return { done: outcome as ProtectedOutcome }
                }
                case "ended":
                    throw new Error("the session ended before the user answered")
            }
        },
        signal,
    )
}

/** What the daemon did with a protected delete or rename. */
export type ChangeOutcome = { outcome: "done" } | { outcome: "denied" } | { outcome: "refused"; reason: string }

function change(
    session: SessionChannel,
    request: { type: "delete" | "rename" } & Record<string, unknown>,
    signal?: AbortSignal,
): Promise<ChangeOutcome> {
    type Line = ({ type: "delete" | "rename" } & ChangeOutcome) | { type: "ended" }
    return send<Line, ChangeOutcome>(
        session,
        request,
        (line) => {
            switch (line.type) {
                case "delete":
                case "rename": {
                    const { type: _, ...outcome } = line
                    return { done: outcome as ChangeOutcome }
                }
                case "ended":
                    throw new Error("the session ended before the user answered")
            }
        },
        signal,
    )
}

/**
 * Asks the daemon to delete the protected file or symlink `file` (the link itself): it asks the user in every client
 * and deletes on approval, with the folders the delete leaves empty.
 */
export function requestDelete(session: SessionChannel, file: string, signal?: AbortSignal): Promise<ChangeOutcome> {
    return change(session, { type: "delete", path: path.resolve(file) }, signal)
}

/**
 * Asks the daemon to rename the protected file or symlink `from` to `to`, also protected, which must not exist: it asks
 * the user in every client and renames on approval.
 */
export function requestRename(
    session: SessionChannel,
    from: string,
    to: string,
    signal?: AbortSignal,
): Promise<ChangeOutcome> {
    return change(session, { type: "rename", from: path.resolve(from), to: path.resolve(to) }, signal)
}

/**
 * What a lift opens in pi's running sandbox (#408): a file or folder to write (also a socket to connect to or create
 * there), a file to read, one Mach service, or TCP listening.
 */
export type LiftTarget =
    | { kind: "write"; path: string }
    | { kind: "read"; path: string }
    | { kind: "service"; name: string }
    | { kind: "listen" }

/** What the daemon answers a lift with. */
export type LiftLine =
    | { type: "granted"; tokens: string[] }
    | { type: "denied" }
    /** Not granted: a floor target, no answer in time, the run ended, a token not issued. (`refused` is the channel's own.) */
    | { type: "not_granted"; reason: string }
    | { type: "unsupported" }
    | { type: "ended" }

/** Asks the daemon to widen pi's sandbox for `targets` (the user answers); resolves with its answer. */
export function requestLift(
    session: SessionChannel,
    targets: LiftTarget[],
    reason: string,
    signal?: AbortSignal,
): Promise<Exclude<LiftLine, { type: "ended" }>> {
    const resolved = targets.map((target) => {
        switch (target.kind) {
            case "write":
            case "read":
                return { ...target, path: path.resolve(target.path) }
            case "service":
            case "listen":
                return target
        }
    })
    return send<LiftLine, Exclude<LiftLine, { type: "ended" }>>(
        session,
        { type: "lift", targets: resolved, reason },
        (line) => {
            switch (line.type) {
                case "ended":
                    throw new Error("the session ended before the user answered")
                case "granted":
                case "denied":
                case "not_granted":
                case "unsupported":
                    return { done: line }
            }
        },
        signal,
    )
}

/** One line of the `lifts` stream: consume a token, or release one. */
export type LiftsLine =
    /** `for_child`: a process pi started (an MCP server) was blocked; it inherits the grant only once started again. */
    | { type: "grant"; id: number; token: string; lift: LiftTarget; for_child: boolean }
    | { type: "revoke"; id: number }
    | { type: "ended" }

/** pi's reply about a grant. */
export type LiftsReply = { type: "consumed"; id: number } | { type: "failed"; id: number; message: string }

/** An open `lifts` stream. */
export interface LiftsStream {
    /** Tells the daemon what became of a grant. */
    reply(reply: LiftsReply): void
    /** Closes the stream: the daemon ends every grant. */
    close(): void
    /** Resolves when the stream closes, from either side. */
    closed: Promise<void>
}

/**
 * Opens pi's `lifts` stream: the daemon sends each grant (a token bound to this process) and each revocation as the
 * user answers block questions and runs settle. Every line goes to `onLine`; the caller replies with `reply`.
 */
export function openLifts(
    session: SessionChannel,
    onLine: (line: Exclude<LiftsLine, { type: "ended" }>) => void,
): LiftsStream {
    const sock = net.connect(session.socket)
    sock.setEncoding("utf-8")
    let buf = ""
    let done: () => void = () => {}
    const closed = new Promise<void>((resolve) => (done = resolve))
    sock.on("data", (chunk: string) => {
        buf += chunk
        let newline: number
        while ((newline = buf.indexOf("\n")) >= 0) {
            const text = buf.slice(0, newline)
            buf = buf.slice(newline + 1)
            if (!text) continue
            let line: LiftsLine | RefusedLine
            try {
                line = JSON.parse(text) as LiftsLine | RefusedLine
            } catch {
                sock.destroy()
                return
            }
            switch (line.type) {
                case "grant":
                case "revoke":
                    onLine(line)
                    break
                case "ended":
                case "refused":
                    sock.destroy()
                    return
            }
        }
    })
    sock.on("close", () => done())
    sock.on("error", () => sock.destroy())
    sock.write(`${JSON.stringify({ token: session.token, request: { type: "lifts" } })}\n`)
    return {
        reply: (reply) => {
            if (!sock.destroyed) sock.write(`${JSON.stringify(reply)}\n`)
        },
        close: () => sock.destroy(),
        closed,
    }
}

/** Where a widened or host run ran: a widened sandbox, or the host with no sandbox. */
export type RanRuntime = "sandbox" | "host"
/** What made it run there: a saved `[[sandbox.commands]]` entry, the user's answer, or their answer for this session. */
export type RanBy = "grant" | "approval" | "session"

/** What the daemon answers a run request with, line by line. */
export type RunLine =
    | { type: "ran"; runtime: RanRuntime; by: RanBy }
    | { type: "output"; data: string }
    | { type: "exit"; code: number }
    | { type: "timed_out" }
    | { type: "not_run"; reason: string }
    | { type: "error"; message: string }
    /** The blocks the daemon recorded for a failed run (`operation target`, with why one isn't asked about). */
    | { type: "blocks"; blocks: string[]; note?: string }
    /** The run failed on a block and the user is asked to run it again: what follows is the rerun's, or `not_rerun`. */
    | { type: "blocked" }
    /** The user didn't approve running it again: the first run's exit follows. */
    | { type: "not_rerun"; reason: string }

/** The agent's rerun request: the side of the user's question it opens on. */
export interface Rerun {
    runtime: "sandbox" | "host"
}

/** What a run from pi's process runs: a shell command (pi's shell and prefix), or a program with no shell. */
export type Program = { kind: "shell"; command: string } | { kind: "exec"; argv: string[] }

/**
 * Where a run from pi's process asks to run: the session's own sandbox (never asked), the sandbox widened by
 * `[sandbox]` entries (as a narrowed `[[sandbox.commands]]` grant takes them), or the host. The daemon decides.
 */
export type RunWhere = { kind: "sandbox" } | { kind: "widened"; grants: Record<string, unknown> } | { kind: "host" }

/** Who a run is for. */
export type RunOrigin =
    /** The agent's bash tool call; `env` is pi's shell environment, used when it runs with the session's own rules. */
    | { kind: "bash_call"; call_id: string; command: string; env: Record<string, string>; rerun?: Rerun }
    /** A command the user typed (`!`): always the session's own rules. */
    | { kind: "typed"; command: string; env: Record<string, string> }
    /** Code in pi's process (an extension, a workflow tool). */
    | { kind: "pi"; program: Program; runtime: RunWhere }

export interface RunRequest {
    origin: RunOrigin
    cwd: string
    timeout?: number
    /** Why it should run outside the session's sandbox, shown to the user. */
    reason?: string
}

/** A worker, as the daemon reports it. */
export interface WorkerInfo {
    path: string
    source: string
    label: string
    /** The stable ID of the work item the worker is for. */
    item_id: string | null
    /** The branch piton reset the worker to, and why it chose it. */
    base: WorkerBase
}

/** A worker's base branch and why piton chose it (`Base` in `cli/src/project/worker.rs`). */
export type WorkerBase =
    | { kind: "work"; branch: string; from: "task" | "planned_task" | "parent" }
    | { kind: "default"; branch: string; why: "no_item" | "unknown" | "unrecorded" }
    | { kind: "recorded"; branch: string }

/** A worker and its live sessions. */
export interface WorkerEntry extends WorkerInfo {
    sessions: Array<{ key: number; workspace: string }>
}

/** Why the daemon refused a worker operation (`WorkerRefusal`): its `kind`, and what it carries. */
export type WorkerRefusal = { kind: string } & Record<string, unknown>

/** What the daemon answered a worker request with. */
export type WorkerOutcome<T> =
    | { kind: "done"; value: T }
    | { kind: "refused"; refusal: WorkerRefusal }
    /** Not done: the user denied it or didn't answer, or `[workers.permissions]` turns it off. */
    | { kind: "notDone"; reason: string }

type WorkerLine =
    | { type: "worker_created"; worker: WorkerInfo }
    | { type: "workers"; workers: WorkerEntry[] }
    | { type: "worker_deleted"; stopped: number; warning: string | null }
    | { type: "worker_refused"; refusal: WorkerRefusal }
    | { type: "not_done"; reason: string }
    | { type: "ended" }

function workerRequest<T>(
    session: SessionChannel,
    request: { type: string } & Record<string, unknown>,
    done: (line: WorkerLine) => T | undefined,
    signal?: AbortSignal,
): Promise<WorkerOutcome<T>> {
    return send<WorkerLine, WorkerOutcome<T>>(
        session,
        request,
        (line) => {
            switch (line.type) {
                case "worker_refused":
                    return { done: { kind: "refused", refusal: line.refusal } }
                case "not_done":
                    return { done: { kind: "notDone", reason: line.reason } }
                case "ended":
                    throw new Error("the session ended before the daemon answered")
                case "worker_created":
                case "workers":
                case "worker_deleted": {
                    const value = done(line)
                    if (value === undefined)
                        throw new Error(`piton's daemon answered ${request.type} with ${line.type}`)
                    return { done: { kind: "done", value } }
                }
            }
        },
        signal,
    )
}

/**
 * Asks the daemon to create a worker of this session's source. The daemon decides from `[workers.permissions]
 * create_by_agent` and asks the user when it says so; waits as long as the user takes.
 */
export function createWorker(
    session: SessionChannel,
    request: { name: string; label?: string; item_id?: string },
    signal?: AbortSignal,
): Promise<WorkerOutcome<WorkerInfo>> {
    return workerRequest(
        session,
        { type: "worker_create", ...request },
        (line) => (line.type === "worker_created" ? line.worker : undefined),
        signal,
    )
}

/** This session's source's workers, with their live sessions. Never asks. */
export function listWorkers(session: SessionChannel, signal?: AbortSignal): Promise<WorkerOutcome<WorkerEntry[]>> {
    return workerRequest(
        session,
        { type: "worker_list" },
        (line) => (line.type === "workers" ? line.workers : undefined),
        signal,
    )
}

/**
 * Asks the daemon to delete one of this session's source's workers, as `[workers.permissions] delete_by_agent` says.
 * Its sessions stop; when this session runs in it, this session ends.
 */
export function deleteWorker(
    session: SessionChannel,
    worker: string,
    signal?: AbortSignal,
): Promise<WorkerOutcome<{ stopped: number; warning: string | null }>> {
    return workerRequest(
        session,
        { type: "worker_delete", path: path.resolve(worker) },
        (line) => (line.type === "worker_deleted" ? { stopped: line.stopped, warning: line.warning } : undefined),
        signal,
    )
}

// Work relations (`cli/src/agent/relations.rs`): the workflow tools record what they make and the state they set, and
// read an entity back. Directories are absolute on the wire; the daemon answers with them relative to the source's
// `.piton/.local/`.

/** A tracker item's stable ID: `github:<owner>/<repo>#<n>` (lowercased names), `linear:issue:<uuid>`, `linear:project:<uuid>`. */
export type TrackerItemId = string

/** A tracker item's facts as last seen. */
export interface TrackerItem {
    id: TrackerItemId
    reference?: string
    title: string
    url?: string
}

/** A parent's branches. */
export interface ParentBranches {
    base: string
    umbrella?: string
    relation: "none" | "umbrella"
}

/** A started entity's kind with its branch contract. */
export type WorkflowEntityShape =
    | { kind: "epic"; branches: ParentBranches }
    | { kind: "task"; branch: { name: string; start: string; target: string } }
    | { kind: "parent_task"; branches: ParentBranches }

/** What an entity is for: a tracker item, or nothing (a local Task, with its own title). */
export type WorkflowEntityOwner = { kind: "tracked"; item: TrackerItem } | { kind: "local"; title: string }

/** A started entity's workflow state: the workflows' own, which the daemon stores whole and never reads inside. */
export type WorkflowState = Record<string, unknown>

/** A value as last known, with where it came from and when. */
export interface Kept<T> {
    value: T
    source: { kind: "intent"; session: number } | { kind: "read" }
    at: number
}

export type Lifecycle = "backlog" | "todo" | "in_progress" | "in_review" | "done" | "canceled"
export type RelationPhase = "planning" | "execution" | "self_review"
export type PullState = "open" | "draft" | "merged" | "closed"

export interface TrackerItemView extends TrackerItem {
    status?: Kept<{ kind: "lifecycle"; lifecycle: Lifecycle } | { kind: "unmapped"; name: string }>
    phase?: Kept<RelationPhase | null>
}

export interface PullRequestView {
    repository: string
    number: number
    url: string
    head: string
    target: string
    part?: { order: number; title: string }
    state?: Kept<PullState>
    checks?: Kept<unknown>
}

/** A workflow entity and its relations, as stored. */
export type WorkflowEntityView = (
    | { state: "planned" }
    | { state: "started"; directory: string; shape: WorkflowEntityShape; workflow: WorkflowState; revision: number }
) & {
    owner: { kind: "tracked"; item: TrackerItemView } | { kind: "local"; title: string }
    plan?: string
    parent?: { item: TrackerItemId; kind: "epic" | "parent_task"; reference?: string; directory?: string }
    children: Array<TrackerItemView & { directory?: string }>
    pull_requests: PullRequestView[]
    sessions: number[]
}

/** A started workflow entity, as the source's list shows it. */
export interface WorkflowEntitySummary {
    directory: string
    shape: WorkflowEntityShape
    item?: TrackerItemId
    /** Its item's reference (`#12`, `ENG-12`), as last seen. */
    reference?: string
}

/** Why the daemon refused a relation request (`RelationRefusal`); nothing changed. */
export type RelationRefusal =
    | { why: "outside_shared"; directory: string }
    | { why: "workflow_entity_conflict"; directory: string; item: TrackerItemId }
    | { why: "unknown_workflow_entity" }
    | { why: "unknown_tracker_item"; item: TrackerItemId }
    | { why: "unknown_pull_request"; repository: string; number: number }
    | { why: "unknown_parent"; item: TrackerItemId }
    | { why: "parent_is_not_a_parent"; item: TrackerItemId }
    | { why: "local_not_task" }
    | { why: "tracker_item_elsewhere"; item: TrackerItemId }
    | { why: "child_missing"; item: TrackerItemId }
    | { why: "not_a_part_task" }
    | { why: "pull_request_elsewhere"; repository: string; number: number }
    | { why: "stale_state"; revision: number | null }

/** The daemon refused a relation request. */
export class RelationRefused extends Error {
    constructor(
        readonly refusal: RelationRefusal,
        message: string,
    ) {
        super(message)
        this.name = "RelationRefused"
    }
}

/** A started workflow entity's facts and workflow state, as `workflow_entity_started` and `workflow_entity_changed` carry them. */
export interface WorkflowEntityFacts {
    directory: string
    owner: WorkflowEntityOwner
    shape: WorkflowEntityShape
    parent?: TrackerItemId
    workflow: WorkflowState
    /** The revision read: none only for an entity not started yet. */
    revision?: number
    /** `workflow_entity_changed` only: the entity's current directory, for a change that moves it and replaces its item. */
    from?: string
}

/** A relation request as it goes on the wire. */
export type RelationRequest =
    | ({ type: "workflow_entity_started" | "workflow_entity_changed" } & WorkflowEntityFacts)
    | { type: "workflow_entity_workflow"; directory: string; revision: number; workflow: WorkflowState }
    | { type: "plan_published"; directory: string; url: string }
    | { type: "children_planned"; parent: TrackerItemId; children: TrackerItem[] }
    | {
          type: "pull_request_recorded"
          directory: string
          repository: string
          number: number
          url: string
          head: string
          target: string
          part?: { title: string }
      }
    | { type: "pull_request_forgotten"; directory: string; repository: string; number: number }
    | { type: "tracker_item_status"; item: TrackerItemId; status: Lifecycle }
    | { type: "tracker_item_phase"; item: TrackerItemId; phase: RelationPhase | null }
    | { type: "pull_request_state"; repository: string; number: number; state: PullState }
    | {
          type: "relations"
          by: { kind: "directory"; directory: string } | { kind: "tracker_item"; item: TrackerItemId }
      }
    | { type: "workflow_entities" }

/** What the daemon answers a relation request with. */
export type RelationLine =
    | { type: "relations"; workflow_entity: WorkflowEntityView }
    | { type: "workflow_entities"; workflow_entities: WorkflowEntitySummary[] }
    | { type: "tracker_item"; tracker_item: TrackerItemView }
    | { type: "pull_request"; pull_request: PullRequestView }
    | { type: "refused_relation"; refusal: RelationRefusal; message: string }
    | { type: "failed"; message: string }
    | { type: "ended" }

/** Sends one relation request and resolves with the daemon's answer line: the channel, or a test's fake daemon. */
export type RelationTransport = (request: RelationRequest) => Promise<RelationLine>

/** The transport over a session's channel. */
export function channelRelationTransport(session: SessionChannel): RelationTransport {
    return (request) => send<RelationLine, RelationLine>(session, { ...request }, (line) => ({ done: line }))
}

/** A transport for the requests about one source checkout's entities (a test's fake daemon keeps each apart). */
export type RelationTransports = (source: string) => RelationTransport

let relationOverride: RelationTransports | undefined

/** Replaces the relation transport with a test's fake daemon; `undefined` restores the session's channel. */
export function setRelationTransport(transports: RelationTransports | undefined): void {
    relationOverride = transports
}

/**
 * This process's relation transport for `source`. The daemon answers for the session's own source whatever `source`
 * says; outside a Piton session there's no transport, so `who` can't run.
 */
export function relationTransport(who: string, source: string): RelationTransport {
    if (relationOverride) return relationOverride(source)
    const current = channel()
    switch (current.kind) {
        case "session":
            return channelRelationTransport(current)
        case "noSession":
            throw new Error(`${who} need a Piton session: run pi through piton (piton start, or one of the apps)`)
    }
}

/** The answer's value, or the refusal or failure as an error. */
function relationAnswer<T>(
    line: RelationLine,
    request: RelationRequest,
    pick: (
        line: Extract<RelationLine, { type: "relations" | "workflow_entities" | "tracker_item" | "pull_request" }>,
    ) => T | undefined,
): T {
    switch (line.type) {
        case "refused_relation":
            throw new RelationRefused(line.refusal, `piton's daemon refused ${request.type}: ${line.message}`)
        case "failed":
            throw new Error(`piton's daemon couldn't answer ${request.type}: ${line.message}`)
        case "ended":
            throw new Error("the session ended")
        case "relations":
        case "workflow_entities":
        case "tracker_item":
        case "pull_request": {
            const value = pick(line)
            if (value === undefined) throw new Error(`piton's daemon answered ${request.type} with ${line.type}`)
            return value
        }
    }
}

/** The daemon's work relations, through one transport. Directories go absolute. */
export class Relations {
    constructor(private readonly transport: RelationTransport) {}

    private async workflowEntity(request: RelationRequest): Promise<WorkflowEntityView> {
        return relationAnswer(await this.transport(request), request, (line) =>
            line.type === "relations" ? line.workflow_entity : undefined,
        )
    }

    private async trackerItem(request: RelationRequest): Promise<TrackerItemView> {
        return relationAnswer(await this.transport(request), request, (line) =>
            line.type === "tracker_item" ? line.tracker_item : undefined,
        )
    }

    /** A workflow entity started, or started again, in this session, which takes its item up. */
    workflowEntityStarted(facts: Omit<WorkflowEntityFacts, "from">): Promise<WorkflowEntityView> {
        return this.workflowEntity({
            ...facts,
            type: "workflow_entity_started",
            directory: path.resolve(facts.directory),
        })
    }

    /** A started entity's branch, kind, parent, directory, or title changed, over the revision read. */
    workflowEntityChanged(facts: WorkflowEntityFacts & { revision: number }): Promise<WorkflowEntityView> {
        return this.workflowEntity({
            ...facts,
            type: "workflow_entity_changed",
            directory: path.resolve(facts.directory),
            ...(facts.from ? { from: path.resolve(facts.from) } : {}),
        })
    }

    /** A started entity's workflow state, over the revision read. */
    workflowEntityWorkflow(directory: string, revision: number, workflow: WorkflowState): Promise<WorkflowEntityView> {
        return this.workflowEntity({
            type: "workflow_entity_workflow",
            directory: path.resolve(directory),
            revision,
            workflow,
        })
    }

    planPublished(directory: string, url: string): Promise<WorkflowEntityView> {
        return this.workflowEntity({ type: "plan_published", directory: path.resolve(directory), url })
    }

    childrenPlanned(parent: TrackerItemId, children: TrackerItem[]): Promise<WorkflowEntityView> {
        return this.workflowEntity({ type: "children_planned", parent, children })
    }

    pullRequestRecorded(
        pullRequest: Omit<Extract<RelationRequest, { type: "pull_request_recorded" }>, "type">,
    ): Promise<WorkflowEntityView> {
        return this.workflowEntity({
            ...pullRequest,
            type: "pull_request_recorded",
            directory: path.resolve(pullRequest.directory),
        })
    }

    pullRequestForgotten(directory: string, repository: string, number: number): Promise<WorkflowEntityView> {
        return this.workflowEntity({
            type: "pull_request_forgotten",
            directory: path.resolve(directory),
            repository,
            number,
        })
    }

    trackerItemStatus(item: TrackerItemId, status: Lifecycle): Promise<TrackerItemView> {
        return this.trackerItem({ type: "tracker_item_status", item, status })
    }

    trackerItemPhase(item: TrackerItemId, phase: RelationPhase | null): Promise<TrackerItemView> {
        return this.trackerItem({ type: "tracker_item_phase", item, phase })
    }

    async pullRequestState(repository: string, number: number, state: PullState): Promise<PullRequestView> {
        const request: RelationRequest = { type: "pull_request_state", repository, number, state }
        return relationAnswer(await this.transport(request), request, (line) =>
            line.type === "pull_request" ? line.pull_request : undefined,
        )
    }

    /** The workflow entity at `directory`. */
    byDirectory(directory: string): Promise<WorkflowEntityView> {
        return this.workflowEntity({ type: "relations", by: { kind: "directory", directory: path.resolve(directory) } })
    }

    /** The workflow entity for tracker item `item` in this source, or undefined when none is recorded. */
    async byTrackerItem(item: TrackerItemId): Promise<WorkflowEntityView | undefined> {
        try {
            return await this.workflowEntity({ type: "relations", by: { kind: "tracker_item", item } })
        } catch (error) {
            if (error instanceof RelationRefused && error.refusal.why === "unknown_workflow_entity") return undefined
            throw error
        }
    }

    /** The source's started workflow entities. */
    async workflowEntities(): Promise<WorkflowEntitySummary[]> {
        const request: RelationRequest = { type: "workflow_entities" }
        return relationAnswer(await this.transport(request), request, (line) =>
            line.type === "workflow_entities" ? line.workflow_entities : undefined,
        )
    }
}

/** This process's relations for `source`. Outside a Piton session, `who` can't run. */
export function relations(source: string, who = "workflow tools"): Relations {
    return new Relations(relationTransport(who, source))
}

/** How a run ended, for the caller. */
export type RunEnd = { kind: "exited"; code: number } | { kind: "timedOut" } | { kind: "notRun"; reason: string }

/**
 * Sends a run request and streams the daemon's answer: every line but the last to `onLine`. Resolves with how it ended:
 * the exit code, a timeout, or why it didn't run (denied, unanswered, refused by the session). Rejects when the daemon
 * couldn't run it, or `signal` stops it (the daemon kills it).
 */
export function run(
    session: SessionChannel,
    request: RunRequest,
    onLine: (line: Extract<RunLine, { type: "ran" | "output" | "blocks" | "blocked" | "not_rerun" }>) => void,
    signal?: AbortSignal,
): Promise<RunEnd> {
    return send<RunLine, RunEnd>(
        session,
        { type: "run", ...request },
        (line) => {
            switch (line.type) {
                case "exit":
                    return { done: { kind: "exited", code: line.code } }
                case "timed_out":
                    return { done: { kind: "timedOut" } }
                case "not_run":
                    return { done: { kind: "notRun", reason: line.reason } }
                case "error":
                    throw new Error(`piton's daemon couldn't run it: ${line.message}`)
                case "ran":
                case "output":
                case "blocks":
                case "blocked":
                case "not_rerun":
                    onLine(line)
                    return undefined
            }
        },
        signal,
    )
}

/** How a queued message is delivered: a steer at the next turn boundary, a follow-up when the run would stop. */
export type QueueLane = "steer" | "follow_up"

/** One of pi's boundaries: a turn ended, the run would stop, or the run settled. */
export type QueueBoundary = "turn_end" | "agent_end" | "settled"

/** How the turn or run before a boundary ended. */
export type QueueEnded = "normally" | "aborted" | "error" | "length"

/** An image block as pi takes it. */
export interface PiImage {
    type: "image"
    data: string
    mimeType: string
}

/** The one message to hand pi at a boundary: `deliverAs` is pi's (`steer` or `followUp`). */
export interface QueueHandover {
    deliver_as: "steer" | "followUp"
    text: string
    images: PiImage[]
}

type QueueLine = { type: "added" } | { type: "next"; handover: QueueHandover | null } | { type: "ended" }

/** Hands the daemon a message pi would have queued: the daemon holds it until its boundary. */
export function queueAdd(session: SessionChannel, lane: QueueLane, text: string, images: PiImage[]): Promise<void> {
    return send<QueueLine, void>(session, { type: "queue", op: { kind: "add", lane, text, images } }, (line) => {
        switch (line.type) {
            case "added":
                return { done: undefined }
            case "next":
                throw new Error("piton's daemon answered an add with a hand-off")
            case "ended":
                throw new Error("the session ended")
        }
    })
}

/** Asks the daemon for the message to hand pi at `boundary`, after a turn or run that `ended` so. */
export function queueNext(
    session: SessionChannel,
    boundary: QueueBoundary,
    ended: QueueEnded,
): Promise<QueueHandover | undefined> {
    return send<QueueLine, QueueHandover | undefined>(
        session,
        { type: "queue", op: { kind: "next", boundary, ended } },
        (line) => {
            switch (line.type) {
                case "next":
                    return { done: line.handover ?? undefined }
                case "added":
                    throw new Error("piton's daemon answered a boundary with an add")
                case "ended":
                    return { done: undefined }
            }
        },
    )
}
