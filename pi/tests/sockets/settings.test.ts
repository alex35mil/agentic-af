import "../host-runtime.ts"
import { withSessionFacts, writeConfig } from "../host-runtime.ts"

import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import * as fs from "node:fs"
import * as path from "node:path"
import { describe, it } from "node:test"

import { currentRuntime } from "../../extensions/__lib/runtime.ts"
import { inspectPersistentPermissions } from "../../extensions/permissions/index.ts"
import { nativeMcpFixture } from "../native-mcp-fixture.ts"

describe("runtime selection in a session", () => {
    it("is the session's runtime", async () => {
        await withSessionFacts("sandbox", async () => assert.equal(await currentRuntime(), "sandbox"))
    })

    it("resolves configuration in the session's runtime when none is named", async () => {
        const h = nativeMcpFixture()
        try {
            execFileSync("git", ["init", "--quiet"], { cwd: h.root })
            const nested = path.join(h.root, "src/nested")
            fs.mkdirSync(nested, { recursive: true })
            writeConfig(fs.realpathSync(h.root), { "tools.permissions.sandbox.allow": ["bash(npm *)"] })
            assert.equal(inspectPersistentPermissions(nested).runtime, "host")
            await withSessionFacts("sandbox", () => {
                const sandbox = inspectPersistentPermissions(nested)
                assert.equal(sandbox.runtime, "sandbox")
                assert.deepEqual(sandbox.settings.allow, ["bash(npm *)"])
            })
        } finally {
            await h.cleanup()
        }
    })
})
