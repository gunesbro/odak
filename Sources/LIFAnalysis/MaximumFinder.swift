/// ImageJ's `Process ▸ Find Maxima…` with output "Point Selection" (ImageJ 1.54f
/// `ij/plugin/filter/MaximumFinder.java`, public domain), as the auto-QC macro runs it:
/// `run("Find Maxima...", "prominence=<p> output=[Point Selection]")` with a cell ROI selected — not strict,
/// edge maxima kept, dark background, no threshold, float image (not an EDM).
///
/// Ported semantics (line numbers refer to MaximumFinder.java @ 1.54f):
/// - The ROI: ImageJ sets the processor's ROI to the selection's bounding rectangle. The global min/max (l. 499)
///   and the candidate local maxima (`getSortedMaxPoints`, l. 574) come from that rectangle only (the mask is
///   *not* applied there); neighbours outside the rectangle are still compared. The flood fill that measures
///   prominence (`analyzeAndMarkMaxima`, l. 645) runs over the whole image. Only the final point is tested with
///   `roi.contains(x, y)` (l. 764) — for a mask ROI, the mask bit. So a maximum just outside the cell can still
///   suppress one inside it, and the result is not simply "whole-image maxima ∩ cell".
/// - Local maximum: no 8-neighbour strictly higher, and value ≠ the rectangle's minimum (l. 582–608).
/// - Sorting (l. 614–626): key = (Int32((v − min)·Float(2e9 / (max − min))) << 32) | offset, ascending; processed
///   from the highest key down, so equal values are visited in decreasing pixel offset.
/// - Flood fill (l. 666–735): neighbours in the order N, NE, E, SE, S, SW, W, NW; a neighbour already PROCESSED,
///   or higher than v0 + maxSortingError (= 1.1·(max − min)/2e9 in float, l. 523), disqualifies the maximum; a
///   neighbour with v ≥ v0 − Float(prominence) joins the area; a higher one within the sorting error restarts from it.
/// - The single output point is the EQUAL (same height) pixel nearest to the centroid of the equal pixels; ties go
///   to the earliest-listed pixel (l. 739–760). Output order = processing order (`xyCoordinates.addPoint`),
///   which `getSelectionCoordinates` returns unchanged.
/// - Not strict: the highest maximum is accepted even if nothing is `prominence` below it; `maximumPossible` needs
///   max > min within the rectangle (l. 506).
public enum MaximumFinder {
    public struct Point: Sendable, Hashable, Codable {
        public let x: Int
        public let y: Int
        public init(x: Int, y: Int) { self.x = x; self.y = y }
    }

    /// Reusable scratch memory for repeated calls on images of one size (one per thread; never shared between
    /// concurrent calls). `types` is all-zero between calls: each call clears only the pixels it marked.
    final class Workspace {
        let count: Int
        var types: [UInt8]
        var pList: [Int32]
        /// Offsets marked in `types` by the current call (candidates and flooded pixels), cleared on exit.
        var touched: [Int32] = []
        init(count: Int) {
            self.count = count
            types = [UInt8](repeating: 0, count: count)
            pList = [Int32](repeating: 0, count: count)
        }
    }

    /// The maxima ImageJ would put in the point selection, in `getSelectionCoordinates` order.
    /// - Parameters:
    ///   - prominence: the value the command parsed (see `MacroNumber.roundTrip`); negative is treated as 0.
    ///   - roi: the cell; nil = whole image. A mask of a different size, or with no pixel set, gives no maxima.
    /// - Returns: nil if cancelled.
    public static func findMaxima(_ image: Image2D<Float>, prominence: Double, roi: CellMask? = nil,
                                  isCancelled: () -> Bool = { false }) -> [Point]? {
        findMaxima(image, prominence: prominence, roi: roi,
                   workspace: Workspace(count: image.width * image.height), isCancelled: isCancelled)
    }

