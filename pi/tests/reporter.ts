/**
 * The pi test tasks' `node:test` reporter: nothing for a passing test; each failure with its suite path, location,
 * and error (its stack included); the output of each file that failed; then the run's totals, as the spec reporter
 * prints them. `PITON_TEST_REPORTER=spec` gets the spec reporter back (`mise.toml`, `docs/development.md`).
 */
import * as path from "node:path"
import type { EventData } from "node:test"
import type { TestEvent } from "node:test/reporters"
import { inspect } from "node:util"

/** What a file's events built up: the names of the tests started at each nesting level, its output, and whether it failed. */
interface FileState {
    path: string[]
    output: string[]
    failed: boolean
}

/** Node sets these on a failure's error and on a file's output; `@types/node` doesn't declare them. */
type FailureError = Error & { failureType?: string }
type Output = EventData.TestStdout & { entryFile?: string }

/** A suite's own failure that only repeats its tests' failures, or a test its parent's failure cancelled. */
const ECHOES = new Set(["subtestsFailed", "cancelledByParent"])

export default async function* reporter(source: AsyncIterable<TestEvent>): AsyncGenerator<string> {
    const files = new Map<string, FileState>()
    const state = (file: string | undefined): FileState => {
        const key = file ?? ""
        let found = files.get(key)
        if (!found) {
            found = { path: [], output: [], failed: false }
            files.set(key, found)
        }
        return found
    }
    const totals: string[] = []

    for await (const event of source) {
        switch (event.type) {
            case "test:start": {
                const file = state(event.data.file)
                file.path.length = event.data.nesting
                file.path.push(event.data.name)
                break
            }
            case "test:fail": {
                const data = event.data
                const error: FailureError = data.details.error
                if (error.failureType !== undefined && ECHOES.has(error.failureType)) break
                const file = state(data.file)
                file.failed = true
                const names = [...file.path.slice(0, data.nesting), data.name].join(" › ")
                yield `✖ ${names}${location(data)}\n${indent(inspect(error.cause ?? error))}\n\n`
                break
            }
            case "test:stdout":
            case "test:stderr": {
                // `file` is relative here; `entryFile` is the absolute path the test events carry.
                const data: Output = event.data
                state(data.entryFile).output.push(data.message)
                break
            }
            case "test:diagnostic":
                if (event.data.nesting === 0 && event.data.file === undefined) totals.push(`ℹ ${event.data.message}\n`)
                break
            case "test:coverage":
            case "test:complete":
            case "test:dequeue":
            case "test:enqueue":
            case "test:pass":
            case "test:plan":
            case "test:summary":
            case "test:watch:drained":
            case "test:watch:restarted":
                break
        }
    }

    for (const [file, { failed, output }] of files) {
        if (!failed || output.length === 0) continue
        yield `Output of ${path.relative(process.cwd(), file) || "the run"}:\n${output.join("")}\n`
    }
    yield* totals
}

function location({ name, file, line, column }: EventData.TestFail): string {
    if (file === undefined) return ""
    const relative = path.relative(process.cwd(), file)
    // A file that failed outside any test is reported under its own path.
    if (name === relative || name === file) return ""
    return line === undefined ? ` (${relative})` : ` (${relative}:${line}:${column ?? 1})`
}

function indent(text: string): string {
    return text.replace(/^/gm, "  ")
}
