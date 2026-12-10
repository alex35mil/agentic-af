import PitonKit
import SwiftUI

/// One tool call's full view, opened from its row in an expanded block, drawn by the view it declared (`ToolView`), else
/// by its kind (`ToolKind`); the core decides both. The only place that chooses a renderer. `read` shows its path;
/// `bash` and other tools their input and output; `edit` and `write` their diff; `codemode` its script and the calls it
/// made. A call longer than its kind's limits starts collapsed to its first input and last output lines.
struct ToolCallView: View {
    let call: ToolDisplay
    let store: Store
    let session: SessionKey
    let images: ImageLibrary

    var body: some View {
        if let view = call.item.view {
            DeclaredToolView(placement: .call(call), view: view)
        } else {
            byKind
        }
    }

    @ViewBuilder private var byKind: some View {
        switch call.item.kind {
        case .read(let path, _):
            ReadBlock(call: call, path: path)
        case .bash(let command):
            ToolBlock(call: call, input: command, limits: .shell, store: store, session: session, images: images)
        case .other(let input):
            ToolBlock(call: call, input: input ?? "", limits: .shell, store: store, session: session, images: images)
        case .edit(let path), .write(let path):
            FileChangeBlock(call: call, path: path, store: store, session: session)
        case .codemode(let code, let calls):
            ToolBlock(
                call: call, input: code, nested: calls, limits: .script, store: store, session: session,
                images: images)
        }
    }
}

extension ToolKind {
    /// What a call's line says after its name: a path, a command, an input, or a script's newest call.
    var headline: String? {
        switch self {
        case .read(let path, _), .edit(let path), .write(let path): path
        case .bash(let command): Self.firstLine(command)
        case .other(let input): input.map(Self.firstLine)
        case .codemode(_, let calls): calls.last.map { "\($0.name) \($0.args)" }
        }
    }

    private static func firstLine(_ text: String) -> String {
        text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
    }
}

/// A `read` call: the full path it read, selectable, and why it failed when it did. Its line count is on its row.
private struct ReadBlock: View {
    let call: ToolDisplay
    let path: String
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.xs) {
            Text(path)
                .font(typography.data(.caption))
                .foregroundStyle(theme.secondary)
                .textSelection(.enabled)
            if call.item.status != .done, let preview = call.preview, !preview.isEmpty {
                Text(preview)
                    .font(typography.data(.conversationCode(.output)))
                    .foregroundStyle(theme.secondary)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
        }
        .pitonCard(border: call.item.status.color(theme).opacity(0.4), marker: call.item.status.color(theme))
    }
}

/// How much of a block shows until it's expanded: pi.nvim's limits.
private struct BlockLimits {
    /// Input lines shown from the start.
    let input: Int
    /// Output lines shown from the end.
    let output: Int

    /// `bash` and other tools.
    static let shell = BlockLimits(input: 1, output: 1)
    /// A `codemode` script.
    static let script = BlockLimits(input: 10, output: 5)
}

/// A call's input and output, collapsed to its first input lines and last output lines when it's longer than its
/// limits, expandable to all of it; and for a script, the calls it made between the two.
private struct ToolBlock: View {
    let call: ToolDisplay
    let input: String
    var nested: [NestedCall] = []
    let limits: BlockLimits
    let store: Store
    let session: SessionKey
    let images: ImageLibrary
    @State private var expanded = false
    /// The full output, once fetched (the preview is a bounded, text-only tail).
    @State private var full: [ContentBlock]?
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    private var tool: ToolItem { call.item }

