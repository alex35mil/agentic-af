import "./host-runtime.ts"

import assert from "node:assert/strict"
import * as fs from "node:fs"
import * as path from "node:path"
import { describe, it } from "node:test"

const PACKAGE = path.resolve(import.meta.dirname, "..")
const WORKFLOWS = path.join(PACKAGE, "workflows")

/** Every TypeScript file under `dir`. */
function sources(dir: string): string[] {
    return fs.readdirSync(dir, { withFileTypes: true, recursive: true }).flatMap((entry) => {
        if (!entry.isFile() || !/\.(ts|mts)$/.test(entry.name)) return []
        return [path.join(entry.parentPath, entry.name)]
    })
}

/** The relative module specifiers a file imports or re-exports, static and dynamic. */
function relativeImports(file: string): string[] {
    const text = fs.readFileSync(file, "utf8")
    const specifiers = [
        ...text.matchAll(/(?:^|[\s;])(?:import|export)\s[^"'`]*?from\s*["']([^"']+)["']/gm),
        ...text.matchAll(/(?:^|[\s;])import\s*["']([^"']+)["']/gm),
        ...text.matchAll(/import\(\s*["']([^"']+)["']\s*\)/g),
    ].map((match) => match[1])
    return specifiers.filter((specifier) => specifier.startsWith("."))
}

// The daemon loads the workflows only where they're on, so everything else must work without them.
describe("package boundaries", () => {
    it("keeps the general extensions and skills free of workflow code", () => {
        const roots = ["extensions", "skills"].map((dir) => path.join(PACKAGE, dir))
        const files = roots.flatMap(sources)
        assert.ok(files.length > 0)
        const leaks = files.flatMap((file) =>
            relativeImports(file)
                .filter((specifier) => {
                    const target = path.resolve(path.dirname(file), specifier)
                    return target === WORKFLOWS || target.startsWith(WORKFLOWS + path.sep)
                })
                .map((specifier) => `${path.relative(PACKAGE, file)} imports ${specifier}`),
        )
        assert.deepEqual(leaks, [])
    })

    it("keeps no entity record in files: piton's daemon is its only store", () => {
        // The workflow tools read and write entity records only through piton's daemon (`Relations`, #629).
        const files = sources(path.join(WORKFLOWS, "extensions"))
        assert.ok(files.length > 0)
        const readers = files.filter((file) => /metadata\.json|resource-ids\.json/.test(fs.readFileSync(file, "utf8")))
        assert.deepEqual(
            readers.map((file) => path.relative(PACKAGE, file)),
            [],
        )
    })

    it("declares only the general part in the package manifest; the daemon adds the workflows", () => {
        const manifest = JSON.parse(fs.readFileSync(path.join(PACKAGE, "package.json"), "utf8")).pi
        assert.deepEqual(manifest.extensions, ["./extensions"])
        assert.deepEqual(manifest.skills, ["./skills"])
        for (const part of ["extensions", "skills"]) assert.ok(fs.statSync(path.join(WORKFLOWS, part)).isDirectory())
        assert.equal(fs.existsSync(path.join(WORKFLOWS, "package.json")), false)
    })
})
