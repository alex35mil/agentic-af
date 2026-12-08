import { Type } from "typebox"

import { compile } from "../../../extensions/__lib/schema.js"
import * as project from "../../../extensions/__lib/project.js"
import { DeliverableKindSchema, type DeliverableKind } from "../__lib/domain.js"
import { readEntity, requireDeliverable, resolveEntityDirectory, saveEntity } from "../__lib/entity.js"
import { assertArtifactPersistencePrepared } from "../__lib/project-config.js"

export const TaskKindInputSchema = Type.Object(
    {
        entityDir: Type.String({ minLength: 1, description: "Task directory" }),
        kind: DeliverableKindSchema,
    },
    { additionalProperties: false },
)
export const TaskKindInputValidator = compile(TaskKindInputSchema)

/**
 * Records a Task's new Kind, which the user requested or approved. Only the Kind changes: lifecycle, identity, branch,
 * parent, and artifacts stay. The item's `kind` label is the agent's separate label step.
 */
export async function setTaskKind(cwd: string, entityDir: string, kind: DeliverableKind) {
    const root = project.resolveRootDir(cwd)
    assertArtifactPersistencePrepared(root)
    const entity = await readEntity(resolveEntityDirectory(root, cwd, entityDir))
    const status = requireDeliverable(entity.status, "A Kind change")
    if (status.kind === kind) return { state: "unchanged" as const, kind }
    await saveEntity(entity, { ...status, kind })
    return { state: "changed" as const, from: status.kind, kind }
}
