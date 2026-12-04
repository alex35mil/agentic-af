import "./host-runtime.ts"

import assert from "node:assert/strict"
import { describe, it } from "node:test"

import { createEventBus, type ExtensionAPI } from "@earendil-works/pi-coding-agent"

import { type Contribution, contributeToPitonContext } from "../extensions/__lib/piton-context.ts"
import pitonContext, {
    gatherContributions,
    notesBytes,
    PITON_CONTEXT_SECTION,
    PITON_NOTES_BUDGET,
    renderPitonContext,
} from "../extensions/piton-context/index.ts"
import registerIntegrations from "../workflows/extensions/integrations/index.ts"

type Handler = (event: unknown, ctx: unknown) => unknown

/** A minimal ExtensionAPI: a shared event bus and the handlers registered on it. */
function fakePi() {
    const handlers = new Map<string, Handler[]>()
    const events = createEventBus()
    const pi = {
        events,
        on: (name: string, handler: Handler) => handlers.set(name, [...(handlers.get(name) ?? []), handler]),
    } as unknown as ExtensionAPI
    const run = async (cwd = "/repo") => {
        const sections: Record<string, string> = {}
        for (const handler of handlers.get("before_agent_start") ?? [])
            await handler({ systemPromptOptions: { sections } }, { cwd })
        return sections
    }
    return { pi, run }
}

const note = (id: string, order: number, text: string): Contribution => ({
    id,
    order,
    title: id[0].toUpperCase() + id.slice(1),
    content: { kind: "note", text },
})

describe("Piton context section", () => {
    it("renders contributions in order under their titles, and leaves the section out when none applies", async () => {
        const { pi, run } = fakePi()
        // Contributors before and after the owner both count: the request goes out on every run.
        contributeToPitonContext(pi, () => note("workers", 200, "Workers note."))
        pitonContext(pi)
        contributeToPitonContext(pi, () => note("sandbox", 100, "Sandbox note."))
        contributeToPitonContext(pi, () => undefined)
        const section = (await run())[PITON_CONTEXT_SECTION]
        assert.ok(section)
        assert.ok(section.indexOf("# Sandbox\n\nSandbox note.") < section.indexOf("# Workers\n\nWorkers note."))

        const empty = fakePi()
        pitonContext(empty.pi)
        contributeToPitonContext(empty.pi, () => undefined)
        assert.equal(renderPitonContext([]), undefined)
        assert.equal(PITON_CONTEXT_SECTION in (await empty.run()), false)
    })

    it("asks contributors for the run's working directory", () => {
        const { pi } = fakePi()
        const seen: string[] = []
        contributeToPitonContext(pi, ({ cwd }) => {
            seen.push(cwd)
            return undefined
        })
        gatherContributions(pi, "/work/one")
        assert.deepEqual(seen, ["/work/one"])
    })

    it("keeps a contribution's own headings under its title", () => {
        const text = renderPitonContext([
            {
                id: "project-policies",
                order: 1,
                title: "Project Policies",
                content: {
                    kind: "userContent",
                    text: "Precedence.\n\n## From a.md\n\nA.\n\n```md\n# not a heading\n```",
                },
            },
        ])!
        assert.match(text, /# Project Policies\n\nPrecedence\.\n\n### From a\.md/)
        assert.match(text, /```md\n# not a heading\n```/)
    })

    it("counts Piton's notes against the budget, never the user's content", () => {
        const user: Contribution = {
            id: "project-policies",
            order: 1,
            title: "Project Policies",
            content: { kind: "userContent", text: "x".repeat(10_000) },
        }
        assert.equal(notesBytes([note("a", 1, "abc"), user]), 3)
    })

    it("keeps every note this package contributes within the budget", () => {
        const { pi } = fakePi()
        registerIntegrations({ ...pi, registerTool() {}, registerCommand() {} } as unknown as ExtensionAPI)
        // The workflows contribute in a workspace that uses them; the test runtime's settings have them on.
        const contributions = gatherContributions(pi, process.cwd())
        assert.ok(contributions.some((contribution) => contribution.id === "workflows"))
        assert.ok(notesBytes(contributions) <= PITON_NOTES_BUDGET, `notes take ${notesBytes(contributions)} bytes`)
    })
})
