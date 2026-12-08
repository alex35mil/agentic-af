import * as project from "../../../../extensions/__lib/project.js"
import { planParts, readEntityStatus, resolveEntityDirectory } from "../../__lib/entity.js"
import { assertArtifactPersistencePrepared } from "../../__lib/project-config.js"
import { loadIntegrationRoles, requireForge, requireTracker } from "../config.js"
import { pullRequestIssueReference } from "../forge/github/issue-link.js"
import { assertEntityForge, assertEntityTracker } from "../policy.js"
import { renderProviderBody } from "./projection.js"

/**
 * Renders a provider body. A tracker body is an entity's plan, so it needs the entity and the tracker. A PR body needs
 * only the forge; with an entity, it's checked against the entity and ends in its issue line: `Closes #N` for the
 * entity's same-repository issue, or `Part of <issue>` for a part of a Task that ships in parts. `render_provider_body`
 * and `submit_task` both render through here.
 */
export async function renderEntityProviderBody(
    cwd: string,
    input: { entityDir?: string; destination: "tracker" | "pullRequest"; source: string },
): Promise<string> {
    const roles = loadIntegrationRoles(cwd)
    if (input.entityDir === undefined) {
        if (input.destination === "tracker") throw new Error("a tracker body is an entity's plan: pass its entityDir")
        requireForge(roles, "PR body rendering")
        return renderProviderBody(input.source, { kind: "github-pull-request" })
    }
    assertArtifactPersistencePrepared(cwd)
    const root = project.resolveRootDir(cwd)
    const status = await readEntityStatus(resolveEntityDirectory(root, cwd, input.entityDir))

    if (input.destination === "tracker") {
        const configured = requireTracker(roles, "tracker body rendering")
        assertEntityTracker(status, configured)
        return renderProviderBody(input.source, {
            kind: configured.provider === "github" ? "github-plan-comment" : "linear-plan-document",
            parts: planParts(status),
        })
    }
    const forge = requireForge(roles, "PR body rendering")
    assertEntityForge(status, forge)
    const reference = pullRequestIssueReference(roles, status)
    switch (reference.kind) {
        case "none":
            return renderProviderBody(input.source, { kind: "github-pull-request" })
        case "closes":
        case "partOf":
            return renderProviderBody(input.source, { kind: "github-pull-request", issueReference: reference })
    }
}
