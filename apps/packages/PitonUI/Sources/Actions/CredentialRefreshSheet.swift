import PitonKit
import SwiftUI

/// Refresh Credentials: choose the secrets the live sessions' fnox proxies use (or all), confirm when some of their
/// sessions are busy, then watch the host restart them once they're all idle. The host decides and keeps the wait
/// (`daemon.state`'s `credential_refresh`), so another device sees it too and can cancel it. Restarts keep the
/// conversation.
struct CredentialRefreshSheet: View {
    @Environment(\.theme) private var theme
    @Environment(\.typography) private var typography
    let store: Store
    let done: () -> Void
    @State private var listing: CredentialListing?
    @State private var failed: String?
    @State private var chosen: Set<String> = []
    @State private var all = true
    /// The busy sessions to confirm waiting for.
    @State private var busy: [CredentialSession]?
    @State private var sending = false
    /// How a refresh that didn't wait ended.
    @State private var finished: CredentialOutcome?

    var body: some View {
        NavigationStack {
            PitonForm { content }
                .navigationTitle("Refresh credentials")
                .toolbar { toolbar }
                .task { await load() }
        }
        #if os(macOS)
            .frame(minWidth: 440, idealWidth: 500, minHeight: 300, idealHeight: 420)
        #endif
        .alert(
            "Wait for busy sessions?",
            isPresented: Binding(get: { busy != nil }, set: { if !$0 { busy = nil } }),
            presenting: busy
        ) { _ in
            Button("Restart When Idle") { Task { await refresh(wait: true) } }
            Button("Cancel", role: .cancel) {}
        } message: { sessions in
            Text(
                "\(names(sessions)) \(sessions.count == 1 ? "is" : "are") in a turn or waiting for an answer. Every "
                    + "session restarts once all of them are idle; nothing restarts before. You can cancel while it waits."
            )
        }
    }

    /// What the host's refresh is now, as this sheet shows it.
    private var refresh: CredentialRefresh { store.daemon?.credentialRefresh ?? .none }

    @ViewBuilder private var content: some View {
        if let finished {
            outcome(finished)
        } else {
            switch refresh {
            case .waiting(_, let sessions):
                waiting(sessions)
            case .restarting:
                Section {
                    Label {
                        Text("Restarting…")
                    } icon: {
                        PitonSpinner(.inline, label: "Restarting")
                    }
                }
            case .none, .ended, .canceled:
                choose
            }
        }
        if let failed {
            Text(failed).foregroundStyle(theme.danger.fg).font(.caption)
        }
    }

    @ViewBuilder private var choose: some View {
        switch listing {
        case nil:
            if failed == nil { PitonSpinner(.header, label: "Loading") }
        case .fnoxOff?:
            Section {
                Text("No session runs behind fnox's credential proxy, so there's nothing to refresh.")
            }
        case .ready(let secrets, let sessions)?:
            Section {
                Toggle("All secrets", isOn: $all)
                ForEach(secrets) { secret in
                    Toggle(isOn: chosenBinding(secret.secret)) {
                        VStack(alignment: .leading) {
                            Text(secret.secret).font(typography.data())
                            Text(used(secret, sessions)).font(.caption).foregroundStyle(theme.dim)
                        }
                    }
                    .disabled(all)
                }
            } footer: {
                Text(
                    "Clears them from fnox's cache, then restarts the sessions that use them so they read the new "
                        + "values. Conversations are kept.")
            }
        }
    }

    @ViewBuilder private func waiting(_ sessions: [CredentialSession]) -> some View {
        Section {
            Label {
                Text("Waiting for these sessions to be idle")
            } icon: {
                PitonSpinner(.inline, label: "Waiting")
            }
            ForEach(sessions) { session in
                HStack {
                    Text(session.title ?? "Session \(session.session)")
                    Spacer()
                    Text(describe(session.status)).font(.caption).foregroundStyle(theme.dim)
                }
            }
        } footer: {
            Text("They restart together once every one is idle. Cancel to leave them as they are.")
        }
    }

    @ViewBuilder private func outcome(_ outcome: CredentialOutcome) -> some View {
        Section {
            Label(
                outcome.restarted.count == 1 ? "1 session restarted" : "\(outcome.restarted.count) sessions restarted",
                systemImage: "checkmark.circle")
            ForEach(outcome.failed, id: \.session) { failed in
                Label("Session \(failed.session): \(failed.message)", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(theme.danger.fg)
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        switch (finished, refresh) {
        case (.some, _):
            ToolbarItem(placement: .confirmationAction) { Button("Done") { done() } }
        case (nil, .waiting):
            ToolbarItem(placement: .cancellationAction) { Button("Hide") { done() } }
            ToolbarItem(placement: .destructiveAction) {
                Button("Cancel Refresh", role: .destructive) {
                    Task { if !(await store.cancelCredentialRefresh()) { failed = store.lastError } }
                }
            }
        case (nil, .restarting):
            ToolbarItem(placement: .cancellationAction) { Button("Hide") { done() } }
        case (nil, .none), (nil, .ended), (nil, .canceled):
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { done() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Refresh") { Task { await refresh(wait: false) } }
                    .disabled(!canRefresh || sending)
            }
        }
    }

    private var canRefresh: Bool {
        switch listing {
        case .ready?: all || !chosen.isEmpty
        case .fnoxOff?, nil: false
        }
    }

    private var secrets: CredentialSecrets { all ? .all : .named(chosen.sorted()) }

    private func chosenBinding(_ secret: String) -> Binding<Bool> {
        Binding(
            get: { all || chosen.contains(secret) },
            set: { on in
                if on { chosen.insert(secret) } else { chosen.remove(secret) }
            })
    }

    private func used(_ secret: CredentialInUse, _ sessions: [CredentialSession]) -> String {
        let titles = secret.sessions.compactMap { key in sessions.first { $0.session == key }?.title }
        let count = secret.sessions.count == 1 ? "1 session" : "\(secret.sessions.count) sessions"
        return titles.isEmpty ? "Used by \(count)" : "Used by \(count): \(titles.joined(separator: ", "))"
    }

    private func names(_ sessions: [CredentialSession]) -> String {
        sessions.map { $0.title.map { "“\($0)”" } ?? "Session \($0.session)" }.joined(separator: ", ")
    }

    private func describe(_ status: SessionStatus) -> String {
        switch status {
        case .idle: "idle"
        case .working: "working"
        case .needsInput: "waiting for an answer"
        case .stopping: "stopping"
        }
    }

    private func load() async {
        do {
            listing = try await store.credentials()
            failed = nil
        } catch {
            failed = String(describing: error)
        }
    }

    private func refresh(wait: Bool) async {
        sending = true
        defer { sending = false }
        do {
            switch try await store.refreshCredentials(secrets, wait: wait) {
            case .busy(let sessions): busy = sessions
            // The host's state shows the wait from here.
            case .waiting: failed = nil
            case .done(let outcome): finished = outcome
            }
        } catch {
            failed = String(describing: error)
        }
    }
}
