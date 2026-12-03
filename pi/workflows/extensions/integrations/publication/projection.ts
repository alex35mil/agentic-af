import type { ShippedPart } from "../../__lib/parts.js"

/** How a plan is published: a GitHub issue comment or a Linear document. */
export type PlanPresentationKind = "github-plan-comment" | "linear-plan-document"

/**
 * A plan carries the Task's finished parts, in shipped order, which render as a code-owned Parts section; every other
 * entity, and a Task that doesn't ship in parts, passes none.
 */
export type ProviderBodyPresentation =
    | { kind: PlanPresentationKind; parts: readonly ShippedPart[] }
    | { kind: "github-pull-request"; issueReference?: PullRequestIssueLine }

/** The issue line under a PR body: `Closes #N`, or `Part of <reference>` for a part of a Task that ships in parts. */
export type PullRequestIssueLine = { kind: "closes"; issueNumber: number } | { kind: "partOf"; reference: string }

function issueLine(line: PullRequestIssueLine): string {
    switch (line.kind) {
        case "closes":
            return `Closes #${line.issueNumber}`
        case "partOf":
            return partOfLine(line.reference)
    }
}

function partOfLine(reference: string): string {
    return `Part of ${reference}`
}

/** Whether a PR body carries the rendered `Part of <reference>` line: how restore tells a Task's parts. */
export function hasPartOfLine(body: string, reference: string): boolean {
    return body.split(/\r?\n/).some((line) => line.trim() === partOfLine(reference))
}

export const LINEAR_PLAN_DOCUMENT_TITLE = "Plan"

const expectedSource = "Provider body requires a nonempty ## Overview followed by nonempty level-two detail sections."

export function renderProviderBody(source: string, presentation: ProviderBodyPresentation): string {
    const { overview, sections, newline } = splitProviderSource(removeRootHeading(source))
    const separation = newline.repeat(2)
    let body: string
    if (presentation.kind === "github-pull-request") {
        const folds = sections.map((section) =>
            renderGitHubDetails(
                section.title,
                trimSectionEnd(section.content.replace(/^(?:[ \t]*\r?\n)+/, "")),
                newline,
            ),
        )
        body = `${overview}${separation}<hr />${separation}${folds.join(separation)}`
    } else {
        const details = trimSectionEnd(sections.map((section) => section.heading + section.content).join(""))
        const parts = renderPlanParts(presentation.parts, newline)
        const visible = renderPlanOverview(overview, newline, presentation.kind) + (parts && separation + parts)
        if (presentation.kind === "linear-plan-document") {
            assertNoLinearFoldLines(visible, "plan overview")
            assertNoLinearFoldLines(details, "plan details")
        }
        const folded =
            presentation.kind === "linear-plan-document"
                ? `${LINEAR_FOLD_OPEN} Full plan${separation}${details}${separation}${LINEAR_FOLD_OPEN}`
                : renderGitHubDetails("Full plan", details, newline)
        body = `${visible}${separation}${folded}`
    }
    return presentation.kind === "github-pull-request" && presentation.issueReference !== undefined
        ? `${body}${separation}---${separation}${issueLine(presentation.issueReference)}`
        : body
}

// Linear's native fold: `>>> Title` opens it and a bare `>>>` closes it. Linear treats any line
// starting with `>>>` as a fold boundary, even inside fenced code, so content must not have one.
export const LINEAR_FOLD_OPEN = ">>>"

export function hasLinearFoldLine(text: string): boolean {
    return /^[ \t]*>>>/m.test(text)
}

export function assertNoLinearFoldLines(text: string, label: string): void {
    if (hasLinearFoldLine(text))
        throw new Error(
            `Linear reads a line starting with \`>>>\` as a fold boundary, even inside code blocks; rewrite that line in the ${label} before publishing`,
        )
}

interface ProviderSourceSection {
    title: string
    heading: string
    content: string
}

function renderGitHubDetails(title: string, content: string, newline: string): string {
    const label = title
        .replaceAll("&", "&amp;")
        .replaceAll("<", "&lt;")
        .replaceAll(">", "&gt;")
        .replaceAll('"', "&quot;")
    const separation = newline.repeat(2)
    return `<details>${newline}<summary>${label}</summary>${separation}${content}${separation}</details>`
}

