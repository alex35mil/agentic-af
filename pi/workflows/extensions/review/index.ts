import * as fs from "node:fs"
import * as path from "node:path"

import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent"
import { Type, type Static } from "typebox"
import { compile, parse } from "../../../extensions/__lib/schema.js"
import { workflowTools } from "../__lib/tools.js"

import * as project from "../../../extensions/__lib/project.js"
import { PITON_DIR } from "../../../extensions/__lib/settings.js"
import { isBaseRuleActive } from "../../../extensions/__lib/rules.js"
import { completionArtifact, EPIC_ROOT, TASK_ROOT, type DeliverableKind } from "../__lib/domain.js"
import {
    entityLabel,
    LOCAL_REVIEWS_DIR,
    LOCAL_NOTES_FILE,
    type ParentEntityStatus,
    readEntityStatus,
    readPendingEntries,
    type DeliverableStatus,
    requireDelivery,
    resolveEntityPath,
    taskParent,
} from "../__lib/entity.js"
import { assertParentTasksParse, listsParentTasks, type Parent, parentPlan, readParent } from "../__lib/parent.js"
import * as Git from "../../../extensions/__lib/git.js"
import { assertArtifactPersistencePrepared, readProjectPolicies as readPolicies } from "../__lib/project-config.js"
import {
    CANDIDATE_FILE,
    isFailedOutcome,
    lastValidReviewRound,
    readReviewCycle,
    readReviewOutcome,
    readReviewRounds,
    REVIEW_PHASES,
    reviewRoundName,
    type ReviewPhase,
    writeReviewPass,
} from "../__lib/review-rounds.js"
import { branchDiff } from "../../../extensions/review/engine/diff.js"
import { reviewAgentOutputInstructions, ReviewResponseSchema } from "../../../extensions/review/engine/findings.js"
import { reviewerEnvironment } from "../../../extensions/review/engine/model.js"
import {
    fence,
    MAX_EMBEDDED_FILE_BYTES,
    readOptional,
    REVIEW_CREDIBLE_CASE_INSTRUCTIONS,
    REVIEW_DOCUMENT_INSTRUCTIONS,
    REVIEW_GIT_INSTRUCTIONS,
    truncate,
} from "../../../extensions/review/engine/prompt.js"
import {
    executeReviewRound,
    recordEntityResponses,
    renderReviewRoundResult,
    REVIEW_REPORT_FILE,
    reviewRoundDetails,
} from "../../../extensions/review/engine/round.js"
import { registerPullRequestReview } from "./pull-request.js"
import { buildEpicReviewPrompt } from "./epic.js"
import {
    chooseReviewPass,
    NO_PASS_PROMPT,
    type PassPrompt,
    reviewPassNotice,
    reviewPassPrompt,
    reviewPassRecord,
    type RoundPass,
} from "./pass.js"
import {
    CODE_STRUCTURE_RULE,
    FINAL_CODE_LAYOUT_CHECKS,
    parentTaskListChecks,
    PLAN_CODE_LAYOUT_CHECKS,
    PLAN_COMMIT_STEP_CHECKS,
    REVIEW_AUTHORITY_INSTRUCTIONS,
} from "./checks.js"

/** Review categories whose rounds copy the reviewed document into `candidate.md`. */
type SnapshotPhase = "plan" | "final"
type ReviewEntity = "epic" | "task"

/**
 * A merge conflict between a Deliverable branch and its target, as a `conflict-plan` round saw it.
 * `preMergeBase` is the branch commit the target merges into: the branch head, or, when replanning
 * after a committed but unpushed merge of this target, that merge's first parent.
 */
export interface ConflictRecord {
    branch: string
    target: string
    preMergeBase: string
    targetSha: string
    resolution: string
}

/** What a Deliverable review round reviews, with the inputs only its category carries. */
export type DeliverableReviewRound =
    | { phase: "plan"; planSnapshot: string }
    | { phase: "interim"; subject?: string }
    | { phase: "final"; completionSnapshot: string }
    | { phase: "conflict-plan"; conflict: ConflictRecord; record: string }
    | { phase: "conflict-merge"; conflict: ConflictRecord; merge: string; checks: string; record: string }

const CONFLICT_RECORD_FILE = "conflict.json"
const MERGE_RECORD_FILE = "merge.json"
const Sha = Type.String({ pattern: "^[0-9a-f]{40,64}$" })
const ConflictRecordSchema = Type.Object(
    {
        branch: Type.String({ minLength: 1 }),
        target: Type.String({ minLength: 1 }),
        preMergeBase: Sha,
        targetSha: Sha,
        resolution: Type.String({ minLength: 1 }),
    },
    { additionalProperties: false },
)
const ConflictRecordValidator = compile(ConflictRecordSchema)

const optionalReviewerProperties = {
    instructions: Type.Optional(Type.String({ description: "Extra review instructions" })),
    model: Type.Optional(Type.String({ description: "The reviewer's model pattern" })),
}

const subjectProperty = Type.String({ description: "interim: what to review" })
// The plan's required parts are in `conflicts.md`; the description names them for the call.
const resolutionProperty = Type.String({
    minLength: 1,
    description:
        "conflict-plan: how each conflicting file is resolved, plus Target changes to keep (each target commit's SHA, PR, and what survives)",
})
const checksProperty = Type.String({
    minLength: 1,
    description: "conflict-merge: each check run on the merged tree, with its result",
})
// Only the categories whose finished cycle doesn't restart freely take it.
const newReviewProperty = Type.String({
    minLength: 1,
    description: "plan and final, after their cycle finished: what changed that needs another review",
})

// One strict object per Deliverable review category, so each input exists only where it's used.
function deliverableRequests(directory: string) {
    const base = { entity: Type.Literal("task"), entityDir: Type.String({ description: directory }) }
    const strict = { additionalProperties: false } as const
    return [
        Type.Object(
            {
                ...base,
                phase: Type.Literal("plan"),
                newReview: Type.Optional(newReviewProperty),
                ...optionalReviewerProperties,
            },
            strict,
        ),
        Type.Object(
            {
                ...base,
                phase: Type.Literal("interim"),
                subject: Type.Optional(subjectProperty),
                ...optionalReviewerProperties,
            },
            strict,
        ),
        Type.Object(
            {
                ...base,
                phase: Type.Literal("final"),
                newReview: Type.Optional(newReviewProperty),
                ...optionalReviewerProperties,
            },
            strict,
        ),
        Type.Object(
            {
                ...base,
                phase: Type.Literal("conflict-plan"),
                resolution: resolutionProperty,
                ...optionalReviewerProperties,
            },
            strict,
        ),
        Type.Object(
            { ...base, phase: Type.Literal("conflict-merge"), checks: checksProperty, ...optionalReviewerProperties },
            strict,
        ),
    ] as const
}

