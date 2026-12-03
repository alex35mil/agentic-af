import "./host-runtime.ts"

import assert from "node:assert/strict"
import { describe, it } from "node:test"

import {
    comparablePlan,
    hasAnnouncementToken,
    planFingerprint,
    planSourceDiff,
    renderAnnouncement,
} from "../workflows/extensions/integrations/publication/plan-announcement.ts"
import { unifiedDiff } from "../workflows/extensions/integrations/publication/plan-diff.ts"
import type { DeliverableStatus } from "../workflows/extensions/__lib/entity.ts"
import type { IntegrationRoles } from "../workflows/extensions/integrations/config.ts"
import { partComment, renderPartComment } from "../workflows/extensions/integrations/part-comment.ts"
import { fixtureToolName, workflowMcpCatalog } from "./mcp-catalog-fixture.ts"
import {
    publishedPlanParts,
    renderProviderBody,
    restoreProviderSource,
} from "../workflows/extensions/integrations/publication/projection.ts"
import type { ShippedPart } from "../workflows/extensions/__lib/parts.ts"

const overview = "## Overview\n\nMake entries easy to scan.\n\n### Plan highlights\n\n- Preserve all details."
const details =
    "## Behavior\n\nKeep `src/example.ts`, **formatting**, and tables.\n\n| Case | Outcome |\n| --- | --- |\n| Read | Complete |"
const source = `# Plan\n\n${overview}\n\n${details}\n`
const githubOverview = "# Plan\n\nMake entries easy to scan.\n\n## Highlights\n\n- Preserve all details."
const github = `${githubOverview}\n\n<details>\n<summary>Full plan</summary>\n\n${details}\n\n</details>`

