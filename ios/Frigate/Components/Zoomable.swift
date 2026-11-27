import SwiftUI

/// Pinch to zoom (1x–6x) on the spot between the fingers, drag to pan while zoomed, double-tap
/// to zoom in on the tapped spot or reset. On iOS 18 and later the picture follows the fingers
/// while pinching, as in Photos: moving both fingers pans while zooming, and lifting one lets
/// the other pan on.
/// The content stays clipped to its frame, so overlays outside it are not affected.
///
/// With `contentAspect` (a video shown fitted in the frame, with black bars) the zoom knows where
/// the picture is: panning stops at the picture's edges, not at the bars, and once the picture is
/// zoomed past the bars it fills the frame. Double-tap then fills the frame in one step.
/// With `fill` as well (a panoramic camera in a taller box) it starts filled, and double-tap
/// switches between filled and the whole picture; `fill` follows what the viewer chose.
struct Zoomable: ViewModifier {
    var maxScale: CGFloat = 6
    var contentAspect: CGFloat? = nil
    var fill: Binding<Bool>? = nil
    /// The part of the picture on screen (0...1 of its width and height), as it changes.
    var onViewport: ((CGRect) -> Void)? = nil
    /// The viewer zoomed in beyond where the picture started (filled, or the whole picture).
    var onZoomIn: (() -> Void)? = nil

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    /// While two fingers pinch, the one-finger drag leaves the offset alone.
    @State private var pinching = false
    /// Where the current drag started from, so a drag that goes on after a pinch does not jump.
    @State private var dragBase: CGSize?
    /// The drag's previous translation: a sudden leap means the tracked finger changed (one of
    /// two fingers lifted), and the drag starts again from where the picture is.
    @State private var lastTranslation: CGSize?
    /// The pinch's centroid (from the frame's centre), scale, offset and the recognizer's factor
    /// when it was last anchored: again whenever two fingers are back down.
    @State private var pinchStart: (location: CGPoint, scale: CGFloat, offset: CGSize, factor: CGFloat)?
    /// Where the finger left down after a pinch was, and the offset then: it pans on from there.
    @State private var fingerStart: (location: CGPoint, offset: CGSize)?

    func body(content: Content) -> some View {
        GeometryReader { geo in
            content
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
                .contentShape(Rectangle())
                .pinch(magnify: magnify(in: geo.size)) { state, factor, location, touches in
                    pinch(state, factor: factor, location: location, touches: touches, size: geo.size)
                }
                .simultaneousGesture(scale > 1 ? pan(in: geo.size) : nil)
                // A trackpad's two-finger swipe pans while zoomed, as in other apps on the Mac.
                .scrollPan(enabled: scale > 1) { delta in
                    offset = clamp(CGSize(width: offset.width + delta.width, height: offset.height + delta.height), size: geo.size)
                    lastOffset = offset
                }
                .onAppear { applyFill(geo.size) }
                .onChange(of: geo.size) { _, size in applyFill(size, keepZoom: true) }
                .onChange(of: contentAspect) { _, _ in applyFill(geo.size, keepZoom: true) }
                .onChange(of: fill?.wrappedValue) { _, _ in applyFill(geo.size, keepZoom: true) }
                .onChange(of: scale) { _, s in
                    report(geo.size)
                    let start = fill?.wrappedValue == true ? fillScale(geo.size) : 1
                    if s > start * 1.05 { onZoomIn?() }
                }
                .onChange(of: offset) { _, _ in report(geo.size) }
                .onTapGesture(count: 2) { location in
                    let filled = fillScale(geo.size)
                    withAnimation(.easeOut(duration: 0.2)) {
                        if let fill {
                            // Filled <-> the whole picture.
                            if abs(scale - filled) < 0.05 { reset(); fill.wrappedValue = false }
                            else { setScale(filled, size: geo.size); fill.wrappedValue = true }
                        } else if scale > 1 { reset() } else if filled > 1.2 {
                            // A letterboxed picture: fill the frame.
                            setScale(filled, size: geo.size)
                        } else {
                            let anchor = CGPoint(x: location.x - geo.size.width / 2, y: location.y - geo.size.height / 2)
                            let target = zoomed(around: anchor, to: 2.5)
                            scale = 2.5
                            lastScale = 2.5
                            offset = clamp(target, size: geo.size)
                            lastOffset = offset
                        }
                    }
                }
        }
    }

    private func magnify(in size: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { v in
                scale = min(max(lastScale * v.magnification, 1), upperScale(size))
                // The spot between the fingers stays under them.
                let anchor = CGPoint(x: (v.startAnchor.x - 0.5) * size.width, y: (v.startAnchor.y - 0.5) * size.height)
                offset = clamp(zoomed(around: anchor, to: scale), size: size)
            }
            .onEnded { _ in
                lastScale = scale
                if scale <= 1.02 { withAnimation(.easeOut(duration: 0.15)) { reset() } }
                offset = clamp(offset, size: size)
                lastOffset = offset
                followFill(size)
            }
    }