// An Epic's rounds: its plan, and, with an umbrella branch, the conflict rounds of merging its base into it and the
// final round before it ships.
const EPIC_PHASES = ["plan", "final", "conflict-plan", "conflict-merge"] as const
const EPIC_DIRECTORY = `Epic directory under ${EPIC_ROOT}/`
function epicRequests() {
    const base = { entity: Type.Literal("epic"), entityDir: Type.String({ description: EPIC_DIRECTORY }) }
    const strict = { additionalProperties: false } as const
    return [
        Type.Object(
            {
                ...base,
                phase: Type.Literal("plan"),
                newReview: Type.Optional(newReviewProperty),
                ...optionalReviewerProperties,
            },
            strict,
        ),
        Type.Object(
            {
                ...base,
                phase: Type.Literal("final"),
                newReview: Type.Optional(newReviewProperty),
                ...optionalReviewerProperties,
            },
            strict,
        ),
        Type.Object(
            {
                ...base,
                phase: Type.Literal("conflict-plan"),
                resolution: resolutionProperty,
                ...optionalReviewerProperties,
            },
            strict,
        ),
        Type.Object(
            { ...base, phase: Type.Literal("conflict-merge"), checks: checksProperty, ...optionalReviewerProperties },
            strict,
        ),
    ] as const
}
const EpicToolParameters = Type.Object(
    {
        entityDir: Type.String({ description: EPIC_DIRECTORY }),
        phase: Type.Enum(EPIC_PHASES, { type: "string" }),
        resolution: Type.Optional(resolutionProperty),
        checks: Type.Optional(checksProperty),
        newReview: Type.Optional(newReviewProperty),
        ...optionalReviewerProperties,
    },
    { additionalProperties: false },
)
const TASK_DIRECTORY = "The Task's directory"

export const ReviewRequestSchema = Type.Union([...epicRequests(), ...deliverableRequests(TASK_DIRECTORY)])
export const ReviewRequestValidator = compile(ReviewRequestSchema)
type ReviewAgentParams = Static<typeof ReviewRequestSchema>

// Tool roots must be plain objects, so each tool declares every input flat; parsing into
// `ReviewRequestSchema` then rejects inputs its category doesn't take.
function deliverableToolParameters(directory: string) {
    return Type.Object(
        {
            entityDir: Type.String({ description: directory }),
            phase: Type.Enum(REVIEW_PHASES, { type: "string" }),
            subject: Type.Optional(subjectProperty),
            resolution: Type.Optional(resolutionProperty),
            checks: Type.Optional(checksProperty),
            newReview: Type.Optional(newReviewProperty),
            ...optionalReviewerProperties,
        },
        { additionalProperties: false },
    )
}

export const RecordReviewResponseSchema = Type.Object(
    {
        entityDir: Type.String({ description: "Epic or Task directory" }),
        phase: Type.Enum(REVIEW_PHASES, { type: "string" }),
        round: Type.Integer({ minimum: 1 }),
        responses: Type.Array(ReviewResponseSchema, {
            description:
                "Only the findings you reject or that need the user's decision. Accepted findings need no record.",
        }),
    },
    { additionalProperties: false },
)
export const RecordReviewResponseValidator = compile(RecordReviewResponseSchema)
type RecordReviewResponseParams = Static<typeof RecordReviewResponseSchema>

interface ParentContext {
    parent: Parent
    content: string
}

const PASS_MODEL =
    "The tool chooses the pass from the saved rounds: a review, or, after a blocked review, one verification pass limited to the fixes. A finished plan or final cycle needs newReview for another review."

export default function (pi: ExtensionAPI) {
    const tools = workflowTools(pi, "reviews")
    registerPullRequestReview(pi)
    const reviews = [
        ["epic", EpicToolParameters],
        ["task", deliverableToolParameters(TASK_DIRECTORY)],
    ] as const
    for (const [entity, parameters] of reviews) {
        const validator = compile(parameters)
        tools.registerTool(
            {
                name: `review_${entity}`,
                label: `review_${entity}`,
                description:
                    entity === "epic"
                        ? `Run one Epic review round: plan (epic.md), or, for an Epic with an umbrella branch, final (its result.md, with the umbrella branch's diff against its base, before it ships), conflict-plan (required resolution: how merging its base into the umbrella branch resolves the conflicts), and conflict-merge (the committed merge, against the approved resolution). ${PASS_MODEL} Persists one numbered local review round.`
                        : "Run one Task review round: plan (plan.md), interim, final (result.md or report.md with the branch diff), conflict-plan, or conflict-merge. After a blocked round, the next call verifies the fixes.",
                parameters,

                async execute(_toolCallId, params, signal, onUpdate, ctx) {
                    const input: ReviewAgentParams = parse(ReviewRequestValidator, {
                        ...parse(validator, params),
                        entity,
                    })
                    assertArtifactPersistencePrepared(ctx.cwd)
                    const entityDir = resolveEntityDir(ctx.cwd, input.entityDir)
                    const phase = input.phase

                    if (!fs.existsSync(entityDir)) {
                        return textResult(`Entity directory does not exist: ${path.relative(ctx.cwd, entityDir)}`, true)
                    }
                    await assertReviewEntity(entityDir, input.entity)
                    await assertReviewPreconditions(entityDir, phase)
                    const pass = chooseReviewPass(
                        readReviewCycle(entityDir, phase),
                        phase,
                        "newReview" in input ? input.newReview : undefined,
                    )
                    const subject =
                        input.entity === "epic" && input.phase === "plan"
                            ? ({ entity: "epic" } as const)
                            : ({
                                  entity: "deliverable",
                                  prepared: await prepareDeliverableRound(ctx.cwd, entityDir, input),
                              } as const)
                    // The reference for an Epic review's Task-marker check: the text the last valid round saw.
                    const previousEpic = lastValidReviewRound(entityDir, phase)

                    const round = nextReviewRound(entityDir, phase)
                    const reviewRoundDir = await createReviewRoundDirectory(entityDir, phase, round)
                    writeReviewPass(reviewRoundDir, reviewPassRecord(pass))
                    const requestPath = path.join(reviewRoundDir, "request.md")

                    let snapshotPath: string | undefined
                    let prompt: string
                    if (subject.entity === "epic") {
                        snapshotPath = await snapshotCandidate(entityDir, "epic.md", "plan", round)
                        prompt = await buildEpicReviewPrompt(ctx, entityDir, snapshotPath, {
                            pass: await reviewPassPrompt(entityDir, phase, pass, snapshotPath),
                            previousCandidate: previousEpic
                                ? await readOptional(path.join(previousEpic.directory, CANDIDATE_FILE))
                                : "",
                            instructions: input.instructions,
                        })
                    } else {
                        const reviewRound = await snapshotDeliverableRound(entityDir, subject.prepared, round)
                        snapshotPath = deliverableRoundSnapshot(reviewRound)
                        const passPrompt = await reviewPassPrompt(entityDir, phase, pass, candidateOf(reviewRound))
                        prompt = await (async () => {
                            switch (reviewRound.phase) {
                                case "final":
                                case "conflict-plan":
                                case "conflict-merge":
                                    if (await isParentDirectory(entityDir))
                                        return buildParentBranchPrompt(
                                            ctx,
                                            entityDir,
                                            reviewRound,
                                            input.instructions,
                                            passPrompt,
                                        )
                                    break
                                case "plan":
                                case "interim":
                                    break
                            }
                            return buildDeliverableReviewPrompt(
                                ctx,
                                entityDir,
                                reviewRound,
                                input.instructions,
                                passPrompt,
                            )
                        })()
                    }
                    onUpdate?.(textResult(`Review agent started: ${path.relative(ctx.cwd, requestPath)}`))

                    const { report } = await executeReviewRound({
                        environment: reviewerEnvironment(pi, ctx.modelRegistry),
                        cwd: ctx.cwd,
                        directory: reviewRoundDir,
                        additionalFiles: snapshotPath ? [snapshotPath] : [],
                        prompt,
                        signal,
                        model: input.model,
                        agentName: `${input.entity}-review`,
                        progressLabel: `${input.entity === "epic" ? "Epic" : "Deliverable"} review agent`,
                        toolset: "filesAndGit",
                        onUpdate: (update) => onUpdate?.(textResult(update)),
                    }).catch((error: unknown) => {
                        const message = error instanceof Error ? error.message : String(error)
                        const failedGate = failedReviewGate(entityDir, phase, round)
                        throw new Error(failedGate ? `${message}\n\n${formatFailedReviewPause(failedGate)}` : message)
                    })

                    const notice = [passLine(pass), reviewPassNotice(pass, report.signoff, report.findings.length)]
                        .filter((part) => part !== undefined)
                        .join("\n\n")
                    return textResult(
                        renderReviewRoundResult(report, round, notice),
                        false,
                        reviewRoundDetails(report, { pass: reviewPassRecord(pass) }),
                    )
                },
            },
            // Every Task runs two to four rounds, so review_task is listed: no schema lookup per Task.
            { listed: entity === "task" },
        )
    }

    tools.registerTool({
        name: "record_review_response",
        label: "record_review_response",
        description:
            "Record the findings of an Epic or Task review round that you reject or that need the user's decision, each with a plain explanation. Accepted findings need no record. The verification pass and later reviews read this record. Calling it again replaces the round's record.",
        parameters: RecordReviewResponseSchema,

        async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
            const input: RecordReviewResponseParams = parse(RecordReviewResponseValidator, params)
            assertArtifactPersistencePrepared(ctx.cwd)
            const entityDir = resolveEntityDir(ctx.cwd, input.entityDir)
            const status = await readEntityStatus(entityDir)
            switch (status.entity) {
                case "epic":
                case "parentTask":
                    assertParentPhase(status, input.phase)
                    break
                case "task":
                    break
            }

            const roundName = reviewRoundName(input.phase, input.round)
            const roundDir = path.join(entityDir, LOCAL_REVIEWS_DIR, roundName)
            if (!fs.existsSync(path.join(roundDir, REVIEW_REPORT_FILE)))
                throw new Error(`review report does not exist: ${roundName}`)
            await recordEntityResponses(roundDir, input.responses)
            return textResult(`Recorded ${input.responses.length} response(s) for ${roundName}.`, false, {
                round: roundName,
                responseCount: input.responses.length,
            })
        },
    })
}

