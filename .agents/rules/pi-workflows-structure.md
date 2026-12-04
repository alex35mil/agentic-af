---
paths:
    - "pi/workflows/extensions/**"
    - "pi/workflows/metrics/**"
---

# pi workflows code structure

`pi/workflows/extensions/` has one folder per workflow or capability, each with a `README.md`: `init`, `epic`, `task`,
`deliverable`, `pr`, `review`, `project-setup`, `integrations`. The workflows' shared domain (entities, parents, plan
Tasks, branches, review rounds) lives in `__lib/`, one file per concept. General code shared with the extensions
comes from `pi/extensions/__lib/`; nothing outside `pi/workflows/` imports from here.

`integrations/` groups its code by concept, and places provider code by who uses it:

- **Concept folders** hold a concept with several files: `publication/`, `blockers/`, `resource-ids/`, `labels/`,
  `plan-tasks/`. The folder carries the concept's name, so its files don't repeat it (`resource-ids/operations.ts`,
  not `resource-ids/resource-id-operations.ts`).
- **Provider code for one concept** sits in that concept's folder as `<provider>.ts` (`blockers/github.ts`,
  `publication/linear.ts`), never as a `-github`/`-linear` suffix at the root.
- **Provider code both roles use** lives in a provider folder at the root: `github/` (the GitHub API client, Project
  reads) and `linear/` (the Linear client).
- **Provider code for one role** lives under the role: `tracker/<provider>/`, `forge/<provider>/`.
- **Single-file concepts** shared across integrations stay at the root next to `index.ts` (`config.ts`, `records.ts`,
  `phase.ts`, `gate.ts`).
- **Name shared code by the concept,** not by its first caller.

Each folder's README names its files; update it in the same change when a file moves or a concept changes owner.

`pi/workflows/metrics/` is developer tooling, not loaded by pi: `mise run workflows:measure` reads pi session files
and reports what workflows cost and whether they ran their steps. One file per concept: `session.ts` (the only code
that knows pi's session format), `events.ts`, `stages.ts`, `steps.ts`, `aggregate.ts`, and `cli.ts`; `baseline.json`
holds numbers only, never session paths or content.
