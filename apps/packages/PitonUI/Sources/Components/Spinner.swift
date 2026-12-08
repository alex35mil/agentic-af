import QuartzCore
import SwiftUI

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

/// Work in progress: four accent bars rising and falling out of step, like a level meter, glowing as much as the
/// palette says. `.standalone` stands alone in an empty area (a loading screen); `.header` sits beside a header's title;
/// `.inline` in a row, beside a label.
///
/// Core Animation runs the bars (layer animations in a small platform view), so no SwiftUI view, this one's included,
/// updates or lays out per frame: the conversation around a running tool stays still (`piton-bench`'s `working` phase).
/// With Reduce Motion the bars stand still at uneven heights.
struct PitonSpinner: View {
    enum Size {
        case standalone, header, inline
    }

    let size: Size
    let label: String
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ size: Size, label: String = "Working") {
        self.size = size
        self.label = label
    }

    var body: some View {
        let side = side
        Bars(color: theme.accent.fg, glow: theme.glow, animated: !reduceMotion)
            .frame(width: side, height: side)
            .accessibilityElement()
            .accessibilityLabel(label)
    }

    /// The square's side: a type size from the theme, so it follows the theme's text.
    private var side: CGFloat {
        switch size {
        case .standalone: theme.space.xl
        case .header: theme.length(TextSize.footnote.token)
        case .inline: theme.length(TextSize.label.token)
        }
    }
}

// MARK: Drawing

/// Where each bar sits and how it moves, as fractions of the square's side and of one cycle.
private enum Meter {
    /// One cycle: low, high, low.
    static let cycle: CFTimeInterval = 1.05
    static let width: CGFloat = 0.15
    static let height: CGFloat = 0.75
    static let lowest: CGFloat = 0.28
    /// Each bar's left edge.
    static let lefts: [CGFloat] = [0.10, 0.35, 0.59, 0.83]
    /// How far into the cycle each bar starts, so they run out of step.
    static let starts: [Double] = [0.11, 0.47, 0.21, 0.65]
    /// Each bar's height when it stands still (Reduce Motion).
    static let still: [CGFloat] = [0.5, 0.9, 0.65, 0.35]
}

/// The bars' layers in the platform view's layer. They're laid out in its bounds, colored, and glow through its shadow,
/// and their animations run while it's in a window: AppKit and UIKit drop layer animations when a view leaves its
/// window.
@MainActor
private final class BarsLayers {
    private let bars: [CALayer] = Meter.lefts.map { _ in CALayer() }
    private weak var host: CALayer?
    private var animated = true

    func install(in layer: CALayer) {
        host = layer
        layer.shadowOffset = .zero
        for bar in bars { layer.addSublayer(bar) }
    }

    func update(color: CGColor, glow: Double, animated: Bool, inWindow: Bool) {
        let restart = self.animated != animated
        self.animated = animated
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for bar in bars { bar.backgroundColor = color }
        host?.shadowColor = color
        host?.shadowOpacity = Float(glow)
        CATransaction.commit()
        if restart { run(inWindow: inWindow) }
    }

    func layout(in bounds: CGRect) {
        let side = min(bounds.width, bounds.height)
        host?.shadowRadius = side / 9
        let width = side * Meter.width
        let height = side * Meter.height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, bar) in bars.enumerated() {
            bar.bounds = CGRect(x: 0, y: 0, width: width, height: height)
            bar.position = CGPoint(x: bounds.minX + side * Meter.lefts[index] + width / 2, y: bounds.midY)
            bar.cornerRadius = width / 2
        }
        CATransaction.commit()
    }

    /// Starts the bars when the view is in a window and animated, stops them otherwise; when stopped, they stand at
    /// their still heights.
    func run(inWindow: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, bar) in bars.enumerated() {
            bar.removeAnimation(forKey: "meter")
            bar.transform = CATransform3DMakeScale(1, animated ? Meter.lowest : Meter.still[index], 1)
            guard animated, inWindow else { continue }
            let meter = CABasicAnimation(keyPath: "transform.scale.y")
            meter.fromValue = Meter.lowest
            meter.toValue = 1
            meter.duration = Meter.cycle / 2
            meter.autoreverses = true
            meter.repeatCount = .infinity
            meter.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            meter.timeOffset = Meter.starts[index] * Meter.cycle
            meter.isRemovedOnCompletion = false
            bar.add(meter, forKey: "meter")
        }
        CATransaction.commit()
    }
}

#if os(macOS)
    private struct Bars: NSViewRepresentable {
        let color: Color
        let glow: Double
        let animated: Bool

        func makeNSView(context: Context) -> BarsView { BarsView() }

        // The environment carries the window's appearance, so a light/dark switch updates the view and recolors it.
        func updateNSView(_ view: BarsView, context: Context) {
            view.update(color: color.resolve(in: context.environment).cgColor, glow: glow, animated: animated)
        }

        final class BarsView: NSView {
            private let layers = BarsLayers()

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
            override var isFlipped: Bool { true }

            func update(color: CGColor, glow: Double, animated: Bool) {
                layers.update(color: color, glow: glow, animated: animated, inWindow: window != nil)
            }

            override func layout() {
                super.layout()
                layers.layout(in: bounds)
            }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                layers.run(inWindow: window != nil)
            }

            // Clicks go to what's under it: a spinner is never the target.
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }
    }
#else
    private struct Bars: UIViewRepresentable {
        let color: Color
        let glow: Double
        let animated: Bool

        func makeUIView(context: Context) -> BarsView { BarsView() }

        // The environment carries the appearance, so a light/dark switch updates the view and recolors it.
        func updateUIView(_ view: BarsView, context: Context) {
            view.update(color: color.resolve(in: context.environment).cgColor, glow: glow, animated: animated)
        }

        final class BarsView: UIView {
            private let layers = BarsLayers()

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

            func update(color: CGColor, glow: Double, animated: Bool) {
                layers.update(color: color, glow: glow, animated: animated, inWindow: window != nil)
            }

            override func layoutSubviews() {
                super.layoutSubviews()
                layers.layout(in: bounds)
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
