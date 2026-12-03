# Tracker integration

The agent follows the [GitHub](../../../references/integrations/tracker/github.md) or [Linear](../../../references/integrations/tracker/linear.md) procedure and calls registered provider tools directly. Local context reads configuration and entity state; initialization records the tracker object and its Resource IDs. `linear/workspace.ts` owns setup's view of a Linear workspace: the read-only inspection, the status defaults, and the per-team proposed mapping. `github/phase-evidence.ts` reads lifecycle and Phase from a GitHub Project item. Code both roles use for one provider lives in `../github/` and `../linear/` (Linear's API client and its status creates are in `../linear/client.ts`).

- Configuration: [setup](../../../references/setup.md).
- Shared contract: [integration roles](../../../references/integrations/shared.md).
- Owned local IDs: `../resource-ids/resource-ids.ts` and `../resource-ids/operations.ts`.
