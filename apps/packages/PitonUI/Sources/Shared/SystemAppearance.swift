import Observation
import PitonKit

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// The system's light or dark appearance, read from the system rather than from a view's `colorScheme`: the theme
/// forces its windows to the palette's appearance, so a window's own scheme reports that choice back, not the system's.
/// Follows the system as it changes.
///
/// On iOS it also forces the app's windows (`force`). SwiftUI's `preferredColorScheme` there overrides the window
/// scene's traits too, so the scene would report the forced appearance instead of the system's; a window's own
/// `overrideUserInterfaceStyle` stays below its scene.
@MainActor
@Observable
final class SystemAppearance {
    static let shared = SystemAppearance()

    private(set) var appearance: PitonKit.Appearance

    #if os(macOS)
        @ObservationIgnored private var observer: NSObjectProtocol?

        private init() {
            appearance = Self.read()
            // Posted when the system appearance changes, Auto's switches included.
            observer = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.appearance = Self.read() }
            }
        }

        /// The global `AppleInterfaceStyle` default: `Dark` while the system is dark, absent while it's light.
        private static func read() -> PitonKit.Appearance {
            UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" ? .dark : .light
        }
    #else
        /// Scenes already followed: their own traits are the system's (a window's override doesn't reach its scene).
        @ObservationIgnored private var followed: Set<ObjectIdentifier> = []
        @ObservationIgnored private var observer: NSObjectProtocol?
        /// The appearance the app's windows are forced to, also applied to windows that appear later.
        @ObservationIgnored private var forced: PitonKit.Appearance?

        /// Forces every window of the app (sheets present inside them) to `appearance`, leaving the scenes' traits to
        /// the system.
        func force(_ appearance: PitonKit.Appearance) {
            forced = appearance
            applyForced()
        }

        private func applyForced() {
            guard let forced else { return }
            let style: UIUserInterfaceStyle =
                switch forced {
                case .light: .light
                case .dark: .dark
                }
            for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                for window in scene.windows where window.overrideUserInterfaceStyle != style {
                    window.overrideUserInterfaceStyle = style
                }
            }
        }

        private init() {
            appearance = .dark
            follow()
            // Scenes connect after launch, and more open on the iPad.
            observer = NotificationCenter.default.addObserver(
                forName: UIScene.didActivateNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.follow()
                    self?.applyForced()
                }
            }
        }

        private func follow() {
            for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                guard followed.insert(ObjectIdentifier(scene)).inserted else { continue }
                scene.registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
                    [weak self] (scene: UIWindowScene, _: UITraitCollection) in
                    self?.appearance = Self.appearance(of: scene)
                }
                appearance = Self.appearance(of: scene)
            }
        }

        private static func appearance(of scene: UIWindowScene) -> PitonKit.Appearance {
            switch scene.traitCollection.userInterfaceStyle {
            case .light: .light
            case .dark, .unspecified: .dark
            @unknown default: .dark
            }
        }
    #endif
}