function passLine(pass: RoundPass): string {
    switch (pass.kind) {
        case "review":
            return "**Pass:** review"
        case "verification":
            return `**Pass:** verification of ${pass.of.entry}`
    }
}

function resolveEntityDir(cwd: string, raw: string): string {
    const root = project.resolveRootDir(cwd)
    return resolveEntityPath(root, cwd, raw)
}

/**
 * Every input a review round needs, checked before the round directory exists, so a rejected
 * review leaves `reviews/` unchanged and doesn't consume a round number.
 */
export async function assertReviewPreconditions(directory: string, phase: ReviewPhase): Promise<void> {
    const status = await readEntityStatus(directory)
    // A Task's parent Epic needs no check here: reading its metadata already requires it.
    switch (status.entity) {
        case "epic":
            assertParentPhase(status, phase)
            switch (phase) {
                case "plan":
                    break
                // Conflict rounds check repository state in `prepareConflictRound`.
                case "conflict-plan":
                case "conflict-merge":
                    return
                case "final":
                    return assertFinalInputs(directory, entityLabel(status), "result.md", "the Epic")
                case "interim":
                    throw new Error("unreachable: assertParentPhase refuses it")
            }
            if (!fs.existsSync(path.join(directory, "brief.md")))
                throw new Error(`${entityLabel(status)} review requires brief.md`)
            if (!fs.existsSync(path.join(directory, "epic.md")))
                throw new Error(`${entityLabel(status)} review requires epic.md`)
            if (phase === "plan")
                assertParentTasksParse(fs.readFileSync(path.join(directory, "epic.md"), "utf-8"), "epic")
            return
        case "parentTask":
            assertParentPhase(status, phase)
            if (phase === "final")
                return assertFinalInputs(directory, entityLabel(status), "result.md", "the parent Task")
            break
        case "task":
            break
    }
    switch (phase) {
        case "plan":
            if (!fs.existsSync(path.join(directory, "plan.md")))
                throw new Error(`${entityLabel(status)} plan review requires plan.md`)
            // A Task's plan may list subtasks, which acceptance parses.
            assertParentTasksParse(fs.readFileSync(path.join(directory, "plan.md"), "utf-8"), "parentTask")
            return
        case "interim":
        // Conflict rounds check repository state in `prepareConflictRound`.
        case "conflict-plan":
        case "conflict-merge":
            return
        case "final":
            break
    }
    assertFinalInputs(directory, entityLabel(status), completionArtifact(status.kind), status.kind)
}

/** A final round needs no unchecked pending entries and a non-empty completion artifact. */
function assertFinalInputs(directory: string, label: string, artifact: ReviewedDocument, owner: string): void {
    const pendingEntries = readPendingEntries(directory)
    if (pendingEntries.length > 0)
        throw new Error(
            `${label} final review requires zero unchecked pending entries; unresolved entries: ${pendingEntries.map(({ line }) => `line ${line}`).join(", ")}`,
        )
    const content = fs.existsSync(path.join(directory, artifact))
        ? fs.readFileSync(path.join(directory, artifact), "utf-8")
        : ""
    if (!content.trim()) throw new Error(`${owner} final review requires a non-empty ${artifact}`)
}

/**
 * A parent's review rounds: its plan, and, with an umbrella branch, the conflict rounds of merging its base into it
 * and the final round before it ships. Its children deliver the rest, so it has no interim round.
 */
