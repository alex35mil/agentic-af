import "./host-runtime.ts"

import assert from "node:assert/strict"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import { DeliveryCleanupInputSchema } from "../workflows/extensions/deliverable/cleanup.ts"

// Structural checks for workflow guidance. These tests deliberately avoid asserting
// specific wording in Markdown: guidance prose is reviewed, not regex-pinned.

function markdownFiles(directory: string): string[] {
    return fs.readdirSync(directory, { withFileTypes: true }).flatMap((entry) => {
        const file = path.join(directory, entry.name)
        return entry.isDirectory() ? markdownFiles(file) : entry.name.endsWith(".md") ? [file] : []
    })
}

function links(file: string): { target: string; anchor?: string }[] {
    const source = fs.readFileSync(file, "utf-8")
    const raw = [
        ...[...source.matchAll(/`((?:\.\.\/|\.\/)[^`\n]+\.md)`/g)].map((match) => match[1]),
        ...[...source.matchAll(/\]\(([^\s)]+\.md(?:#[^)]*)?)\)/g)].map((match) => match[1]),
    ].filter((link) => !link.includes("://"))
    return raw.map((link) => {
        const [relative, anchor] = link.split("#")
        return { target: path.normalize(path.join(path.dirname(file), relative)), anchor }
    })
}

function dependencies(file: string): string[] {
    return [...new Set(links(file).map((link) => link.target))]
}

function guidanceGraph(entry: string, seen = new Set<string>()): Set<string> {
    if (seen.has(entry)) return seen
    seen.add(entry)
    for (const dependency of dependencies(entry)) guidanceGraph(dependency, seen)
    return seen
}

function headingSlugs(file: string): Set<string> {
    const source = fs.readFileSync(file, "utf-8").replace(/```[\s\S]*?```/g, "")
    return new Set(
        [...source.matchAll(/^#{1,6}\s+(.+?)\s*#*$/gm)].map((match) =>
            match[1]
                .trim()
                .toLowerCase()
                .replace(/[^\p{L}\p{N}\s_-]/gu, "")
                .replace(/\s/g, "-"),
        ),
    )
}

function hasReadFirst(file: string): boolean {
    return /^#{1,6}\s+Read first\s*$/im.test(fs.readFileSync(file, "utf-8").replace(/```[\s\S]*?```/g, ""))
}

function readFirst(file: string): string[] {
    const source = fs.readFileSync(file, "utf-8").replace(/```[\s\S]*?```/g, "")
    const section = source.match(/^## Read first\n([\s\S]*?)(?=^#{1,2} |(?![\s\S]))/m)?.[1]
    if (!section) return []
    // Every list item in the section counts, bulleted or numbered, including blank-separated ones.
    const list = section
        .split("\n")
        .filter((line) => /^\s*(?:[-*+]|\d+[.)]) /.test(line))
        .join("\n")
    return [...list.matchAll(/\]\(([^)#\s]+\.md)(?:#[^)]*)?\)/g)].map((match) =>
        path.normalize(path.join(path.dirname(file), match[1])),
    )
}

function skillGrants(skill: string): string[] {
    const frontmatter = fs.readFileSync(`workflows/skills/${skill}/SKILL.md`, "utf-8").split("---")[1]
    return [...frontmatter.matchAll(/^ +- +"([^"]+)"$/gm)].map((match) => match[1])
}

const guidanceFiles = [
    "README.md",
    "UPGRADING.md",
    ...markdownFiles("workflows"),
    ...markdownFiles("extensions"),
    ...markdownFiles("skills"),
]

describe("workflow guidance structure", () => {
    it("resolves every concrete Markdown dependency from its owning directory", () => {
        for (const file of guidanceFiles) {
            for (const dependency of dependencies(file)) {
                assert.equal(fs.existsSync(dependency), true, `${file} references missing ${dependency}`)
            }
        }
    })

    it("resolves every Markdown heading anchor", () => {
        for (const file of guidanceFiles) {
            for (const { target, anchor } of links(file)) {
                if (!anchor || !fs.existsSync(target)) continue
                assert.ok(headingSlugs(target).has(anchor), `${file} links to missing heading ${target}#${anchor}`)
            }
        }
    })

    it("keeps shared operational contracts reachable from every work skill", () => {
        for (const skill of ["epic", "task"]) {
            const graph = guidanceGraph(`workflows/skills/${skill}/SKILL.md`)
            for (const reference of [
                "core.md",
                "tools.md",
                "artifacts.md",
                "planning.md",
                "phase.md",
                "review.md",
                "communication.md",
                "setup.md",
                "integrations/shared.md",
                "integrations/tracker/github.md",
                "integrations/tracker/linear.md",
                "integrations/forge/github.md",
                "integrations/forge/merge.md",
                "integrations/recovery.md",
                "session-analysis.md",
            ])
                assert.ok(graph.has(`workflows/references/${reference}`), `${skill} must reach ${reference}`)
            if (skill !== "epic")
                for (const reference of [
                    "deliverable.md",
                    "deliverable/submission.md",
                    "deliverable/shipping.md",
                    "deliverable/extras.md",
                ])
                    assert.ok(graph.has(`workflows/references/${reference}`), `${skill} must reach ${reference}`)
            assert.ok(graph.has("workflows/references/epic.md"), `${skill} must reach epic.md`)
        }
        for (const skill of ["backlog", "todo", "project-setup", "pr"]) {
            const graph = guidanceGraph(`workflows/skills/${skill}/SKILL.md`)
            assert.ok(graph.has("workflows/references/core.md"), `${skill} must reach core.md`)
            if (skill === "pr") {
                for (const reference of [
                    "incoming",
                    "checkout",
                    "fixes",
                    "publishing",
                    "project",
                    "shipping",
                    "automation",
                ])
                    assert.ok(graph.has(`workflows/references/pr/${reference}.md`), `pr must reach pr/${reference}.md`)
                assert.ok(graph.has("workflows/references/integrations/forge/merge.md"), "pr must reach forge/merge.md")
                assert.ok(graph.has("workflows/references/session-analysis.md"), "pr must reach session-analysis.md")
                continue
            }
            if (skill === "project-setup")
                for (const reference of ["github-project", "incoming-pr-intake", "permissions"])
                    assert.ok(
                        graph.has(`workflows/references/setup/${reference}.md`),
                        `project-setup must reach setup/${reference}.md`,
                    )
            assert.ok(graph.has("workflows/references/integrations/shared.md"))
            assert.ok(graph.has("workflows/references/integrations/tracker/github.md"))
            assert.ok(graph.has("workflows/references/integrations/tracker/linear.md"))
        }
    })

    it("lets every skill reach the shared queue and reporting contract", () => {
        for (const skill of ["epic", "task", "backlog", "todo", "project-setup"]) {
            const graph = guidanceGraph(`workflows/skills/${skill}/SKILL.md`)
            assert.ok(graph.has("workflows/references/queue.md"), `${skill} must reach queue.md`)
        }
    })

    it("counts every Read first bullet, including blank-separated ones", () => {
        const directory = fs.mkdtempSync(path.join(os.tmpdir(), "read-first-"))
        try {
            const file = path.join(directory, "SKILL.md")
            fs.writeFileSync(
                file,
                "# Skill\n\n## Read first\n\n- [A](./a.md)\n\n- [B](./b.md#x)\n1. [E](./e.md)\n\nWhen later, read [C](./c.md).\n\n## Next\n\n- [D](./d.md)\n",
            )
            assert.deepEqual(readFirst(file), [
                path.join(directory, "a.md"),
                path.join(directory, "b.md"),
                path.join(directory, "e.md"),
            ])
            const reference = path.join(directory, "reference.md")
            fs.writeFileSync(reference, "# Reference\n\n### Read First\n\n1. [Setup](./setup.md)\n")
            assert.equal(hasReadFirst(reference), true, "a numbered or differently leveled heading is still detected")
            fs.writeFileSync(reference, "# Reference\n\n```md\n## Read first\n```\n")
            assert.equal(hasReadFirst(reference), false, "headings inside code blocks are ignored")
        } finally {
            fs.rmSync(directory, { recursive: true, force: true })
        }
    })

    it("reads up front only what a skill lists under Read first", () => {
        for (const file of markdownFiles("workflows/references"))
            assert.equal(hasReadFirst(file), false, `${file} must not have a Read first section; only skills do`)
        for (const skill of fs.readdirSync("workflows/skills")) {
            const entries = readFirst(`workflows/skills/${skill}/SKILL.md`)
            assert.ok(entries.includes("workflows/references/core.md"), `${skill} must read core.md first`)
            for (const entry of entries) assert.ok(fs.existsSync(entry), `${skill} reads missing ${entry}`)
        }
    })

    it("keeps each skill's up-front instructions within its size budget", () => {
        // Measured plus ~10% headroom, never above the previous budget (last lowered in #194).
        // Lower these as text shrinks; raising one is a deliberate change that needs a stated reason.
        // task and epic: raised for the blocker steps (#440); fitting them in meant dropping the step and tool names.
        // Raised again for Epic conversion (#452): the cuts that fit dropped when and in which order to read its
        // reference. epic raised for the Blocked by guidance (#457): fitting it in (#442) dropped the template line,
        // the format link, and what a missing line means. task and epic raised for parent Tasks (#443): the planTask and
        // restoreParentTask routes, when to read the parent Task reference, and, in the shared planning and artifacts
        // references, that a subtask plan always waits and that a parent Task is a parent; the procedure loads on demand.
        // task raised for Tasks that ship in parts (#465): the grants for its five part tools, where a Task in parts
        // resumes (its current part's branch, or none between parts), and what its parts record and archive are;
        // the procedure loads on demand. epic raised for the code layout (#226): the shared planning reference says when a
        // Task plan has a code layout and what it holds; cutting it would weaken the guidance the user asked to keep
        // whole. epic raised for children started from the parent's session (#535): how to start a startable Task (the
        // Task skill's Initialize) and the boundary that its work needs its own branch, plan, and review; the prune
        // rule forbids cutting what makes a step happen. #448 replaces this budget rule.
        const budgets: Record<string, number> = {
            backlog: 12_200,
            todo: 12_500,
            task: 39_700,
            epic: 41_500,
            pr: 29_700,
            "project-setup": 46_300,
        }
        assert.deepEqual(Object.keys(budgets).sort(), fs.readdirSync("workflows/skills").sort())
        for (const [skill, budget] of Object.entries(budgets)) {
            const entry = `workflows/skills/${skill}/SKILL.md`
            const bytes = [entry, ...readFirst(entry)].reduce((sum, file) => sum + fs.statSync(file).size, 0)
            assert.ok(bytes <= budget, `${skill} loads ${bytes} bytes up front; budget is ${budget}`)
        }
    })

    it("grants the workflow tools each skill requires", () => {
        // The permissions extension reads these grants at runtime; the tool-contract
        // inventory only rejects unknown names, so missing grants are checked here.
        // Both parents (an Epic, and a parent Task through the task skill) submit and ship their umbrella branch.
        const umbrellaDelivery = [
            "sync_umbrella_branch",
            "push_umbrella_branch",
            "begin_resource_creation",
            "record_resource_creation",
            "find_pull_request",
            "prepare_integration_shipping",
            "prepare_integration_merge",
            "cleanup_delivery_branch",
            "prepare_merge_resolution_comment",
        ]
        const required: Record<string, string[]> = {
            epic: [
                "review_epic",
                "prepare_tracker_publication",
                "render_provider_body",
                "inspect_session_analysis",
                "inspect_integrations",
                ...umbrellaDelivery,
            ],
            task: [
                ...umbrellaDelivery,
                "mark_task_in_parts",
                "record_task_part",
                "drop_task_part",
                "discard_task_part",
                "start_next_task_part",
                "review_task",
                "prepare_tracker_publication",
                "render_provider_body",
                "inspect_session_analysis",
                "inspect_integrations",
                "inspect_gate",
                "route_task",
                "preflight_task",
                "init_local_task",
            ],
            pr: ["inspect_session_analysis", "inspect_integrations"],
            "project-setup": ["inspect_permissions", "inspect_project_setup"],
        }
        for (const [skill, tools] of Object.entries(required)) {
            const grants = skillGrants(skill)
            for (const tool of tools) assert.ok(grants.includes(tool), `${skill} must grant ${tool}`)
        }
        assert.deepEqual(skillGrants("todo"), ["inspect_integrations", "inspect_queue_intake"])
    })

    it("keeps setup configuration examples valid JSON", () => {
        const files = ["workflows/references/setup.md", ...markdownFiles("workflows/references/setup")]
        let examples = 0
        for (const file of files) {
            const blocks = [...fs.readFileSync(file, "utf-8").matchAll(/```json\n([\s\S]*?)```/g)]
            examples += blocks.length
            for (const [index, block] of blocks.entries())
                assert.doesNotThrow(() => JSON.parse(block[1]), `${file} JSON example ${index + 1} must parse`)
        }
        assert.ok(examples > 0)
    })

    it("keeps Deliverable cleanup inputs to the one-shot tool schema", () => {
        assert.deepEqual(Object.keys(DeliveryCleanupInputSchema.properties).sort(), ["entityDir", "evidence"])
    })

    it("keeps publication policy separate from the Pi wrapper and MCP attachment", () => {
        const publication = fs.readFileSync("workflows/extensions/integrations/publication/signature.ts", "utf-8")
        assert.doesNotMatch(publication, /^import\b/m)
        const wrapper = fs.readFileSync("workflows/extensions/integrations/publication/signature-tool.ts", "utf-8")
        assert.deepEqual(
            [...wrapper.matchAll(/from "([^"]+)"/g)].map((match) => match[1]),
            ["node:fs", "node:path", "@earendil-works/pi-coding-agent", "typebox", "./signature.js"],
        )
        assert.match(
            fs.readFileSync("workflows/extensions/integrations/index.ts", "utf-8"),
            /from "\.\/publication\/signature-mcp\.js"/,
        )
    })
})
