// A sample suite for `tests/reporter.test.ts`: a pass, a failure in a suite, and a hook failure.
import assert from "node:assert/strict"
import { before, describe, it } from "node:test"

console.log("sample stdout line")

it("quiet passing test", () => {})

describe("outer suite", () => {
    it("loud failing test", () => {
        assert.equal(1, 2)
    })
    it.skip("skipped sample test", () => {})
})

describe("hooked suite", () => {
    before(() => {
        throw new Error("sample hook error")
    })
    it("test the hook cancels", () => {})
})