    var body: some View {
        let inputLines = lines(input)
        let output = full?.text() ?? call.preview ?? ""
        let outputLines = lines(output)
        let long = inputLines.count > limits.input || outputLines.count > limits.output
        VStack(alignment: .leading, spacing: 8) {
            Button {
                expanded.toggle()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    ToolStatusLabel(status: tool.status)
                    Text(tool.name).font(typography.data(.callout)).foregroundStyle(theme.text)
                    Spacer(minLength: 0)
                    if long {
                        // Beside the tool's name: two thirds of its size.
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: typography.points(.callout) * 2 / 3))
                            .foregroundStyle(theme.dim)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!long)
            if !inputLines.isEmpty {
                section(
                    expanded ? inputLines : Array(inputLines.prefix(limits.input)),
                    more: expanded ? 0 : inputLines.count - limits.input, moreFirst: false)
            }
            if !nested.isEmpty {
                NestedCalls(calls: nested)
            }
            if !outputLines.isEmpty {
                section(
                    expanded ? outputLines : Array(outputLines.suffix(limits.output)),
                    more: expanded ? 0 : outputLines.count - limits.output, moreFirst: true)
            }
            if expanded {
                if let refs = full?.images, !refs.isEmpty {
                    ImageStrip(session: session, refs: refs, library: images)
                }
                if tool.truncated && full == nil {
                    Button("Show full output") {
                        Task {
                            if let result = await store.toolOutput(session, callID: tool.callID) {
                                full = ContentBlock.blocks(of: result["content"] ?? result)
                            }
                        }
                    }
                    .buttonStyle(PitonButton(.outline))
                }
            }
        }
        .pitonCard(border: tool.status.color(theme).opacity(0.4), marker: tool.status.color(theme))
    }

    /// Lines shown in the code font, with a note of the lines left out: before them for output (its end shows), after
    /// them for input (its start shows).
    private func section(_ shown: [Substring], more: Int, moreFirst: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if more > 0 && moreFirst { moreNote("…\(more) more \(more == 1 ? "line" : "lines")") }
            ScrollView(.horizontal) {
                Text(shown.joined(separator: "\n"))
                    .font(typography.data(.conversationCode(.output)))
                    .foregroundStyle(theme.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            if more > 0 && !moreFirst { moreNote("+\(more) \(more == 1 ? "line" : "lines")") }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.base)
        .overlay(Rectangle().stroke(theme.hairline, lineWidth: theme.borderWidth))
    }

    private func moreNote(_ text: String) -> some View {
        Text(text).font(typography.data(.caption)).italic().foregroundStyle(theme.dim)
    }

    private func lines(_ text: String) -> [Substring] {
        text.isEmpty ? [] : text.split(separator: "\n", omittingEmptySubsequences: false)
    }
}

/// The calls a script made: each one's status, name, arguments, duration, and error, and under it the view its result
/// declared (a review's report), which the script carried.
private struct NestedCalls: View {
    let calls: [NestedCall]
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(calls.enumerated()), id: \.offset) { _, call in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        NestedStatusMark(status: call.status)
                        Text(call.name).font(typography.data(.caption)).foregroundStyle(theme.text)
                        Text(call.args)
                            .font(typography.data(.caption))
                            .foregroundStyle(theme.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                        if let ms = call.durationMS {
                            Text(duration(ms)).font(typography.data(.caption)).foregroundStyle(theme.dim)
                        }
                    }
                    if let error = call.error {
                        Text(error)
                            .font(typography.data(.conversationCode(.output)))
                            .foregroundStyle(theme.danger.fg)
                            .lineLimit(3)
                            .padding(.leading, theme.space.m)
                            .textSelection(.enabled)
                    }
                    if let view = call.view {
                        DeclaredToolView(placement: .nested, view: view)
                            .padding(.leading, theme.space.m)
                            .padding(.vertical, 4)
                    }
                }
            }
        }
        .padding(.horizontal, 4)
    }

    private func duration(_ ms: Int) -> String {
        ms < 1000 ? "\(ms) ms" : String(format: "%.1f s", Double(ms) / 1000)
    }
}

/// An `edit` or `write` call: its path, and its change as a highlighted diff from the core, fetched when it first shows.
/// A long diff shows its first rows until expanded.
private struct FileChangeBlock: View {
    let call: ToolDisplay
    let path: String
    let store: Store
    let session: SessionKey
    @State private var loaded: Loaded = .loading
    @State private var expanded = false
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    /// Rows shown until it's expanded.
    private static let rows = 20

