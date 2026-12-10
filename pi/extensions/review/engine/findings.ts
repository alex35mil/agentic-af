import { type Static, Type } from "typebox"

// `blocking`: shipping the work as it is would ship a defect, break a stated requirement, or needs a
// decision only the user can make. `note`: everything else; it never blocks or causes another round.
const REVIEW_SEVERITIES = ["blocking", "note"] as const
export type ReviewSeverity = (typeof REVIEW_SEVERITIES)[number]
export type ReviewSignoff = "approved" | "blocked"

export const ReviewResponseFindingSchema = Type.Object(
    {
        id: Type.String({ pattern: "^F[1-9][0-9]*$", description: "Stable finding label from the review" }),
        title: Type.String({ minLength: 1, description: "Short direct problem heading" }),
        problem: Type.String({ minLength: 1, description: "What is wrong, stated directly in plain language" }),
        useCase: Type.String({
            minLength: 1,
            description: "One simple supported scenario that demonstrates the problem",
        }),
        impact: Type.String({ minLength: 1, description: "The concrete observable consequence" }),
        resolution: Type.String({
            minLength: 1,
            description: "The accepted correction, rejection reason, or needed decision",
        }),
        userDecision: Type.Union([Type.String({ minLength: 1 }), Type.Null()], {
            description: "Exact unsettled decision, or null when no user decision is needed",
        }),
    },
    { additionalProperties: false },
)
export const ReviewResponseFindingInputSchema = Type.Object(
    {
        ...Type.Omit(ReviewResponseFindingSchema, ["userDecision"]).properties,
        userDecision: Type.Optional(
            Type.String({
                minLength: 1,
                description: "Exact unsettled decision; omit when no user decision is needed.",
            }),
        ),
    },
    { additionalProperties: false },
)

export function reviewResponseFindings(findings: Static<typeof ReviewResponseFindingInputSchema>[]) {
    return findings.map((finding) => ({ ...finding, userDecision: finding.userDecision ?? null }))
}

// An entity review records only the findings the agent doesn't simply fix.
export const ReviewResponseSchema = Type.Object(
    {
        id: Type.String({ pattern: "^F[1-9][0-9]*$", description: "Finding label from the review" }),
        outcome: Type.Enum(["rejected", "needs-decision"], {
            type: "string",
            description:
                "rejected: the finding is wrong or not worth acting on. needs-decision: only the user can settle it.",
        }),
        explanation: Type.String({
            minLength: 1,
            description: "Plain words: why the finding is rejected, or the decision the user must make",
        }),
    },
    { additionalProperties: false },
)
export type ReviewResponse = Static<typeof ReviewResponseSchema>

export type ReviewFinding = Static<typeof ReviewResponseFindingSchema> & { severity: ReviewSeverity }

export interface ReviewReport {
    findings: ReviewFinding[]
    signoff: ReviewSignoff
}

/** The view a review declares in its tool result (`__lib/tool-view.ts`): its validated report, for the apps' card. */
export type ReviewView = { type: "review" } & ReviewReport

export function reviewView(report: ReviewReport): ReviewView {
    return { type: "review", findings: report.findings, signoff: report.signoff }
}

const FINDING_KEYS = [...Object.keys(ReviewResponseFindingSchema.properties), "severity"]
const REPORT_KEYS = ["findings", "signoff"] as const
const SEVERITIES = new Set<ReviewSeverity>(REVIEW_SEVERITIES)

export function reviewAgentOutputInstructions(): string {
    return [
        "Return only one JSON object. Do not wrap it in Markdown or add commentary.",
        "Your whole response must be that JSON object: put no summary, explanation, or other text before or after it.",
        "Use this exact shape:",
        '{"findings":[{"id":"F1","title":"Short direct title","severity":"blocking|note","problem":"What is wrong","useCase":"One simple supported scenario that demonstrates it","impact":"What concretely happens","resolution":"The direct correction","userDecision":null}],"signoff":"blocked"}',
        "Number finding IDs consecutively from F1. Use an empty findings array when there are no findings.",
        `Every finding must contain exactly these ${FINDING_KEYS.length} keys: ${FINDING_KEYS.join(", ")}. Never leave out severity.`,
        "Write short, direct, concrete sentences. Explain necessary technical terms. Do not use review-process jargon or list corrections without explaining the problem.",
        "Set userDecision to null when established requirements determine the correction. Otherwise state the exact decision the user must make.",
        "A finding is blocking only when the work, shipped as it is, would contain a defect (wrong behavior, a regression, data loss, a security problem), would break a stated requirement (the brief, the plan, a user decision, an active rule, or Project Policies), or can't proceed without a decision only the user can make.",
        "Everything else is a note: improvements, style, extra tests, clearer wording. A note never blocks and never causes another review, so raise only notes worth the reader's time.",
        "Use blocked exactly when at least one finding is blocking, and approved otherwise.",
    ].join("\n")
}

function isBlocking(finding: ReviewFinding): boolean {
    switch (finding.severity) {
        case "blocking":
            return true
        case "note":
            return false
    }
}

export function parseReviewReport(output: string): ReviewReport {
    const value = extractReportObject(output)
    assertRecord(value, "review report")
    assertExactKeys(value, REPORT_KEYS, "review report")
    if (!Array.isArray(value.findings)) throw new Error("review report findings must be an array")
    if (value.signoff !== "approved" && value.signoff !== "blocked") {
        throw new Error("review report signoff must be approved or blocked")
    }

    const findings = value.findings.map((finding, index) => parseFinding(finding, index))
    const blocking = findings.some(isBlocking)
    switch (value.signoff) {
        case "approved":
            if (blocking) throw new Error("approved review report must not contain a blocking finding")
            break
        case "blocked":
            if (!blocking) throw new Error("blocked review report must contain at least one blocking finding")
            break
    }
    return { findings, signoff: value.signoff }
}