function renderPlanOverview(
    overview: string,
    newline: string,
    kind: "github-plan-comment" | "linear-plan-document",
): string {
    let rendered = overview
    for (const heading of [...providerHeadings(overview)].reverse()) {
        if (heading.start === 0 && kind === "linear-plan-document") {
            rendered = rendered.slice(heading.content).replace(/^[ \t]*(?:\r\n|\n)/, "")
            continue
        }
        const title =
            heading.start === 0
                ? "# Plan"
                : heading.level === 3 && heading.title === "Plan highlights"
                  ? "## Highlights"
                  : undefined
        if (title)
            rendered =
                rendered.slice(0, heading.start) +
                title +
                (heading.heading.endsWith("\n") ? newline : "") +
                rendered.slice(heading.content)
    }
    return rendered
}

function* providerHeadings(body: string) {
    let fence: { marker: string; length: number } | undefined
    for (const match of body.matchAll(/[^\n]*(?:\n|$)/g)) {
        const line = match[0].replace(/\r?\n$/, "")
        const marker = /^ {0,3}(`{3,}|~{3,})(.*)$/.exec(line)
        if (fence) {
            if (marker && marker[1][0] === fence.marker && marker[1].length >= fence.length && !marker[2].trim())
                fence = undefined
            continue
        }
        if (marker && (marker[1][0] === "~" || !marker[2].includes("`"))) {
            fence = { marker: marker[1][0], length: marker[1].length }
            continue
        }
        const heading = /^(#{2,3})[ \t]+(\S.*)$/.exec(line)
        if (heading)
            yield {
                start: match.index,
                content: match.index + match[0].length,
                title: heading[2].trimEnd(),
                heading: match[0],
                level: heading[1].length,
            }
    }
    if (fence) throw new Error(`${expectedSource} Close the fenced code block before rendering.`)
}

function splitProviderSource(body: string): { overview: string; sections: ProviderSourceSection[]; newline: string } {
    const overviewHeading = /^##[ \t]+Overview[ \t]*(?:\r\n|\n|$)/.exec(body)
    if (!overviewHeading) throw new Error(expectedSource)

    const sections = [...providerHeadings(body)].filter((heading) => heading.level === 2)
    if (sections.length < 2) throw new Error(expectedSource)
    for (let index = 0; index < sections.length; index++) {
        if (!body.slice(sections[index].content, sections[index + 1]?.start ?? body.length).trim())
            throw new Error(expectedSource)
    }

    const boundary = sections[1].start
    return {
        overview: trimSectionEnd(body.slice(0, boundary)),
        sections: sections.slice(1).map((section, index) => ({
            title: section.title,
            heading: section.heading,
            content: body.slice(section.content, sections[index + 2]?.start ?? body.length),
        })),
        newline: overviewHeading[0].endsWith("\r\n") ? "\r\n" : "\n",
    }
}

function trimSectionEnd(section: string): string {
    return section.replace(/(?:\r?\n[ \t]*)+$/, "")
}

function removeRootHeading(source: string): string {
    const heading = /^#[ \t]+[^\r\n]*(?:\r\n|\n|$)/.exec(source)
    if (!heading) return source

    const remainder = source.slice(heading[0].length)
    const blankLine = /^[ \t]*(?:\r\n|\n)/.exec(remainder)
    return blankLine ? remainder.slice(blankLine[0].length) : remainder
}

const PUBLICATION_MARKER = /^<!-- plan-publication:([^ >]+) -->$/
const ATTRIBUTION = /^(?:<sub>Sent via [^\r\n]+<\/sub>|\*Sent via [^\r\n]+\*)$/

// The publication marker tokens in a published body; GitHub plan comments carry exactly one.
export function publicationMarkerTokens(body: string): string[] {
    return body.split(/\r?\n/).flatMap((line) => PUBLICATION_MARKER.exec(line.trim())?.[1] ?? [])
}

const PARTS_HEADING = "Parts"

/**
 * A plan's Parts section: one line per finished part, linking its PR (Linear doesn't autolink `#N`), with its outcome
 * and title. Empty when nothing has shipped.
 */
export function renderPlanParts(parts: readonly ShippedPart[], newline = "\n"): string {
    if (parts.length === 0) return ""
    const lines = parts.map(
        (part) => `- [#${part.pullRequest.number}](${part.pullRequest.url}) ${part.outcome}: ${part.title}`,
    )
    return [`## ${PARTS_HEADING}`, "", ...lines].join(newline)
}

/**
 * A published plan split into its visible overview, its Parts section (empty when it has none), and its folded
 * details, without the publication marker and attribution, with `\n` newlines. The source overview can't hold a
 * level-two heading (one would end it), so the only level-two `Parts` heading outside a fence is the section, which
 * runs to the fold.
 */
function splitPublishedPlan(body: string, kind: PlanPresentationKind) {
    const lines = body.split(/\r?\n/)
    const kept = lines.filter((line) => !PUBLICATION_MARKER.test(line.trim()) && !ATTRIBUTION.test(line.trim()))
    const text = kept.join("\n").replace(/\s+$/, "")

    // Linear stores the fold as `>>>`, sometimes with trailing spaces on its boundary lines.
    const fold =
        kind === "github-plan-comment"
            ? /\n*<details>\n<summary>Full plan<\/summary>\n\n([\s\S]*?)\n\n<\/details>$/.exec(text)
            : /\n*>>> Full plan[ \t]*\n\n([\s\S]*?)\n\n>>>[ \t]*$/.exec(text)
    if (!fold) throw new Error("published plan has no Full plan fold to restore from")
    const visible = text.slice(0, fold.index)
    const heading = [...providerHeadings(visible)].find((found) => found.level === 2 && found.title === PARTS_HEADING)
    return {
        overview: heading ? visible.slice(0, heading.start) : visible,
        parts: heading ? visible.slice(heading.start).replace(/\s+$/, "") : "",
        details: fold[1],
    }
}

/**
 * The text of a reviewed document's `## Overview` section, without its heading, up to the next level-two heading;
 * undefined when it has none or it's empty.
 */
export function overviewText(source: string): string | undefined {
    const body = removeRootHeading(source)
    const headings = [...providerHeadings(body)].filter((heading) => heading.level === 2)
    const index = headings.findIndex((heading) => heading.title === "Overview")
    if (index < 0) return undefined
    const text = body.slice(headings[index].content, headings[index + 1]?.start ?? body.length).trim()
    return text || undefined
}

/** The Parts section of a published plan, as published; empty when it has none. */
export function publishedPlanParts(body: string, kind: PlanPresentationKind): string {
    return splitPublishedPlan(body, kind).parts
}

// The inverse of tracker plan rendering: rebuilds the reviewed source from a published
// GitHub comment or Linear document body, without its publication marker, attribution, and
// code-rendered Parts section. The root title comes from the tracker item.
export function restoreProviderSource(body: string, kind: PlanPresentationKind, title: string): string {
    const newline = body.includes("\r\n") ? "\r\n" : "\n"
    const split = splitPublishedPlan(body, kind)
    let overview = split.overview
    const details = split.details
    if (kind === "github-plan-comment") {
        if (!/^# Plan\n/.test(overview)) throw new Error("published GitHub plan must start with `# Plan`")
        overview = overview.replace(/^# Plan\n/, "## Overview\n")
    } else overview = `## Overview\n\n${overview}`
    overview = overview.replace(/^## Highlights$/m, "### Plan highlights")
    const text = `# ${title.trim()}\n\n${overview.replace(/\s+$/, "")}\n\n${details}\n`
    return text.replaceAll("\n", newline)
}

export type ProjectionVerification =
    | { result: "exact"; verified: true; requiresApproval: false }
    | { result: "different"; verified: false; requiresApproval: true; guidance: string }

export function verifyMarkdownProjection(expected: string, actual: string): ProjectionVerification {
    if (expected === actual) return { result: "exact", verified: true, requiresApproval: false }
    return {
        result: "different",
        verified: false,
        requiresApproval: true,
        guidance:
            "Review the exact diff. If this is harmless formatting and byte-for-byte comparison is annoying, consider using a Markdown parser and normalized comparison.",
    }
}
