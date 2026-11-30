import * as fs from "node:fs"

import { formatBranchName } from "./domain.js"
import * as Git from "../../../extensions/__lib/git.js"
import type { ProjectConfig } from "./project-config.js"

// A parent's umbrella branch (see `parent.ts`): cut from the parent's base when a plan with the `umbrella` relation
// is accepted, pushed right after, and kept current with `origin` before a child starts and when the parent resumes.
// Git runs in pi's process. Nothing records an upstream: every operation names `origin` and the branch, so nothing
// writes `.git/config`, which the sandbox keeps closed.

/**
 * A parent's umbrella branch name: its directory name rendered with the configured format. No tracker names a
 * parent's branch (a Linear Project has none, and a parent Task's issue branch was its Task branch), so the
 * `tracker` format uses the directory name as is, as a local Task does.
 */
export function umbrellaBranchName(projectConfig: ProjectConfig, directoryName: string): string {
    const format = projectConfig.branches.format
    switch (format) {
        case "tracker":
            return directoryName
        case "identifier-title":
        case "username/identifier-title":
            return formatBranchName(directoryName, format, projectConfig.branches.username)
    }
}

/** The umbrella branch acceptance created from the base at `commit`; nothing is pushed. */
export interface UmbrellaCreation {
    branch: string
    base: string
    commit: string
}

/** Creates the umbrella branch from `base`, which must exist locally; refuses a name that's already a branch. */
export function createUmbrellaBranch(root: string, branch: string, base: string): UmbrellaCreation {
    if (!localCommit(root, base)) throw new Error(`the parent's base ${base} doesn't exist in this clone`)
    Git.run(root, ["check-ref-format", "--branch", branch])
    if (localCommit(root, branch))
        throw new Error(
            `a branch named ${branch} already exists; the umbrella branch must be new, so rename or delete it first`,
        )
    Git.run(root, ["branch", "--no-track", branch, base])
    return { branch, base, commit: localCommit(root, branch)! }
}

/** The state of a parent's umbrella branch after a sync with `origin`. */
export type UmbrellaSync =
    | { state: "current"; branch: string; commit: string }
    | { state: "fastForwarded"; branch: string; from: string; to: string; commits: number }
    /** It's behind `origin` but checked out with uncommitted changes, or in another worktree: nothing moved. */
    | { state: "checkedOut"; branch: string; behind: number; reason: string }
    /** It was missing here and is now created from `origin/<branch>`. */
    | { state: "created"; branch: string; commit: string }
    /** `origin` doesn't have it: it was never pushed. */
    | { state: "unpushed"; branch: string; commit: string }
    /** Local commits `origin` doesn't have, such as the parent's own unpushed fixes: nothing moved. */
    | { state: "ahead"; branch: string; commits: number }
    | { state: "diverged"; branch: string; ahead: number; behind: number }
    /** Neither this clone nor `origin` has it. */
    | { state: "missing"; branch: string }

/**
 * Brings the local umbrella branch up to date with `origin`: fetches it, then fast-forwards the local branch, or
 * creates it from `origin`, without tracking, when it's missing. A branch checked out with uncommitted changes, or
 * in another worktree, never moves: moving its ref would leave the files behind and show merged work as reverted.
 */
export function syncUmbrellaBranch(root: string, branch: string): UmbrellaSync {
    Git.run(root, ["remote", "get-url", "origin"])
    const remote = fetchBranch(root, branch)
    const local = localCommit(root, branch)
    if (!remote) return local ? { state: "unpushed", branch, commit: local } : { state: "missing", branch }
    if (!local) {
        Git.run(root, ["branch", "--no-track", branch, remote])
        return { state: "created", branch, commit: remote }
    }
    if (local === remote) return { state: "current", branch, commit: local }
    const ahead = count(root, `${remote}..${local}`)
    const behind = count(root, `${local}..${remote}`)
    if (ahead > 0 && behind > 0) return { state: "diverged", branch, ahead, behind }
    if (ahead > 0) return { state: "ahead", branch, commits: ahead }
    const checkout = checkedOutAt(root, branch)
    switch (checkout.kind) {
        case "none":
            // `update-ref` with the old commit refuses if the branch moved meanwhile.
            Git.run(root, ["update-ref", `refs/heads/${branch}`, remote, local])
            break
        case "here":
            if (Git.run(root, ["status", "--porcelain", "--untracked-files=no"]))
                return {
                    state: "checkedOut",
                    branch,
                    behind,
                    reason: `${branch} is checked out here with uncommitted changes; commit or set them aside, then sync again`,
                }
            Git.run(root, ["merge", "--ff-only", "--no-edit", remote])
            break
        case "elsewhere":
            return {
                state: "checkedOut",
                branch,
                behind,
                reason: `${branch} is checked out in another worktree (${checkout.worktree}); update it there`,
            }
    }
    return { state: "fastForwarded", branch, from: local, to: remote, commits: behind }
}

/** What pushing the umbrella branch did. */
export interface UmbrellaPush {
    branch: string
    remote: { name: "origin"; url: string }
    commit: string
}

/** Pushes the umbrella branch to `origin` by name, without force and without recording an upstream. */
export function pushUmbrellaBranch(root: string, branch: string): UmbrellaPush {
    const commit = localCommit(root, branch)
    if (!commit) throw new Error(`the umbrella branch ${branch} doesn't exist in this clone; sync it first`)
    const url = Git.run(root, ["remote", "get-url", "origin"])
    Git.run(root, ["push", "origin", `refs/heads/${branch}:refs/heads/${branch}`])
    return { branch, remote: { name: "origin", url }, commit }
}

/** Fetches `branch` from `origin`, updating `origin/<branch>`; its commit, or undefined when `origin` lacks it. */
function fetchBranch(root: string, branch: string): string | undefined {
    if (!Git.run(root, ["ls-remote", "--heads", "origin", `refs/heads/${branch}`])) return undefined
    Git.run(root, ["fetch", "--no-tags", "origin", `+refs/heads/${branch}:refs/remotes/origin/${branch}`])
    return Git.run(root, ["rev-parse", "--verify", `refs/remotes/origin/${branch}^{commit}`])
}

type Checkout = { kind: "none" } | { kind: "here" } | { kind: "elsewhere"; worktree: string }

/** Where `branch` is checked out: nowhere, in this worktree, or in another one. */
function checkedOutAt(root: string, branch: string): Checkout {
    const here = Git.run(root, ["rev-parse", "--show-toplevel"])
    let worktree = ""
    for (const line of Git.run(root, ["worktree", "list", "--porcelain"]).split(/\r?\n/)) {
        if (line.startsWith("worktree ")) worktree = line.slice("worktree ".length)
        if (line !== `branch refs/heads/${branch}`) continue
        return samePath(worktree, here) ? { kind: "here" } : { kind: "elsewhere", worktree }
    }
    return { kind: "none" }
}

function samePath(left: string, right: string): boolean {
    const real = (value: string) => {
        try {
            return fs.realpathSync(value)
        } catch {
            return value
        }
    }
    return real(left) === real(right)
}

function localCommit(root: string, branch: string): string | undefined {
    return Git.tryRun(root, ["rev-parse", "--verify", "--quiet", `refs/heads/${branch}^{commit}`]) || undefined
}

function count(root: string, range: string): number {
    return Number(Git.run(root, ["rev-list", "--count", range]))
}
