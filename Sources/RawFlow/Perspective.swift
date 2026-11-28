import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// A guide drawn along an edge that should be vertical or horizontal.
/// Endpoints are normalized to the oriented (rotated/flipped) image before
/// any perspective or straighten step, top-left origin, y down.
struct GuideLine: Equatable, Hashable, Sendable, Codable {
    var a: CGPoint
    var b: CGPoint
    var vertical: Bool

    static func classify(_ a: CGPoint, _ b: CGPoint, aspect: CGFloat) -> Bool {
        abs(b.y - a.y) > abs(b.x - a.x) * aspect
    }
}

/// Guided perspective: finds a rotation plus vertical/horizontal keystone
/// that makes vertical guides vertical and horizontal guides horizontal.
enum Perspective {
    /// θ (radians), a (projective y), b (projective x), in centered coordinates
    /// scaled so the long half-edge is 1, y up.
    struct Solution { var theta = 0.0, a = 0.0, b = 0.0 }

    static func map(_ p: CGPoint, _ s: Solution) -> CGPoint {
        let d = s.b * p.x + s.a * p.y + 1
        let x = p.x / d, y = p.y / d
        let c = cos(s.theta), n = sin(s.theta)
        return CGPoint(x: c * x - n * y, y: n * x + c * y)
    }

    /// Guides in pixel space (y up, origin bottom-left) for an image of size w×h.
    static func solve(_ guides: [GuideLine], w: CGFloat, h: CGFloat) -> Solution? {
        guard !guides.isEmpty else { return nil }
        let half = max(w, h) / 2
        func centered(_ p: CGPoint) -> CGPoint {
            CGPoint(x: (p.x * w - w / 2) / half, y: ((1 - p.y) * h - h / 2) / half)
        }
        let lines = guides.map { (centered($0.a), centered($0.b), $0.vertical) }
        let cx = w / 2 / half, cy = h / 2 / half
        let corners = [CGPoint(x: -cx, y: -cy), CGPoint(x: cx, y: -cy), CGPoint(x: -cx, y: cy), CGPoint(x: cx, y: cy)]

        func cost(_ v: [Double]) -> Double {
            let s = Solution(theta: v[0], a: v[1], b: v[2])
            // Keep every corner in front of the projection.
            for c in corners where s.b * c.x + s.a * c.y + 1 < 0.25 { return 1e6 }
            var e = 0.0
            for (p, q, vert) in lines {
                let p2 = map(p, s), q2 = map(q, s)
                let len = max(1e-6, hypot(q2.x - p2.x, q2.y - p2.y))
                let d = vert ? (q2.x - p2.x) / len : (q2.y - p2.y) / len
                e += d * d
            }
            // Small pull to zero picks the gentlest correction when underdetermined.
            return e + 1e-4 * v[0] * v[0] + 1e-3 * (v[1] * v[1] + v[2] * v[2])
        }
        let v = nelderMead(cost, start: [0, 0, 0], step: 0.05)
        return Solution(theta: v[0], a: v[1], b: v[2])
    }

    /// Solution plus the output crop, in pixel space (y up) of a w×h input.
    struct Frame { var s: Solution; var w: CGFloat; var h: CGFloat; var crop: CGRect }

    static func frame(_ guides: [GuideLine], w: CGFloat, h: CGFloat) -> Frame? {
        guard let s = solve(guides, w: w, h: h) else { return nil }
        let half = max(w, h) / 2
        func px(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            let m = map(CGPoint(x: (x - w / 2) / half, y: (y - h / 2) / half), s)
            return CGPoint(x: m.x * half + w / 2, y: m.y * half + h / 2)
        }
        let quad = [px(0, 0), px(w, 0), px(w, h), px(0, h)]
        let center = CGPoint(x: quad.map(\.x).reduce(0, +) / 4, y: quad.map(\.y).reduce(0, +) / 4)
        var lo = 0.0, hi = 2.0
        for _ in 0..<30 {
            let k = (lo + hi) / 2
            let r = CGRect(x: center.x - w * k / 2, y: center.y - h * k / 2, width: w * k, height: h * k)
            if contains(quad, r) { lo = k } else { hi = k }
        }
        let r = CGRect(x: center.x - w * lo / 2, y: center.y - h * lo / 2, width: w * lo, height: h * lo)
        return Frame(s: s, w: w, h: h, crop: r)
    }

