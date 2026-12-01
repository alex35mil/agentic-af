/**
 * Review Extension
 *
 * An independent read-only reviewer for any change: the `review` tool runs one review of uncommitted work, a commit, a
 * range, the current branch against a base, or a set of paths, and saves nothing. `engine/` runs the reviewer and its
 * rounds; workflow reviews (Tasks, Epics, incoming PRs) build their own prompts and call it too.
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent"

import { registerStandaloneReview } from "./standalone.js"

export default function (pi: ExtensionAPI): void {
    registerStandaloneReview(pi)
}
