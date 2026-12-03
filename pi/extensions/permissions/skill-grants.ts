/**
 * Skill grants: with `skill_grants = true`, trusted local skills' `allowed-tools` frontmatter becomes allow rules,
 * cached until a skill file changes.
 */

import * as fs from "node:fs"
import * as path from "node:path"

import { parseFrontmatter, type ExtensionAPI } from "@earendil-works/pi-coding-agent"

import { parseRule, type PermissionSettings, validatePermissionSettings } from "./rules.js"

interface SkillCommandInfo {
    name: string
    sourceInfo: {
        path: string
        scope: "user" | "project" | "temporary"
    }
}

export interface SkillAllowSource {
    skill: string
    location: string
    path: string
    rules: string[]
}

export interface DerivedSkillAllowState {
    cacheKey: string
    rules: string[]
    sources: SkillAllowSource[]
}

const LOCAL_SKILL_SCOPES = new Set(["user", "project", "temporary"])
let cachedDerivedSkillAllowState: DerivedSkillAllowState | undefined

function parseRuleList(value: unknown): string[] {
    if (Array.isArray(value)) {
        return value
            .filter((entry): entry is string => typeof entry === "string")
            .filter((entry) => entry.trim().length > 0)
    }

    if (typeof value === "string") return value.trim() ? [value] : []
    return []
}

function getSkillAllowedRules(skillPath: string): string[] {
    let rules: string[]
    try {
        const content = fs.readFileSync(skillPath, "utf-8")
        const { frontmatter } = parseFrontmatter<Record<string, unknown>>(content)
        rules = [...parseRuleList(frontmatter.allowed_tools), ...parseRuleList(frontmatter["allowed-tools"])]
    } catch {
        return []
    }

    validatePermissionSettings({ allow: rules })
    return expandSkillRelativeRules(
        rules.map((rule) => rule.trim()),
        path.dirname(skillPath),
    )
}

function expandSkillRelativeRules(rules: string[], skillDir: string): string[] {
    return rules.map((rule) => expandSkillRelativeRule(rule, skillDir))
}

function expandSkillRelativeRule(rule: string, skillDir: string): string {
    const parsed = parseRule(rule)
    if (!parsed.argPattern) return rule

    const expandedArgPattern = parsed.argPattern.replace(
        /(^|\s)(\.\/\S+)/g,
        (_match, prefix: string, token: string) => {
            return `${prefix}${path.resolve(skillDir, token)}`
        },
    )
    if (expandedArgPattern === parsed.argPattern) return rule
    return `${parsed.toolPattern}(${expandedArgPattern})`
}

function buildSkillAllowCacheKey(skills: SkillCommandInfo[]): string {
    return skills
        .map((skill) => {
            const skillPath = skill.sourceInfo.path ?? ""
            let stamp = "missing"

            if (skillPath) {
                try {
                    const stat = fs.statSync(skillPath)
                    stamp = `${stat.mtimeMs}:${stat.size}`
                } catch {
                    stamp = "missing"
                }
            }

            return `${skill.sourceInfo.scope}:${skillPath}:${stamp}`
        })
        .sort()
        .join("\n")
}

function getDerivedSkillAllowState(pi: ExtensionAPI): DerivedSkillAllowState {
    const skills = pi
        .getCommands()
        .filter(
            (command) =>
                command.source === "skill" &&
                LOCAL_SKILL_SCOPES.has(command.sourceInfo.scope) &&
                typeof command.sourceInfo.path === "string",
        )
        .map(
            (command): SkillCommandInfo => ({
                name: command.name,
                sourceInfo: {
                    path: command.sourceInfo.path,
                    scope: command.sourceInfo.scope,
                },
            }),
        )
        .sort((a, b) => a.sourceInfo.path.localeCompare(b.sourceInfo.path))

    const cacheKey = buildSkillAllowCacheKey(skills)
    if (cachedDerivedSkillAllowState?.cacheKey === cacheKey) {
        return cachedDerivedSkillAllowState
    }

    const sources = skills
        .map((skill) => {
            const rules = getSkillAllowedRules(skill.sourceInfo.path)
            return {
                skill: skill.name.replace(/^skill:/, ""),
                location: skill.sourceInfo.scope,
                path: skill.sourceInfo.path,
                rules,
            }
        })
        .filter((skill) => skill.rules.length > 0)

    cachedDerivedSkillAllowState = {
        cacheKey,
        rules: [...new Set(sources.flatMap((skill) => skill.rules))],
        sources,
    }
    return cachedDerivedSkillAllowState
}

const NO_SKILL_GRANTS: Omit<DerivedSkillAllowState, "cacheKey"> = { rules: [], sources: [] }

/** Skills' `allowed-tools` as allow rules, when the settings opt in (`skill_grants = true`); none otherwise. */
export function skillGrants(pi: ExtensionAPI, settings: PermissionSettings): Omit<DerivedSkillAllowState, "cacheKey"> {
    return settings.skillGrants === true ? getDerivedSkillAllowState(pi) : NO_SKILL_GRANTS
}

export function mergeSkillAllowRules(settings: PermissionSettings, skillRules: string[]): PermissionSettings {
    if (skillRules.length === 0) return settings

    return {
        ...settings,
        allow: [...new Set([...(settings.allow ?? []), ...skillRules])],
    }
}