describe("workflow provider body renderer", () => {
    it("titles GitHub plans and highlights while folding the complete supporting details", () => {
        assert.equal(renderProviderBody(source, { kind: "github-plan-comment", parts: [] }), github)
        assert.ok(!github.includes("<details open>"))
    })

    it("uses Linear's stored `>>>` fold without changing the content", () => {
        assert.equal(
            renderProviderBody(source, { kind: "linear-plan-document", parts: [] }),
            `${githubOverview.slice("# Plan\n\n".length)}\n\n>>> Full plan\n\n${details}\n\n>>>`,
        )
    })

    it("shows a Task's finished parts after the overview, and restores the plan without them", () => {
        const parts: ShippedPart[] = [
            {
                branch: "5-a",
                title: "First part",
                pullRequest: { number: 7, url: "https://github.com/o/r/pull/7" },
                outcome: "merged",
            },
            {
                branch: "5-b",
                title: "Second part",
                pullRequest: { number: 8, url: "https://github.com/o/r/pull/8" },
                outcome: "dropped",
            },
        ]
        const section =
            "## Parts\n\n- [#7](https://github.com/o/r/pull/7) merged: First part\n- [#8](https://github.com/o/r/pull/8) dropped: Second part"
        // An overview with a fenced `## Parts` line keeps it: only the rendered section is cut.
        const fenced = source.replace("- Preserve all details.", "- Preserve all details.\n\n```\n## Parts\n```")
        for (const kind of ["github-plan-comment", "linear-plan-document"] as const) {
            const rendered = renderProviderBody(fenced, { kind, parts })
            const fold = kind === "github-plan-comment" ? "<details>" : ">>> Full plan"
            assert.ok(rendered.includes(`\`\`\`\n\n${section}\n\n${fold}`))
            assert.equal(publishedPlanParts(rendered, kind), section)
            assert.equal(restoreProviderSource(rendered, kind, "Plan"), fenced)
            // Linear stores list items with `*`; the restored plan still drops them.
            assert.equal(restoreProviderSource(rendered.replaceAll("\n- [#", "\n* [#"), kind, "Plan"), fenced)
            assert.equal(publishedPlanParts(renderProviderBody(fenced, { kind, parts: [] }), kind), "")
        }
    })

    it("renders a merged part's comment from its result's Overview", () => {
        const part: ShippedPart = {
            branch: "5-a",
            title: "First part",
            pullRequest: { number: 7, url: "https://github.com/o/r/pull/7" },
            outcome: "merged",
        }
        const result = "# Result\n\n## Overview\n\n- Did it.\n\n## Verification\n\n- Ran it.\n"
        assert.equal(
            renderPartComment(2, part, result),
            "**Part 2 merged:** [#7](https://github.com/o/r/pull/7) First part\n\n- Did it.\n\nThe issue stays open until the Task is done.",
        )
        assert.doesNotMatch(renderPartComment(2, part, undefined), /\n\n.*\n\n/)

        // Where it goes: a Linear issue's comment; nothing for a local Task or with the tracker off.
        const tracker = { state: "on", config: { provider: "linear", mcpServer: "linear" } }
        const roles = { tracker, forge: { state: "off" } } as unknown as IntegrationRoles
        const linear = {
            tracker: {
                provider: "linear",
                resource: "issue",
                external: { issueId: "issue-uuid", identifier: "ENG-5" },
            },
        } as unknown as DeliverableStatus
        const comment = partComment(roles, linear, 1, part, result, workflowMcpCatalog("linear"))
        assert.ok(comment.state === "post")
        assert.equal(comment.mutation.tool, fixtureToolName("linear", "save_comment"))
        assert.deepEqual(Object.keys(comment.mutation.arguments).sort(), ["body", "issueId"])
        assert.equal(comment.mutation.arguments.issueId, "issue-uuid")
        // A `>>>` line would break Linear's comment, and the part is already recorded: it stays unposted.
        const folded = partComment(
            roles,
            linear,
            1,
            part,
            result.replace("- Did it.", ">>> Did it."),
            workflowMcpCatalog("linear"),
        )
        assert.equal(folded.state, "unposted")
        const local = {
            tracker: { provider: "local", createdAt: "2026-01-01T00:00:00Z" },
        } as unknown as DeliverableStatus
        assert.equal(partComment(roles, local, 1, part, result, workflowMcpCatalog("linear")).state, "none")
        const off = { tracker: { state: "off" }, forge: { state: "off" } } as unknown as IntegrationRoles
        assert.equal(partComment(off, linear, 1, part, result, workflowMcpCatalog("linear")).state, "none")
        // A missing registration leaves the comment unposted with its body.
        assert.equal(partComment(roles, linear, 1, part, result, workflowMcpCatalog("github")).state, "unposted")
    })

    it("rejects Linear plans with a line Linear would read as a fold boundary", () => {
        for (const invalid of [
            source.replace("Make entries", ">>> Make entries"),
            source.replace("Keep `src", ">>> Keep `src"),
            source.replace("| Read | Complete |", "| Read | Complete |\n\n```\n>>> quoted\n```"),
        ]) {
            assert.throws(() => renderProviderBody(invalid, { kind: "linear-plan-document", parts: [] }), /`>>>`/)
            // GitHub has no such boundary.
            renderProviderBody(invalid, { kind: "github-plan-comment", parts: [] })
        }
    })

    it("separates the PR overview from one fold per section, keeping Not run inside Verification", () => {
        const summary = "## Overview\n\nDelivered the concise layout. Live UI rendering is unverified."
        const support =
            "## Implementation\n\nOne shared renderer.\n\n## Verification\n\n- `npm test` — passed.\n\n**Not run:**\n\n- Live Linear rendering — no approved test entry."
        const result = `# Result\n\n${summary}\n\n${support}\n`
        assert.equal(
            renderProviderBody(result, { kind: "github-pull-request" }),
            `${summary}\n\n<hr />\n\n<details>\n<summary>Implementation</summary>\n\nOne shared renderer.\n\n</details>\n\n<details>\n<summary>Verification</summary>\n\n- \`npm test\` — passed.\n\n**Not run:**\n\n- Live Linear rendering — no approved test entry.\n\n</details>`,
        )
    })

    it("places the eligible closing reference after the closed PR fold", () => {
        const expected = `${overview}\n\n<hr />\n\n<details>\n<summary>Behavior</summary>\n\n${details.slice("## Behavior\n\n".length)}\n\n</details>`
        assert.equal(
            renderProviderBody(source, {
                kind: "github-pull-request",
                issueReference: { kind: "closes", issueNumber: 21 },
            }),
            `${expected}\n\n---\n\nCloses #21`,
        )
        // A part of a Task that ships in parts never closes the issue.
        for (const reference of ["#21", "octo/other#21", "ENG-21"])
            assert.equal(
                renderProviderBody(source, {
                    kind: "github-pull-request",
                    issueReference: { kind: "partOf", reference },
                }),
                `${expected}\n\n---\n\nPart of ${reference}`,
            )
        assert.equal(renderProviderBody(source, { kind: "github-pull-request" }), expected)
    })

    it("keeps nested subsections and fenced headings inside their owning PR section", () => {
        const content = "Evidence.\n\n### Nested details\n\n```markdown\n## Example, not a section\n```"
        assert.equal(
            renderProviderBody(
                `## Overview\n\nConclusion.\n\n## Findings\n\n${content}\n\n## Verification\n\nChecked.\n`,
                { kind: "github-pull-request" },
            ),
            `## Overview\n\nConclusion.\n\n<hr />\n\n<details>\n<summary>Findings</summary>\n\n${content}\n\n</details>\n\n<details>\n<summary>Verification</summary>\n\nChecked.\n\n</details>`,
        )
    })

    it("uses technical section headings as literal HTML-safe summary labels", () => {
        assert.equal(
            renderProviderBody('## Overview\n\nSummary.\n\n## API <T> & "options"\n\nKeep the body.\n', {
                kind: "github-pull-request",
            }),
            "## Overview\n\nSummary.\n\n<hr />\n\n<details>\n<summary>API &lt;T&gt; &amp; &quot;options&quot;</summary>\n\nKeep the body.\n\n</details>",
        )
    })

    it("preserves CRLF in per-section PR folds and the divider", () => {
        const input = "## Overview\r\n\r\nSummary.\r\n\r\n## Verification\r\n\r\nPassed.\r\n"
        assert.equal(
            renderProviderBody(input, { kind: "github-pull-request" }),
            "## Overview\r\n\r\nSummary.\r\n\r\n<hr />\r\n\r\n<details>\r\n<summary>Verification</summary>\r\n\r\nPassed.\r\n\r\n</details>",
        )
    })

    it("accepts approved sanitized sources without a root title and removes only a leading H1", () => {
        assert.equal(
            renderProviderBody(source.slice("# Plan\n\n".length), { kind: "github-plan-comment", parts: [] }),
            github,
        )
        assert.equal(
            renderProviderBody(source.replace("# Plan\n\n", "# Plan\n"), { kind: "github-plan-comment", parts: [] }),
            github,
        )
    })

    it("preserves CRLF content and uses matching wrapper separation", () => {
        assert.equal(
            renderProviderBody(source.replaceAll("\n", "\r\n"), { kind: "github-plan-comment", parts: [] }),
            github.replaceAll("\n", "\r\n"),
        )
    })

    it("does not split headings inside backtick or tilde fenced examples", () => {
        for (const marker of ["```", "~~~~"]) {
            const visible = `## Overview\n\nA configuration example:\n\n${marker}markdown\n## Not a boundary\n### Plan highlights\n\n<details>\n<summary>Example</summary>\n+++ Full plan\n${marker}\n\n### Highlights\n\n- Keep examples intact.`
            const support = `## Evidence\n\n${marker}markdown\n## Nested sample\n\nKeep this too.\n${marker}\n\n- A real list.`
            assert.equal(
                renderProviderBody(`# Report\n\n${visible}\n\n${support}\n`, {
                    kind: "github-plan-comment",
                    parts: [],
                }),
                `${visible.replace("## Overview", "# Plan")}\n\n<details>\n<summary>Full plan</summary>\n\n${support}\n\n</details>`,
            )
        }
    })

    it("honors fence marker type, length, indentation, and trailing content", () => {
        const visible =
            "## Overview\n\nA nested fence example:\n\n   ````markdown\n```\n~~~~\n```` not a closer\n## Still inside\n   `````\n\nDone."
        assert.equal(
            renderProviderBody(`${visible}\n\n${details}`, { kind: "github-plan-comment", parts: [] }),
            `${visible.replace("## Overview", "# Plan")}\n\n<details>\n<summary>Full plan</summary>\n\n${details}\n\n</details>`,
        )
    })

    it("preserves retained whitespace and normalizes only section separation", () => {
        const visible = "## Overview\n\nKeep this hard break.  "
        const support = "## Evidence\n\nKeep this indentation and trailing spaces.  "
        assert.equal(
            renderProviderBody(`${visible}\n\n\n${support}\n\n`, { kind: "linear-plan-document", parts: [] }),
            `${visible.slice("## Overview\n\n".length)}\n\n>>> Full plan\n\n${support}\n\n>>>`,
        )
    })

    it("rejects sources without a nonempty overview and nonempty supporting sections", () => {
        for (const invalid of [
            "",
            "# Plan\n\n## Outcome\n\nDetails.",
            "## Overview\n\nOnly an overview.",
            "## Overview\n\n## Details\n\nSupport.",
            "## Overview\n\nSummary.\n\n## Details\n",
            "## Overview\n\nSummary.\n\n## Empty\n\n## Details\n\nSupport.",
            "## Overview\n\nSummary.\n\n## Details\n\n```\nUnclosed.",
        ])
            assert.throws(
                () => renderProviderBody(invalid, { kind: "github-plan-comment", parts: [] }),
                /requires a nonempty ## Overview/,
            )
    })
})

