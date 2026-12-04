import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"

import { type Contribution, type ContributionRequest, PITON_CONTEXT_EVENT } from "../__lib/piton-context.js"

/** The system-prompt section's tag: `<piton>`. */
export const PITON_CONTEXT_SECTION = "piton"

/** What Piton's own notes may take together, in bytes; user content (Project Policies) isn't counted. */
export const PITON_NOTES_BUDGET = 4096

const LEAD = "What Piton adds to this session. Each part applies while its feature is on."

// Owns the one `<piton>` section of the system prompt. On every agent run it asks the features for their part
// (`__lib/piton-context.ts`), renders what they return in order, and leaves the section out when none applies.
export default function pitonContext(pi: ExtensionAPI): void {
    pi.on("before_agent_start", async (event, ctx) => {
        const section = renderPitonContext(gatherContributions(pi, ctx.cwd))
        const sections = event.systemPromptOptions.sections
        if (section) sections[PITON_CONTEXT_SECTION] = section
        else delete sections[PITON_CONTEXT_SECTION]
    })
}

/** Every contribution for this run. Contributors add theirs synchronously while the request is emitted. */
export function gatherContributions(pi: Pick<ExtensionAPI, "events">, cwd: string): Contribution[] {
    const contributions: Contribution[] = []
    const request: ContributionRequest = { run: { cwd }, add: (contribution) => contributions.push(contribution) }
    pi.events.emit(PITON_CONTEXT_EVENT, request)
    return contributions
}

/** The section's text, or nothing when no feature contributed. */
export function renderPitonContext(contributions: readonly Contribution[]): string | undefined {
    if (contributions.length === 0) return undefined
    const ordered = [...contributions].sort((a, b) => a.order - b.order || a.id.localeCompare(b.id))
    const parts = ordered.map(
        (contribution) => `# ${contribution.title}\n\n${demoteHeadings(contribution.content.text.trim())}`,
    )
    return [LEAD, ...parts].join("\n\n")
}

/** The bytes Piton's own notes take; user content isn't counted. */
export function notesBytes(contributions: readonly Contribution[]): number {
    return contributions.reduce((sum, contribution) => {
        switch (contribution.content.kind) {
            case "note":
                return sum + Buffer.byteLength(contribution.content.text)
            case "userContent":
                return sum
        }
    }, 0)
}

/** Moves every Markdown heading one level down, so a contribution's own headings stay under its title. */
function demoteHeadings(text: string): string {
    let fence: string | undefined
    return text
        .split("\n")
        .map((line) => {
            const marker = line.match(/^\s*(```+|~~~+)/)?.[1]
            if (marker) {
                if (!fence) fence = marker
                else if (marker.startsWith(fence)) fence = undefined
                return line
            }
            return !fence && /^#{1,5} /.test(line) ? `#${line}` : line
        })
        .join("\n")
}
