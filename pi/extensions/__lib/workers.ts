/**
 * The worker tools' names. The workers extension registers them; piton's daemon decides each call, so the permissions
 * extension leaves them alone. Here so neither extension imports the other.
 */
export const WORKER_TOOLS = ["create_worker", "list_workers", "delete_worker"] as const
