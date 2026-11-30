/**
 * The rule inventory: which rule files apply in a workspace, and what each one is. The rules extension delivers them
 * to the model; workflows ask it whether a base rule is active, so both get the same answer.
 *
 * Rules come from the pi package's base rules (`pi/rules/`), then piton's configuration chain: `agents/rules` in the
 * global tier, then `.agents/rules` in each parent folder and the workspace's checkout. Farthest first; within a folder,
 * by path. `[rules]` in `config.toml` turns a base rule off by name; a file at the top of a user's rules folder with a
 * base rule's name replaces it, under the same switch.
 */

import { createHash } from "node:crypto"
import * as fs from "node:fs"
import * as path from "node:path"
import { fileURLToPath } from "node:url"

import { parseFrontmatter } from "@earendil-works/pi-coding-agent"

import { type LevelKind, resolveSettings, section } from "./settings.js"

/** The pi package's base rules. */
export const BASE_RULES_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../rules")

/** Where a rule file comes from: the pi package, or a level of piton's configuration chain. */
export type RuleLevel = "base" | LevelKind

/** Which base rule a file is, or stands in for. A user's own rule is none. */
export type BaseRole =
    | { kind: "base"; name: string }
    | { kind: "replacement"; name: string; replaced: string }
    | { kind: "own" }

export interface RuleFile {
    id: string
    level: RuleLevel
    role: BaseRole
    filePath: string
    displayPath: string
    patterns: string[]
    body: string
}

/** What the inventory couldn't use, each reported while the rest of the rules still apply. */
export type RuleIssue =
    /** Nothing could be resolved: only the base rules apply, each on. */
    | { kind: "configuration"; message: string }
    /** `[rules]` can't be used: every base rule is on. */
    | { kind: "switches"; message: string }
    /** A `[rules]` key that names no base rule. */
    | { kind: "unknownSwitch"; name: string }

export interface RuleInventory {
    repoRoot: string
    /** Rule folders, farthest first, with their levels. */
    ruleDirs: { dir: string; level: RuleLevel }[]
    /** The rules that apply, farthest first. */
    rules: RuleFile[]
    issues: RuleIssue[]
}

type RuleFrontmatter = {
    paths?: string | string[]
}

/** The rules that apply in `cwd`'s workspace. */
export function scanRules(cwd: string): RuleInventory {
    const base = readFolder(BASE_RULES_DIR, "base", path.resolve(cwd))
    let resolved
    let folders
    try {
        resolved = resolveSettings(cwd)
        folders = section(resolved.instructions).rules
    } catch (error) {
        return {
            repoRoot: path.resolve(cwd),
            ruleDirs: [{ dir: BASE_RULES_DIR, level: "base" }],
            rules: base.map(asBase),
            issues: [{ kind: "configuration", message: errorMessage(error) }],
        }
    }
    const repoRoot = resolved.checkout
    const issues: RuleIssue[] = []
    let switches: Record<string, boolean> = {}
    try {
        switches = section(resolved.rules)
    } catch (error) {
        issues.push({ kind: "switches", message: errorMessage(error) })
    }
    const baseRules = new Map(base.map((file) => [ruleName(file.filePath), file]))
    for (const name of Object.keys(switches)) if (!baseRules.has(name)) issues.push({ kind: "unknownSwitch", name })

    const ruleDirs = [
        { dir: BASE_RULES_DIR, level: "base" as const },
        ...folders.map((dir) => ({ dir, level: chainLevel(dir, resolved.global, repoRoot) })),
    ]
    const userRules = ruleDirs.slice(1).flatMap(({ dir, level }) =>
        readFolder(dir, level, repoRoot).map((file): RuleFile => {
            const name = ruleName(file.filePath)
            const replaced = baseRules.get(name)
            return replaced && path.dirname(file.filePath) === path.resolve(dir)
                ? { ...file, role: { kind: "replacement", name, replaced: replaced.filePath } }
                : file
        }),
    )
    const replacedNames = new Set(
        userRules.flatMap((rule) => (rule.role.kind === "replacement" ? [rule.role.name] : [])),
    )
    const rules = [...base.map(asBase).filter((rule) => !replacedNames.has(ruleName(rule.filePath))), ...userRules]
    return { repoRoot, ruleDirs, rules: rules.filter((rule) => switchedOn(rule.role, switches)), issues }
}

/** Whether the base rule `name` applies in `cwd`'s workspace: its own text, or a user's replacement of it. */
export function isBaseRuleActive(cwd: string, name: string): boolean {
    return scanRules(cwd).rules.some((rule) => {
        switch (rule.role.kind) {
            case "base":
            case "replacement":
                return rule.role.name === name
            case "own":
                return false
        }
    })
}

/** A rule's file name without `.md`: a base rule's name. */
export function ruleName(filePath: string): string {
    return path.basename(filePath, ".md")
}

/** How an issue reads in `/rules` and the startup widget. */
export function describeIssue(issue: RuleIssue): string {
    switch (issue.kind) {
        case "configuration":
            return `Configuration can't be resolved; only base rules apply: ${issue.message}`
        case "switches":
            return `[rules] can't be used; every base rule is on: ${issue.message}`
        case "unknownSwitch":
            return `[rules] names no base rule: ${issue.name}`
    }
}

