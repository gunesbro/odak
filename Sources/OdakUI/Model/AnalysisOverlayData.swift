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

/// One cell's shapes for the overlay (outline paths at every level of detail, number position, pixel spans), built
/// once per cell record and shared by every geometry whose cells include that record unchanged, so a cell edit
/// rebuilds only the cells it touched (N3).
///
/// `@unchecked Sendable`: immutable after init; `CGPath` is immutable and thread-safe.
final class OverlayCellShape: @unchecked Sendable {
    let record: CellRecord
    let cell: OverlayCell
    let outline: CGPath
    /// The outline simplified at each of `OverlayGeometry.tolerances`.
    let simplified: [CGPath]
    /// The cell's pixel runs: (row, x0, x1 exclusive) triples.
    let spans: [Int32]
    /// The edit handles on the outline (cell editing), computed here off the main actor.
    let handles: [CGPoint]

    init(record: CellRecord, cell: OverlayCell, outline: CGPath, simplified: [CGPath], spans: [Int32]) {
        self.record = record
        self.cell = cell
        self.outline = outline
        self.simplified = simplified
        self.spans = spans
        handles = CellEditGeometry.handles(outline, maximum: CellEditGeometry.maxHandles)
    }

    /// O(box area).
    static func build(_ record: CellRecord, width: Int, height: Int, areaMicrons2: Double) -> OverlayCellShape {
        let mask = record.mask(width: width, height: height)
        let box = mask.bounds
        var spans: [Int32] = []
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
                    spans += [Int32(y), Int32(start), Int32(x)]
                    let length = Double(x - start)
                    sumX += (Double(start) + Double(x)) / 2 * length
                    sumY += (Double(y) + 0.5) * length
                    n += length
                }
            }
        }
        let loops = mask.outline.map { loop in loop.map { CGPoint(x: $0.x, y: $0.y) } }
        let centroid = n > 0 ? CGPoint(x: sumX / n, y: sumY / n) : CGPoint(x: box.minX, y: box.minY)
        let cell = OverlayCell(id: record.id, label: OverlayGeometry.labelPoint(centroid, mask: mask),
                               bounds: CGRect(x: box.minX, y: box.minY, width: box.width, height: box.height),
                               areaMicrons2: areaMicrons2)
        // At ≥ 100 % zoom the outline is the mask's exact pixel boundary (owner ruling R3); the marching-squares loops
        // only feed the zoomed-out simplifications (≤ 0.6 pt off on screen).
        return OverlayCellShape(record: record, cell: cell, outline: OverlayGeometry.path(OverlayGeometry.pixelEdgeLoops(mask)),
                                simplified: OverlayGeometry.tolerances.map { tolerance in
                                    OverlayGeometry.path(loops.map { OverlayGeometry.simplify($0, tolerance: tolerance) })
                                }, spans: spans)
    }
}

/// The cells' shapes for the overlay, built off the main actor: outlines as vector paths in image space (zoom only
/// transforms them), number positions, and a row-span index for hover hit-testing (a binary search in one image
/// row, never a scan of the cells' pixels). Depends only on the cells, so a re-classification reuses it, and a cell
/// edit reuses every unchanged cell's shape (`OverlayCellShape`).
///
/// `@unchecked Sendable`: immutable after `build`; `CGPath` is immutable and thread-safe.
final class OverlayGeometry: @unchecked Sendable {
    let width: Int
    let height: Int
    /// The cells without counts, in analysis order.
    let cells: [OverlayCell]
    /// Per cell, parallel to `cells`.
    let shapes: [OverlayCellShape]
    /// One closed path per cell (outer boundaries and holes), image space; parallel to `cells`.
    let outlines: [CGPath]
    /// Every cell's outline in one path (drawn with one stroke).
    let allOutlines: CGPath
    /// The analysis' cell records this was built from (to tell when it can be reused).
    let records: [CellRecord]
    /// Simplified outlines for zoomed-out views (coarsest last): marching-squares outlines have a vertex every half
    /// pixel, which costs far more to stroke than it shows once a pixel is smaller than a point.
    let simplified: [OutlineLevel]
    /// How many cells' shapes this build made (the others were reused; tests).
    let builtCells: Int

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