function assertParentPhase(status: ParentEntityStatus, phase: ReviewPhase): void {
    const noun = status.entity === "epic" ? "an Epic" : "a parent Task"
    switch (phase) {
        case "plan":
        case "conflict-plan":
        case "conflict-merge":
            return
        case "final":
            if (status.umbrella) return
            throw new Error(
                `${noun} without an umbrella branch has no final review: its children deliver to its base ${status.base}`,
            )
        case "interim":
            throw new Error(
                `${noun} has plan reviews, and conflict and final reviews for its umbrella branch; its children deliver the rest`,
            )
    }
}

async function isParentDirectory(entityDir: string): Promise<boolean> {
    const status = await readEntityStatus(entityDir)
    switch (status.entity) {
        case "epic":
        case "parentTask":
            return true
        case "task":
            return false
    }
}

async function assertReviewEntity(directory: string, expected: ReviewEntity): Promise<void> {
    const status = await readEntityStatus(directory)
    // A parent Task is a Task: review_task reviews its plan, and its phase checks refuse the rest.
    const actual: ReviewEntity = (() => {
        switch (status.entity) {
            case "epic":
                return "epic"
            case "task":
            case "parentTask":
                return "task"
        }
    })()
    if (actual !== expected) {
        throw new Error(`directory contains ${status.entity}, not requested ${expected}: ${directory}`)
    }
}

export async function createReviewRoundDirectory(
    entityDir: string,
    phase: ReviewPhase,
    round: number,
): Promise<string> {
    const reviewsDir = path.join(entityDir, LOCAL_REVIEWS_DIR)
    await fs.promises.mkdir(reviewsDir, { recursive: true })
    const reviewRoundDir = path.join(reviewsDir, reviewRoundName(phase, round))
    await fs.promises.mkdir(reviewRoundDir, { recursive: false })
    return reviewRoundDir
}

export type ReviewedDocument = "epic.md" | "plan.md" | "report.md" | "result.md"

/**
 * The document a snapshot category reviews: the plan, or the completion artifact. A parent's final round reviews the
 * `result.md` for its whole umbrella branch, whatever its Kind.
 */
async function reviewedDocument(entityDir: string, phase: SnapshotPhase): Promise<ReviewedDocument> {
    const status = await readEntityStatus(entityDir)
    switch (status.entity) {
        case "epic":
            switch (phase) {
                case "plan":
                    return "epic.md"
                case "final":
                    return "result.md"
            }
            break
        case "parentTask":
            switch (phase) {
                case "plan":
                    return "plan.md"
                case "final":
                    return "result.md"
            }
            break
        case "task":
            switch (phase) {
                case "plan":
                    return "plan.md"
                case "final":
                    return completionArtifact(status.kind)
            }
    }
    throw new Error("unreachable: every entity and snapshot phase has a document")
}

/**
 * Copies the reviewed document into `reviews/<phase>-NNN/candidate.md`, so the round keeps the text
 * the reviewer saw while the document itself keeps changing.
 */
export async function snapshotCandidate(
    entityDir: string,
    document: ReviewedDocument,
    phase: SnapshotPhase,
    round: number,
): Promise<string> {
    const reviewRoundDir = path.join(entityDir, LOCAL_REVIEWS_DIR, reviewRoundName(phase, round))
    await fs.promises.mkdir(reviewRoundDir, { recursive: true })
    const snapshotPath = path.join(reviewRoundDir, CANDIDATE_FILE)
    const sourcePath = path.join(entityDir, document)
    if (!fs.existsSync(sourcePath)) throw new Error(`Reviewed document does not exist: ${document}`)
    const temporaryPath = `${snapshotPath}.${process.pid}.tmp`
    try {
        await fs.promises.copyFile(sourcePath, temporaryPath)
        await fs.promises.rename(temporaryPath, snapshotPath)
    } finally {
        await fs.promises.rm(temporaryPath, { force: true })
    }
    return snapshotPath
}

function nextReviewRound(entityDir: string, phase: ReviewPhase): number {
    return (readReviewRounds(entityDir, phase).at(-1)?.round ?? 0) + 1
}

/** Consecutive failed rounds that always pause. A failed round returned no valid report and isn't a pass. */
export const FAILED_REVIEW_PAUSE_AFTER = 2

/** Returns the current failure streak when the just-completed failed round reaches the fixed pause limit. */
export function failedReviewGate(entityDir: string, phase: ReviewPhase, completedRound: number): number[] | undefined {
    let failedRounds: number[] = []
    for (const { round, directory: roundDir } of readReviewRounds(entityDir, phase)) {
        if (round > completedRound) break
        const outcome = readReviewOutcome(roundDir)
        if (!outcome) continue
        failedRounds = isFailedOutcome(outcome) ? [...failedRounds, round] : []
    }
    return failedRounds.at(-1) === completedRound && failedRounds.length >= FAILED_REVIEW_PAUSE_AFTER
        ? failedRounds
        : undefined
}

export function formatFailedReviewPause(failedRounds: readonly number[]): string {
    const rounds = failedRounds.map((round) => round.toString().padStart(3, "0")).join(", ")
    return [
        `Review rounds ${rounds} failed in a row without a valid report.`,
        "Stop. Do not run another review in this category yet.",
        "Tell the user which rounds failed and why, and show any unvalidated reviewer output as evidence only, never as a review or signoff.",
        "Then ask the user how to proceed, and wait for their answer.",
    ].join("\n")
}

/** The Task under a Task review: a deliverable Task, or a parent Task (plan rounds only). */
async function reviewedTaskStatus(entityDir: string) {
    const status = await readEntityStatus(entityDir)
    switch (status.entity) {
        case "epic":
            throw new Error(`expected Task status in ${entityDir}`)
        case "task":
        case "parentTask":
            return status
    }
}

/**
 * The branch a Task's review is about: its delivered branch (a whole Task's, or the current part's), or none between
 * parts, when only a plan review can run.
 */
function deliverableBranches(
    status: DeliverableStatus,
): { state: "branch"; name: string; target: string; part: boolean } | { state: "between"; target: string } {
    const current = status.parts?.current
    if (!current) return { state: "branch", name: status.branch.name, target: status.branch.target, part: false }
    switch (current.state) {
        case "working":
            return { state: "branch", name: current.branch, target: status.branch.target, part: true }
        case "between":
            return { state: "between", target: status.branch.target }
    }
}

/**
 * The branch a conflict round merges into and the target it merges: the delivered branch, which is a whole Task's
 * branch, the current part's branch for a Task in parts, or a parent's umbrella branch, into its target or base.
 */
export async function conflictBranches(entityDir: string): Promise<{ name: string; target: string }> {
    const delivery = requireDelivery(await readEntityStatus(entityDir), "A conflict review")
    return { name: delivery.branch, target: delivery.target }
}

/** A Deliverable round's checked inputs, resolved before its directory exists so a refusal consumes no round. */
export type PreparedDeliverableRound =
    | { phase: "plan" }
    | { phase: "interim"; subject?: string }
    | { phase: "final" }
    | { phase: "conflict-plan"; conflict: ConflictRecord }
    | { phase: "conflict-merge"; conflict: ConflictRecord; merge: string; planRound: string; checks: string }

