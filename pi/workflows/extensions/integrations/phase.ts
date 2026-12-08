import { type Static, Type } from "typebox"

import { compile } from "../../../extensions/__lib/schema.js"
import { type LifecycleState, type Phase, projectedPhase } from "../__lib/domain.js"
import type { EntityType } from "../__lib/domain.js"
import type { GitHubPhaseField, LinearTracker, TrackerConfig } from "./config.js"
import type { LinearPhaseGroup, LinearPhaseGroups } from "./labels/labels.js"
import {
    githubProjectFieldWrite,
    type McpToolResolver,
    planLifecycleMutation,
    type ProviderMutation,
    type TrackerItem,
} from "./tracker-fields.js"

const NameSchema = Type.String({ minLength: 1 })
const NullableNameSchema = Type.Union([NameSchema, Type.Null()])

// Normalized facts from complete, fresh native reads; never cached provider state.
export const NativePhaseFactsSchema = Type.Union([
    Type.Object(
        {
            provider: Type.Literal("github"),
            field: Type.Object({ name: NameSchema, dataType: NameSchema }, { additionalProperties: false }),
            current: NullableNameSchema,
        },
        { additionalProperties: false },
    ),
    Type.Object(
        {
            provider: Type.Literal("linear"),
            catalog: Type.Array(
                Type.Object(
                    {
                        id: NameSchema,
                        name: NameSchema,
                        team: NullableNameSchema,
                        parentId: NullableNameSchema,
                        isGroup: Type.Boolean(),
                        groupType: Type.Union([Type.Literal("singleSelect"), Type.Literal("multiSelect"), Type.Null()]),
                        retiredAt: NullableNameSchema,
                    },
                    { additionalProperties: false },
                ),
            ),
            applied: Type.Array(NameSchema, { uniqueItems: true }),
        },
        { additionalProperties: false },
    ),
])
export const NativePhaseFactsValidator = compile(NativePhaseFactsSchema)
export type NativePhaseFacts = Static<typeof NativePhaseFactsSchema>
type LinearFacts = Extract<NativePhaseFacts, { provider: "linear" }>

/**
 * The native Phase to show: one while In Progress, `none` to clear it otherwise. A string enum, not a
 * nullable union, so every harness keeps the choice in the model-facing schema.
 */
export const TargetPhaseSchema = Type.Enum(["planning", "execution", "selfReview", "none"], {
    type: "string",
    description:
        "The Phase to show: planning, execution, or selfReview while the item is In Progress; none otherwise, which clears it.",
})
export type TargetPhase = Static<typeof TargetPhaseSchema>

export function targetPhase(target: TargetPhase): Phase | null {
    switch (target) {
        case "planning":
        case "execution":
        case "selfReview":
            return target
        case "none":
            return null
    }
}

export const LinearPhaseInputSchema = Type.Object(
    {
        catalog: Type.Array(
            Type.Object(
                {
                    id: NameSchema,
                    name: NameSchema,
                    team: Type.Optional(NameSchema),
                    parentId: Type.Optional(NameSchema),
                    isGroup: Type.Boolean(),
                    groupType: Type.Optional(Type.Enum(["singleSelect", "multiSelect"], { type: "string" })),
                    retiredAt: Type.Optional(NameSchema),
                },
                { additionalProperties: false },
            ),
        ),
        applied: Type.Array(NameSchema, { uniqueItems: true }),
    },
    { additionalProperties: false },
)
export const LinearPhaseInputValidator = compile(LinearPhaseInputSchema)

/** Absence denotes the observed native empty value, never missing overall read evidence. */
export function linearPhaseFacts(input: Static<typeof LinearPhaseInputSchema>): NativePhaseFacts {
    return {
        provider: "linear",
        catalog: input.catalog.map((label) => ({
            ...label,
            team: label.team ?? null,
            parentId: label.parentId ?? null,
            groupType: label.groupType ?? null,
            retiredAt: label.retiredAt ?? null,
        })),
        applied: input.applied,
    }
}

/** How the configured tracker shows Phase natively, when it does. */
export type PhaseRepresentation =
    | { provider: "github"; field: GitHubPhaseField }
    | { provider: "linear"; groups: LinearPhaseGroups }

export type TrackerPhase = { state: "configured"; representation: PhaseRepresentation } | { state: "notConfigured" }

/** Phase is optional configuration; without it, workflows track no Phase, locally or natively. */
export function trackerPhase(tracker: TrackerConfig): TrackerPhase {
    switch (tracker.provider) {
        case "github":
            return tracker.fields.phase
                ? { state: "configured", representation: { provider: "github", field: tracker.fields.phase } }
                : { state: "notConfigured" }
        case "linear":
            return tracker.phase
                ? { state: "configured", representation: { provider: "linear", groups: tracker.phase } }
                : { state: "notConfigured" }
    }
}