    /// Normalized input point (top-left origin, y down) → normalized output point.
    static func forward(_ p: CGPoint, _ f: Frame) -> CGPoint {
        let half = max(f.w, f.h) / 2
        let c = CGPoint(x: (p.x * f.w - f.w / 2) / half, y: ((1 - p.y) * f.h - f.h / 2) / half)
        let m = map(c, f.s)
        let x = m.x * half + f.w / 2, y = m.y * half + f.h / 2
        return CGPoint(x: (x - f.crop.minX) / f.crop.width, y: 1 - (y - f.crop.minY) / f.crop.height)
    }

    /// Inverse of `forward`.
    static func inverse(_ q: CGPoint, _ f: Frame) -> CGPoint {
        let half = max(f.w, f.h) / 2
        let x = f.crop.minX + q.x * f.crop.width, y = f.crop.minY + (1 - q.y) * f.crop.height
        let m = CGPoint(x: (x - f.w / 2) / half, y: (y - f.h / 2) / half)
        // undo rotation
        let c = cos(f.s.theta), n = sin(f.s.theta)
        let u = CGPoint(x: c * m.x + n * m.y, y: -n * m.x + c * m.y)
        // undo projective: u = p / (b px + a py + 1)
        let d = 1 / max(1e-6, 1 - f.s.b * u.x - f.s.a * u.y)
        let p = CGPoint(x: u.x * d, y: u.y * d)
        return CGPoint(x: (p.x * half + f.w / 2) / f.w, y: 1 - (p.y * half + f.h / 2) / f.h)
    }

    /// Applies the guided correction and crops to the largest rectangle with
    /// the original aspect ratio that has no empty corners.
    static func apply(_ img: CIImage, guides: [GuideLine]) -> CIImage {
        let w = img.extent.width, h = img.extent.height
        guard let fr = frame(guides, w: w, h: h) else { return img }
        let s = fr.s
        let half = max(w, h) / 2
        func px(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            let m = map(CGPoint(x: (x - w / 2) / half, y: (y - h / 2) / half), s)
            return CGPoint(x: m.x * half + w / 2, y: m.y * half + h / 2)
        }
        let t = CIFilter.perspectiveTransform()
        t.inputImage = img
        t.topLeft = px(0, h); t.topRight = px(w, h); t.bottomLeft = px(0, 0); t.bottomRight = px(w, 0)
        guard let out = t.outputImage else { return img }
        let r = fr.crop.integral
        return out.cropped(to: r).transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
    }

    /// Convex quad (counter-clockwise) contains all corners of the rect.
    static func contains(_ q: [CGPoint], _ r: CGRect) -> Bool {
        let pts = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                   CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
        for p in pts {
            for i in 0..<4 {
                let a = q[i], b = q[(i + 1) % 4]
                if (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x) < 0 { return false }
            }
        }
        return true
    }

    static func nelderMead(_ f: ([Double]) -> Double, start: [Double], step: Double, iterations: Int = 400) -> [Double] {
        let n = start.count
        var pts = [start] + (0..<n).map { i in var p = start; p[i] += step; return p }
        var vals = pts.map(f)
        for _ in 0..<iterations {
            let order = vals.indices.sorted { vals[$0] < vals[$1] }
            pts = order.map { pts[$0] }; vals = order.map { vals[$0] }
            if vals[n] - vals[0] < 1e-12 { break }
            let c = (0..<n).map { j in pts[0..<n].map { $0[j] }.reduce(0, +) / Double(n) }
            func along(_ t: Double) -> [Double] { (0..<n).map { c[$0] + t * (pts[n][$0] - c[$0]) } }
            let r = along(-1), fr = f(r)
            if fr < vals[0] {
                let e = along(-2), fe = f(e)
                if fe < fr { pts[n] = e; vals[n] = fe } else { pts[n] = r; vals[n] = fr }
            } else if fr < vals[n - 1] {
                pts[n] = r; vals[n] = fr
            } else {
                let k = along(0.5), fk = f(k)
                if fk < vals[n] {
                    pts[n] = k; vals[n] = fk
                } else {
                    for i in 1...n {
                        pts[i] = (0..<n).map { pts[0][$0] + 0.5 * (pts[i][$0] - pts[0][$0]) }
                        vals[i] = f(pts[i])
                    }
                }
            }
        }
        return pts[vals.indices.min { vals[$0] < vals[$1] }!]
    }
}