function commitParents(root: string, commit: string): string[] {
    return Git.run(root, ["rev-parse", `${commit}^@`])
        .split("\n")
        .filter(Boolean)
}

/**
 * The conflict between the stored branch and the fetched `origin/<target>`, for a `conflict-plan` round.
 * When the branch head is an unpushed merge of that same target (replanning after a committed merge),
 * the conflict is the one between its first parent and the target: where `git reset --keep` returns.
 */
export async function conflictForPlan(root: string, entityDir: string, resolution: string): Promise<ConflictRecord> {
    const branch = await conflictBranches(entityDir)
    const targetRef = `refs/remotes/origin/${branch.target}`
    if (!Git.succeeds(root, ["rev-parse", "--verify", "--quiet", `${targetRef}^{commit}`]))
        throw new Error(`conflict-plan review requires the fetched target ${targetRef}; fetch origin first`)
    const targetSha = Git.run(root, ["rev-parse", `${targetRef}^{commit}`])
    const head = Git.run(root, ["rev-parse", `refs/heads/${branch.name}^{commit}`])
    const parents = commitParents(root, head)
    const pushed = Git.succeeds(root, ["merge-base", "--is-ancestor", head, `refs/remotes/origin/${branch.name}`])
    const preMergeBase = parents.length === 2 && parents[1] === targetSha && !pushed ? parents[0] : head
    if (Git.succeeds(root, ["merge-base", "--is-ancestor", targetSha, preMergeBase]))
        throw new Error(`${branch.name} already contains ${targetRef}; there is no conflict to plan`)
    return { branch: branch.name, target: branch.target, preMergeBase, targetSha, resolution }
}

/**
 * The merge under a `conflict-merge` round and the plan it must follow. Only the newest `conflict-plan`
 * round counts, it must have approved, and the merge's parents must be exactly the pre-merge base and
 * target SHA that round recorded, so a plan for an earlier conflict never covers a later merge.
 */
export async function conflictForMerge(root: string, entityDir: string) {
    const newest = readReviewRounds(entityDir, "conflict-plan").at(-1)
    if (!newest) throw new Error("conflict-merge review requires an approved conflict-plan round")
    const outcome = readReviewOutcome(newest.directory)
    if (outcome?.exitCode !== 0 || outcome.signoff !== "approved")
        throw new Error(`conflict-merge review requires the newest conflict-plan round to be approved: ${newest.entry}`)
    const conflict: ConflictRecord = parse(
        ConflictRecordValidator,
        JSON.parse(await fs.promises.readFile(path.join(newest.directory, CONFLICT_RECORD_FILE), "utf-8")),
    )
    const branch = await conflictBranches(entityDir)
    if (conflict.branch !== branch.name || conflict.target !== branch.target)
        throw new Error(`${newest.entry} recorded a different branch or target than the stored branch contract`)
    const merge = Git.run(root, ["rev-parse", `refs/heads/${branch.name}^{commit}`])
    const parents = commitParents(root, merge)
    if (parents.length !== 2) throw new Error(`conflict-merge review requires ${branch.name} to end in a merge commit`)
    if (parents[0] !== conflict.preMergeBase || parents[1] !== conflict.targetSha)
        throw new Error(
            `the merge's parents don't match ${newest.entry} (pre-merge base ${conflict.preMergeBase}, target ${conflict.targetSha}); review a resolution plan for this merge first`,
        )
    return { conflict, merge, planRound: newest.entry }
}

export async function prepareDeliverableRound(
    cwd: string,
    entityDir: string,
    input: ReviewAgentParams,
): Promise<PreparedDeliverableRound> {
    switch (input.phase) {
        case "plan":
            return { phase: input.phase }
        case "final":
            if (await isParentDirectory(entityDir)) await assertOnUmbrellaBranch(project.resolveRootDir(cwd), entityDir)
            return { phase: input.phase }
        case "interim":
            return { phase: "interim", subject: input.subject }
        case "conflict-plan":
            return {
                phase: "conflict-plan",
                conflict: await conflictForPlan(project.resolveRootDir(cwd), entityDir, input.resolution),
            }
        case "conflict-merge":
            return {
                phase: "conflict-merge",
                ...(await conflictForMerge(project.resolveRootDir(cwd), entityDir)),
                checks: input.checks,
            }
    }
}

/** A parent's final round diffs the checkout against its base, so the checkout must be on the umbrella branch. */
async function assertOnUmbrellaBranch(root: string, entityDir: string): Promise<void> {
    const { branch } = requireDelivery(await readEntityStatus(entityDir), "A parent's final review")
    const current = Git.tryRun(root, ["symbolic-ref", "--quiet", "--short", "HEAD"])
    if (current !== branch)
        throw new Error(
            `a parent's final review reviews its umbrella branch ${branch}; switch to it first (this checkout is on ${current || "a detached HEAD"})`,
        )
}

async function writeRoundRecord(entityDir: string, phase: ReviewPhase, round: number, name: string, value: unknown) {
    const file = path.join(entityDir, LOCAL_REVIEWS_DIR, reviewRoundName(phase, round), name)
    await fs.promises.writeFile(file, `${JSON.stringify(value, null, 4)}\n`, { encoding: "utf-8", flag: "wx" })
    return file
}

export async function snapshotDeliverableRound(
    entityDir: string,
    prepared: PreparedDeliverableRound,
    round: number,
): Promise<DeliverableReviewRound> {
    switch (prepared.phase) {
        case "plan":
            return {
                phase: "plan",
                planSnapshot: await snapshotCandidate(
                    entityDir,
                    await reviewedDocument(entityDir, "plan"),
                    "plan",
                    round,
                ),
            }
        case "interim":
            return { phase: "interim", subject: prepared.subject }
        case "final":
            return {
                phase: "final",
                completionSnapshot: await snapshotCandidate(
                    entityDir,
                    await reviewedDocument(entityDir, "final"),
                    "final",
                    round,
                ),
            }
        case "conflict-plan": {
            const record = await writeRoundRecord(
                entityDir,
                prepared.phase,
                round,
                CONFLICT_RECORD_FILE,
                prepared.conflict,
            )
            return { phase: "conflict-plan", conflict: prepared.conflict, record }
        }
        case "conflict-merge": {
            const record = await writeRoundRecord(entityDir, prepared.phase, round, MERGE_RECORD_FILE, {
                merge: prepared.merge,
                planRound: prepared.planRound,
                checks: prepared.checks,
            })
            return {
                phase: "conflict-merge",
                conflict: prepared.conflict,
                merge: prepared.merge,
                checks: prepared.checks,
                record,
            }
        }
    }
}

/** The round's `candidate.md`, for the categories that snapshot one. */
function candidateOf(round: DeliverableReviewRound): string | undefined {
    switch (round.phase) {
        case "plan":
            return round.planSnapshot
        case "final":
            return round.completionSnapshot
        case "interim":
        case "conflict-plan":
        case "conflict-merge":
            return undefined
    }
}

