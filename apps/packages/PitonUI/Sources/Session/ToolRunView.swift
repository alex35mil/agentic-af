import PitonKit
import SwiftUI

/// A run of consecutive tool calls as one block (`ToolRun`). Its header shows how many calls it has and how many failed.
/// Collapsed, as it starts, it shows only the call it's on (`ToolRun.current`) and builds no views for the others.
/// Expanded, it lists every call as its own expandable card, in a container that scrolls once it's taller than most of
/// the conversation. Its expanded state is the view's own, so it stays while calls join the block (which keeps its id).
struct ToolRunView: View {
    let run: ToolRun
    let store: Store
    let session: SessionKey
    let images: ImageLibrary
    @State private var expanded = false
    @Environment(\.theme) private var theme
    @Environment(\.conversationHeight) private var conversationHeight

    var body: some View {
        let color = run.current.item.status.color(theme)
        VStack(alignment: .leading, spacing: theme.space.s) {
            header
            if expanded {
                FittedScroll(min: 0, max: conversationHeight.map { $0 * 0.6 } ?? .infinity) {
                    VStack(alignment: .leading, spacing: theme.space.s) {
                        ForEach(run.calls) { call in
                            ToolView(call: call, store: store, session: session, images: images)
                        }
                    }
                }
            } else {
                Button {
                    expanded = true
                } label: {
                    // In its own compositing group: without it, the header's thinking indicator redrew the output's
                    // clipped text on every frame (`piton-bench`'s `thinking` phase: 240 → 395 M instructions/s; 252
                    // with it). The indicator alone in the header costs nothing more than in an agent message's.
                    CurrentCall(call: run.current).contentShape(Rectangle()).compositingGroup()
                }
                .buttonStyle(.plain)
            }
        }
        .pitonCard(border: color.opacity(0.4), marker: color)
    }

    private var header: some View {
        Button {
            expanded.toggle()
        } label: {
            HStack(spacing: 8) {
                SectionLabel("Tool calls")
                PitonBadge("\(run.calls.count)")
                    .accessibilityLabel("\(run.calls.count) tool calls")
                if run.failed > 0 {
                    PitonBadge("\(run.failed)", role: .danger)
                        .accessibilityLabel("\(run.failed) failed")
                }
                switch run.activity {
                case .thinking:
                    ThinkingIndicator()
                case .responding:
                    PitonSpinner(.inline, label: "Responding")
                case .finished:
                    EmptyView()
                }
                Spacer(minLength: 0)
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10))
                    .foregroundStyle(theme.dim)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The call a collapsed block shows: its status, name, and most telling argument, then the newest lines of its output.
private struct CurrentCall: View {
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
                if let summary = call.summary {
                    Text(summary)
                        .font(typography.data(.caption))
                        .foregroundStyle(theme.secondary)
                        .lineLimit(1)
                }
            }
            if let preview = call.preview, !preview.isEmpty {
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

    /// Room for `lines` lines of caption text.
    private var outputHeight: CGFloat {
        Self.lines * (theme.length("font.caption.size") * 1.25 + theme.lineSpacing)
    }
}

extension EnvironmentValues {
    /// The conversation's visible height, from its scroll view; nil until it's known. An expanded tool block takes
    /// at most part of it.
    @Entry var conversationHeight: CGFloat?
}
