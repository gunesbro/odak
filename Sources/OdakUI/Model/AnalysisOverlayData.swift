import Foundation
import CoreGraphics
import LIFKit
import LIFRender
import LIFAnalysis
import OdakCore

/// One cell of the on-image analysis overlay (AnalysisOverlay board): its number, where the number goes, and the
/// row its hover tooltip shows. Image coordinates: pixels, origin top-left, pixel (x, y) spans [x, x + 1).
struct OverlayCell: Sendable, Equatable {
    let id: Int
    /// Where the cell's number is drawn: the centroid, moved onto the cell when the centroid falls outside it.
    let label: CGPoint
    let bounds: CGRect
    let areaMicrons2: Double
    var yellow = 0
    var red = 0
    var black = 0

    var total: Int { yellow + red + black }
    /// Yellow / red-only, nil without red-only puncta (shown as "—").
    var ratio: Double? { ResultsTable.ratio(yellow: yellow, red: red) }
}

/// The cells' shapes for the overlay, built off the main actor: outlines as vector paths in image space (zoom only
/// transforms them), number positions, and a row-span index for hover hit-testing (a binary search in one image
/// row, never a scan of the cells' pixels). Depends only on the cells, so a re-classification reuses it.
///
/// `@unchecked Sendable`: immutable after `build`; `CGPath` is immutable and thread-safe.
final class OverlayGeometry: @unchecked Sendable {
    let width: Int
    let height: Int
    /// The cells without counts, in analysis order.
    let cells: [OverlayCell]
    /// One closed path per cell (outer boundaries and holes), image space; parallel to `cells`.
    let outlines: [CGPath]
    /// Every cell's outline in one path (drawn with one stroke).
    let allOutlines: CGPath
    /// The analysis' cell records this was built from (to tell when it can be reused).
    let records: [CellRecord]
    /// Simplified outlines for zoomed-out views (coarsest last): marching-squares outlines have a vertex every half
    /// pixel, which costs far more to stroke than it shows once a pixel is smaller than a point.
    let simplified: [OutlineLevel]

    struct OutlineLevel {
        /// Largest distance (image pixels) between the simplified and the full outline.
        let tolerance: CGFloat
        let outlines: [CGPath]
        let all: CGPath
    }

    /// Simplification tolerances (image pixels) of `simplified`.
    static let tolerances: [CGFloat] = [0.75, 2.5]
    /// A simplified outline is used while its tolerance is at most this many points on screen.
    static let screenTolerance: CGFloat = 0.6

    /// The outlines to stroke at `scale` (points per image pixel): the coarsest that stays within 0.6 points.
    func outlines(scale: CGFloat) -> (outlines: [CGPath], all: CGPath) {
        if let level = simplified.last(where: { $0.tolerance * scale <= Self.screenTolerance }) {
            return (level.outlines, level.all)
        }
        return (outlines, allOutlines)
    }
    /// Per image row, the cells' pixel spans sorted by `x0` (cells never overlap).
    private let rows: [[Span]]

    struct Span: Sendable, Equatable {
        let x0: Int32
        /// Exclusive.
        let x1: Int32
        /// Index into `cells`.
        let cell: Int32
    }

    private init(width: Int, height: Int, cells: [OverlayCell], loops: [[[CGPoint]]], records: [CellRecord],
                 rows: [[Span]]) {
        self.width = width
        self.height = height
        self.cells = cells
        let full = Self.paths(loops)
        outlines = full.outlines
        allOutlines = full.all
        simplified = Self.tolerances.map { tolerance in
            let level = Self.paths(loops.map { $0.map { Self.simplify($0, tolerance: tolerance) } })
            return OutlineLevel(tolerance: tolerance, outlines: level.outlines, all: level.all)
        }
        self.records = records
        self.rows = rows
    }

    private static func paths(_ loops: [[[CGPoint]]]) -> (outlines: [CGPath], all: CGPath) {
        let all = CGMutablePath()
        let outlines = loops.map { cell -> CGPath in
            let path = CGMutablePath()
            for loop in cell where loop.count > 1 {
                path.addLines(between: loop)
                path.closeSubpath()
            }
            all.addPath(path)
            return path
        }
        return (outlines, all)
    }

    /// Ramer–Douglas–Peucker on a closed loop: split at the first point and the point farthest from it.
    static func simplify(_ loop: [CGPoint], tolerance: CGFloat) -> [CGPoint] {
        guard loop.count > 4 else { return loop }
        let first = loop[0]
        var far = 0, farDistance: CGFloat = -1
        for (i, p) in loop.enumerated() {
            let d = hypot(p.x - first.x, p.y - first.y)
            if d > farDistance { far = i; farDistance = d }
        }
        let a = Array(loop[0...far]), b = Array(loop[far...]) + [first]
        let left = polyline(a, tolerance: tolerance), right = polyline(b, tolerance: tolerance)
        let out = left + right.dropFirst().dropLast()
        return out.count >= 3 ? out : loop
    }