export const PHASE_NOT_CONFIGURED = "Phase isn't configured for this tracker; skip every Phase step"

export function requirePhase(tracker: TrackerConfig): PhaseRepresentation {
    const phase = trackerPhase(tracker)
    switch (phase.state) {
        case "configured":
            return phase.representation
        case "notConfigured":
            throw new Error(PHASE_NOT_CONFIGURED)
    }
}

/**
 * Whether the entity shows a Phase, and where: the GitHub Project field, or the Linear label group for its label
 * kind. The Phase itself lives only on the tracker, and the Phase tools resolve its values.
 */
export function phaseSummary(tracker: TrackerConfig, entity: EntityType) {
    const configured = trackerPhase(tracker)
    switch (configured.state) {
        case "notConfigured":
            return { state: "notConfigured" as const, instruction: PHASE_NOT_CONFIGURED }
        case "configured":
            break
    }
    const native = configured.representation
    switch (native.provider) {
        case "github":
            return { state: "configured" as const, provider: native.provider, field: native.field.field }
        case "linear":
            return {
                state: "configured" as const,
                provider: native.provider,
                labelGroup: linearGroup(native.groups, entity).group.name,
            }
    }
}

function linearGroup(groups: LinearPhaseGroups, entity: EntityType): LinearPhaseGroup {
    return entity === "epic" ? groups.projects : groups.issues
}

/** The entity's Linear Phase group for its label kind, when Phase is configured. */
export function linearPhaseGroup(groups: LinearPhaseGroups | undefined, entity: EntityType) {
    return groups ? linearGroup(groups, entity) : undefined
}

export function validateGitHubPhaseField(
    configured: GitHubPhaseField,
    facts: Extract<NativePhaseFacts, { provider: "github" }>,
): void {
    // GitHub spells the type SINGLE_SELECT in GraphQL and single_select through the MCP. Setup validates
    // the options, and GitHub rejects a write of a missing one, so runtime checks only identity and type.
    if (facts.field.name !== configured.field || facts.field.dataType.toLowerCase() !== "single_select") {
        throw new Error("configured GitHub Phase requires its exact Project single-select field")
    }
}

export function resolveLinearPhaseGroup(tracker: LinearTracker, entity: EntityType, catalog: LinearFacts["catalog"]) {
    if (!tracker.phase) throw new Error(PHASE_NOT_CONFIGURED)
    const configured = linearGroup(tracker.phase, entity)
    const team = configured.scope === "workspace" ? null : tracker.team
    const groups = catalog.filter((label) => label.name === configured.group.name && label.team === team)
    if (groups.length !== 1 || !groups[0].isGroup || groups[0].retiredAt !== null) {
        throw new Error("Linear Phase requires one active group in the exact configured scope")
    }
    const group = groups[0]
    // Both label kinds can be multi-select. A Project label group without a type is single-select
    // by Linear's schema contract; an issue label group always reports its type.
    const singleSelect = group.groupType === "singleSelect" || (entity === "epic" && group.groupType === null)
    if (!singleSelect) {
        throw new Error(`Linear ${entity === "epic" ? "Project" : "issue"} Phase requires a single-select group`)
    }
    const children = catalog.filter((label) => label.parentId === group.id)
    const values = Object.fromEntries(
        Object.entries(configured.values).map(([phase, { name }]) => {
            const matches = children.filter((label) => label.name === name)
            if (
                matches.length !== 1 ||
                matches[0].isGroup ||
                matches[0].retiredAt !== null ||
                matches[0].team !== team
            ) {
                throw new Error(`Linear Phase requires one active child in its configured group: ${name}`)
            }
            return [phase, matches[0].id]
        }),
    ) as Record<Phase, string>
    return { groupId: group.id, childIds: children.map((label) => label.id), values }
}

/** The absolute native Phase assignment: a GitHub field value, or a Linear issue's or Project's full label set. */
export type PhaseAssignment =
    | { provider: "github"; field: string; value: string | null }
    | { provider: "linear"; labels: string[] }

/**
 * Only a changed native assignment carries the call that applies it, as top-level `mutation` like every other
 * prepared provider call; an unchanged one has nothing to run.
 */
export type PhaseMutation =
    | { assignment: PhaseAssignment; nativeChanged: false }
    | { assignment: PhaseAssignment; nativeChanged: true; mutation: ProviderMutation }

function phaseMutation(assignment: PhaseAssignment, changed: boolean, mutation: () => ProviderMutation): PhaseMutation {
    return changed ? { assignment, nativeChanged: true, mutation: mutation() } : { assignment, nativeChanged: false }
}