function deliverableRoundSnapshot(round: DeliverableReviewRound): string | undefined {
    switch (round.phase) {
        case "plan":
            return round.planSnapshot
        case "interim":
            return undefined
        case "final":
            return round.completionSnapshot
        case "conflict-plan":
        case "conflict-merge":
            return round.record
    }
}

function deliverableKindReviewFocus(kind: DeliverableKind): string {
    switch (kind) {
        case "feature":
            return "Feature focus: intended behavior, interfaces, implementation ownership, integration, regressions, and verification."
        case "bugfix":
            return "Bugfix focus: symptom evidence, demonstrated root cause, whether the proposed change fixes that cause, regressions, and verification."
        case "refactor":
            return "Refactor focus: structural goal, preserved behavior/interfaces, stated invariants, migration boundary, and verification of no unintended behavior change."
        case "research":
            return "Research focus: question and boundaries, evidence quality, support for conclusions, explicit uncertainty, and useful next steps. Product behavior must remain unchanged."
        case "audit":
            return "Audit focus: declared scope and criteria, evidence for each finding, completeness, actionable recommendations, and limitations. Audit work must not remediate findings in product code."
        case "chore":
            return "Chore focus: concrete maintenance outcome, operational constraints, scope discipline, and practical verification."
    }
}

function conflictRoundFocus(round: Extract<DeliverableReviewRound, { phase: "conflict-plan" | "conflict-merge" }>) {
    switch (round.phase) {
        case "conflict-plan":
            return [
                `Conflict resolution plan focus: merging ${round.conflict.target} into ${round.conflict.branch} conflicts, and the plan below says how a merge of the target into the branch will resolve it. Nothing is merged yet.`,
                `Inspect the actual conflicts yourself: git_read merge-tree with ["--write-tree", "--name-only", "--messages", "${round.conflict.preMergeBase}", "${round.conflict.targetSha}"] lists them, and git_read diff, show, and log on both sides show what each side changed since their merge base.`,
                "Check that the plan covers every conflicting file and hunk, keeps the intent of both sides, describes each side's change accurately, and stays within the plan's behavior. A resolution that changes planned behavior needs the user's decision, not a resolution plan.",
                `Check the plan's Target changes to keep section: git_read log with ["--oneline", "${round.conflict.preMergeBase}..${round.conflict.targetSha}", "--", <conflicting files>] lists the target commits that touch the conflicting files, and each must match an entry. A missing commit, or a resolution that drops or weakens a listed change, is a blocking finding.`,
            ].join("\n")
        case "conflict-merge":
            return [
                `Conflict merge focus: ${round.merge} merges the target into the branch and resolves the conflicts. Review it against the approved resolution plan below.`,
                `Inspect the exact resolution: git_read show with ["--remerge-diff", "${round.merge}"] shows how the committed result differs from Git's automatic merge, including conflict markers. Use git_read diff and show on either parent for context.`,
                "Check that the resolution follows the plan, loses no change from either side, adds no unrelated change, and leaves no conflict markers. The checks run on the merged tree are listed below: check that they cover the conflicting areas.",
                "Check the merged result against the plan's Target changes to keep section. A listed change that the merge drops or weakens is a blocking finding.",
            ].join("\n")
    }
}

function deliverableRoundFocus(round: DeliverableReviewRound, artifact: string, planned: boolean): string {
    switch (round.phase) {
        case "plan":
            return [
                "Plan review focus: would work that follows this plan ship a defect or break a stated requirement? Check hidden assumptions, risky files, missing verification of the behavior at stake, and product or domain decisions the plan makes without the user. Do not require boilerplate sections or more detail than the work needs.",
                PLAN_COMMIT_STEP_CHECKS,
            ].join(" ")
        case "interim":
            return "Interim review focus: adversarially review current work or the requested subject. Inspect only what is needed and call out uncertainty, missing evidence, and concrete next actions."
        case "final":
            return [
                planned
                    ? "Final review focus: correctness against the plan and current kind strategy, regressions, security, tests/verification, and missed requirements."
                    : "Final review focus: this Deliverable took the direct path and has no plan, so brief.md is the requirement. Check correctness against it and current kind strategy, regressions, security, tests/verification, and missed requirements.",
                `Verify that the completion artifact under review (${artifact}, copied into this round's ${CANDIDATE_FILE}) describes the implementation and only verification that actually ran.`,
            ].join(" ")
        case "conflict-plan":
        case "conflict-merge":
            return conflictRoundFocus(round)
    }
}

/**
 * The code layout checks a Task's round adds while the `code-structure` base rule is active, as the rules extension
 * decides it. A plan that lists subtasks has none: each subtask plans its own layout.
 */
function codeLayoutChecks(cwd: string, round: DeliverableReviewRound, listsSubtasks: boolean): string {
    switch (round.phase) {
        case "plan":
            return !listsSubtasks && isBaseRuleActive(cwd, CODE_STRUCTURE_RULE) ? PLAN_CODE_LAYOUT_CHECKS : ""
        case "final":
            return isBaseRuleActive(cwd, CODE_STRUCTURE_RULE) ? FINAL_CODE_LAYOUT_CHECKS : ""
        case "interim":
        case "conflict-plan":
        case "conflict-merge":
            return ""
    }
}

/** A round on a parent's umbrella branch: merging its base in, or the final review before it ships. */
type ParentBranchRound = Extract<DeliverableReviewRound, { phase: "final" | "conflict-plan" | "conflict-merge" }>

/** What a parent branch round is about, and what it checks. */
function parentBranchRound(round: ParentBranchRound, noun: string, branch: string, base: string, artifact: string) {
    switch (round.phase) {
        case "final":
            return {
                purpose: `This round reviews the whole umbrella branch against ${base} before it ships into it: every child's merged work and the ${noun}'s own commits, which its notes.md lists.`,
                focus: [
                    `Final review focus: the integrated result in the branch changes below against the ${noun}'s plan and brief. Check that the children fit together, that no child breaks another, regressions, security, missed requirements of the plan, and the ${noun}'s own commits.`,
                    `Verify that the completion artifact under review (${artifact}, copied into this round's ${CANDIDATE_FILE}) describes the whole branch and only verification that actually ran on it.`,
                ].join(" "),
            }
        case "conflict-plan":
        case "conflict-merge":
            return {
                purpose: `This round merges the base into the umbrella branch ${branch} to keep it current.`,
                focus: conflictRoundFocus(round),
            }
    }
}

/**
 * A round on a parent's umbrella branch: merging its base in, or the final review before the branch ships. The
 * parent's plan and brief are the requirement, and its notes list its own commits; it has no Kind focus, since its
 * children deliver most of the work.
 */