export function renderReviewFindings(findings: readonly ReviewFinding[]): string {
    const lines = ["## Review findings", ""]
    if (findings.length === 0) return [...lines, "None."].join("\n")

    findings.forEach((finding, index) => {
        lines.push(
            `### ${index + 1}. ${trimBoundaryWhitespace(finding.title)} (${finding.id}, ${finding.severity})`,
            "",
            `**Problem:** ${trimBoundaryWhitespace(finding.problem)}`,
            "",
            `**Use case:** ${trimBoundaryWhitespace(finding.useCase)}`,
            "",
            `**Impact:** ${trimBoundaryWhitespace(finding.impact)}`,
            "",
            `**Resolution:** ${trimBoundaryWhitespace(finding.resolution)}`,
            "",
            `**User decision needed:** ${finding.userDecision === null ? "No." : `Yes. ${trimBoundaryWhitespace(finding.userDecision)}`}`,
        )
        if (index < findings.length - 1) lines.push("")
    })
    return lines.join("\n")
}

export function renderReviewDocument(report: ReviewReport): string {
    return `${renderReviewFindings(report.findings)}\n\n## Review status\n\n**Signoff:** ${report.signoff}\n`
}

/** Accepts one report object, alone or surrounded by prose or a code fence; validation stays strict. */
function extractReportObject(output: string): unknown {
    const trimmed = output.trim()
    try {
        return JSON.parse(trimmed)
    } catch {
        // Fall through to locating the report object inside surrounding text.
    }
    const candidates: Record<string, unknown>[] = []
    let index = trimmed.indexOf("{")
    while (index !== -1) {
        const end = balancedObjectEnd(trimmed, index)
        let candidate: unknown
        if (end !== undefined) {
            try {
                candidate = JSON.parse(trimmed.slice(index, end + 1))
            } catch {
                candidate = undefined
            }
        }
        if (isRecord(candidate) && "findings" in candidate) {
            candidates.push(candidate)
            index = trimmed.indexOf("{", end! + 1)
        } else {
            index = trimmed.indexOf("{", index + 1)
        }
    }
    if (candidates.length === 0) throw new Error("reviewer output must contain one JSON review report object")
    if (candidates.length > 1)
        throw new Error(`reviewer output contains ${candidates.length} JSON review report objects; return exactly one`)
    return candidates[0]
}

function balancedObjectEnd(text: string, start: number): number | undefined {
    let depth = 0
    let inString = false
    let escaped = false
    for (let index = start; index < text.length; index++) {
        const char = text[index]
        if (inString) {
            if (escaped) escaped = false
            else if (char === "\\") escaped = true
            else if (char === '"') inString = false
        } else if (char === '"') {
            inString = true
        } else if (char === "{") {
            depth++
        } else if (char === "}") {
            depth--
            if (depth === 0) return index
        }
    }
    return undefined
}

function parseFinding(value: unknown, index: number): ReviewFinding {
    const context = `review finding ${index + 1}`
    assertRecord(value, context)
    assertExactKeys(value, FINDING_KEYS, context)
    const expectedId = `F${index + 1}`
    if (value.id !== expectedId) throw new Error(`${context} id must be ${expectedId}`)
    if (typeof value.severity !== "string" || !SEVERITIES.has(value.severity as ReviewSeverity)) {
        throw new Error(`${context} severity is invalid`)
    }
    const title = requiredString(value.title, `${context} title`)
    const useCase = requiredString(value.useCase, `${context} useCase`)
    const problem = requiredString(value.problem, `${context} problem`)
    const impact = requiredString(value.impact, `${context} impact`)
    const resolution = requiredString(value.resolution, `${context} resolution`)
    const userDecision = value.userDecision
    if (userDecision !== null && (typeof userDecision !== "string" || !userDecision.trim())) {
        throw new Error(`${context} userDecision must be null or a non-empty string`)
    }
    return {
        id: value.id,
        title,
        severity: value.severity as ReviewSeverity,
        useCase,
        problem,
        impact,
        resolution,
        userDecision,
    }
}

function isRecord(value: unknown): value is Record<string, unknown> {
    return value !== null && typeof value === "object" && !Array.isArray(value)
}

function assertRecord(value: unknown, context: string): asserts value is Record<string, unknown> {
    if (!isRecord(value)) throw new Error(`${context} must be an object`)
}

function assertExactKeys(value: Record<string, unknown>, expected: readonly string[], context: string): void {
    const actual = Object.keys(value)
    const missing = expected.filter((key) => !actual.includes(key))
    const unexpected = actual.filter((key) => !expected.includes(key))
    const problems = [
        ...(missing.length ? [`is missing ${missing.join(", ")}`] : []),
        ...(unexpected.length ? [`has unexpected ${unexpected.join(", ")}`] : []),
    ]
    if (problems.length) throw new Error(`${context} ${problems.join(" and ")}`)
}

function requiredString(value: unknown, context: string): string {
    if (typeof value !== "string" || !value.trim()) throw new Error(`${context} must be non-empty`)
    return value
}

function trimBoundaryWhitespace(value: string): string {
    return value.trim()
}