export function planPhaseMutation(
    tracker: TrackerConfig,
    item: TrackerItem,
    phase: Phase | null,
    lifecycle: LifecycleState,
    facts: NativePhaseFacts,
    resolveTool: McpToolResolver,
): PhaseMutation {
    const native = requirePhase(tracker)
    const call = (operation: string, args: Record<string, unknown>): ProviderMutation => ({
        tool: resolveTool(tracker.mcpServer, operation),
        arguments: args,
    })
    const projected = projectedPhase(lifecycle, phase)
    if (
        tracker.provider === "github" &&
        native.provider === "github" &&
        facts.provider === "github" &&
        item.tracker.provider === "github"
    ) {
        validateGitHubPhaseField(native.field, facts)
        const value = projected === null ? null : native.field.values[projected]
        const field = native.field.field
        const { repository, external } = item.tracker
        return phaseMutation({ provider: "github", field, value }, facts.current !== value, () =>
            githubProjectFieldWrite(
                tracker,
                { repository, issueNumber: external.issueNumber },
                field,
                value,
                resolveTool,
            ),
        )
    }
    if (
        tracker.provider === "linear" &&
        native.provider === "linear" &&
        facts.provider === "linear" &&
        item.tracker.provider === "linear"
    ) {
        const record = item.tracker
        const group = resolveLinearPhaseGroup(tracker, item.entity, facts.catalog)
        const managed = new Set(group.childIds)
        const labels = facts.applied.filter((id) => !managed.has(id))
        if (projected !== null) labels.push(group.values[projected])
        const current = new Set(facts.applied)
        const changed = labels.length !== current.size || labels.some((id) => !current.has(id))
        return phaseMutation({ provider: "linear", labels }, changed, () => {
            // Only `id` and the full label set: the write changes nothing but labels.
            switch (record.resource) {
                case "project":
                    return call("save_project", { id: record.external.projectId, labels })
                case "issue":
                    return call("save_issue", { id: record.external.issueId, labels })
            }
        })
    }
    throw new Error("native Phase facts do not match the configured tracker provider")
}

/**
 * The Status and Phase `planActivityWrites` sets, as the kept state reports them: Phase only when the tracker shows it.
 */
export function activityState(
    tracker: TrackerConfig,
    lifecycle: LifecycleState,
    activity: Phase | null,
): { lifecycle: LifecycleState; phase?: Phase | null } {
    switch (trackerPhase(tracker).state) {
        case "configured":
            return { lifecycle, phase: projectedPhase(lifecycle, activity) }
        case "notConfigured":
            return { lifecycle }
    }
}

/**
 * The absolute writes that set an item's Status and Phase together: the Status for `lifecycle`, and the Phase for
 * `activity` while In Progress, cleared otherwise. Writing both at once needs no read of the current Phase on GitHub,
 * since each field is set to its value outright. Linear keeps Phase as a label among the item's labels, so it needs
 * the item's label facts (`labels`) and writes Status and labels in one save. With Phase not configured, only Status.
 */
export function planActivityWrites(
    tracker: TrackerConfig,
    item: TrackerItem,
    lifecycle: LifecycleState,
    activity: Phase | null,
    resolveTool: McpToolResolver,
    labels?: Extract<NativePhaseFacts, { provider: "linear" }>,
): ProviderMutation[] {
    const status = planLifecycleMutation(tracker, item, lifecycle, resolveTool)
    const configured = trackerPhase(tracker)
    if (configured.state === "notConfigured") return [status]
    const phase = projectedPhase(lifecycle, lifecycle === "inProgress" ? activity : null)
    switch (tracker.provider) {
        case "github": {
            if (item.tracker.provider !== "github" || configured.representation.provider !== "github")
                throw new Error("the entity's tracker item doesn't match the configured tracker provider")
            const field = configured.representation.field
            return [
                status,
                githubProjectFieldWrite(
                    tracker,
                    { repository: item.tracker.repository, issueNumber: item.tracker.external.issueNumber },
                    field.field,
                    phase === null ? null : field.values[phase],
                    resolveTool,
                ),
            ]
        }
        case "linear": {
            if (!labels) throw new Error("Linear Phase needs the item's label facts: its label catalog and applied IDs")
            const group = resolveLinearPhaseGroup(tracker, item.entity, labels.catalog)
            const managed = new Set(group.childIds)
            const applied = labels.applied.filter((id) => !managed.has(id))
            if (phase !== null) applied.push(group.values[phase])
            // One save: the Status write's fields plus the full label set.
            return [{ tool: status.tool, arguments: { ...status.arguments, labels: applied } }]
        }
    }
}
