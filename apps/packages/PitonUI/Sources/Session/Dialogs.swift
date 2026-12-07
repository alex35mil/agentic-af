import PitonKit
import SwiftUI

/// A pending extension dialog: a file change to review (the core marks it), or a select, confirm, input, or editor.
struct DialogCard: View {
    let dialog: Dialog
    /// The review's diff, from the core.
    let diff: () async throws -> FileReviewDiff
    let answer: (DialogAnswer) -> Void

    var body: some View {
        if let review = dialog.review {
            FileReviewCard(review: review, diff: diff, answer: answer).id(dialog.id)
        } else {
            QuestionCard(dialog: dialog, answer: answer)
        }
    }
}

/// A file change to approve: pi's file review, or a protected file the daemon writes on approval. Shows the file and
/// its highlighted diff; the answer is the plain Accept or Reject every reader of this dialog understands, and works
/// while the diff loads or when it can't.
struct FileReviewCard: View {
    @Environment(\.theme) private var theme
    let review: FileReview
    let diff: () async throws -> FileReviewDiff
    let answer: (DialogAnswer) -> Void
    @Environment(\.typography) private var typography
    @State private var loaded: Loaded = .loading

    private enum Loaded {
        case loading
        case rows([CodeRow])
        case failed(String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Review change", color: theme.accent.fg)
            Text(review.path).font(typography.data(.callout)).textSelection(.enabled)
            Group {
                switch loaded {
                case .loading:
                    HStack(spacing: 0) {
                        PitonSpinner(.inline, label: "Loading diff").padding(.leading, theme.space.s)
                        note("Loading diff…")
                    }
                case .rows(let rows):
                    PitonCode(rows)
                case .failed(let error):
                    note("Couldn't load the diff: \(error)")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: 260, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
            .background(theme.base)
            .overlay(Rectangle().stroke(theme.hairline, lineWidth: theme.borderWidth))
            .task {
                do {
                    loaded = .rows(CodeRow.diff(try await diff().diff))
                } catch {
                    loaded = .failed(String(describing: error))
                }
            }
            HStack {
                Button("Accept") { answer(.value(FileReview.accept)) }
                    .buttonStyle(PitonButton(.filled))
                Button("Reject") { answer(.value(FileReview.reject)) }
                    .buttonStyle(PitonButton(.outline, role: .quiet))
            }
        }
        .pitonCard(border: theme.accent.fg.opacity(0.7), fill: theme.overlay, marker: theme.accent.fg)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(typography.data(.footnote))
            .foregroundStyle(theme.dim)
            .padding(8)
    }
}

/// A question: select, confirm, input, or editor.
struct QuestionCard: View {
    @Environment(\.theme) private var theme
    let dialog: Dialog
    let answer: (DialogAnswer) -> Void
    @State private var text = ""
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Needs input", color: theme.accent.fg)
            Text(dialog.title ?? "Pi is asking").font(typography.content(.headline))
            if let message = dialog.message {
                Text(message).font(typography.content(.callout)).foregroundStyle(theme.secondary)
            }
            switch dialog.method {
            case .select:
                ForEach(dialog.options ?? [], id: \.self) { option in
                    Button(option) { answer(.value(option)) }
                        .buttonStyle(PitonButton(.outline))
                }
            case .confirm:
                HStack {
                    Button("Yes") { answer(.confirmed(true)) }.buttonStyle(PitonButton(.filled))
                    Button("No") { answer(.confirmed(false)) }.buttonStyle(PitonButton(.outline))
                }
            case .input, .editor:
                PitonTextField(
                    dialog.placeholder ?? "Answer", text: $text, axis: .vertical,
                    lines: dialog.method == .editor ? 4...12 : 1...3
                )
                .onAppear { text = dialog.prefill ?? "" }
                Button("Send") { answer(.value(text)) }.buttonStyle(PitonButton(.filled))
            }
            Button("Dismiss") { answer(.cancelled) }
                .buttonStyle(PitonButton(.outline, role: .quiet))
        }
        .pitonCard(border: theme.accent.fg.opacity(0.7), fill: theme.overlay, marker: theme.accent.fg)
    }
}
