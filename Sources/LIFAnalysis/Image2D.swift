import LIFKit

/// A row-major 2D image of samples. Analysis works on `Image2D<Float>` holding the raw stored values
/// (no rescaling), whatever the file's bit depth or pixel stride.
public struct Image2D<T: Sendable>: Sendable {
    public let width: Int
    public let height: Int
    public var pixels: [T]

    public init(width: Int, height: Int, pixels: [T]) {
        precondition(width >= 0 && height >= 0 && pixels.count == width * height, "pixel count must match size")
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public init(width: Int, height: Int, repeating value: T) {
        self.init(width: width, height: height, pixels: Array(repeating: value, count: width * height))
    }

    @inlinable
    public subscript(x: Int, y: Int) -> T {
        get { pixels[y * width + x] }
        set { pixels[y * width + x] = newValue }
    }
}

extension Image2D: Equatable where T: Equatable {}

public extension Image2D where T == Float {
    /// The plane's raw sample values (8-, 12- or 16-bit, planar or pixel-interleaved), unscaled.
    init(plane: LIFPlane) {
        var pixels = [Float](repeating: 0, count: plane.width * plane.height)
        for y in 0..<plane.height {
            for x in 0..<plane.width {
                pixels[y * plane.width + x] = Float(plane.sample(x: x, y: y))
            }
        }
        self.init(width: plane.width, height: plane.height, pixels: pixels)
    }
}

/// An integer pixel rectangle, half-open: x in `minX..<maxX`, y in `minY..<maxY`.
public struct PixelRect: Sendable, Equatable, Codable {
    public var minX, minY, maxX, maxY: Int
    public init(minX: Int, minY: Int, maxX: Int, maxY: Int) {
        self.minX = minX; self.minY = minY; self.maxX = maxX; self.maxY = maxY
    }
    public var width: Int { max(0, maxX - minX) }
    public var height: Int { max(0, maxY - minY) }
    public var isEmpty: Bool { width == 0 || height == 0 }
}

/// One cell (or nucleus): its bounding box in the image plus a bit mask local to that box — ImageJ's
/// rectangle-plus-mask ROI model. Memory is proportional to the cell, not the image. `id` is stable
/// across edits; it is the number shown on the image and in the results table.
public struct CellMask: Sendable, Equatable {
    public let id: Int
    /// Size of the image the mask belongs to.
    public let width: Int
    public let height: Int
    /// Tight bounding box of the set pixels (empty for an empty mask).
    public private(set) var bounds: PixelRect
    /// Row-major bits of the bounding box: `bounds.width * bounds.height` entries.
    public private(set) var localBits: [Bool]
    public private(set) var area: Int

    /// From a bounding box and its local bits. The box is tightened to the set pixels.
    public init(id: Int, width: Int, height: Int, bounds: PixelRect, localBits: [Bool]) {
        precondition(localBits.count == bounds.width * bounds.height, "local mask size must match its bounds")
        precondition(bounds.minX >= 0 && bounds.minY >= 0 && bounds.maxX <= width && bounds.maxY <= height,
                     "bounds must lie inside the image")
        self.id = id
        self.width = width
        self.height = height
        var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min, count = 0
        let boxWidth = bounds.width
        for index in localBits.indices where localBits[index] {
            let x = index % boxWidth, y = index / boxWidth
            if x < minX { minX = x }
            if x > maxX { maxX = x }
            if y < minY { minY = y }
            if y > maxY { maxY = y }
            count += 1
        }
        area = count
        guard count > 0 else {
            self.bounds = PixelRect(minX: 0, minY: 0, maxX: 0, maxY: 0)
            self.localBits = []
            return
        }
        if minX == 0, minY == 0, maxX == bounds.width - 1, maxY == bounds.height - 1 {
            self.bounds = bounds
            self.localBits = localBits
        } else {
            let tightWidth = maxX - minX + 1, tightHeight = maxY - minY + 1
            var tight = [Bool](repeating: false, count: tightWidth * tightHeight)
            for y in 0..<tightHeight {
                for x in 0..<tightWidth {
                    tight[y * tightWidth + x] = localBits[(y + minY) * boxWidth + (x + minX)]
                }
            }
            self.bounds = PixelRect(minX: bounds.minX + minX, minY: bounds.minY + minY,
                                    maxX: bounds.minX + maxX + 1, maxY: bounds.minY + maxY + 1)
            self.localBits = tight
        }
    }

    /// From image-sized row-major bits (`width * height` entries).
    public init(id: Int, width: Int, height: Int, bits: [Bool]) {
        precondition(bits.count == width * height, "mask size must match")
        self.init(id: id, width: width, height: height,
                  bounds: PixelRect(minX: 0, minY: 0, maxX: width, maxY: height), localBits: bits)
    }

    /// Image-sized row-major bits. Allocates `width * height` entries on every read — use `contains`,
    /// `bounds` and `localBits` in loops; this exists for tests and one-off conversions.
    public var bits: [Bool] {
        get {
            var full = [Bool](repeating: false, count: width * height)
            let boxWidth = bounds.width
            for y in 0..<bounds.height {
                for x in 0..<boxWidth where localBits[y * boxWidth + x] {
                    full[(y + bounds.minY) * width + (x + bounds.minX)] = true
                }
            }
            return full
        }
        set { self = CellMask(id: id, width: width, height: height, bits: newValue) }
    }

    @inlinable
    public func contains(x: Int, y: Int) -> Bool {
        x >= bounds.minX && y >= bounds.minY && x < bounds.maxX && y < bounds.maxY
            && localBits[(y - bounds.minY) * (bounds.maxX - bounds.minX) + (x - bounds.minX)]
    }
}