export async function buildParentBranchPrompt(
    ctx: ExtensionContext,
    parentDir: string,
    round: ParentBranchRound,
    instructions?: string,
    pass: PassPrompt = NO_PASS_PROMPT,
): Promise<string> {
    const parent = await readParent(project.resolveRootDir(ctx.cwd), parentDir)
    const delivery = requireDelivery(parent.status, "A parent branch review")
    const plan = await readOptional(parent.planPath)
    const brief = await readOptional(path.join(parentDir, "brief.md"))
    const notes = await readOptional(path.join(parentDir, LOCAL_NOTES_FILE))
    const projectPolicies = await readProjectPolicies(ctx.cwd)
    const noun = parent.plan.noun
    const about = parentBranchRound(round, noun, delivery.branch, delivery.target, "result.md")
    const completion = round.phase === "final" ? await readOptional(round.completionSnapshot) : ""
    if (round.phase === "final" && !completion.trim())
        throw new Error(`the ${noun}'s final review requires a non-empty completion snapshot`)
    const diff = round.phase === "final" ? await branchDiff(ctx.cwd, delivery.target) : ""
    return [
        "# Review Agent Request",
        "",
        `${parent.plan.noun} directory: ${path.relative(ctx.cwd, parentDir)}`,
        `Phase: ${round.phase}`,
        "",
        "You are an independent senior code review agent running in a fresh context.",
        "You are read-only. Do not modify files. Do not ask the user questions directly.",
        "Follow all rules supplied by the rules extension. If reviewing files that may match path-scoped rules, read those files first so the rules extension can load applicable rules. A violated rule is a broken requirement.",
        ...REVIEW_AUTHORITY_INSTRUCTIONS,
        REVIEW_DOCUMENT_INSTRUCTIONS,
        "Review the artifacts and repository state. Be specific, terse, and actionable.",
        REVIEW_GIT_INSTRUCTIONS,
        `This ${noun}'s umbrella branch is ${delivery.branch}: its children deliver into it, and it merges into its base ${delivery.target} at the end. ${about.purpose}`,
        "It is valid to report no findings. Do not invent a finding to justify the review.",
        REVIEW_CREDIBLE_CASE_INSTRUCTIONS,
        ...pass.instructions,
        "",
        "Authority model:",
        "- Main agent owns plan and implementation.",
        "- Review agent owns critique/signoff only.",
        "- User owns product/domain decisions and final approval.",
        "",
        reviewAgentOutputInstructions(),
        "",
        about.focus,
        instructions ? `\nExtra instructions:\n${instructions}` : "",
        projectPolicies ? ["", "# Project Policies (policies.md)", "", projectPolicies].join("\n") : "",
        "",
        "---",
        "",
        [
            `# ${parent.plan.file}`,
            "",
            fence(truncate(plan || "(missing)", MAX_EMBEDDED_FILE_BYTES), "markdown"),
            "",
        ].join("\n"),
        "# brief.md",
        "",
        fence(truncate(brief || "(missing)", MAX_EMBEDDED_FILE_BYTES), "markdown"),
        "",
        `# notes.md (the ${noun}'s working notes, with its own commits)`,
        "",
        fence(truncate(notes || "(missing)", MAX_EMBEDDED_FILE_BYTES), "markdown"),
        "",
        ...(round.phase === "final"
            ? [
                  `# ${path.relative(ctx.cwd, round.completionSnapshot)} (completion artifact under review)`,
                  "",
                  fence(truncate(completion, MAX_EMBEDDED_FILE_BYTES), "markdown"),
                  "",
              ]
            : conflictContext(round)),
        pass.sections,
        diff ? ["# Branch changes", "", diff].join("\n") : "",
    ]
        .filter(Boolean)
        .join("\n")
}

function conflictContext(round: Extract<DeliverableReviewRound, { phase: "conflict-plan" | "conflict-merge" }>) {
    const { conflict } = round
    const merge = round.phase === "conflict-merge" ? [`- Merge commit: ${round.merge}`] : []
    const checks =
        round.phase === "conflict-merge"
            ? [
                  "# Checks run on the merged tree",
                  "",
                  fence(truncate(round.checks, MAX_EMBEDDED_FILE_BYTES), "text"),
                  "",
              ]
            : []
    return [
        "# Merge conflict",
        "",
        `- Branch: ${conflict.branch}, merging from ${conflict.preMergeBase}`,
        `- Target: ${conflict.target} at ${conflict.targetSha}`,
        ...merge,
        "",
        round.phase === "conflict-plan" ? "# Resolution plan under review" : "# Approved resolution plan",
        "",
        fence(truncate(conflict.resolution, MAX_EMBEDDED_FILE_BYTES), "markdown"),
        "",
        ...checks,
    ]
}