    private enum Loaded {
        case loading
        case rows([CodeRow])
        case failed(String)
    }

    var body: some View {
        let tool = call.item
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                ToolStatusLabel(status: tool.status)
                Text(tool.name).font(typography.data(.callout)).foregroundStyle(theme.text)
            }
            Text(path)
                .font(typography.data(.caption))
                .foregroundStyle(theme.secondary)
                .textSelection(.enabled)
            Group {
                switch loaded {
                case .loading:
                    HStack(spacing: 0) {
                        PitonSpinner(.inline, label: "Loading diff").padding(.leading, theme.space.s)
                        note("Loading diff…")
                    }
                case .rows(let rows):
                    VStack(alignment: .leading, spacing: 0) {
                        PitonCode(
                            expanded ? rows : Array(rows.prefix(Self.rows)), size: .conversationCode(.text),
                            height: .whole)
                        if rows.count > Self.rows {
                            Button(expanded ? "Show less" : "Show all \(rows.count) lines") { expanded.toggle() }
                                .buttonStyle(PitonButton(.outline, role: .quiet))
                                .padding(theme.space.s)
                        }
                    }
                case .failed(let error):
                    note("Couldn't load the diff: \(error)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(theme.base)
            .overlay(Rectangle().stroke(theme.hairline, lineWidth: theme.borderWidth))
            // Again when the call finishes: until then the diff is against the file before the change.
            .task(id: tool.status) {
                do {
                    loaded = .rows(CodeRow.diff(try await store.toolDiff(session, callID: tool.callID).diff))
                } catch {
                    loaded = .failed(String(describing: error))
                }
            }
            if let preview = call.preview, !preview.isEmpty, tool.status != .done {
                // Why it didn't apply: a rejection's reason, an error.
                Text(preview)
                    .font(typography.data(.conversationCode(.output)))
                    .foregroundStyle(theme.secondary)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
        }
        .pitonCard(border: tool.status.color(theme).opacity(0.4), marker: tool.status.color(theme))
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(typography.data(.footnote))
            .foregroundStyle(theme.dim)
            .padding(8)
    }
}

/// A tool call's status as its card's label says it, with a spinner while it runs.
struct ToolStatusLabel: View {
    let status: ToolStatus
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            SectionLabel(status.label, color: status.color(theme))
            if case .running = status {
                PitonSpinner(.inline, label: "Running")
            }
        }
    }
}

private struct NestedStatusMark: View {
    let status: NestedCall.Status
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        let (symbol, color, label): (String, Color, String) =
            switch status {
            case .running: ("circle.dotted", theme.accent.fg, "Running")
            case .done: ("checkmark", theme.success.fg, "Done")
            case .error: ("xmark", theme.danger.fg, "Failed")
            case .cancelled: ("minus", theme.dim, "Cancelled")
            case .rejected: ("hand.raised", theme.warning.fg, "Rejected")
            case .aborted: ("stop", theme.dim, "Aborted")
            }
        Image(systemName: symbol)
            // Beside the call's name: three quarters of its size.
            .font(.system(size: typography.points(.caption) * 0.75, weight: .bold))
            .foregroundStyle(color)
            .frame(width: 12)
            .accessibilityLabel(label)
    }
}

extension ToolStatus {
    /// What a tool call's card says of it.
    var label: String {
        switch self {
        case .pending: "Tool call · pending"
        case .running: "Tool call · running"
        case .done: "Tool result"
        case .error: "Tool error"
        case .rejected: "Rejected"
        case .aborted: "Aborted"
        }
    }

    /// Its card's marker and border.
    func color(_ theme: Theme) -> Color {
        switch self {
        case .pending: theme.dim
        case .running: theme.accent.fg
        case .done: theme.success.fg
        case .error: theme.danger.fg
        case .rejected: theme.warning.fg
        case .aborted: theme.dim
        }
    }
}