    /// Assembles the geometry from per-cell shapes: O(cells + spans).
    private init(width: Int, height: Int, shapes: [OverlayCellShape], builtCells: Int) {
        self.width = width
        self.height = height
        self.shapes = shapes
        self.builtCells = builtCells
        cells = shapes.map(\.cell)
        records = shapes.map(\.record)
        outlines = shapes.map(\.outline)
        allOutlines = Self.combined(outlines)
        simplified = Self.tolerances.indices.map { level in
            let paths = shapes.map { $0.simplified[level] }
            return OutlineLevel(tolerance: Self.tolerances[level], outlines: paths, all: Self.combined(paths))
        }
        var rows = [[Span]](repeating: [], count: max(height, 0))
        for (index, shape) in shapes.enumerated() {
            let s = shape.spans
            var k = 0
            while k + 2 < s.count {
                let y = Int(s[k])
                if y >= 0, y < rows.count { rows[y].append(Span(x0: s[k + 1], x1: s[k + 2], cell: Int32(index))) }
                k += 3
            }
        }
        for y in rows.indices where rows[y].count > 1 { rows[y].sort { $0.x0 < $1.x0 } }
        self.rows = rows
    }

    static func path(_ loops: [[CGPoint]]) -> CGPath {
        let path = CGMutablePath()
        for loop in loops where loop.count > 1 {
            path.addLines(between: loop)
            path.closeSubpath()
        }
        return path
    }

    /// The mask's boundary along pixel edges: closed loops of pixel corners (outer boundaries clockwise on screen, y
    /// down; holes anticlockwise), with corners on straight runs dropped. Filling the loops with the even–odd rule gives
    /// back exactly the mask; pixels touching only diagonally stay in one loop (8-connected, as the labelling).
    /// O(box area).
    static func pixelEdgeLoops(_ mask: CellMask) -> [[CGPoint]] {
        let box = mask.bounds
        guard box.width > 0, box.height > 0 else { return [] }
        let columns = box.width + 1
        @inline(__always) func key(_ x: Int, _ y: Int) -> Int { (y - box.minY) * columns + (x - box.minX) }
        // Directed edges with the cell on their right (y down); a corner starts at most two of them (two only where
        // pixels touch diagonally). Indexed by boundary corner only: memory follows the boundary, not the box.
        var from: [Int] = [], to: [Int] = []
        var first: [Int: Int] = [:], second: [Int: Int] = [:]
        func add(_ ax: Int, _ ay: Int, _ bx: Int, _ by: Int) {
            let a = key(ax, ay)
            if first[a] == nil { first[a] = from.count } else { second[a] = from.count }
            from.append(a)
            to.append(key(bx, by))
        }
        for y in box.minY..<box.maxY {
            for x in box.minX..<box.maxX where mask.contains(x: x, y: y) {
                if !mask.contains(x: x, y: y - 1) { add(x, y, x + 1, y) }
                if !mask.contains(x: x + 1, y: y) { add(x + 1, y, x + 1, y + 1) }
                if !mask.contains(x: x, y: y + 1) { add(x + 1, y + 1, x, y + 1) }
                if !mask.contains(x: x - 1, y: y) { add(x, y + 1, x, y) }
            }
        }
        @inline(__always) func point(_ k: Int) -> (x: Int, y: Int) { (k % columns + box.minX, k / columns + box.minY) }
        func direction(_ e: Int) -> (x: Int, y: Int) {
            let a = point(from[e]), b = point(to[e])
            return (b.x - a.x, b.y - a.y)
        }
        var used = [Bool](repeating: false, count: from.count)
        var loops: [[CGPoint]] = []
        for start in from.indices where !used[start] {
            var chain: [Int] = []
            var e = start
            while !used[e] {
                used[e] = true
                chain.append(e)
                var a = first[to[e]] ?? -1, b = second[to[e]] ?? -1
                if a >= 0, used[a] { a = -1 }
                if b >= 0, used[b] { b = -1 }
                if a < 0 { swap(&a, &b) }
                guard a >= 0 else { break }
                if b >= 0 {
                    // A corner shared by two diagonal pixels: turn left, which keeps them in one loop.
                    let d = direction(e), c = direction(b)
                    e = d.x * c.y - d.y * c.x < 0 ? b : a
                } else {
                    e = a
                }
            }
            // Keep only the corners where the direction changes.
            var loop: [CGPoint] = []
            for (i, edge) in chain.enumerated() {
                let previous = direction(chain[(i + chain.count - 1) % chain.count]), current = direction(edge)
                if previous != current {
                    let p = point(from[edge])
                    loop.append(CGPoint(x: p.x, y: p.y))
                }
            }
            if loop.count >= 3 { loops.append(loop) }
        }
        return loops
    }