    private func pan(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { v in
                defer { lastTranslation = v.translation }
                guard !pinching else { dragBase = nil; return }
                if let last = lastTranslation,
                   hypot(v.translation.width - last.width, v.translation.height - last.height) > 40 {
                    dragBase = nil
                }
                let base = dragBase ?? CGSize(width: offset.width - v.translation.width, height: offset.height - v.translation.height)
                dragBase = base
                offset = clamp(CGSize(width: base.width + v.translation.width,
                                      height: base.height + v.translation.height), size: size)
            }
            .onEnded { _ in
                dragBase = nil
                lastTranslation = nil
                if !pinching { lastOffset = offset }
            }
    }

    /// A UIKit pinch (iOS 18+): zooms around the fingers and follows them as they move.
    /// When one finger lifts, the other one pans on, as in Photos: it is anchored where it is
    /// (the centroid leaps to it, and following that leap would throw the picture aside). A
    /// second finger coming back anchors the pinch anew.
    private func pinch(_ state: UIGestureRecognizer.State, factor: CGFloat, location: CGPoint, touches: Int, size: CGSize) {
        let point = CGPoint(x: location.x - size.width / 2, y: location.y - size.height / 2)
        switch state {
        case .began:
            pinching = true
            pinchStart = (point, scale, offset, factor)
            fingerStart = nil
        case .changed:
            if touches == 1 {
                pinchStart = nil
                guard scale > 1 else { fingerStart = nil; return }
                guard let start = fingerStart else { fingerStart = (point, offset); return }
                offset = clamp(CGSize(width: start.offset.width + point.x - start.location.x,
                                      height: start.offset.height + point.y - start.location.y), size: size)
                return
            }
            fingerStart = nil
            guard touches >= 2 else { pinchStart = nil; return }
            guard let start = pinchStart else { pinchStart = (point, scale, offset, factor); return }
            scale = min(max(start.scale * factor / max(start.factor, 0.01), 1), upperScale(size))
            // The content that was under the fingers at the start stays under them.
            let content = CGPoint(x: (start.location.x - start.offset.width) / start.scale,
                                  y: (start.location.y - start.offset.height) / start.scale)
            offset = clamp(CGSize(width: point.x - content.x * scale, height: point.y - content.y * scale), size: size)
        default:
            pinching = false
            pinchStart = nil
            fingerStart = nil
            lastScale = scale
            if scale <= 1.02 { withAnimation(.easeOut(duration: 0.15)) { reset() } }
            offset = clamp(offset, size: size)
            lastOffset = offset
            followFill(size)
        }
    }

    /// The offset that keeps the content under `anchor` (from the frame's centre) in place when
    /// the scale goes from `lastScale` to `newScale`.
    private func zoomed(around anchor: CGPoint, to newScale: CGFloat) -> CGSize {
        let factor = newScale / lastScale
        return CGSize(width: anchor.x - (anchor.x - lastOffset.width) * factor,
                      height: anchor.y - (anchor.y - lastOffset.height) * factor)
    }

    /// The picture's size at scale 1: fitted in the frame, or the frame itself.
    private func pictureSize(_ size: CGSize) -> CGSize {
        guard let a = contentAspect, a > 0, size.width > 0, size.height > 0 else { return size }
        return size.width / size.height > a ? CGSize(width: size.height * a, height: size.height)
                                            : CGSize(width: size.width, height: size.width / a)
    }

    /// The scale at which the picture covers the frame.
    private func fillScale(_ size: CGSize) -> CGFloat {
        let p = pictureSize(size)
        guard p.width > 0, p.height > 0 else { return 1 }
        return max(size.width / p.width, size.height / p.height)
    }

    /// As far as `maxScale` beyond filling the frame.
    private func upperScale(_ size: CGSize) -> CGFloat { max(maxScale, fillScale(size) * 3) }

    /// Keeps the picture covering the frame where it is larger than the frame, and centred where
    /// it is not (the black bars are never panned into view).
    private func clamp(_ o: CGSize, size: CGSize) -> CGSize {
        let p = pictureSize(size)
        let maxX = max(0, (p.width * scale - size.width) / 2)
        let maxY = max(0, (p.height * scale - size.height) / 2)
        return CGSize(width: min(max(o.width, -maxX), maxX), height: min(max(o.height, -maxY), maxY))
    }

    private func setScale(_ s: CGFloat, size: CGSize) {
        scale = s; lastScale = s
        offset = clamp(.zero, size: size); lastOffset = offset
    }

    /// Filled when the viewer wants it: on appearing, and when the frame or picture changes.
    private func applyFill(_ size: CGSize, keepZoom: Bool = false) {
        guard let fill else { offset = clamp(offset, size: size); lastOffset = offset; return }
        if fill.wrappedValue {
            // A change of frame keeps a zoom the viewer chose beyond filling.
            let filled = fillScale(size)
            if !keepZoom || scale < filled { setScale(filled, size: size) } else { offset = clamp(offset, size: size); lastOffset = offset }
        } else if !keepZoom {
            reset()
        }
        report(size)
    }

