import PitonKit
import SwiftUI

/// A prompt box whose text is a draft the host keeps (`PromptDraft`): saved after a pause in typing and when the box
/// goes, shown on every device. Its body grows as it's typed; `controls` is the row under it (where a new session runs,
/// sandbox or host, and later the model and attachments). `submit` gets the text.
struct PromptBox<Controls: View>: View {
    @Environment(\.theme) private var theme
    let draft: PromptDraft
    let placeholder: String
    let canSubmit: Bool
    let submit: (String) -> Void
    @ViewBuilder let controls: () -> Controls
    @State private var saving: Task<Void, Never>?
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Composer(
                draft: Binding(get: { draft.text }, set: { text in edit(text) }), working: false,
                send: { _ in send() }, abort: {})
            HStack(spacing: 10) {
                controls()
                Spacer()
                if let error = draft.error {
                    Text(error).font(typography.data(.caption)).foregroundStyle(theme.danger.fg).lineLimit(1)
                } else if draft.replaced {
                    Text("Updated from another device").font(typography.data(.caption)).foregroundStyle(theme.dim)
                }
            }
            .font(typography.data(.caption))
        }
        .onDisappear { saveNow() }
    }

    private func edit(_ text: String) {
        draft.edit(text)
        saving?.cancel()
        saving = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await draft.commit()
        }
    }

    private func saveNow() {
        guard saving != nil else { return }
        saving?.cancel()
        saving = nil
        let draft = draft
        Task { await draft.commit() }
    }

    private func send() {
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSubmit, !text.isEmpty else { return }
        saving?.cancel()
        saving = nil
        submit(draft.text)
    }
}