    /// Ramer–Douglas–Peucker on an open polyline (iterative), keeping both ends.
    static func polyline(_ points: [CGPoint], tolerance: CGFloat) -> [CGPoint] {
        guard points.count > 2 else { return points }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var stack = [(0, points.count - 1)]
        while let (s, e) = stack.popLast() {
            guard e > s + 1 else { continue }
            let a = points[s], b = points[e]
            let dx = b.x - a.x, dy = b.y - a.y
            let length = max(hypot(dx, dy), 1e-9)
            var best = s, bestDistance: CGFloat = 0
            for i in (s + 1)..<e {
                let p = points[i]
                let d = abs(dy * (p.x - a.x) - dx * (p.y - a.y)) / length
                if d > bestDistance { best = i; bestDistance = d }
            }
            if bestDistance > tolerance {
                keep[best] = true
                stack.append((s, best))
                stack.append((best, e))
            }
        }
        return points.indices.filter { keep[$0] }.map { points[$0] }
    }

    /// The index (into `cells`) of the cell under image point `q`, or nil. O(log spans in that row).
    func cellIndex(at q: CGPoint) -> Int? {
        guard q.x.isFinite, q.y.isFinite, q.x >= 0, q.y >= 0 else { return nil }
        let x = Int(q.x.rounded(.down)), y = Int(q.y.rounded(.down))
        guard y < rows.count, x < width else { return nil }
        let spans = rows[y]
        var lo = 0, hi = spans.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if Int(spans[mid].x1) <= x { lo = mid + 1 } else { hi = mid }
        }
        guard lo < spans.count, Int(spans[lo].x0) <= x else { return nil }
        return Int(spans[lo].cell)
    }

    /// Whether this geometry fits `analysis` (same cells and image size).
    func fits(_ analysis: SeriesAnalysis) -> Bool {
        width == analysis.width && height == analysis.height && records == analysis.cells
    }

    /// O(Σ cell box area): call it off the main actor.
    static func build(_ analysis: SeriesAnalysis, isCancelled: () -> Bool = { false }) -> OverlayGeometry? {
        HeavyWorkProbe.note("analysis overlay")
        let width = analysis.width, height = analysis.height
        var cells: [OverlayCell] = []
        var loops: [[[CGPoint]]] = []
        var rows = [[Span]](repeating: [], count: max(height, 0))
        cells.reserveCapacity(analysis.cells.count)
        loops.reserveCapacity(analysis.cells.count)
        for record in analysis.cells {
            if isCancelled() { return nil }
            let mask = record.mask(width: width, height: height)
            let index = Int32(cells.count)
            let box = mask.bounds
            var sumX = 0.0, sumY = 0.0, n = 0.0
            if box.width > 0, box.height > 0 {
                for y in box.minY..<box.maxY {
                    var x = box.minX
                    while x < box.maxX {
                        guard mask.contains(x: x, y: y) else {
                            x += 1
                            continue
                        }
                        let start = x
                        while x < box.maxX, mask.contains(x: x, y: y) { x += 1 }
                        rows[y].append(Span(x0: Int32(start), x1: Int32(x), cell: index))
                        let length = Double(x - start)
                        sumX += (Double(start) + Double(x)) / 2 * length
                        sumY += (Double(y) + 0.5) * length
                        n += length
                    }
                }
            }
            loops.append(mask.outline.map { loop in loop.map { CGPoint(x: $0.x, y: $0.y) } })
            let centroid = n > 0 ? CGPoint(x: sumX / n, y: sumY / n) : CGPoint(x: box.minX, y: box.minY)
            cells.append(OverlayCell(id: record.id, label: labelPoint(centroid, mask: mask),
                                     bounds: CGRect(x: box.minX, y: box.minY, width: box.width, height: box.height),
                                     areaMicrons2: analysis.areaMicrons2(record)))
        }
        for y in rows.indices where rows[y].count > 1 { rows[y].sort { $0.x0 < $1.x0 } }
        return OverlayGeometry(width: width, height: height, cells: cells, loops: loops, records: analysis.cells,
                               rows: rows)
    }

    /// The centroid when it lies in the cell, else the cell pixel nearest to it in its row (or column).
    static func labelPoint(_ centroid: CGPoint, mask: CellMask) -> CGPoint {
        let cx = Int(centroid.x.rounded(.down)), cy = Int(centroid.y.rounded(.down))
        if mask.contains(x: cx, y: cy) { return centroid }
        let box = mask.bounds
        var best: (distance: Int, point: CGPoint)?
        if cy >= box.minY, cy < box.maxY {
            for x in box.minX..<box.maxX where mask.contains(x: x, y: cy) {
                let d = abs(x - cx)
                if best.map({ d < $0.distance }) ?? true { best = (d, CGPoint(x: Double(x) + 0.5, y: centroid.y)) }
            }
        }
        if best == nil, cx >= box.minX, cx < box.maxX {
            for y in box.minY..<box.maxY where mask.contains(x: cx, y: y) {
                let d = abs(y - cy)
                if best.map({ d < $0.distance }) ?? true { best = (d, CGPoint(x: centroid.x, y: Double(y) + 0.5)) }
            }
        }
        return best?.point ?? centroid
    }
}