    static func findMaxima(_ image: Image2D<Float>, prominence: Double, roi: CellMask?, workspace: Workspace,
                           isCancelled: () -> Bool) -> [Point]? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else { return [] }
        precondition(workspace.count == width * height && workspace.types.count == workspace.count
                     && workspace.pList.count == workspace.count, "workspace must match the image size")
        let rect: (x0: Int, y0: Int, x1: Int, y1: Int)
        if let roi = roi {
            // ImageJ's ROI rectangle is the selection's bounding box: exactly `CellMask.bounds`.
            guard roi.width == width, roi.height == height, !roi.bounds.isEmpty else { return [] }
            rect = (roi.bounds.minX, roi.bounds.minY, roi.bounds.maxX, roi.bounds.maxY)
        } else {
            rect = (0, 0, width, height)
        }
        let tolerance = prominence < 0 ? 0 : prominence
        let px = image.pixels
        var types = workspace.types
        workspace.types = []                         // keep the buffer uniquely referenced while we mutate it
        var touched = workspace.touched
        workspace.touched = []
        defer {
            for t in touched { types[Int(t)] = 0 }   // leave the workspace all-zero for the next call
            touched.removeAll(keepingCapacity: true)
            workspace.types = types
            workspace.touched = touched
        }

        // Global min/max over the ROI rectangle.
        var globalMin = Float.greatestFiniteMagnitude
        var globalMax = -Float.greatestFiniteMagnitude
        for y in rect.y0..<rect.y1 {
            for x in rect.x0..<rect.x1 {
                let v = px[y * width + x]
                if globalMin > v { globalMin = v }
                if globalMax < v { globalMax = v }
            }
        }
        let maximumPossible = globalMax > globalMin
        guard maximumPossible else { return [] }

        // getSortedMaxPoints
        var maxPoints: [Int64] = []
        for y in rect.y0..<rect.y1 {
            if y % 50 == 0 && isCancelled() { return nil }
            let isInnerY = y != 0 && y != height - 1
            for x in rect.x0..<rect.x1 {
                let i = y * width + x
                let v = px[i]
                if v == globalMin { continue }
                var isMax = true
                let isInner = isInnerY && x != 0 && x != width - 1
                for d in 0..<8 where isInner || isWithin(x, y, d, width, height) {
                    let vNeighbor = px[(y + dirY[d]) * width + x + dirX[d]]
                    if vNeighbor > v {
                        isMax = false
                        break
                    }
                }
                if isMax {
                    types[i] = maximum
                    touched.append(Int32(i))
                    maxPoints.append(Int64(i))       // value filled in below, as ImageJ does in a second pass
                }
            }
        }
        let vFactor = Float(2e9 / Double(globalMax - globalMin))
        for j in 0..<maxPoints.count {
            let p = Int(maxPoints[j])
            let iValue = javaFloatToInt((px[p] - globalMin) * vFactor)
            maxPoints[j] = Int64(iValue) << 32 | Int64(p)
        }
        maxPoints.sort()
        let maxSortingError: Float = 1.1 * ((globalMax - globalMin) / 2e9)