function switchedOn(role: BaseRole, switches: Record<string, boolean>): boolean {
    switch (role.kind) {
        case "base":
        case "replacement":
            return switches[role.name] !== false
        case "own":
            return true
    }
}

function asBase(file: RuleFile): RuleFile {
    return { ...file, role: { kind: "base", name: ruleName(file.filePath) } }
}

function chainLevel(dir: string, global: string, repoRoot: string): LevelKind {
    if (isWithinDir(dir, global)) return "global"
    if (isWithinDir(dir, repoRoot)) return "repository"
    return "parent"
}

function readFolder(dir: string, level: RuleLevel, repoRoot: string): RuleFile[] {
    return findMarkdownFiles(dir)
        .map((filePath) => parseRuleFile(filePath, level, repoRoot))
        .filter((rule): rule is RuleFile => Boolean(rule))
        .sort((a, b) => a.displayPath.localeCompare(b.displayPath))
}

function parseRuleFile(filePath: string, level: RuleLevel, repoRoot: string): RuleFile | undefined {
    const raw = fs.readFileSync(filePath, "utf-8")
    const { frontmatter, body } = parseFrontmatter<RuleFrontmatter>(raw)
    const trimmedBody = body.trim()
    if (!trimmedBody) return undefined

    const patterns = normalizeRulePatterns(frontmatter.paths)
    const resolved = path.resolve(filePath)
    return {
        id: createHash("sha256")
            .update(JSON.stringify([resolved, patterns, trimmedBody]))
            .digest("hex"),
        level,
        role: { kind: "own" },
        filePath: resolved,
        displayPath: formatDisplayPath(resolved, level, repoRoot),
        patterns,
        body: trimmedBody,
    }
}

function findMarkdownFiles(dir: string): string[] {
    if (!fs.existsSync(dir)) return []

    const results: string[] = []
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
        const fullPath = path.join(dir, entry.name)
        if (entry.isDirectory()) {
            results.push(...findMarkdownFiles(fullPath))
            continue
        }
        if (entry.isFile() && entry.name.endsWith(".md")) {
            results.push(path.resolve(fullPath))
        }
    }

    return results.sort((a, b) => a.localeCompare(b))
}

function normalizeRulePatterns(input: unknown): string[] {
    const values = Array.isArray(input) ? input : typeof input === "string" ? [input] : []
    return values
        .map((value) => normalizePosixPath(String(value).trim()).replace(/^\.\//, "").replace(/^\/+/, ""))
        .filter(Boolean)
}

function formatDisplayPath(filePath: string, level: RuleLevel, repoRoot: string): string {
    switch (level) {
        case "base":
            return `base: ${ruleName(filePath)}`
        case "repository": {
            const relativePath = normalizePosixPath(path.relative(repoRoot, filePath))
            return relativePath || path.basename(filePath)
        }
        case "global":
        case "parent":
            return filePath
    }
}

function errorMessage(error: unknown): string {
    return error instanceof Error ? error.message : String(error)
}

export function normalizePosixPath(value: string): string {
    return value.replace(/\\/g, "/")
}

export function isWithinDir(target: string, dir: string): boolean {
    const relativePath = path.relative(dir, target)
    return relativePath === "" || (!relativePath.startsWith("..") && !path.isAbsolute(relativePath))
}

/** Whether a path-scoped rule covers `targetPath`: a file inside the repository matching one of its patterns. */
export function matchesRule(rule: RuleFile, targetPath: string, repoRoot: string): boolean {
    if (!isWithinDir(targetPath, repoRoot)) return false
    const candidate = normalizePosixPath(path.relative(repoRoot, targetPath))
    if (!candidate) return false
    return rule.patterns.some((pattern) => matchesGlob(pattern, candidate))
}

function matchesGlob(pattern: string, value: string): boolean {
    return expandBraces(pattern).some((candidate) => globToRegExp(candidate).test(value))
}

function expandBraces(pattern: string): string[] {
    const match = pattern.match(/\{([^{}]+)\}/)
    if (!match || match.index === undefined) return [pattern]

    const [token, body] = match
    const idx = match.index
    return body
        .split(",")
        .map((part) => part.trim())
        .flatMap((part) => expandBraces(pattern.slice(0, idx) + part + pattern.slice(idx + token.length)))
}

function globToRegExp(pattern: string): RegExp {
    const normalized = normalizePosixPath(pattern).replace(/^\.\//, "").replace(/^\/+/, "")
    let regex = "^"

    for (let i = 0; i < normalized.length; i++) {
        const char = normalized[i]

        if (char === "*") {
            const next = normalized[i + 1]
            if (next === "*") {
                i += 1
                if (normalized[i + 1] === "/") {
                    regex += "(?:.*\\/)?"
                    i += 1
                } else {
                    regex += ".*"
                }
            } else {
                regex += "[^/]*"
            }
            continue
        }

        if (char === "?") {
            regex += "[^/]"
            continue
        }

        regex += escapeRegex(char)
    }

    regex += "$"
    return new RegExp(regex)
}

function escapeRegex(value: string): string {
    return value.replace(/[|\\{}()[\]^$+?.]/g, "\\$&")
}
