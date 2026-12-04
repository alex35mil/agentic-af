# Piton Context Extension

Owns Piton's one system-prompt section, `<piton>`: what Piton adds to the session, gathered from the features that are on.

## How it works

On every agent run (`before_agent_start`), the extension asks each feature for its part over pi's event bus and renders what comes back into `sections.piton`. With nothing to show, the section is left out.

- **Contributing:** a feature calls `contributeToPitonContext(pi, (run) => contribution)` from `../__lib/piton-context.ts`. The function runs on every agent run, synchronously, with the run's `cwd`, and returns the feature's part or nothing. A feature that's off doesn't contribute, so the section only ever describes what's active.
- **A contribution** has an `id`, an `order` (ties break by `id`), a `title`, and content: Piton's own `note`, or the user's own text as `userContent` (Project Policies), which the session carries whole.
- **Rendering:** a one-line lead, then each contribution as `# <title>` and its text in order. Headings inside a contribution move one level down, so they stay under its title.
- **Budget:** Piton's notes together stay under `PITON_NOTES_BUDGET` (4 KB); `pi/tests/piton-context.test.ts` checks every contribution the package registers. User content isn't counted.

The owner and the contributors may load in any order: the request goes out on each run, not at load.

## Contributors

| Order | Contribution | Owner |
| --- | --- | --- |
| 300 | Workflows: the workflow rule | `workflows/extensions/integrations/workflow-context.ts` |
| 310 | Project Policies, with their precedence | `workflows/extensions/integrations/workflow-context.ts` |

The sandbox and `rerun`, protected writes, workers, rules, and review join through the same call in Manage what Piton adds to the agent's system prompt (#353). Lower orders are for those general features, so the workflows' parts come last.

## Configuration

None.