    /// A pinch that ends filled or beyond counts as filled; one back to the whole picture does not.
    private func followFill(_ size: CGSize) {
        guard let fill else { return }
        let filled = scale >= fillScale(size) - 0.02 && fillScale(size) > 1.01
        if fill.wrappedValue != filled { fill.wrappedValue = filled }
    }

    private func report(_ size: CGSize) {
        guard let onViewport else { return }
        let p = pictureSize(size)
        let w = p.width * scale, h = p.height * scale
        guard w > 0, h > 0 else { return }
        let vw = min(1, size.width / w), vh = min(1, size.height / h)
        let x = min(max((w / 2 - offset.width - size.width / 2) / w, 0), 1 - vw)
        let y = min(max((h / 2 - offset.height - size.height / 2) / h, 0), 1 - vh)
        onViewport(CGRect(x: x, y: y, width: vw, height: vh))
    }

    private func reset() {
        scale = 1; lastScale = 1
        offset = .zero; lastOffset = .zero
    }
}

private extension View {
    /// A pinch that follows the fingers on iOS 18 and later; SwiftUI's fixed-anchor magnify before.
    @ViewBuilder
    func pinch(magnify: some Gesture,
               _ action: @escaping (UIGestureRecognizer.State, CGFloat, CGPoint, Int) -> Void) -> some View {
        // The Mac: a trackpad pinch reaches SwiftUI's magnify gesture, not a UIKit recognizer.
        if #available(iOS 18.0, *), !ProcessInfo.processInfo.isMacCatalystApp {
            gesture(PinchRecognizer(action: action))
        } else {
            gesture(magnify)
        }
    }
}

private extension View {
    /// Two-finger trackpad scrolling while `enabled` (iOS 18 and later).
    @ViewBuilder
    func scrollPan(enabled: Bool, _ onPan: @escaping (CGSize) -> Void) -> some View {
        if #available(iOS 18.0, *) { gesture(ScrollPanRecognizer(enabled: enabled, onPan: onPan)) } else { self }
    }
}

/// Two-finger scrolling on a trackpad (Mac, iPad), reported as the change since the last event.
/// Touches on the screen never start it.
@available(iOS 18.0, *)
private struct ScrollPanRecognizer: UIGestureRecognizerRepresentable {
    var enabled: Bool
    let onPan: (CGSize) -> Void

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let g = UIPanGestureRecognizer()
        g.allowedScrollTypesMask = .continuous
        g.allowedTouchTypes = []
        return g
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        recognizer.isEnabled = enabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let t = recognizer.translation(in: recognizer.view)
        recognizer.setTranslation(.zero, in: recognizer.view)
        if recognizer.state == .changed { onPan(CGSize(width: t.x, height: t.y)) }
    }
}

@available(iOS 18.0, *)
private struct PinchRecognizer: UIGestureRecognizerRepresentable {
    let action: (UIGestureRecognizer.State, CGFloat, CGPoint, Int) -> Void

    func makeUIGestureRecognizer(context: Context) -> UIPinchGestureRecognizer { UIPinchGestureRecognizer() }

    func handleUIGestureRecognizerAction(_ recognizer: UIPinchGestureRecognizer, context: Context) {
        action(recognizer.state, recognizer.scale, context.converter.localLocation, recognizer.numberOfTouches)
    }
}

extension View {
    func zoomable(maxScale: CGFloat = 6, contentAspect: CGFloat? = nil, fill: Binding<Bool>? = nil,
                  onViewport: ((CGRect) -> Void)? = nil, onZoomIn: (() -> Void)? = nil) -> some View {
        modifier(Zoomable(maxScale: maxScale, contentAspect: contentAspect, fill: fill, onViewport: onViewport, onZoomIn: onZoomIn))
    }
}

/// Cameras much wider than 16:9 (a 180-degree panoramic camera is about 3.3:1). On a phone held
/// upright they get a 16:9 box, filled and panned sideways, instead of a strip a third as tall.
/// Whether a camera starts filled is remembered per camera; filled is the default.
enum Panorama {
    static func isPanoramic(_ aspect: CGFloat) -> Bool { aspect > 2.2 }
    static let boxAspect: CGFloat = 16 / 9

    static func fill(camera: String) -> Binding<Bool> {
        let key = "panoramaFill." + camera
        return Binding(get: { UserDefaults.standard.object(forKey: key) as? Bool ?? true },
                       set: { UserDefaults.standard.set($0, forKey: key) })
    }
}

/// Where the filled view is in the panorama: a thin track with the visible part lit.
struct PanoramaPosition: View {
    let viewport: CGRect

    var body: some View {
        GeometryReader { geo in
            Capsule().fill(.white.opacity(0.25))
                .overlay(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.9))
                        .frame(width: max(8, geo.size.width * viewport.width))
                        .offset(x: geo.size.width * viewport.minX)
                }
        }
        .frame(width: 64, height: 3)
        .shadow(color: .black.opacity(0.5), radius: 2)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
