import * as fs from "node:fs"

import { type Static, Type } from "typebox"

import {
    type DeliverableKind,
    DeliverableKindSchema,
    LINEAR_IDENTIFIER_PATTERN,
    validateDeliverableKind,
} from "./domain.js"
import { writeTextAtomically } from "./files.js"

interface PlanTaskFields {
    title: string
    kind: DeliverableKind
    // ``**Labels:** `group=value`, …``: the Task's label selection, grouped by label group. Without
    // the line, every group is empty; Task issue processing checks it against the configuration.
    labels: Record<string, string[]>
    // ``**Blocked by:** `Title`, …``: the sibling Tasks that must finish first, by title, in the line's
    // order. Without the line, nothing in the parent blocks the Task, so it can run in parallel.
    blockedBy: string[]
    // `**Summary:** …`: one line on what the Task is for. The parent keeps only this once the issue exists.
    summary: string
}

// One planned Task in a parent's accepted plan: a `### ` section under its Task list. The Task issue is the
// home of its design: before the issue exists the section carries the design that becomes the
// issue body; once tagged, the section is only a reference and the issue body holds the design.
export type PlanTask = PlanTaskFields &
    (
        | {
              issue: "pending"
              // The section body after `**Summary:**`: the Task's full design, sent as the new issue's body.
              design: string
          }
        | {
              issue: "tagged"
              // The Task's tracker reference: `#12` or `ENG-12`.
              marker: string
              // ``**Status:** `canceled` ``: removed from the plan; its issue is canceled, never started.
              canceled: boolean
          }
    )

/** The marker of a tagged Task, or undefined before its issue exists. */
export function planTaskMarker(task: PlanTask): string | undefined {
    switch (task.issue) {
        case "pending":
            return undefined
        case "tagged":
            return task.marker
    }
}

/**
 * The plan that lists a parent's Tasks: an Epic's `epic.md` under `## Tasks`, or a parent Task's `plan.md` under
 * `## Subtasks`. Both use the same section format, graph, and accepted list.
 */
export type PlanDocument = "epic" | "task"

export function tasksHeading(document: PlanDocument): "## Tasks" | "## Subtasks" {
    switch (document) {
        case "epic":
            return "## Tasks"
        case "task":
            return "## Subtasks"
    }
}

/** What a plan's error messages call the plan and one of its Tasks. */
function nouns(document: PlanDocument): { plan: string; task: string } {
    switch (document) {
        case "epic":
            return { plan: "Epic", task: "Epic Task" }
        case "task":
            return { plan: "Task plan", task: "Subtask" }
    }
}

const MARKER = `#[1-9][0-9]*|${LINEAR_IDENTIFIER_PATTERN.slice(1, -1)}`
const TASK_HEADING = /^###\s+(.*\S)\s*$/
const TAGGED_TITLE = new RegExp(`^\\[(${MARKER})\\]\\s+(\\S.*)$`)

interface Line {
    index: number
    text: string
    // Inside a fenced code block, where headings and fields are plain text.
    fenced: boolean
}

