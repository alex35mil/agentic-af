import PitonKit
import SwiftUI

/// One tool call, drawn by the view it declared (`ToolView`), else by its kind (`ToolKind`); the core decides both. The
/// only place that chooses a renderer.
///
/// - `.current`: the one call a collapsed block shows, on a few lines, building nothing it doesn't show.
/// - `.listed`: a call in an expanded block. `read` is one row (a block lists consecutive rows together, as `ToolLines`);
///   `bash` and other tools show their input and output; `edit` and `write` their diff; `codemode` its script and the
///   calls it made. A call longer than its kind's limits starts collapsed to its first input and last output lines.
struct ToolCallView: View {
    enum Presentation {
        case current, listed
    }

    let call: ToolDisplay
    let presentation: Presentation
    let store: Store
    let session: SessionKey
    let images: ImageLibrary

    var body: some View {
        if let view = call.item.view {
            DeclaredToolView(call: call, view: view, presentation: presentation)
        } else {
            byKind
        }
    }

    @ViewBuilder private var byKind: some View {
        switch presentation {
        case .current:
            CurrentToolCall(call: call)
        case .listed:
            switch call.item.kind {
            case .read:
                ToolLines(calls: [call])
            case .bash(let command):
                ToolBlock(call: call, input: command, limits: .shell, store: store, session: session, images: images)
            case .other(let input):
                ToolBlock(
                    call: call, input: input ?? "", limits: .shell, store: store, session: session, images: images)
            case .edit(let path), .write(let path):
                FileChangeBlock(call: call, path: path, store: store, session: session)
            case .codemode(let code, let calls):
                ToolBlock(
                    call: call, input: code, nested: calls, limits: .script, store: store, session: session,
                    images: images)
            }
        }
    }
}

/// What a call's line says after its name: a path, a command, an input, or a script's newest call.
private func headline(_ kind: ToolKind) -> String? {
    switch kind {
    case .read(let path, _), .edit(let path), .write(let path): path
    case .bash(let command): firstLine(command)
    case .other(let input): input.map(firstLine)
    case .codemode(_, let calls): calls.last.map { "\($0.name) \($0.args)" }
    }
}

private func firstLine(_ text: String) -> String {
    text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
}

/// The call a collapsed block shows: its status, name, and headline, then the newest lines of its output for the kinds
/// that have output to show.
private struct CurrentToolCall: View {
    let call: ToolDisplay
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    /// The output lines it shows, at most.
    private static let lines: CGFloat = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ToolStatusLabel(status: call.item.status)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(call.item.name).font(typography.data(.callout)).foregroundStyle(theme.text)
                if let headline = headline(call.item.kind) {
                    Text(headline)
                        .font(typography.data(.caption))
                        .foregroundStyle(theme.secondary)
                        .lineLimit(1)
                }
                if case .read(_, let lines?) = call.item.kind {
                    LineCount(lines: lines)
                }
            }
            if showsOutput, let preview = call.preview, !preview.isEmpty {
                // Its newest lines: the text at its full height, bottom-aligned in a frame of a few lines and clipped,
                // so the view never splits the text into lines on a redraw.
                Text(preview)
                    .font(typography.data(.caption))
                    .foregroundStyle(theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, maxHeight: outputHeight, alignment: .bottomLeading)
                    .clipped()
                    .padding(10)
                    .background(theme.base)
                    .overlay(Rectangle().stroke(theme.hairline, lineWidth: theme.borderWidth))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A read's output is the file, and an edit's or write's a confirmation: only their line is worth the room.
    private var showsOutput: Bool {
        switch call.item.kind {
        case .bash, .codemode, .other: true
        case .read, .edit, .write: false
        }
    }

    /// Room for `lines` lines of caption text.
    private var outputHeight: CGFloat {
        Self.lines * (theme.length("font.caption.size") * 1.25 + theme.lineSpacing)
    }
}

/// Consecutive one-line calls as one card of rows, without gaps: `read path (42 lines)`.
struct ToolLines: View {
    let calls: [ToolDisplay]
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(calls) { call in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    ToolStatusMark(status: call.item.status)
                    Text(call.item.name).font(typography.data(.callout)).foregroundStyle(theme.text)
                    if let headline = headline(call.item.kind) {
                        Text(headline)
                            .font(typography.data(.caption))
                            .foregroundStyle(theme.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    if case .read(_, let lines?) = call.item.kind {
                        LineCount(lines: lines)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .pitonCard(border: theme.hairline)
    }
}

private struct LineCount: View {
    let lines: Int
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography

    var body: some View {
        Text("(\(lines) \(lines == 1 ? "line" : "lines"))")
            .font(typography.data(.caption))
            .italic()
            .foregroundStyle(theme.dim)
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
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10))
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
                    .font(typography.data(.caption))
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

/// The calls a script made: each one's status, name, arguments, duration, and error.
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
                            .font(typography.data(.caption))
                            .foregroundStyle(theme.danger.fg)
                            .lineLimit(3)
                            .padding(.leading, theme.space.m)
                            .textSelection(.enabled)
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
                        PitonCode(expanded ? rows : Array(rows.prefix(Self.rows)), height: .whole)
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
                    .font(typography.data(.caption))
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

/// A one-line call's status: a spinner while it runs, else a mark in the status's color.
private struct ToolStatusMark: View {
    let status: ToolStatus
    @Environment(\.theme) private var theme

    var body: some View {
        switch status {
        case .running:
            PitonSpinner(.inline, label: "Running")
        case .pending, .done, .error, .rejected, .aborted:
            Image(systemName: status.symbol)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(status.color(theme))
                .frame(width: 12)
                .accessibilityLabel(status.label)
        }
    }
}

private struct NestedStatusMark: View {
    let status: NestedCall.Status
    @Environment(\.theme) private var theme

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
            .font(.system(size: 9, weight: .bold))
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

    /// A one-line call's mark.
    var symbol: String {
        switch self {
        case .pending: "circle"
        case .running: "circle.dotted"
        case .done: "checkmark"
        case .error: "xmark"
        case .rejected: "hand.raised"
        case .aborted: "stop"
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
