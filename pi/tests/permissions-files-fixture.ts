/** The file-permission harness shared by `permissions-files.test.ts` and its socket half in `sockets/`. */

import { writePermissions } from "./config-fixture.ts"

import * as fs from "node:fs"
import { syncBuiltinESMExports } from "node:module"
import * as path from "node:path"

import { Type } from "typebox"
import type { JsonObject } from "@earendil-works/pi-ai"
import registerPermission from "../extensions/permissions/index.ts"
import { nativeMcpFixture } from "./native-mcp-fixture.ts"

export const note = {
    path: "target.txt",
    side: "proposed" as const,
    lineStart: 1,
    lineEnd: 1,
    lines: ["after"],
    note: "Explain the complete naming choice before more work.\nDo not omit this second line.",
}
export const args = (kind: "edit" | "write"): JsonObject =>
    kind === "edit"
        ? { path: "target.txt", edits: [{ oldText: "before", newText: "after" }] }
        : { path: "target.txt", content: "after" }
export const protectedArgs = (kind: "edit" | "write"): JsonObject =>
    kind === "edit"
        ? { path: ".piton/config.toml", edits: [{ oldText: '"codemode"', newText: '"codemode", "read"' }] }
        : { path: ".piton/config.toml", content: "" }
export const textOf = (outcome: Awaited<ReturnType<ReturnType<typeof nativeMcpFixture>["run"]>>) =>
    outcome.result.content.map((part) => (part.type === "text" ? part.text : "")).join("\n")

export async function fixture(
    mode: "allow" | "ask" | "deny" = "ask",
    rules: { allow?: readonly string[]; ask?: readonly string[]; deny?: readonly string[] } = {},
) {
    const h = nativeMcpFixture({ servers: [] })
    const file = path.join(h.root, "target.txt")
    writePermissions(h.root, {
        defaultMode: mode,
        ask: [...(rules.ask ?? [])],
        deny: [...(rules.deny ?? [])],
        allow: ["codemode", "later", ...(rules.allow ?? [])],
    })
    fs.writeFileSync(file, "before")
    await registerPermission(h.pi)
    let choice: string | undefined = "Accept"
    let editorContent: string | undefined
    let prompts = 0
    let status: string | undefined
    let later = 0
    let writes = 0
    const writeFile = fs.promises.writeFile
    fs.promises.writeFile = async (...parameters) => {
        if (parameters[0] === file) writes++
        return writeFile(...parameters)
    }
    syncBuiltinESMExports()
    h.context.ui.setStatus = (key: string, text: string | undefined) => {
        if (key === "permissions") status = text
    }
    h.context.ui.select = async () => {
        prompts++
        if (editorContent !== undefined) fs.writeFileSync(file, editorContent)
        return choice
    }
    h.pi.registerTool({
        name: "later",
        label: "later",
        description: "Record later work",
        parameters: Type.Object({}),
        async execute() {
            later++
            return { content: [{ type: "text", text: "later work" }], details: undefined }
        },
    })
    return {
        ...h,
        file,
        choose(value: string | undefined, applied?: string) {
            choice = value
            editorContent = applied
        },
        prompts: () => prompts,
        status: () => status,
        writes: () => writes,
        later: () => later,
        content: () => fs.readFileSync(file, "utf-8"),
        async cleanup() {
            fs.promises.writeFile = writeFile
            syncBuiltinESMExports()
            await h.cleanup()
        },
    }
}
