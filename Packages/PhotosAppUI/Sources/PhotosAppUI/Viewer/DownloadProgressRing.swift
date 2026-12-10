import UIKit

/// A small ring that fills as the original downloads, shown in the page's corner.
final class DownloadProgressRing: UIView {
    private let track = CAShapeLayer()
    private let fill = CAShapeLayer()
    private let lineWidth: CGFloat = 2.5

    /// 0...1.
    var progress: Double = 0 {
        didSet {
            fill.strokeEnd = CGFloat(min(max(progress, 0), 1))
            accessibilityValue = progress.formatted(.percent.precision(.fractionLength(0)))
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        for shape in [track, fill] {
            shape.fillColor = UIColor.clear.cgColor
            shape.lineWidth = lineWidth
            layer.addSublayer(shape)
        }
        track.strokeColor = UIColor.white.withAlphaComponent(0.3).cgColor
        fill.strokeColor = UIColor.white.cgColor
        fill.lineCap = .round
        fill.strokeEnd = 0
        layer.shadowOpacity = 0.3
        layer.shadowRadius = 3
        layer.shadowOffset = .zero
        isAccessibilityElement = true
        accessibilityLabel = String(localized: "Downloading original")
        accessibilityTraits = .updatesFrequently
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let radius = (min(bounds.width, bounds.height) - lineWidth) / 2
        let circle = UIBezierPath(
            arcCenter: CGPoint(x: bounds.midX, y: bounds.midY), radius: radius,
            startAngle: -.pi / 2, endAngle: .pi * 1.5, clockwise: true
        ).cgPath
        for shape in [track, fill] {
            shape.frame = bounds
            shape.path = circle
        }
    }
}
