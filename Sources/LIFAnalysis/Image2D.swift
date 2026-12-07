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

/// One cell (or nucleus) as an image-sized bit mask. `id` is stable across edits; it is the number shown
/// on the image and in the results table.
public struct CellMask: Sendable, Equatable {
    public let id: Int
    public let width: Int
    public let height: Int
    /// Row-major, `width * height` entries.
    public var bits: [Bool]

    public init(id: Int, width: Int, height: Int, bits: [Bool]) {
        precondition(bits.count == width * height, "mask size must match")
        self.id = id
        self.width = width
        self.height = height
        self.bits = bits
    }

    public var area: Int { bits.reduce(0) { $1 ? $0 + 1 : $0 } }

    @inlinable
    public func contains(x: Int, y: Int) -> Bool {
        x >= 0 && y >= 0 && x < width && y < height && bits[y * width + x]
    }
}