describe("plan update announcements", () => {
    const lines = (count: number) => Array.from({ length: count }, (_, index) => `line ${index + 1}`).join("\n")

    it("diffs lines into separate hunks with three lines of context", () => {
        const before = lines(20)
        const after = before.replace("line 2\n", "line two\n").replace("line 18", "line 18\nadded")
        assert.equal(
            unifiedDiff(before, after),
            [
                "@@ -1,5 +1,5 @@",
                " line 1",
                "-line 2",
                "+line two",
                " line 3",
                " line 4",
                " line 5",
                "@@ -16,5 +16,6 @@",
                " line 16",
                " line 17",
                " line 18",
                "+added",
                " line 19",
                " line 20",
            ].join("\n"),
        )
        assert.equal(unifiedDiff(before, before), "")
    })

    it("ignores the root title, blank lines and bullet markers, but not fenced code", () => {
        const plan = "# Old title\n\n## Overview\n\n- A\n\n```\n* kept\n\n```\n"
        assert.equal(planSourceDiff(plan, "# New title\n## Overview\n* A\n```\n* kept\n\n```\n"), "")
        assert.match(planSourceDiff(plan, plan.replace("* kept", "- kept")), /^-\* kept\n\+- kept$/m)
    })

    // ALE-7-shaped: what Linear returns for a plan it stored.
    const written = [
        "# Title",
        "",
        "## Overview",
        "",
        "- Keep [docs](https://x.y/a_b) and https://x.y/c.",
        "- [x] Done with __bold__ and _em_, but `restore_epic_plan_source` and snake_case stay.",
        "",
        "| Left | Right |",
        "|:---|---:|",
        "| a | b |",
        "",
        "~~~ts",
        "const a_b = __c__",
        "~~~",
        "",
        "Trailing spaces.  ",
    ].join("\n")
    const stored = [
        "## Overview",
        "",
        "* Keep [docs](<https://x.y/a_b>) and [https://x.y/c](<https://x.y/c>).",
        "* [X] Done with **bold** and *em*, but `restore_epic_plan_source` and snake_case stay.",
        "",
        "| Left | Right |",
        "| -- | -- |",
        "| a | b |",
        "",
        "```ts",
        "const a_b = __c__",
        "```",
        "",
        "Trailing spaces.",
    ].join("\n")

    it("treats Linear's stored rewrites as unchanged and keeps code untouched", () => {
        assert.equal(comparablePlan(stored), comparablePlan(written))
        assert.equal(planFingerprint(stored), planFingerprint(written))
        assert.equal(planSourceDiff(stored, written), "")
        // Inside inline code and fenced code, underscores are content.
        assert.notEqual(comparablePlan("Use `__init__`."), comparablePlan("Use `**init**`."))
        assert.notEqual(comparablePlan("```\n__c__\n```"), comparablePlan("```\n**c**\n```"))
        assert.equal(comparablePlan("a snake_case_name"), "a snake_case_name")
    })

    it("prints changed lines as written, undoing Linear's code-safe rewrites in removed lines", () => {
        const revised = written
            .replace("and https://x.y/c.", "and https://x.y/d.")
            .replace("snake_case stay.", "snake_case changed.")
        const diff = planSourceDiff(stored, revised)
        assert.match(
            diff,
            /^-- Keep \[docs\]\(https:\/\/x\.y\/a_b\) and \[https:\/\/x\.y\/c\]\(https:\/\/x\.y\/c\)\.$/m,
        )
        assert.match(diff, /^\+- Keep \[docs\]\(https:\/\/x\.y\/a_b\) and https:\/\/x\.y\/d\.$/m)
        assert.match(diff, /^-- \[x\] Done with \*\*bold\*\* .*`restore_epic_plan_source`/m)
        assert.match(
            diff,
            /^\+- \[x\] Done with __bold__ and _em_, but `restore_epic_plan_source` and snake_case changed\.$/m,
        )
        // Unchanged context prints as the new source has it.
        assert.match(diff, /^ \|:---\|---:\|$/m)
    })

    it("renders the origin, summary, plan link and a provider-folded diff", () => {
        const common = { summary: "Changed.", token: "t", diff: "@@ -1 +1 @@\n-a\n+b" }
        const githubPlan = { presentation: "github", commentId: 555 } as const
        const linearPlan = { presentation: "linear", url: "https://linear.app/x/document/plan" } as const
        const github = renderAnnouncement({ ...common, fromTask: "ENG-4", plan: githubPlan })
        // GitHub links by fragment, so the reader stays on the issue.
        assert.match(
            github,
            /^\*\*Plan updated\*\* from Task ENG-4\n\nChanged\.\n\n\[View the updated plan\]\(#issuecomment-555\)/,
        )
        assert.doesNotMatch(github, /https?:/)
        assert.match(
            github,
            /<details>\n<summary>Plan diff<\/summary>\n\n```diff\n@@ -1 \+1 @@\n-a\n\+b\n```\n\n<\/details>/,
        )
        assert.ok(github.endsWith("<!-- plan-announcement:t -->"))
        assert.ok(hasAnnouncementToken("github", github, "t"))
        // Without a Task origin, the heading names none.
        const linear = renderAnnouncement({ ...common, plan: linearPlan })
        assert.match(linear, /^\*\*Plan updated\*\*\n\nChanged\./)
        // Linear shows HTML comments, so its token rides on the plan link instead.
        assert.ok(linear.includes("[View the updated plan](https://linear.app/x/document/plan?publication=t)"))
        assert.doesNotMatch(linear, /<!--/)
        assert.ok(hasAnnouncementToken("linear", linear, "t"))
        assert.ok(hasAnnouncementToken("linear", linear.replace("(https", "(<https").replace("=t)", "=t>)"), "t"))
        assert.equal(hasAnnouncementToken("linear", linear, "other"), false)
        assert.match(linear, /\n>>> Plan diff\n\n```diff\n[\s\S]*\n```\n\n>>>$/)
        // `>>>` folds hold diffs with `+++` lines too.
        assert.match(renderAnnouncement({ ...common, diff: "+++ added", plan: linearPlan }), />>> Plan diff/)
        assert.throws(() => renderAnnouncement({ ...common, summary: ">>> quoted", plan: linearPlan }), /`>>>`/)
        // A fence inside the diff gets a longer outer fence.
        assert.match(renderAnnouncement({ ...common, diff: "+```", plan: githubPlan }), /````diff/)
        const huge = renderAnnouncement({
            ...common,
            diff: "+x".repeat(40_000),
            plan: githubPlan,
        })
        assert.doesNotMatch(huge, /```diff/)
        assert.match(huge, /too large/)
        assert.ok(huge.endsWith("<!-- plan-announcement:t -->"))
    })
})