export async function buildDeliverableReviewPrompt(
    ctx: ExtensionContext,
    deliverableDir: string,
    round: DeliverableReviewRound,
    instructions?: string,
    pass: PassPrompt = NO_PASS_PROMPT,
): Promise<string> {
    const phase = round.phase
    const relDeliverableDir = path.relative(ctx.cwd, deliverableDir)
    let planPath: string
    let completionSnapshot: string | undefined
    let subject: string | undefined
    let conflict: string[] = []
    switch (round.phase) {
        case "plan":
            planPath = round.planSnapshot
            break
        case "interim":
            planPath = path.join(deliverableDir, "plan.md")
            subject = round.subject
            break
        case "final":
            planPath = path.join(deliverableDir, "plan.md")
            completionSnapshot = round.completionSnapshot
            break
        case "conflict-plan":
        case "conflict-merge":
            planPath = path.join(deliverableDir, "plan.md")
            conflict = conflictContext(round)
            break
    }
    const relPlanPath = path.relative(ctx.cwd, planPath)
    const plan = await readOptional(planPath)
    const brief = await readOptional(path.join(deliverableDir, "brief.md"))
    // The Task as piton's daemon keeps it: its Kind, branch, parent, and workflow state.
    const entityStatus = await reviewedTaskStatus(deliverableDir)
    const artifact = completionArtifact(entityStatus.kind)
    const completion = completionSnapshot ? await readOptional(completionSnapshot) : ""
    if (completionSnapshot && !completion.trim())
        throw new Error(`${entityStatus.kind} final review requires a non-empty completion snapshot`)
    const relCompletionSnapshot = completionSnapshot ? path.relative(ctx.cwd, completionSnapshot) : ""
    // Root completion artifacts other than the one under review stay visible as context, e.g. earlier research.
    const context: string[] = []
    for (const name of ["report.md", "result.md"]) {
        if (completionSnapshot && name === artifact) continue
        const content = await readOptional(path.join(deliverableDir, name))
        if (content)
            context.push(
                [`# ${name} (context)`, "", fence(truncate(content, MAX_EMBEDDED_FILE_BYTES), "markdown"), ""].join(
                    "\n",
                ),
            )
    }
    const parentContext = await readParentContext(ctx.cwd, deliverableDir)
    const parentPlan = parentContext?.parent.plan
    const projectPolicies = await readProjectPolicies(ctx.cwd)
    const branchLine = (() => {
        switch (entityStatus.entity) {
            case "task": {
                const branches = deliverableBranches(entityStatus)
                switch (branches.state) {
                    case "between":
                        return `This Task ships in parts and is between parts: it has no branch now. Its parts start from and target ${branches.target}.`
                    case "branch": {
                        const { name, target, part } = branches
                        const noun = part ? "current part's branch" : "Deliverable branch"
                        return `The ${noun} is ${name}; its target is ${target}. For example, git_read log with ["--oneline", "${target}..${name}"] lists the branch's commits.`
                    }
                }
            }
            case "parentTask":
                return `This is a parent Task: it has no branch of its own. Its subtasks start from and target ${entityStatus.base}.`
        }
    })()
    const diff =
        phase === "final"
            ? await branchDiff(
                  ctx.cwd,
                  requireDelivery(await readEntityStatus(deliverableDir), "A final review").target,
              )
            : ""
    // A plan that lists subtasks gets the parent checks an Epic plan gets, with the last reviewed copy as the
    // reference for markers that must survive.
    const listsSubtasks = phase === "plan" && listsParentTasks(plan, "parentTask")
    const previousPlan = listsSubtasks ? previousPlanCandidate(deliverableDir, planPath) : ""
    const layoutChecks = codeLayoutChecks(ctx.cwd, round, listsSubtasks)

    return [
        "# Review Agent Request",
        "",
        `Deliverable directory: ${relDeliverableDir}`,
        `Phase: ${phase}`,
        plan ? `Reviewed plan: ${relPlanPath}` : "Reviewed plan: none (direct path); brief.md is the requirement",
        relCompletionSnapshot ? `Reviewed completion artifact: ${relCompletionSnapshot}` : "",
        parentContext ? `Parent ${parentPlan!.noun}: ${parentContext.parent.directory}` : "",
        subject ? `Subject: ${subject}` : "",
        "",
        "You are an independent senior code review agent running in a fresh context.",
        "You are read-only. Do not modify files. Do not ask the user questions directly.",
        "Follow all rules supplied by the rules extension. If reviewing files that may match path-scoped rules, read those files first so the rules extension can load applicable rules. A violated rule is a broken requirement.",
        ...REVIEW_AUTHORITY_INSTRUCTIONS,
        REVIEW_DOCUMENT_INSTRUCTIONS,
        "Review the artifacts and repository state. Be specific, terse, and actionable.",
        REVIEW_GIT_INSTRUCTIONS,
        branchLine,
        parentPlan
            ? `The parent ${parentPlan.noun} is context: its goal and this Task's outcome. Tasks update the parent's ${parentPlan.file} in place, so a difference between the Task and that text is not a finding by itself. Report one only when the Task breaks the parent's goal or a user decision.`
            : "",
        ...(listsSubtasks ? SUBTASK_PLAN_CHECKS : []),
        "It is valid to report no findings. Do not invent a finding to justify the review.",
        REVIEW_CREDIBLE_CASE_INSTRUCTIONS,
        ...pass.instructions,
        "",
        "Authority model:",
        "- Main agent owns plan and implementation.",
        "- Review agent owns critique/signoff only.",
        "- User owns product/domain decisions and final approval.",
        "",
        reviewAgentOutputInstructions(),
        "",
        deliverableKindReviewFocus(entityStatus.kind),
        deliverableRoundFocus(round, artifact, Boolean(plan)),
        layoutChecks,
        instructions ? `\nExtra instructions:\n${instructions}` : "",
        projectPolicies ? ["", "# Project Policies (policies.md)", "", projectPolicies].join("\n") : "",
        "",
        "---",
        "",
        plan ? [`# ${relPlanPath}`, "", fence(truncate(plan, MAX_EMBEDDED_FILE_BYTES), "markdown"), ""].join("\n") : "",
        "# brief.md",
        "",
        fence(truncate(brief || "(missing)", MAX_EMBEDDED_FILE_BYTES), "markdown"),
        "",
        "# Entity",
        "",
        fence(truncate(JSON.stringify(entityStatus, null, 2), MAX_EMBEDDED_FILE_BYTES), "json"),
        "",
        ...conflict,
        completion
            ? [
                  `# ${relCompletionSnapshot} (completion artifact under review)`,
                  "",
                  fence(truncate(completion, MAX_EMBEDDED_FILE_BYTES), "markdown"),
                  "",
              ].join("\n")
            : "",
        ...context,
        previousPlan
            ? [
                  "# Previously reviewed plan.md",
                  "",
                  "Shown only as the reference for existing subtask markers.",
                  "",
                  fence(truncate(previousPlan, MAX_EMBEDDED_FILE_BYTES), "markdown"),
                  "",
              ].join("\n")
            : "",
        parentContext?.content ?? "",
        pass.sections,
        diff ? ["# Branch changes", "", diff].join("\n") : "",
    ]
        .filter(Boolean)
        .join("\n")
}

/** The parent a planned Task's review sees as context: its plan and brief (`__lib/parent.ts`). */
async function readParentContext(cwd: string, deliverableDir: string): Promise<ParentContext | undefined> {
    const container = taskParent(deliverableDir)
    switch (container.kind) {
        case "none":
            return undefined
        case "epic":
        case "task":
            break
    }
    const root = project.resolveRootDir(cwd)
    const parent = await readParent(root, container.directory)
    const plan = await readOptional(parent.planPath)
    const brief = await readOptional(path.join(container.directory, "brief.md"))
    const content = [
        `# Parent ${parent.plan.noun} context`,
        "",
        `Directory: ${parent.directory}`,
        "",
        `## ${parent.plan.file}`,
        "",
        fence(truncate(plan || "(missing)", MAX_EMBEDDED_FILE_BYTES), "markdown"),
        "",
        "## brief.md",
        "",
        fence(truncate(brief || "(missing)", MAX_EMBEDDED_FILE_BYTES), "markdown"),
    ].join("\n")
    return { parent, content }
}

// Checks a Task plan that lists subtasks gets, as an Epic plan gets them for its Tasks.
const SUBTASK_PLAN_CHECKS = [
    "This plan lists `## Subtasks`: accepting it makes the Task a parent Task with no branch of its own, and creates one issue per subtask. Also check only for:",
    ...parentTaskListChecks(parentPlan("parentTask")),
]

/** The plan the last valid plan round reviewed, when it isn't this round's own snapshot. */
function previousPlanCandidate(entityDir: string, current: string): string {
    const previous = lastValidReviewRound(entityDir, "plan")
    if (!previous) return ""
    const candidate = path.join(previous.directory, CANDIDATE_FILE)
    if (path.resolve(candidate) === path.resolve(current) || !fs.existsSync(candidate)) return ""
    return fs.readFileSync(candidate, "utf-8")
}

async function readProjectPolicies(cwd: string): Promise<string> {
    return truncate(readPolicies(cwd), MAX_EMBEDDED_FILE_BYTES)
}

function textResult(text: string, isError = false, details?: unknown) {
    return {
        isError,
        details,
        content: [{ type: "text" as const, text }],
    }
}
