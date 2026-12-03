---
paths:
    - "pi/extensions/**"
---

# pi extensions code structure

`pi/extensions/` holds the general extensions, which work with or without the workflows.

- **One folder per extension**, named for what it does (`permissions`, `web-search`), with `index.ts` and a `README.md`.
  `index.ts` registers the extension: its tools, commands, events, and session state. It holds no domain logic once
  the extension has more than one concern.
- **A larger extension** adds one file per concern next to `index.ts`, named for the concept (`permissions/rules.ts`,
  `permissions/bash.ts`, `permissions/skill-grants.ts`), or a subfolder when a concern has several files
  (`review/engine/`). Callers and tests import a concept from the file that owns it; `index.ts` never re-exports it.
- **Shared code** used by several extensions, or by the workflows, lives in `__lib/`, one file per concept (`__lib/agent.ts`
  is the channel to the daemon, `__lib/settings.ts` piton's resolved configuration). Code used by one extension stays
  in that extension's folder.
- **Boundary:** nothing here imports from `pi/workflows/` (`pi/tests/package-boundaries.test.ts`). The workflows may
  import from here.
- **Tests** live in `pi/tests/`, named after the extension (`permissions-bash.test.ts`).
