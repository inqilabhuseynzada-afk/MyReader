import SwiftUI
import UIKit
import PDFKit

/// Tracks a single stylus/finger touch and ignores palms. A second finger landing right after the
/// first makes this recognizer fail so the two-finger scroll/zoom gestures can take over.
final class PenRecognizer: UIGestureRecognizer {
    static let palmRadius: CGFloat = 40

    private(set) var startPoint = CGPoint.zero
    private(set) var currentPoint = CGPoint.zero
    private(set) var isTap = false
    private var tracked: UITouch?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches where touch.majorRadius <= Self.palmRadius {
            if tracked == nil {
                tracked = touch
                startPoint = touch.location(in: view)
                currentPoint = startPoint
            } else if state == .possible {
                state = .failed
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = tracked, touches.contains(touch) else { return }
        currentPoint = touch.location(in: view)
        switch state {
        case .possible:
            if hypot(currentPoint.x - startPoint.x, currentPoint.y - startPoint.y) > 4 { state = .began }
        case .began, .changed:
            state = .changed
        default: break
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = tracked, touches.contains(touch) else { return }
        currentPoint = touch.location(in: view)
        switch state {
        case .possible:
            isTap = true
            state = .ended
        case .began, .changed:
            state = .ended
        default: break
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = tracked, touches.contains(touch) else { return }
        state = (state == .possible) ? .failed : .cancelled
    }

    override func reset() {
        tracked = nil
        isTap = false
    }
}

/// Hosts the PDFView plus a transparent "ink" layer that is active while the highlighter or eraser is selected.
/// With a tool active, one touch draws; two fingers scroll and pinch.
final class PDFCanvas: UIView, UIGestureRecognizerDelegate {
    private weak var model: ReaderModel?
    let pdfView: PDFView
    private let nightView = UIView()
    private let inkView = UIView()
    private let pen = PenRecognizer()
    private let twoFingerPan = UIPanGestureRecognizer()
    private let pinch = UIPinchGestureRecognizer()

    private var displayLink: CADisplayLink?
    private var flingVelocity = CGPoint.zero
    private var pinchStartScale: CGFloat = 1

    init(model: ReaderModel) {
        self.model = model
        self.pdfView = model.pdfView
        super.init(frame: .zero)

        pdfView.frame = bounds
        pdfView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(pdfView)

        nightView.frame = bounds
        nightView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        nightView.backgroundColor = .white
        nightView.layer.compositingFilter = "differenceBlendMode"
        nightView.isUserInteractionEnabled = false
        nightView.isHidden = true
        addSubview(nightView)

        inkView.frame = bounds
        inkView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        inkView.backgroundColor = .clear
        inkView.isHidden = true
        addSubview(inkView)

        pen.addTarget(self, action: #selector(handlePen(_:)))
        pen.delegate = self
        inkView.addGestureRecognizer(pen)

        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 3
        twoFingerPan.addTarget(self, action: #selector(handlePan(_:)))
        twoFingerPan.delegate = self
        inkView.addGestureRecognizer(twoFingerPan)

        pinch.addTarget(self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        inkView.addGestureRecognizer(pinch)
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    private var lastWidth: CGFloat = 0
    private var lastFit: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        // Keep "fit to width" honest when the side panel opens or the iPad rotates.
        if abs(bounds.width - lastWidth) > 1 {
            lastWidth = bounds.width
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pdfView.document != nil else { return }
                let fit = self.pdfView.scaleFactorForSizeToFit
                let zoomedByUser = self.lastFit > 0 && abs(self.pdfView.scaleFactor - self.lastFit) / self.lastFit > 0.02
                guard fit > 0, !zoomedByUser else { return }
                self.pdfView.scaleFactor = fit
                self.lastFit = fit
            }
        }
    }

    func apply(tool: Tool, night: Bool) {
        inkView.isHidden = (tool == .hand)
        nightView.isHidden = !night
        pdfView.backgroundColor = night ? Theme.nightBackground : Theme.readerBackground
    }

    // MARK: Drawing

    @objc private func handlePen(_ g: PenRecognizer) {
        guard let model else { return }
        switch g.state {
        case .began:
            model.strokeBegan(at: g.startPoint)
            model.strokeMoved(to: g.currentPoint)
        case .changed:
            model.strokeMoved(to: g.currentPoint)
        case .ended:
            if g.isTap { model.tapped(at: g.currentPoint) } else { model.strokeEnded(at: g.currentPoint) }
        case .cancelled:
            model.strokeCancelled()
        default: break
        }
    }

    // MARK: Two-finger scroll + pinch

    private var scrollView: UIScrollView? {
        func find(in view: UIView) -> UIScrollView? {
            for sub in view.subviews {
                if let sv = sub as? UIScrollView { return sv }
                if let nested = find(in: sub) { return nested }
            }
            return nil
        }
        return find(in: pdfView)
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        guard let sv = scrollView else { return }
        switch g.state {
        case .began:
            stopFling()
        case .changed:
            let t = g.translation(in: self)
            g.setTranslation(.zero, in: self)
            scroll(sv, by: CGPoint(x: -t.x, y: -t.y))
        case .ended:
            flingVelocity = g.velocity(in: self)
            startFling()
        default: break
        }
    }

    private func scroll(_ sv: UIScrollView, by delta: CGPoint) {
        let inset = sv.adjustedContentInset
        let minX = -inset.left
        let maxX = max(minX, sv.contentSize.width - sv.bounds.width + inset.right)
        let minY = -inset.top
        let maxY = max(minY, sv.contentSize.height - sv.bounds.height + inset.bottom)
        sv.contentOffset = CGPoint(
            x: min(max(sv.contentOffset.x + delta.x, minX), maxX),
            y: min(max(sv.contentOffset.y + delta.y, minY), maxY))
    }

    private func startFling() {
        stopFling()
        guard hypot(flingVelocity.x, flingVelocity.y) > 60 else { return }
        let link = CADisplayLink(target: self, selector: #selector(stepFling(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopFling() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func stepFling(_ link: CADisplayLink) {
        guard let sv = scrollView else { stopFling(); return }
        let dt = link.targetTimestamp - link.timestamp
        scroll(sv, by: CGPoint(x: -flingVelocity.x * dt, y: -flingVelocity.y * dt))
        let decay = pow(0.998, dt * 1000)
        flingVelocity = CGPoint(x: flingVelocity.x * decay, y: flingVelocity.y * decay)
        if hypot(flingVelocity.x, flingVelocity.y) < 20 { stopFling() }
    }

    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            pinchStartScale = pdfView.scaleFactor
        case .changed:
            let target = pinchStartScale * g.scale
            pdfView.scaleFactor = min(max(target, pdfView.minScaleFactor), pdfView.maxScaleFactor)
        default: break
        }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (g === twoFingerPan && other === pinch) || (g === pinch && other === twoFingerPan)
    }
}

struct PDFCanvasView: UIViewRepresentable {
    let model: ReaderModel
    let tool: Tool
    let night: Bool

    func makeUIView(context: Context) -> PDFCanvas { PDFCanvas(model: model) }

    func updateUIView(_ canvas: PDFCanvas, context: Context) {
        canvas.apply(tool: tool, night: night)
    }
}

struct PDFThumbnailStrip: UIViewRepresentable {
    let pdfView: PDFView

    func makeUIView(context: Context) -> PDFThumbnailView {
        let view = PDFThumbnailView()
        view.pdfView = pdfView
        view.thumbnailSize = CGSize(width: 110, height: 150)
        view.layoutMode = .vertical
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: PDFThumbnailView, context: Context) {}
}