/// Everything the overlay draws for one analysis revision: the cells' geometry (shared between revisions with the
/// same cells), per-cell counts, spot centres by class, and each class's markers as one image-space path at the
/// usual ring radius (drawn with the view transform whenever the on-screen radius is not clamped).
///
/// `@unchecked Sendable`: immutable after `build`.
final class AnalysisOverlayData: @unchecked Sendable {
    let series: Int
    let revision: UInt64
    let z: Int
    let geometry: OverlayGeometry
    /// Geometry plus counts; parallel to `geometry.cells`.
    let cells: [OverlayCell]
    let yellow: [CGPoint]
    let red: [CGPoint]
    let black: [CGPoint]
    /// Image-space markers at `AnalysisOverlayGeometry.imageRadius`.
    let yellowRings: CGPath
    let redRings: CGPath
    let blackCrosses: CGPath

    private init(series: Int, revision: UInt64, z: Int, geometry: OverlayGeometry, cells: [OverlayCell],
                 yellow: [CGPoint], red: [CGPoint], black: [CGPoint]) {
        self.series = series
        self.revision = revision
        self.z = z
        self.geometry = geometry
        self.cells = cells
        self.yellow = yellow
        self.red = red
        self.black = black
        let r = AnalysisOverlayGeometry.imageRadius
        yellowRings = AnalysisOverlayGeometry.rings(yellow, transform: .identity, radius: r, visible: nil)
        redRings = AnalysisOverlayGeometry.rings(red, transform: .identity, radius: r, visible: nil)
        blackCrosses = AnalysisOverlayGeometry.crosses(black, transform: .identity, radius: r, visible: nil)
    }

    var width: Int { geometry.width }
    var height: Int { geometry.height }
    var outlines: [CGPath] { geometry.outlines }
    var allOutlines: CGPath { geometry.allOutlines }
    var yellowCount: Int { yellow.count }
    var redCount: Int { red.count }
    var blackCount: Int { black.count }

    func cellIndex(at q: CGPoint) -> Int? { geometry.cellIndex(at: q) }

    /// Builds the overlay of `analysis`, reusing `reuse` when it has the same cells (a re-classification changes
    /// only the spots: O(spots)). Call it off the main actor.
    static func build(_ analysis: SeriesAnalysis, revision: UInt64, reuse: OverlayGeometry? = nil,
                      isCancelled: () -> Bool = { false }) -> AnalysisOverlayData? {
        let geometry: OverlayGeometry
        if let reuse, reuse.fits(analysis) {
            geometry = reuse
        } else if let built = OverlayGeometry.build(analysis, isCancelled: isCancelled) {
            geometry = built
        } else {
            return nil
        }
        if isCancelled() { return nil }
        let counts = analysis.countsByCell
        let cells = geometry.cells.map { shape -> OverlayCell in
            var cell = shape
            if let c = counts[shape.id] {
                cell.yellow = c.yellow
                cell.red = c.red
                cell.black = c.black
            }
            return cell
        }
        var yellow: [CGPoint] = [], red: [CGPoint] = [], black: [CGPoint] = []
        for spot in analysis.spots {
            let p = CGPoint(x: Double(spot.x) + 0.5, y: Double(spot.y) + 0.5)
            switch spot.cls {
            case .yellow: yellow.append(p)
            case .red: red.append(p)
            case .black: black.append(p)
            }
        }
        return AnalysisOverlayData(series: analysis.series, revision: revision, z: analysis.z, geometry: geometry,
                                   cells: cells, yellow: yellow, red: red, black: black)
    }
}

