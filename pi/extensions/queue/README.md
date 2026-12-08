# Queue Extension

Hands the session's queue to piton's daemon, so every client shows each message sent while the agent works and can
edit, remove, or switch it until it's delivered. Registered only in a session piton's daemon launched; elsewhere pi
queues as it always does.

- **Taking:** an `input` with a `streamingBehavior` (a steer or a follow-up pi would queue), from any source but
  `extension`, is answered `handled` at once and sent to the daemon (`queue` `add` on the session's channel,
  `__lib/agent.ts`) with its images. It never waits for the daemon: an input handler that waits lets the run pass its
  boundaries meanwhile.
- **Handing over:** at `turn_end`, `agent_end`, and `agent_settled` it asks the daemon for the one message to deliver
  there (`queue` `next`, with how the turn or run ended) and gives it to pi with `sendUserMessage` (`deliverAs` its
  lane; at `agent_settled` none, which starts a run), with `expandPromptTemplates` so skills and prompt templates expand
  as they would have. pi awaits these handlers before it reads its own queue, so the message goes at that boundary.
- **What the daemon hands over** (`cli/src/session/queue.rs`): the steers waiting at a boundary merged into one message,
  or one follow-up when the run would stop; nothing after an abort (the queue waits for the user), and nothing after an
  error pi may retry or a cut-off reply until the run settles.
- **When the daemon can't take a message,** pi gets it back as it would have queued it.

See "The queue" in `docs/design.md`.
