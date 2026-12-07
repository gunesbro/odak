import Foundation

public enum LIFDimensionID: Int, Sendable {
    case x = 1, y = 2, z = 3, t = 4, lambda = 5, rotation = 6, xt = 7, tslice = 8, mosaic = 10
}

public struct LIFDimension: Equatable, Sendable {
    public let id: LIFDimensionID
    public let count: Int
    /// Metres, whole axis (first to last pixel centre).
    public let length: Double
    public let bytesInc: Int

    public init(id: LIFDimensionID, count: Int, length: Double, bytesInc: Int) {
        self.id = id
        self.count = count
        self.length = length
        self.bytesInc = bytesInc
    }
}

public enum LUTPreset: String, CaseIterable, Codable, Sendable {
    case red, green, blue, cyan, magenta, yellow, grey
}

public struct LIFChannel: Equatable, Sendable {
    public let index: Int
    public let bitDepth: Int
    public let bytesPerSample: Int
    public let bytesInc: Int
    /// 0 grey, 1 R, 2 G, 3 B
    public let tag: Int
    public let lutName: String
    public let defaultLUT: LUTPreset

    public init(index: Int, bitDepth: Int, bytesPerSample: Int, bytesInc: Int, tag: Int, lutName: String, defaultLUT: LUTPreset) {
        self.index = index
        self.bitDepth = bitDepth
        self.bytesPerSample = bytesPerSample
        self.bytesInc = bytesInc
        self.tag = tag
        self.lutName = lutName
        self.defaultLUT = defaultLUT
    }
}

public struct LIFMetadata: Equatable, Codable, Sendable {
    public var objective: String?
    public var magnification: Double?
    public var numericalAperture: Double?
    public var zoom: Double?
    public var pinholeAiry: Double?
    /// Immersion medium as the objective settings state it (e.g. "OIL"), when present.
    public var immersion: String?
    public var lasers: [String]
    public var systemType: String?
    public var microscopeModel: String?
    public var acquisitionDate: Date?

    public init(objective: String? = nil, magnification: Double? = nil, numericalAperture: Double? = nil,
                zoom: Double? = nil, pinholeAiry: Double? = nil, lasers: [String] = [],
                systemType: String? = nil, microscopeModel: String? = nil, acquisitionDate: Date? = nil,
                immersion: String? = nil) {
        self.objective = objective
        self.magnification = magnification
        self.numericalAperture = numericalAperture
        self.zoom = zoom
        self.pinholeAiry = pinholeAiry
        self.lasers = lasers
        self.systemType = systemType
        self.microscopeModel = microscopeModel
        self.acquisitionDate = acquisitionDate
        self.immersion = immersion
    }
}

public struct PixelSize: Equatable, Codable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct LIFSeries: Identifiable, Equatable, Sendable {
    public let id: Int
    public let name: String
    /// Folder names (ancestor Elements below the document's top Element).
    public let path: [String]
    public let memoryBlockName: String
    public let memorySize: Int
    public let width: Int
    public let height: Int
    /// Z, >= 1
    public let depth: Int
    /// T, >= 1
    public let frames: Int
    public let tiles: Int
    public let channels: [LIFChannel]
    public let dimensions: [LIFDimension]
    public let pixelSizeMicrons: PixelSize
    public let zStepMicrons: Double?
    public let metadata: LIFMetadata

    public init(id: Int, name: String, path: [String], memoryBlockName: String, memorySize: Int,
                width: Int, height: Int, depth: Int, frames: Int, tiles: Int,
                channels: [LIFChannel], dimensions: [LIFDimension],
                pixelSizeMicrons: PixelSize, zStepMicrons: Double?, metadata: LIFMetadata) {
        self.id = id
        self.name = name
        self.path = path
        self.memoryBlockName = memoryBlockName
        self.memorySize = memorySize
        self.width = width
        self.height = height
        self.depth = depth
        self.frames = frames
        self.tiles = tiles
        self.channels = channels
        self.dimensions = dimensions
        self.pixelSizeMicrons = pixelSizeMicrons
        self.zStepMicrons = zStepMicrons
        self.metadata = metadata
    }
}