/// Image ↔ view mapping and marker geometry for the overlay, as plain math (tested). View coordinates here are
/// SwiftUI's: points, origin top-left of the tile (the canvas itself for the composite), y down.
enum AnalysisOverlayGeometry {
    /// Image → view: the same mapping as the canvas layers (`ViewportTransform.imageFrame`), flipped to y-down.
    static func transform(_ t: ViewportTransform, view: CGSize) -> CGAffineTransform {
        CGAffineTransform(a: t.scale, b: 0, c: 0, d: t.scale, tx: view.width / 2 - t.center.x * t.scale,
                          ty: view.height / 2 - t.center.y * t.scale)
    }

    /// View (y down) → image point.
    static func imagePoint(_ p: CGPoint, transform t: ViewportTransform, view: CGSize) -> CGPoint {
        CGPoint(x: t.center.x + (p.x - view.width / 2) / t.scale, y: t.center.y + (p.y - view.height / 2) / t.scale)
    }

    /// The image rect shown in a view of `size`.
    static func visibleImageRect(_ t: ViewportTransform, view: CGSize) -> CGRect {
        let a = imagePoint(.zero, transform: t, view: view)
        return CGRect(x: a.x, y: a.y, width: view.width / t.scale, height: view.height / t.scale)
    }

    /// The marker radius in image pixels while it is not clamped (the board's 6.97 px ring).
    static let imageRadius: CGFloat = 7
    static let minRadius: CGFloat = 3.5
    static let maxRadius: CGFloat = 9

    /// Ring radius in points: 7 image pixels, at least 3.5 and at most 9 points, so markers stay readable zoomed out
    /// and do not swamp the puncta zoomed in.
    static func markerRadius(scale: CGFloat) -> CGFloat { min(max(imageRadius * scale, minRadius), maxRadius) }

    /// True when the radius is 7 image pixels at `scale`: the prepared image-space marker paths can be drawn as they
    /// are (no per-frame path building).
    static func usesImageSpaceMarkers(scale: CGFloat) -> Bool {
        imageRadius * scale >= minRadius && imageRadius * scale <= maxRadius
    }

    static let ringWidth: CGFloat = 1.5
    static let outlineWidth: CGFloat = 1.3
    static let hoveredOutlineWidth: CGFloat = 2.4

    /// One path with a ring per point (inside `visible`, view space, when given), so a whole class is one stroke.
    static func rings(_ points: [CGPoint], transform: CGAffineTransform, radius r: CGFloat, visible: CGRect?) -> CGPath {
        let path = CGMutablePath()
        let area = visible?.insetBy(dx: -r - 2, dy: -r - 2)
        for point in points {
            let v = point.applying(transform)
            if let area, !area.contains(v) { continue }
            path.addEllipse(in: CGRect(x: v.x - r, y: v.y - r, width: 2 * r, height: 2 * r))
        }
        return path
    }

    /// One path with a × per point (arms of 0.65 × the ring radius).
    static func crosses(_ points: [CGPoint], transform: CGAffineTransform, radius r: CGFloat, visible: CGRect?) -> CGPath {
        let path = CGMutablePath()
        let a = r * 0.65
        let area = visible?.insetBy(dx: -r - 2, dy: -r - 2)
        for point in points {
            let v = point.applying(transform)
            if let area, !area.contains(v) { continue }
            path.move(to: CGPoint(x: v.x - a, y: v.y - a))
            path.addLine(to: CGPoint(x: v.x + a, y: v.y + a))
            path.move(to: CGPoint(x: v.x + a, y: v.y - a))
            path.addLine(to: CGPoint(x: v.x - a, y: v.y + a))
        }
        return path
    }

    /// Whether a cell's number is drawn: the cell is at least 24 points wide or high on screen.
    static func showsLabel(_ cell: OverlayCell, scale: CGFloat) -> Bool {
        max(cell.bounds.width, cell.bounds.height) * scale >= 24
    }

    /// The number's pill: 16 × 17 points for one digit, 7 points wider per further digit, centred on `center`.
    static func labelPill(_ id: Int, center: CGPoint) -> CGRect {
        let digits = String(id).count
        let w = 16 + CGFloat(max(digits - 1, 0)) * 7
        return CGRect(x: center.x - w / 2, y: center.y - 8.5, width: w, height: 17)
    }

    /// The overlay's tile frames in a canvas of `size`: one per split tile (the canvas's own grid), the whole canvas
    /// for the composite, none for a split view with every channel hidden.
    static func tileFrames(tileCount: Int?, splitEmpty: Bool, size: CGSize, imageSize: CGSize) -> [CGRect] {
        if splitEmpty { return [] }
        guard let count = tileCount else { return [CGRect(origin: .zero, size: size)] }
        let aspect = imageSize.height > 0 ? imageSize.width / imageSize.height : nil
        return SplitGrid.frames(count: count, in: size, gutter: SplitGrid.gutter, aspect: aspect)
    }
}