        // analyzeAndMarkMaxima
        var result: [Point] = []
        let dirOffset = [-width, -width + 1, 1, width + 1, width, width - 1, -1, -width - 1]
        let fTolerance = Float(tolerance)
        let dirX = Self.dirX, dirY = Self.dirY
        let ok: Bool = image.pixels.withUnsafeBufferPointer { px -> Bool in
          types.withUnsafeMutableBufferPointer { types -> Bool in
           workspace.pList.withUnsafeMutableBufferPointer { pList -> Bool in
            var iMax = maxPoints.count - 1
            while iMax >= 0 {
                if iMax % 100 == 0 && isCancelled() { return false }
                var offset0 = Int(Int32(truncatingIfNeeded: maxPoints[iMax]))
                iMax -= 1
                if types[offset0] & processed != 0 { continue }
                var x0 = offset0 % width
                var y0 = offset0 / width
                var v0 = px[offset0]
                var sortingError: Bool
                repeat {
                    pList[0] = Int32(offset0)
                    types[offset0] |= (equal | listed)
                    var listLen = 1
                    var listI = 0
                    sortingError = false
                    var maxPossible = true
                    var xEqual = Double(x0)
                    var yEqual = Double(y0)
                    var nEqual = 1
                    repeat {
                        let offset = Int(pList[listI])
                        let x = offset % width
                        let y = offset / width
                        let isInner = (y != 0 && y != height - 1) && (x != 0 && x != width - 1)
                        for d in 0..<8 {
                            let offset2 = offset + dirOffset[d]
                            if (isInner || isWithin(x, y, d, width, height)) && (types[offset2] & listed) == 0 {
                                if types[offset2] & processed != 0 {
                                    maxPossible = false
                                    break
                                }
                                let x2 = x + dirX[d]
                                let y2 = y + dirY[d]
                                let v2 = px[offset2]
                                if v2 > v0 + maxSortingError {
                                    maxPossible = false
                                    break
                                } else if v2 >= v0 - fTolerance {
                                    if v2 > v0 {
                                        sortingError = true
                                        offset0 = offset2
                                        v0 = v2
                                        x0 = x2
                                        y0 = y2
                                    }
                                    pList[listLen] = Int32(offset2)
                                    touched.append(Int32(offset2))
                                    listLen += 1
                                    types[offset2] |= listed
                                    // (edge-maximum bookkeeping only matters with "exclude edge maxima": off)
                                    if v2 == v0 {
                                        types[offset2] |= equal
                                        xEqual += Double(x2)
                                        yEqual += Double(y2)
                                        nEqual += 1
                                    }
                                }
                            }
                        }
                        listI += 1
                    } while listI < listLen

                    if sortingError {
                        for k in 0..<listLen { types[Int(pList[k])] = 0 }
                    } else {
                        let resetMask: UInt8 = ~(maxPossible ? listed : (listed | equal))
                        xEqual /= Double(nEqual)
                        yEqual /= Double(nEqual)
                        var minDist2 = 1e20
                        var nearestI = 0
                        for k in 0..<listLen {
                            let offset = Int(pList[k])
                            let x = offset % width
                            let y = offset / width
                            types[offset] &= resetMask
                            types[offset] |= processed
                            if maxPossible {
                                types[offset] |= maxArea
                                if types[offset] & equal != 0 {
                                    let dist2 = (xEqual - Double(x)) * (xEqual - Double(x))
                                        + (yEqual - Double(y)) * (yEqual - Double(y))
                                    if dist2 < minDist2 {
                                        minDist2 = dist2
                                        nearestI = k
                                    }
                                }
                            }
                        }
                        if maxPossible {
                            let offset = Int(pList[nearestI])
                            types[offset] |= maxPoint
                            let x = offset % width
                            let y = offset / width
                            if roi?.contains(x: x, y: y) ?? true {
                                result.append(Point(x: x, y: y))
                            }
                        }
                    }
                } while sortingError
            }
            return true
           }
          }
        }
        return ok ? result : nil
    }

    // Pixel type bits (MaximumFinder.java l. 97–103).
    private static let maximum: UInt8 = 1
    private static let listed: UInt8 = 2
    private static let processed: UInt8 = 4
    private static let maxArea: UInt8 = 8
    private static let equal: UInt8 = 16
    private static let maxPoint: UInt8 = 32

    /// Directions clockwise from north (MaximumFinder.java l. 94–95).
    private static let dirX = [0, 1, 1, 1, 0, -1, -1, -1]
    private static let dirY = [-1, -1, 0, 1, 1, 1, 0, -1]

    @inline(__always)
    private static func isWithin(_ x: Int, _ y: Int, _ direction: Int, _ width: Int, _ height: Int) -> Bool {
        let xmax = width - 1, ymax = height - 1
        switch direction {
        case 0: return y > 0
        case 1: return x < xmax && y > 0
        case 2: return x < xmax
        case 3: return x < xmax && y < ymax
        case 4: return y < ymax
        case 5: return x > 0 && y < ymax
        case 6: return x > 0
        case 7: return x > 0 && y > 0
        default: return false
        }
    }

    /// Java's `(int)` cast of a float: truncation toward zero, saturating, NaN → 0.
    @inline(__always)
    static func javaFloatToInt(_ f: Float) -> Int32 {
        if f.isNaN { return 0 }
        if f >= 2_147_483_648 { return Int32.max }
        if f <= -2_147_483_648 { return Int32.min }
        return Int32(f.rounded(.towardZero))
    }
}
