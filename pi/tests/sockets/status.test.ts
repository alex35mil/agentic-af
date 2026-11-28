import { withSessionFacts } from "../host-runtime.ts"
import { harness } from "../status-fixture.ts"

import assert from "node:assert/strict"
import { describe, it } from "node:test"

import { RUNTIME_STATUS } from "../../extensions/status/index.ts"

describe("status extension in a session", () => {
    it("publishes the session's runtime on session start", async () => {
        await withSessionFacts("sandbox", async () => {
            const sandbox = harness("claude-code")
            await sandbox.start()
            assert.equal(sandbox.statuses.get(RUNTIME_STATUS), "sandbox")
        })
    })
})
