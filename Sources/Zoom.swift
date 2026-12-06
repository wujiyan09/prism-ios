import SwiftUI
import UIKit

/// Native UIScrollView zooming around SwiftUI content: pinch-anchored, no re-layout during the gesture,
/// content centred (and sideways sliding locked) when it is narrower/shorter than the view.
struct ZoomScroll<Content: View>: UIViewRepresentable {
    let size: CGSize                 // unscaled content size
    @Binding var zoom: CGFloat
    @Binding var jump: CGFloat?      // unscaled y to bring to the top
    var onScroll: (CGFloat) -> Void  // unscaled y at the view's centre
    var locked = false
    /// User scrolled/zoomed (not programmatic): unscaled top y, zoom.
    var onUser: ((CGFloat, CGFloat) -> Void)? = nil
    @ViewBuilder let content: () -> Content

    func makeCoordinator() -> Coord { Coord() }

    func makeUIView(context: Context) -> UIScrollView {
        let sv = UIScrollView()
        sv.minimumZoomScale = 0.5
        sv.maximumZoomScale = DisplayInfo.maxZoom
        sv.bouncesZoom = true
        sv.alwaysBounceVertical = true
        sv.contentInsetAdjustmentBehavior = .never
        sv.backgroundColor = .clear
        sv.delegate = context.coordinator
        let host = UIHostingController(rootView: content())
        host.view.backgroundColor = .clear
        if #available(iOS 16.4, *) { host.safeAreaRegions = [] }
        host.view.frame = CGRect(origin: .zero, size: size)
        sv.addSubview(host.view)
        sv.contentSize = size
        context.coordinator.host = host
        context.coordinator.parent = self
        context.coordinator.size = size
        context.coordinator.cmd = CmdZoom.install(on: sv, apply: { [weak sv, weak c = context.coordinator] k, p in
            guard let sv else { return }
            sv.zoom(by: k, at: p)
            if let par = c?.parent { DispatchQueue.main.async { par.zoom = sv.zoomScale } }
        }, blocked: { [weak c = context.coordinator] in c?.parent?.locked ?? false })
        return sv
    }

    func updateUIView(_ sv: UIScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        c.host?.rootView = content()
        sv.minimumZoomScale = locked ? zoom : 0.5
        sv.maximumZoomScale = locked ? zoom : DisplayInfo.maxZoom
        if c.size != size, let hv = c.host?.view {
            c.size = size
            let z = sv.zoomScale
            hv.bounds = CGRect(origin: .zero, size: size)
            sv.contentSize = CGSize(width: size.width * z, height: size.height * z)
            hv.center = CGPoint(x: sv.contentSize.width / 2, y: sv.contentSize.height / 2)
        }
        if !sv.isZooming && !sv.isZoomBouncing && abs(sv.zoomScale - zoom) > 0.001 {
            sv.setZoomScale(zoom, animated: jump == nil)
            let z = zoom
            DispatchQueue.main.asyncAfter(deadline: .now() + (jump == nil ? 0.35 : 0)) { [weak sv, weak c] in c?.sharpenNow(sv, z) }
        }
        if let y = jump {
            DispatchQueue.main.async {
                let maxY = max(-sv.contentInset.top, sv.contentSize.height - sv.bounds.height + sv.contentInset.bottom)
                sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: min(maxY, y * sv.zoomScale)), animated: false)
                jump = nil
            }
        }
        DispatchQueue.main.async { c.center(sv) }
    }

    final class Coord: NSObject, UIScrollViewDelegate {
        var parent: ZoomScroll?
        var host: UIHostingController<Content>?
        var size: CGSize = .zero
        var cmd: CmdZoom?

        func viewForZooming(in s: UIScrollView) -> UIView? { host?.view }
        func scrollViewDidZoom(_ s: UIScrollView) { center(s); if s.isZooming { parent?.onUser?(max(0, s.contentOffset.y) / s.zoomScale, s.zoomScale) } }
        func scrollViewDidEndZooming(_ s: UIScrollView, with v: UIView?, atScale z: CGFloat) {
            if let p = parent, abs(p.zoom - z) > 0.001 { p.zoom = z }
            sharpen(v, z)
        }
        func scrollViewDidScroll(_ s: UIScrollView) {
            guard !s.isZooming, s.zoomScale > 0 else { return }
            parent?.onScroll((s.contentOffset.y + s.bounds.height / 2) / s.zoomScale)
            if s.isTracking || s.isDragging || s.isDecelerating { parent?.onUser?(max(0, s.contentOffset.y) / s.zoomScale, s.zoomScale) }
        }
        func center(_ s: UIScrollView) {
            let ix = max(0, (s.bounds.width - s.contentSize.width) / 2)
            let iy = max(0, (s.bounds.height - s.contentSize.height) / 2)
            let inset = UIEdgeInsets(top: iy, left: ix, bottom: iy, right: ix)
            if s.contentInset != inset { s.contentInset = inset }
            s.alwaysBounceHorizontal = s.contentSize.width > s.bounds.width + 1
            if ix > 0 && abs(s.contentOffset.x + ix) > 0.5 { s.contentOffset.x = -ix }
        }
        func sharpenNow(_ s: UIScrollView?, _ z: CGFloat) { if let s { sharpen(viewForZooming(in: s), z) } }
        /// Re-render ink at the new scale so strokes stay sharp after zooming in.
        private func sharpen(_ v: UIView?, _ z: CGFloat) {
            guard let v else { return }
            let scale = min(DisplayInfo.mainScale * max(1, z), 8)
            func walk(_ x: UIView) {
                if String(describing: type(of: x)).contains("Canvas") { x.contentScaleFactor = scale }
                x.subviews.forEach(walk)
            }
            walk(v)
        }
    }
}
