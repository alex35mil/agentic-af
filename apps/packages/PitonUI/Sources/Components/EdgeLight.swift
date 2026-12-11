import QuartzCore
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// Work going on along an edge: a thin light sweeping across it, in a role's color (the accent by default). Laid over
/// a block's bottom while it works (`.overlay(alignment: .bottom) { PitonEdgeLight() }`), or the window's top while
/// the connection is being opened (`LinkNoticeView`), `height` thick (the theme's border width by default).
///
/// Core Animation runs the sweep (a gradient layer's position in a small platform view), as `PitonSpinner`'s bars, so
/// no SwiftUI view updates or lays out per frame. With Reduce Motion the light stands still in the middle.
struct PitonEdgeLight: View {
    var role: Role = .accent
    var height: CGFloat?
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Sweep(color: role.colors(theme).fg, animated: !reduceMotion)
            .frame(height: height ?? theme.borderWidth)
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)
    }
}

/// How the light moves: a band this wide, crossing in one cycle.
private enum Band {
    /// The band's width, as a fraction of the edge.
    static let width: CGFloat = 0.4
    static let cycle: CFTimeInterval = 1.6
}

@MainActor
private final class SweepLayers {
    private let band = CAGradientLayer()
    private var animated = true
    private var width: CGFloat = 0

    func install(in layer: CALayer) {
        layer.masksToBounds = true
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        layer.addSublayer(band)
    }

    func update(color: CGColor, animated: Bool, inWindow: Bool) {
        let restart = self.animated != animated
        self.animated = animated
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        band.colors = [color.copy(alpha: 0)!, color, color.copy(alpha: 0)!]
        CATransaction.commit()
        if restart { run(inWindow: inWindow) }
    }

    func layout(in bounds: CGRect, inWindow: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        band.bounds = CGRect(x: 0, y: 0, width: bounds.width * Band.width, height: bounds.height)
        band.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
        if bounds.width != width {
            width = bounds.width
            run(inWindow: inWindow)
        }
    }

    /// Sweeps while in a window and animated; otherwise the band rests in the middle.
    func run(inWindow: Bool) {
        band.removeAnimation(forKey: "sweep")
        guard animated, inWindow, width > 0 else { return }
        let half = width * Band.width / 2
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -half
        sweep.toValue = width + half
        sweep.duration = Band.cycle
        sweep.repeatCount = .infinity
        sweep.isRemovedOnCompletion = false
        band.add(sweep, forKey: "sweep")
    }
}

#if os(macOS)
    private struct Sweep: NSViewRepresentable {
        let color: Color
        let animated: Bool

        func makeNSView(context: Context) -> SweepView { SweepView() }

        func updateNSView(_ view: SweepView, context: Context) {
            view.update(color: color.resolve(in: context.environment).cgColor, animated: animated)
        }

        final class SweepView: NSView {
            private let layers = SweepLayers()

            override init(frame: NSRect) {
                super.init(frame: frame)
                wantsLayer = true
                layers.install(in: layer!)
            }

            @available(*, unavailable)
            required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

            override var intrinsicContentSize: NSSize {
                NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
            }

            func update(color: CGColor, animated: Bool) {
                layers.update(color: color, animated: animated, inWindow: window != nil)
            }

            override func layout() {
                super.layout()
                layers.layout(in: bounds, inWindow: window != nil)
            }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                layers.run(inWindow: window != nil)
            }

            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }
    }
#else
    private struct Sweep: UIViewRepresentable {
        let color: Color
        let animated: Bool

        func makeUIView(context: Context) -> SweepView { SweepView() }

        func updateUIView(_ view: SweepView, context: Context) {
            view.update(color: color.resolve(in: context.environment).cgColor, animated: animated)
        }

        final class SweepView: UIView {
            private let layers = SweepLayers()

            override init(frame: CGRect) {
                super.init(frame: frame)
                isUserInteractionEnabled = false
                backgroundColor = .clear
                layers.install(in: layer)
                // The system drops layer animations when the app goes to the background; this brings them back.
                NotificationCenter.default.addObserver(
                    self, selector: #selector(foreground), name: UIApplication.willEnterForegroundNotification,
                    object: nil)
            }

            @available(*, unavailable)
            required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

            override var intrinsicContentSize: CGSize {
                CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
            }

            func update(color: CGColor, animated: Bool) {
                layers.update(color: color, animated: animated, inWindow: window != nil)
            }

            override func layoutSubviews() {
                super.layoutSubviews()
                layers.layout(in: bounds, inWindow: window != nil)
            }

            override func didMoveToWindow() {
                super.didMoveToWindow()
                layers.run(inWindow: window != nil)
            }

            @objc private func foreground() {
                layers.run(inWindow: window != nil)
            }
        }
    }
#endif
