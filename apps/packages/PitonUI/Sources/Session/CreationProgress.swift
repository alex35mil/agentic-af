import PitonKit
import SwiftUI

/// What a session that isn't live shows where its history will be, centered: its project, checkout, and item
/// (`SessionHeader`) above a run's progress (the bar sweeping, and what the running step does), its failure (the error,
/// Discard or Cancel, and Retry for a resume, which has no prompt box), or a stopped session's Resume.
struct CreationProgress: View {
    let store: Store
    let session: SessionEntry
    /// Retries a failed resume (a first run retries from its prompt box).
    let retry: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: theme.space.m) {
            SessionHeader(
                project: session.project, checkout: session.checkout.label, mode: session.mode, item: session.item
            )
            .padding(.bottom, theme.space.s)
            switch session.state {
            case .creating(let run, let step):
                Text(status(run, step))
                    .font(theme.typography.content())
                    .foregroundStyle(theme.secondary)
                PitonProgressBar(active: true)
                    .frame(maxWidth: 280)
            case .failed(let run, _, let error, let message):
                failure(run: run, error: error, message: message)
            case .stopped:
                Text("Stopped. Resuming starts the agent again on this conversation.")
                    .font(theme.typography.content())
                    .foregroundStyle(theme.secondary)
                    .multilineTextAlignment(.center)
                Button("Resume") { Task { _ = await store.resume(session.key) } }
                    .buttonStyle(PitonButton(.filled))
            case .live:
                PitonProgressBar(active: true).frame(maxWidth: 280)
            }
        }
        .frame(maxWidth: 520)
        .padding(theme.space.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func status(_ run: SessionRun, _ step: SessionStep) -> String {
        switch run {
        case .first: step.status
        case .resume: "Resuming\u{2026}"
        }
    }

    @ViewBuilder private func failure(run: SessionRun, error: StepError, message: String) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s) {
            Text(message)
                .font(theme.typography.content())
                .foregroundStyle(theme.danger.fg)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            switch run {
            case .first:
                // The prompt is back in the box: sending it retries, answering the failure's question first.
                Text(hint(error))
                    .font(theme.typography.content(.footnote))
                    .foregroundStyle(theme.dim)
            case .resume:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pitonCard(border: theme.danger.fg.opacity(0.6))
        HStack(spacing: theme.space.s) {
            switch run {
            case .first:
                Button("Discard", role: .destructive) { Task { _ = await store.discardSession(session.key) } }
                    .buttonStyle(PitonButton(.outline, role: .danger))
            case .resume:
                Button("Cancel") { Task { _ = await store.discardSession(session.key) } }
                    .buttonStyle(PitonButton(.outline, role: .quiet))
                Button("Retry", action: retry)
                    .buttonStyle(PitonButton(.filled))
            }
        }
    }

    private func hint(_ error: StepError) -> String {
        switch error {
        case .worker(.some): "Send again to approve the new worker's protected files and retry."
        case .trustNeeded: "Send again to decide whether to trust the project and retry."
        case .title, .worker(nil), .launch, .prompt, .timedOut, .interrupted, .fileInUse: "Send again to retry."
        }
    }
}