function scanLines(content: string): Line[] {
    let fence: string | undefined
    return content.split(/\r?\n/).map((text, index) => {
        const opener = /^\s*(`{3,}|~{3,})/.exec(text)?.[1]
        if (fence) {
            if (opener && opener[0] === fence[0] && opener.length >= fence.length) {
                fence = undefined
            }
            return { index, text, fenced: true }
        }
        if (opener) {
            fence = opener
            return { index, text, fenced: true }
        }
        return { index, text, fenced: false }
    })
}

const isLevelOneOrTwo = (line: Line) => !line.fenced && /^#{1,2}\s/.test(line.text)
const isSectionEnd = (line: Line) => !line.fenced && /^#{1,3}\s/.test(line.text)

// Plan field lines read `**Name:** value`: a bold name, then the value. Values other than the
// summary are code spans: ``**Kind:** `feature` ``, ``**Labels:** `area=fe`, `perf=perf` ``.
type FieldName = "Kind" | "Labels" | "Blocked by" | "Status" | "Summary" | "Branch relation" | "Umbrella branch"
const TASK_FIELDS = ["Kind", "Labels", "Blocked by", "Status", "Summary"] as const satisfies readonly FieldName[]
const BRANCHING_FIELDS = ["Branch relation", "Umbrella branch"] as const satisfies readonly FieldName[]

/** The trimmed value of a `**<name>:** value` line, or undefined when the line is another line. */
function fieldValue(line: Line | undefined, name: FieldName): string | undefined {
    if (!line || line.fenced) return undefined
    const prefix = `**${name}:**`
    const text = line.text.trim()
    return text.startsWith(prefix) ? text.slice(prefix.length).trim() : undefined
}

/** The field a line writes in the plain `Name: value` form, which plans no longer accept. */
function plainField(line: Line | undefined, names: readonly FieldName[]): FieldName | undefined {
    if (!line || line.fenced) return undefined
    return names.find((name) => line.text.trim().startsWith(`${name}:`))
}

const plainFieldMessage = (name: FieldName) =>
    `\`${name}:\` lines are written \`**${name}:** <value>\`, with code-formatted values except the summary`

/** The text inside a value that is exactly one code span, or undefined. */
function codeSpan(value: string): string | undefined {
    return /^`([^`\s]+)`$/.exec(value)?.[1]
}

type ParsedTask = PlanTask & {
    headingIndex: number
    // The `**Summary:**` line and the end of the section, so tagging can drop the design.
    summaryIndex: number
    endIndex: number
}

function parse(content: string, document: PlanDocument): ParsedTask[] {
    const heading = tasksHeading(document)
    const noun = nouns(document)
    const lines = scanLines(content)
    const starts = lines.filter((line) => !line.fenced && line.text.trim() === heading)
    if (starts.length > 1) throw new Error(`${noun.plan} contains more than one \`${heading}\` section`)

    const tasks: ParsedTask[] = []
    const inTasks = new Set<number>()
    if (starts.length === 1) {
        const start = starts[0].index
        const end = lines.find((line) => line.index > start && isLevelOneOrTwo(line))?.index ?? lines.length
        for (let index = start + 1; index < end; index++) inTasks.add(index)
        const headings = lines.filter(
            (line) => line.index > start && line.index < end && !line.fenced && /^###\s/.test(line.text),
        )
        for (const section of headings) {
            const sectionEnd =
                lines.find((line) => line.index > section.index && isSectionEnd(line))?.index ?? lines.length
            const sectionLines = lines.slice(section.index, Math.min(sectionEnd, end))
            tasks.push(parseTask(sectionLines, Math.min(sectionEnd, end), noun.task))
        }
    }
    // A Kind-bearing level-three section outside the Tasks section is a misplaced Task.
    for (const line of lines) {
        if (line.fenced || inTasks.has(line.index) || !/^###\s/.test(line.text)) continue
        const next = lines.slice(line.index + 1).find((candidate) => candidate.text.trim())
        if (fieldValue(next, "Kind") !== undefined)
            throw new Error(`${noun.task} section is outside \`${heading}\`: ${JSON.stringify(line.text.trim())}`)
    }

    const titles = tasks.map((task) => task.title)
    const duplicateTitle = titles.find((title, index) => titles.indexOf(title) !== index)
    if (duplicateTitle) throw new Error(`${noun.plan} contains duplicate Task title ${JSON.stringify(duplicateTitle)}`)
    const markers = tasks.flatMap((task) => planTaskMarker(task) ?? [])
    const duplicateMarker = markers.find((marker, index) => markers.indexOf(marker) !== index)
    if (duplicateMarker) throw new Error(`${noun.plan} contains duplicate Task marker ${duplicateMarker}`)
    assertTaskGraph(tasks, noun)
    return tasks
}

const isCanceled = (task: PlanTask) => task.issue === "tagged" && task.canceled

/**
 * Checks the `**Blocked by:**` graph across every section: each entry names another Task that takes
 * part in the plan, the graph has no cycle, and every Task comes after its blockers. Cycles are
 * checked first, since any cycle also breaks the order rule and its message names the real problem.
 */
function assertTaskGraph(tasks: readonly PlanTask[], noun: { plan: string; task: string }): void {
    const byTitle = new Map(tasks.map((task) => [task.title, task]))
    for (const task of tasks) {
        const fail = (message: string): never => {
            throw new Error(`${noun.task} ${JSON.stringify(task.title)}: ${message}`)
        }
        if (task.blockedBy.length > 0 && isCanceled(task))
            fail("a canceled Task takes no part in the graph; remove its `**Blocked by:**` line")
        for (const title of task.blockedBy) {
            if (title === task.title) fail("a Task can't block itself")
            const blocker = byTitle.get(title)
            if (!blocker)
                fail(`\`**Blocked by:**\` names ${JSON.stringify(title)}, which isn't a Task in this ${noun.plan}`)
            if (isCanceled(blocker!))
                fail(`\`**Blocked by:**\` names ${JSON.stringify(title)}, which is canceled; remove it from the line`)
        }
    }
    const cycle = findCycle(tasks)
    if (cycle)
        throw new Error(`${noun.task}s block each other in a cycle: ${cycle.map((t) => JSON.stringify(t)).join(" → ")}`)
    const position = new Map(tasks.map((task, index) => [task.title, index]))
    for (const [index, task] of tasks.entries()) {
        const later = task.blockedBy.find((title) => position.get(title)! > index)
        if (later)
            throw new Error(
                `${noun.task} ${JSON.stringify(task.title)} comes before its blocker ${JSON.stringify(later)}; move it after its blockers`,
            )
    }
}

/** One cycle in the blocked-by graph, as titles that end where they start, or undefined. */
function findCycle(tasks: readonly PlanTask[]): string[] | undefined {
    const blockers = new Map(tasks.map((task) => [task.title, task.blockedBy]))
    const state = new Map<string, "visiting" | "done">()
    const path: string[] = []
    const visit = (title: string): string[] | undefined => {
        switch (state.get(title)) {
            case "done":
                return undefined
            case "visiting":
                return [...path.slice(path.indexOf(title)), title]
            case undefined:
                break
        }
        state.set(title, "visiting")
        path.push(title)
        for (const blocker of blockers.get(title) ?? []) {
            const cycle = visit(blocker)
            if (cycle) return cycle
        }
        path.pop()
        state.set(title, "done")
        return undefined
    }
    for (const task of tasks) {
        const cycle = visit(task.title)
        if (cycle) return cycle
    }
    return undefined
}

function parseTask(section: Line[], endIndex: number, noun: string): ParsedTask {
    const [heading, ...body] = section
    const headingText = TASK_HEADING.exec(heading.text)?.[1]
    if (!headingText) throw new Error(`${noun} heading has no title: ${JSON.stringify(heading.text)}`)
    const tagged = TAGGED_TITLE.exec(headingText)
    if (!tagged && headingText.startsWith("["))
        throw new Error(`${noun} heading has an invalid Task marker: ${JSON.stringify(heading.text)}`)
    const title = tagged ? tagged[2] : headingText
    const fail = (message: string): never => {
        throw new Error(`${noun} ${JSON.stringify(title)}: ${message}`)
    }

    const fields = body.filter((line) => line.text.trim())
    // A plain-form line among the leading field lines gets the new form as its error. The design
    // after them is free text, so a paragraph starting with `Status:` there is fine.
    for (const line of fields) {
        if (fieldValue(line, "Summary") !== undefined) break
        if (TASK_FIELDS.some((name) => fieldValue(line, name) !== undefined)) continue
        const plain = plainField(line, TASK_FIELDS)
        if (plain) fail(plainFieldMessage(plain))
        break
    }
    const kindValue = fieldValue(fields[0], "Kind")
    if (kindValue === undefined) fail("the first body line must be ``**Kind:** `<kind>` ``")
    const kind = codeSpan(kindValue!)
    if (!kind) fail(`Kind ${JSON.stringify(kindValue)} must be one code span, such as \`\`**Kind:** \`feature\` \`\``)
    let validatedKind: DeliverableKind
    try {
        validatedKind = validateDeliverableKind(kind!)
    } catch {
        return fail(`invalid Kind ${JSON.stringify(kind)}`)
    }
    let nextField = 1
    const labelsValue = fieldValue(fields[nextField], "Labels")
    let labels: Record<string, string[]> = {}
    if (labelsValue !== undefined) {
        labels = parseLabels(labelsValue, fail)
        nextField++
    }
    const blockedByValue = fieldValue(fields[nextField], "Blocked by")
    let blockedBy: string[] = []
    if (blockedByValue !== undefined) {
        blockedBy = parseBlockedBy(blockedByValue, fail)
        nextField++
    }
    const statusValue = fieldValue(fields[nextField], "Status")
    let canceled = false
    if (statusValue !== undefined) {
        if (codeSpan(statusValue) !== "canceled") fail("the only allowed Status is ``**Status:** `canceled` ``")
        if (!tagged) fail("``**Status:** `canceled` `` is only valid on a Task that already has an issue")
        canceled = true
        nextField++
    }
    const summaryLine = fields[nextField]
    const summary = fieldValue(summaryLine, "Summary")
    if (!summary)
        fail(
            "needs a one-line `**Summary:** <what the Task is for>` after `**Kind:**`, `**Labels:**`, `**Blocked by:**`, and `**Status:**`",
        )
    // A field line right after the summary is a misplaced field, not the start of a design: without this
    // check, a `**Blocked by:**` written there would silently drop out of the graph and into the issue body.
    const firstAfterSummary = fields[nextField + 1]
    const misplaced = TASK_FIELDS.find((name) => fieldValue(firstAfterSummary, name) !== undefined)
    if (misplaced)
        fail(
            `\`**${misplaced}:**\` is a field line after \`**Summary:**\`; fields come first, in the order Kind, Labels, Blocked by, Status, Summary`,
        )
    const design = body
        .filter((line) => line.index > summaryLine!.index)
        .map((line) => line.text)
        .join("\n")
        .trim()
    const common = {
        title,
        kind: validatedKind!,
        labels,
        blockedBy,
        summary: summary!,
        headingIndex: heading.index,
        summaryIndex: summaryLine!.index,
        endIndex,
    }
    if (tagged) {
        if (design)
            fail(
                "a Task with an issue keeps only its fields and `**Summary:**` in the plan; its design belongs in the Task issue's body",
            )
        return { ...common, issue: "tagged", marker: tagged[1], canceled }
    }
    if (!design) fail("the design after `**Summary:**` is empty; it becomes the Task issue's body")
    return { ...common, issue: "pending", design }
}

/** `` `area=frontend`, `area=backend`, `perf=perf` `` → `{ area: ["frontend", "backend"], perf: ["perf"] }`. */
function parseLabels(text: string, fail: (message: string) => never): Record<string, string[]> {
    const labels: Record<string, string[]> = {}
    const entries = text.split(",").map((entry) => entry.trim())
    if (entries.length === 1 && entries[0] === "") return labels
    for (const entry of entries) {
        const pair = codeSpan(entry) ?? ""
        const match = /^([a-z][a-z0-9-]*)=([a-z][a-z0-9-]*)$/.exec(pair)
        if (!match) fail(`invalid Labels entry ${JSON.stringify(entry)}; write each entry as \`\` \`group=value\` \`\``)
        const [, group, value] = match!
        const values = (labels[group] ??= [])
        if (values.includes(value)) fail(`Labels repeats ${JSON.stringify(pair)}`)
        values.push(value)
    }
    return labels
}

/** `` `Build the parser`, `Wire the CLI` `` → `["Build the parser", "Wire the CLI"]`. Titles may hold spaces and commas. */
function parseBlockedBy(text: string, fail: (message: string) => never): string[] {
    const titles: string[] = []
    let rest = text
    while (rest) {
        const match = /^`([^`]*\S[^`]*)`\s*(?:,\s*|$)/.exec(rest)
        if (!match)
            fail(
                `invalid \`**Blocked by:**\` entry in ${JSON.stringify(text)}; write each sibling's title as a code span, such as \`\`**Blocked by:** \`Build the parser\`, \`Wire the CLI\`\`\``,
            )
        const title = match![1].trim()
        if (titles.includes(title)) fail(`\`**Blocked by:**\` repeats ${JSON.stringify(title)}`)
        titles.push(title)
        rest = rest.slice(match![0].length)
        if (match![0].trimEnd().endsWith(",") && !rest) fail("`**Blocked by:**` ends with a comma")
    }
    if (titles.length === 0) fail("`**Blocked by:**` names no Task; remove the line when nothing blocks it")
    return titles
}

export function hasPlanTasksSection(content: string, document: PlanDocument): boolean {
    const heading = tasksHeading(document)
    return scanLines(content).some((line) => !line.fenced && line.text.trim() === heading)
}

export function parsePlanTasks(content: string, document: PlanDocument): PlanTask[] {
    return parse(content, document).map(({ headingIndex: _, summaryIndex: __, endIndex: ___, ...task }) => task)
}

export function readPlanTasksFile(planPath: string, document: PlanDocument): PlanTask[] {
    return parsePlanTasks(fs.readFileSync(planPath, "utf-8"), document)
}

// The Task list the user accepted: each Task's title, Kind, labels, blockers, and status, in order.
// Issue markers, summaries, and designs aren't part of it, so tagging a Task or rewording its
// summary or design keeps the list accepted.
export const AcceptedTaskSchema = Type.Object(
    {
        title: Type.String({ minLength: 1 }),
        kind: DeliverableKindSchema,
        labels: Type.Record(Type.String(), Type.Array(Type.String())),
        // Sibling titles from `**Blocked by:**`, sorted.
        blockedBy: Type.Array(Type.String({ minLength: 1 })),
        status: Type.Enum(["planned", "canceled"], { type: "string" }),
    },
    { additionalProperties: false },
)
export type AcceptedTask = Static<typeof AcceptedTaskSchema>

export function planTaskList(tasks: readonly PlanTask[]): AcceptedTask[] {
    return tasks.map((task) => ({
        title: task.title,
        kind: task.kind,
        // Groups and values sorted, so the list compares by content only.
        labels: Object.fromEntries(
            Object.keys(task.labels)
                .sort()
                .map((group) => [group, [...task.labels[group]].sort()]),
        ),
        blockedBy: [...task.blockedBy].sort(),
        status: task.issue === "tagged" && task.canceled ? "canceled" : "planned",
    }))
}

function describeTask(task: AcceptedTask): string {
    const labels = Object.entries(task.labels).flatMap(([group, values]) => values.map((value) => `${group}=${value}`))
    const blockedBy = task.blockedBy.length
        ? [`blocked by ${task.blockedBy.map((title) => `"${title}"`).join(", ")}`]
        : []
    return [
        `"${task.title}"`,
        task.kind,
        ...(labels.length ? [labels.join(", ")] : []),
        ...blockedBy,
        task.status,
    ].join(" · ")
}

/** How `current` differs from `accepted`, one line per difference, or undefined when they are equal. */
export function taskListDifference(
    accepted: readonly AcceptedTask[],
    current: readonly AcceptedTask[],
): string | undefined {
    const lines: string[] = []
    const length = Math.max(accepted.length, current.length)
    for (let index = 0; index < length; index++) {
        const before = accepted[index]
        const after = current[index]
        if (before && after && JSON.stringify(before) === JSON.stringify(after)) continue
        const position = `Task ${index + 1}`
        if (!after) lines.push(`${position}: removed ${describeTask(before!)}`)
        else if (!before) lines.push(`${position}: added ${describeTask(after)}`)
        else lines.push(`${position}: ${describeTask(before)} → ${describeTask(after)}`)
    }
    return lines.length ? lines.join("\n") : undefined
}

/**
 * How a parent's children branch. `none`: the parent has no branch, and its children use the parent's own base.
 * `umbrella`: the parent has a branch cut from its base, its children branch from it, and it merges into the base at
 * the end. A closed set, so `stack` can join it later.
 */
export const BRANCH_RELATIONS = ["none", "umbrella"] as const
export type BranchRelation = (typeof BRANCH_RELATIONS)[number]
export const BranchRelationSchema = Type.Enum(BRANCH_RELATIONS, { type: "string" })

/**
 * The branch lines at the top of a parent's Task list section, before its first Task: ``**Branch relation:** `…` ``
 * (absent means `none`) and the code-written ``**Umbrella branch:** `<name>` `` once the umbrella branch exists.
 */
export interface PlanBranching {
    relation: BranchRelation
    /** The umbrella branch's name, once acceptance created it; kept after the relation returns to `none`. */
    umbrella?: string
}

/** The Task list section's lines before its first Task, where the branch lines live. */
function branchingLines(lines: Line[], document: PlanDocument): Line[] {
    const heading = tasksHeading(document)
    const start = lines.find((line) => !line.fenced && line.text.trim() === heading)
    if (!start) return []
    const end = lines.find((line) => line.index > start.index && isSectionEnd(line))?.index ?? lines.length
    return lines.slice(start.index + 1, end)
}

/** Reads the branch lines of a parent's plan. A plan without its Task list section has the `none` relation. */
export function parsePlanBranching(content: string, document: PlanDocument): PlanBranching {
    const noun = nouns(document).plan
    const fields = new Map<(typeof BRANCHING_FIELDS)[number], string>()
    for (const line of branchingLines(scanLines(content), document)) {
        const plain = plainField(line, BRANCHING_FIELDS)
        if (plain) throw new Error(`${noun} ${plainFieldMessage(plain)}`)
        for (const name of BRANCHING_FIELDS) {
            const value = fieldValue(line, name)
            if (value === undefined) continue
            if (fields.has(name)) throw new Error(`${noun} repeats \`**${name}:**\``)
            fields.set(name, value)
        }
    }
    const relationValue = fields.get("Branch relation")
    const relation = relationValue === undefined ? "none" : branchRelation(codeSpan(relationValue))
    if (!relation)
        throw new Error(
            `${noun} needs \`\`**Branch relation:** \`none\` \`\` or \`\`**Branch relation:** \`umbrella\` \`\`, not ${JSON.stringify(relationValue)}`,
        )
    const umbrellaValue = fields.get("Umbrella branch")
    if (umbrellaValue === undefined) return { relation }
    const umbrella = codeSpan(umbrellaValue)
    if (!umbrella) throw new Error(`${noun} needs \`\`**Umbrella branch:** \`<name>\` \`\`, one code span`)
    return { relation, umbrella }
}

/** The relation a plan line names, or undefined for anything else. */
function branchRelation(value: string | undefined): BranchRelation | undefined {
    return BRANCH_RELATIONS.find((relation) => relation === value)
}

export function readPlanBranching(planPath: string, document: PlanDocument): PlanBranching {
    return parsePlanBranching(fs.readFileSync(planPath, "utf-8"), document)
}

/** What the user accepts of a parent's plan: its branch relation and its Task list. */
export const AcceptedPlanSchema = Type.Object(
    { relation: BranchRelationSchema, tasks: Type.Array(AcceptedTaskSchema) },
    { additionalProperties: false },
)
export type AcceptedPlan = Static<typeof AcceptedPlanSchema>

/** The accepted form of a plan source: its relation and Task list. */
export function planAcceptance(content: string, document: PlanDocument): AcceptedPlan {
    return {
        relation: parsePlanBranching(content, document).relation,
        tasks: planTaskList(parsePlanTasks(content, document)),
    }
}

/** How `current` differs from `accepted`, one line per difference, or undefined when they are equal. */
export function acceptedPlanDifference(accepted: AcceptedPlan, current: AcceptedPlan): string | undefined {
    const relation =
        accepted.relation === current.relation ? [] : [`Branch relation: ${accepted.relation} → ${current.relation}`]
    const tasks = taskListDifference(accepted.tasks, current.tasks)
    const lines = [...relation, ...(tasks ? [tasks] : [])]
    return lines.length ? lines.join("\n") : undefined
}

/**
 * Records the umbrella branch in the plan: a ``**Umbrella branch:** `<name>` `` line right after the
 * ``**Branch relation:** `umbrella` `` line. Writing the same name again is a no-op; another name refuses.
 */
export function writeUmbrellaBranch(planPath: string, document: PlanDocument, name: string): "written" | "unchanged" {
    const content = fs.readFileSync(planPath, "utf-8")
    const branching = parsePlanBranching(content, document)
    if (branching.umbrella === name) return "unchanged"
    const noun = nouns(document).plan
    if (branching.umbrella !== undefined)
        throw new Error(`${noun} already names the umbrella branch ${branching.umbrella}, not ${name}`)
    const relationLine = branchingLines(scanLines(content), document).find(
        (line) => fieldValue(line, "Branch relation") !== undefined,
    )
    if (branching.relation !== "umbrella" || !relationLine)
        throw new Error(`${noun} has no \`\`**Branch relation:** \`umbrella\` \`\` line to record the branch under`)
    const newline = content.includes("\r\n") ? "\r\n" : "\n"
    const lines = content.split(/\r?\n/)
    lines.splice(relationLine.index + 1, 0, `**Umbrella branch:** \`${name}\``)
    writeTextAtomically(planPath, lines.join(newline))
    return "written"
}

// Tags an untagged Task's heading with its new issue's marker and drops its design, which now
// lives in the issue body, leaving the heading, fields, and summary. Re-tagging the same Task
// with the same marker is a no-op, so an interrupted record can be repeated safely.
export function tagPlanTask(
    planPath: string,
    title: string,
    marker: string,
    document: PlanDocument,
): "tagged" | "unchanged" {
    if (!new RegExp(`^(?:${MARKER})$`).test(marker)) throw new Error(`invalid Task marker ${JSON.stringify(marker)}`)
    const noun = nouns(document)
    const content = fs.readFileSync(planPath, "utf-8")
    const tasks = parse(content, document)
    const task = tasks.find((candidate) => candidate.title === title)
    if (!task) throw new Error(`${noun.plan} has no Task titled ${JSON.stringify(title)}`)
    switch (task.issue) {
        case "tagged":
            if (task.marker === marker) return "unchanged"
            throw new Error(`${noun.task} ${JSON.stringify(title)} is already tagged ${task.marker}`)
        case "pending":
            break
    }
    if (tasks.some((candidate) => planTaskMarker(candidate) === marker))
        throw new Error(`${noun.plan} already contains Task marker ${marker}`)
    const newline = content.includes("\r\n") ? "\r\n" : "\n"
    const lines = content.split(/\r?\n/)
    lines[task.headingIndex] = lines[task.headingIndex].replace(/^(###\s+)/, `$1[${marker}] `)
    // One blank line separates the trimmed section from what follows, or ends the file.
    lines.splice(task.summaryIndex + 1, task.endIndex - task.summaryIndex - 1, "")
    writeTextAtomically(planPath, lines.join(newline))
    return "tagged"
}
