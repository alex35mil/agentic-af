---
paths:
    - "cli/**"
---

# CLI code structure

`cli/src` has one top-level module per concept. Each file opens with a `//!` doc that says what it owns; write one for
every new file.

- **Domain modules** own a concept's model and rules: `session`, `project`, `config`, `launch`, `pi`, `tracker`,
  `state`, `trust`, `logging`, `integrations`, `relations` (work relations: tracker items, workflow entities, pull
  requests, kept state), `code` (highlighting and diffing code for the apps).
- **Entry points** expose those domains to one kind of caller and hold no model of their own: `daemon` (the running
  daemon, its registry, and its local socket), `apps` (the native apps' `view` protocol), `agent` (a sandboxed
  session's channel), `commands` (the CLI).
- **A concept reached by several callers** keeps its model in its domain module, with one thin file per entry point
  named for the concept. Workers, for example: `project/worker.rs` (the model), `daemon/workers.rs` (the operations
  every caller shares), `agent/workers.rs` (what a session's agent may ask).
- **Inside a module**, a file owns one concept (`session/questions.rs`, `session/lifts.rs`). A type with many handlers,
  such as the session task, gets a child module whose files are named for the handlers' jobs (`session/task/stop.rs`),
  never after a model module they drive.
- **Tests** sit in the file's `#[cfg(test)] mod tests`, or in a sibling `tests.rs` when they outgrow it
  (`tracker/tests.rs`).
- **Visibility:** `pub` only for what other modules use; `pub(super)` for what a split module shares with its parent.
