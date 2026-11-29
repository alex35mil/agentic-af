import "./host-runtime.ts"

import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import * as path from "node:path"
import { describe, it } from "node:test"

const root = path.resolve(import.meta.dirname, "..")

/**
 * Runs the sample files with the pi test tasks' reporter, as `mise run pi:test:unit` runs the suites. Without
 * `NODE_TEST_CONTEXT`, which the runner sets for this file, so the child runs its own files instead of reporting to it.
 */
function runSamples(): { status: number | null; output: string } {
    const env = { ...process.env }
    delete env.NODE_TEST_CONTEXT
    const result = spawnSync(
        "npx",
        ["tsx", "--test", "--test-reporter=./tests/reporter.ts", "tests/fixtures/reporter/*.sample.ts"],
        { cwd: root, encoding: "utf-8", env },
    )
    return { status: result.status, output: result.stdout + result.stderr }
}

describe("the pi test tasks' reporter", () => {
    const { status, output } = runSamples()

    it("fails the run when a test fails", () => {
        assert.equal(status, 1)
    })

    it("prints nothing for passing or skipped tests, or for a passing file's output", () => {
        assert.doesNotMatch(output, /quiet passing test|another quiet test|skipped sample test/)
        assert.doesNotMatch(output, /clean file output/)
    })

    it("prints each failure with its suite path, location, and error", () => {
        assert.match(
            output,
            /✖ outer suite › loud failing test \(tests\/fixtures\/reporter\/results\.sample\.ts:\d+:\d+\)/,
        )
        assert.match(output, /1 !== 2/)
        assert.match(output, /sample hook error/)
    })

    it("leaves out failures that only repeat another", () => {
        assert.doesNotMatch(output, /test the hook cancels/)
        assert.doesNotMatch(output, /subtests? failed/)
    })

    it("prints the output of a file that failed, including a crash while loading", () => {
        assert.match(output, /✖ tests\/fixtures\/reporter\/crash\.sample\.ts\n/)
        assert.match(output, /sample stderr before the crash/)
        assert.match(output, /sample load error/)
        assert.match(output, /sample stdout line/)
    })

    it("ends with the run's totals", () => {
        assert.match(output, /ℹ tests 6\nℹ suites 2\nℹ pass 2\nℹ fail 2\nℹ cancelled 1\nℹ skipped 1\n/)
    })
})