    private static func combined(_ paths: [CGPath]) -> CGPath {
        let all = CGMutablePath()
        for path in paths { all.addPath(path) }
        return all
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

    /// O(Σ box area of the cells not in `reuse`): call it off the main actor. Cells whose record is unchanged in
    /// `reuse` (same image size) keep their shapes; with the very same cells, `reuse` itself is returned.
    static func build(_ analysis: SeriesAnalysis, reuse: OverlayGeometry? = nil,
                      isCancelled: () -> Bool = { false }) -> OverlayGeometry? {
        if let reuse, reuse.fits(analysis) { return reuse }
        HeavyWorkProbe.note("analysis overlay")
        let width = analysis.width, height = analysis.height
        var old: [Int: OverlayCellShape] = [:]
        if let reuse, reuse.width == width, reuse.height == height {
            for shape in reuse.shapes { old[shape.record.id] = shape }
        }
        var shapes: [OverlayCellShape] = []
        shapes.reserveCapacity(analysis.cells.count)
        var built = 0
        for record in analysis.cells {
            if isCancelled() { return nil }
            let area = analysis.areaMicrons2(record)
            if let shape = old[record.id], shape.record == record, shape.cell.areaMicrons2 == area {
                shapes.append(shape)
            } else {
                shapes.append(OverlayCellShape.build(record, width: width, height: height, areaMicrons2: area))
                built += 1
            }
        }
        return OverlayGeometry(width: width, height: height, shapes: shapes, builtCells: built)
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
/// same cells), per-cell counts and the spot centres by class.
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
    /// only the spots: O(spots)) and its unchanged cells' shapes otherwise (a cell edit). Call it off the main actor.
    static func build(_ analysis: SeriesAnalysis, revision: UInt64, reuse: OverlayGeometry? = nil,
                      isCancelled: () -> Bool = { false }) -> AnalysisOverlayData? {
        guard let geometry = OverlayGeometry.build(analysis, reuse: reuse, isCancelled: isCancelled) else { return nil }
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

    static let ringWidth: CGFloat = 1.5
    static let crossWidth: CGFloat = 1.4
    static let outlineWidth: CGFloat = 1.3
    static let hoveredOutlineWidth: CGFloat = 2.4

    /// The view positions (y down) of `points` whose marker of radius `r` touches `visible`.
    static func visiblePoints(_ points: [CGPoint], transform: CGAffineTransform, radius r: CGFloat,
                              visible: CGRect) -> [CGPoint] {
        let area = visible.insetBy(dx: -r - 2, dy: -r - 2)
        var out: [CGPoint] = []
        for point in points {
            let v = point.applying(transform)
            if area.contains(v) { out.append(v) }
        }
        return out
    }

    /// The side (points) of a marker sprite of radius `r`: the ring plus its line and a point of margin.
    static func spriteSide(radius r: CGFloat) -> CGFloat { (2 * r + ringWidth + 2).rounded(.up) }

    /// A marker drawn once (ring or ×, at `scale` pixels per point) and then stamped at every spot: thousands of
    /// overlapping strokes in one path are far slower to rasterise than as many small image draws.
    static func sprite(radius r: CGFloat, color: CGColor, cross: Bool, scale: CGFloat) -> CGImage? {
        let side = spriteSide(radius: r)
        let pixels = Int((side * scale).rounded(.up))
        guard pixels > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        ctx.setStrokeColor(color)
        let c = side / 2
        if cross {
            let a = r * 0.65
            ctx.setLineWidth(crossWidth)
            ctx.setLineCap(.round)
            ctx.move(to: CGPoint(x: c - a, y: c - a))
            ctx.addLine(to: CGPoint(x: c + a, y: c + a))
            ctx.move(to: CGPoint(x: c + a, y: c - a))
            ctx.addLine(to: CGPoint(x: c - a, y: c + a))
        } else {
            ctx.setLineWidth(ringWidth)
            ctx.addEllipse(in: CGRect(x: c - r, y: c - r, width: 2 * r, height: 2 * r))
        }
        ctx.strokePath()
        return ctx.makeImage()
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
