# Communication

These rules apply to chat and to every prose artifact the workflow writes: briefs, plans, results, review responses, issues, and documentation.

## Audience and language

- **Chat:** rely on context already established; don't restate it.
- **Durable and external text** must make sense without the conversation. **Published text** never points readers at files under `.piton/.local/`; describe the content instead.
- Say what happens and why it matters before implementation or architecture. Use everyday language, define specialized terms on first use, and give concrete examples when they clarify behavior, state, or outcomes.
- Separate decisions, evidence, open questions, and proposals. Never present an inference as a decision or a possibility as implemented.
- Describe the current contract. Mention removed or rejected designs only when the reader needs migration or decision history.
- Be concise by removing repetition and filler, never by dropping meaning. Once the user accepts text, keep its meaning unless they ask for a change.

## Findings and concerns

State the problem, then the simplest realistic use case that shows it (the triggering action, the minimum steps, the observable outcome), then why it matters and what to change. Don't leave the reader to reconstruct the causal chain from implementation details.

## Sending messages

A message is any text sent to people through a provider: issue and PR bodies and comments, review comments and replies, Linear descriptions, comments, and documents, and status updates. Labels, Status, Priority, Phase, and titles are not messages.

1. Show the user the complete text as it will be sent, without the code-added signature, and the destination: provider, repository or workspace, the item, and whether it's new or an edit.
2. Send only after explicit approval. A change to the text or destination needs approval again.
3. "Tell X", "let X know", "reply to X", or "update X on …" asks for a draft, not a send.
4. Relaying a user's complete message unchanged, set `__pi_authorship: "user-verbatim"`.

Skip the text review only when the user explicitly says to send without review (never inferred from urgency), when the text is a workflow publication ([approvals](./core.md#approvals)) or a merge-conflict resolution summary approved with its push, or when you relay a complete user-written message unchanged to a clear destination.

## Offering a workflow report

When the evidence shows a reproducible workflow defect or recurring friction (not the project's own policy, nor a one-off agent mistake), briefly offer to report it. When the user agrees, use the Todo skill.
