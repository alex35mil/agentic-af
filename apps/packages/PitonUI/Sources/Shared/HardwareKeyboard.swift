#if os(iOS)
    import GameController
    import Observation

    /// Whether a hardware keyboard is connected (an iPad's, or one paired with an iPhone): what decides whether a view
    /// takes the keys itself or leaves the on-screen keyboard as it is. Follows keyboards as they connect and disconnect,
    /// so the views reading it update.
    @MainActor
    @Observable
    final class HardwareKeyboard {
        static let shared = HardwareKeyboard()

        enum State {
            case connected
            case absent
        }

        private(set) var state: State

        @ObservationIgnored private var observers: [NSObjectProtocol] = []

        private init() {
            state = Self.read()
            observers = [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect].map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.state = Self.read() }
                }
            }
        }

        private static func read() -> State {
            GCKeyboard.coalesced == nil ? .absent : .connected
        }
    }
#endif
