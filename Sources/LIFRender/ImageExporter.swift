import Foundation
import CoreGraphics
import ImageIO
import LIFKit

public enum ExportFormat: String, Codable, CaseIterable {
    case jpeg, png, tiff8, tiffRaw
}

public enum ExportChannels: Codable, Equatable {
    case composite
    /// One file per visible channel.
    case separate
}

public struct ExportOptions: Codable, Equatable {
    public var format: ExportFormat = .jpeg
    public var jpegQuality: Double = 0.9
    public var scaleBar = true
    public var scale = 1
    public var channels: ExportChannels = .composite
    public var tintSeparateChannels = false

    public init(format: ExportFormat = .jpeg, jpegQuality: Double = 0.9, scaleBar: Bool = true, scale: Int = 1,
                channels: ExportChannels = .composite, tintSeparateChannels: Bool = false) {
        self.format = format
        self.jpegQuality = jpegQuality
        self.scaleBar = scaleBar
        self.scale = scale
        self.channels = channels
        self.tintSeparateChannels = tintSeparateChannels
    }
}

public struct ExportDescription: Codable {
    public var seriesName: String
    public var objective: String?
    public var pixelSizeMicrons: Double
    public var zStepMicrons: Double?
    public var channelNames: [String]

    public init(seriesName: String, objective: String? = nil, pixelSizeMicrons: Double,
                zStepMicrons: Double? = nil, channelNames: [String]) {
        self.seriesName = seriesName
        self.objective = objective
        self.pixelSizeMicrons = pixelSizeMicrons
        self.zStepMicrons = zStepMicrons
        self.channelNames = channelNames
    }
}

/// Image file export through ImageIO. No UI frameworks; safe off the main thread. Holds no state.
public enum ImageExporter {
    /// Writes a rendered 8-bit image as JPEG, PNG or 8-bit TIFF (`.tiffRaw` is written as 8-bit TIFF here;
    /// use `writeRawTIFF` for native-depth planes). The description is stored as JSON (TIFF ImageDescription
    /// and EXIF UserComment for JPEG/TIFF, PNG Description for PNG) and the physical resolution as DPI
    /// (25400 / pixel size in µm).
    public static func writeRendered(_ image: CGImage, to url: URL, format: ExportFormat, quality: Double,
                                     description: ExportDescription) throws {
        let uti: String
        switch format {
        case .jpeg: uti = "public.jpeg"
        case .png: uti = "public.png"
        case .tiff8, .tiffRaw: uti = "public.tiff"
        }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, uti as CFString, 1, nil) else {
            throw LIFRenderError.exportFailed("cannot create \(uti) destination at \(url.path)")
        }
        let json = try descriptionJSON(description)
        var properties: [CFString: Any] = [:]
        if description.pixelSizeMicrons > 0, description.pixelSizeMicrons.isFinite {
            let dpi = 25400 / description.pixelSizeMicrons
            properties[kCGImagePropertyDPIWidth] = dpi
            properties[kCGImagePropertyDPIHeight] = dpi
        }
        switch format {
        case .jpeg:
            properties[kCGImageDestinationLossyCompressionQuality] = min(1, max(0, quality))
            properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFImageDescription: json]
            properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifUserComment: json]
        case .png:
            properties[kCGImagePropertyPNGDictionary] = [kCGImagePropertyPNGDescription: json]
        case .tiff8, .tiffRaw:
            properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFImageDescription: json]
            properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifUserComment: json]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw LIFRenderError.exportFailed("could not write \(url.lastPathComponent)")
        }
    }

    /// Writes a multi-page TIFF with one grey page per plane at native bit depth.
    /// 8-bit planes become 8-bit pages; 12/16-bit planes become 16-bit little-endian pages with the
    /// sample values stored as-is (a 12-bit value 4095 stays 4095, i.e. not rescaled to 65535).
    /// Each page is built from a private copy of its plane (one plane copied at a time).
    /// X/YResolution is written as pixels per µm (1 / pixel size), which is what ImageJ expects together
    /// with the `unit=micron` ImageJ-style description on the first page (`spacing=<z step>`). ImageIO
    /// chooses the TIFF ResolutionUnit tag itself (it may report inch), so other readers should use
    /// the JSON-free ImageJ description rather than the unit tag.
    public static func writeRawTIFF(planes: [LIFPlane], to url: URL, description: ExportDescription) throws {
        guard !planes.isEmpty else { throw LIFRenderError.invalidPlane("no planes to export") }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.tiff" as CFString,
                                                                planes.count, nil) else {
            throw LIFRenderError.exportFailed("cannot create TIFF destination at \(url.path)")
        }
        let pixelsPerMicron = description.pixelSizeMicrons > 0 && description.pixelSizeMicrons.isFinite
            ? 1 / description.pixelSizeMicrons : nil
        let spacing = description.zStepMicrons.map { String($0) } ?? "0"
        let imageJ = "ImageJ=1.54\nimages=\(planes.count)\nchannels=\(planes.count)\nslices=1\n"
            + "hyperstack=true\nunit=micron\nspacing=\(spacing)\n"

        for (index, plane) in planes.enumerated() {
            let image = try greyImage(plane)
            var tiff: [CFString: Any] = [:]
            var page: [CFString: Any] = [:]
            if let perMicron = pixelsPerMicron {
                // ImageIO derives the TIFF X/YResolution tags from the DPI properties (it ignores
                // XResolution in the TIFF dictionary), so the value is passed as "DPI". ImageJ reads
                // X/YResolution as pixels per `unit=` of the ImageDescription, i.e. pixels per µm.
                page[kCGImagePropertyDPIWidth] = perMicron
                page[kCGImagePropertyDPIHeight] = perMicron
                tiff[kCGImagePropertyTIFFResolutionUnit] = 1
            }
            if index == 0 { tiff[kCGImagePropertyTIFFImageDescription] = imageJ }
            page[kCGImagePropertyTIFFDictionary] = tiff
            CGImageDestinationAddImage(destination, image, page as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else {
            throw LIFRenderError.exportFailed("could not write \(url.lastPathComponent)")
        }
    }

    /// Composite → `[base]`. Separate → one URL per channel: `<base>-<channel>.<ext>` (the extension of
    /// `base`, or of the format when `base` has none). Channel names have `/`, `:` and whitespace
    /// replaced by `-`.
    public static func outputURLs(base: URL, options: ExportOptions, channelNames: [String]) -> [URL] {
        guard options.channels == .separate else { return [base] }
        let ext = base.pathExtension.isEmpty ? fileExtension(for: options.format) : base.pathExtension
        let stem = base.deletingPathExtension()
        return channelNames.map { name in
            let safe = String(name.unicodeScalars.map { scalar -> Character in
                scalar == "/" || scalar == ":" || CharacterSet.whitespacesAndNewlines.contains(scalar) ? "-" : Character(scalar)
            })
            return URL(fileURLWithPath: stem.path + "-" + safe).appendingPathExtension(ext)
        }
    }

    // MARK: - Helpers

    static func fileExtension(for format: ExportFormat) -> String {
        switch format {
        case .jpeg: return "jpg"
        case .png: return "png"
        case .tiff8, .tiffRaw: return "tif"
        }
    }

    private static func descriptionJSON(_ description: ExportDescription) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let json = String(data: try encoder.encode(description), encoding: .utf8) else {
            throw LIFRenderError.exportFailed("description is not valid UTF-8")
        }
        return json
    }

    private static func greyImage(_ plane: LIFPlane) throws -> CGImage {
        guard plane.width > 0, plane.height > 0, plane.bytesPerSample == 1 || plane.bytesPerSample == 2,
              plane.rowBytes >= plane.width * plane.bytesPerSample,
              plane.data.count >= (plane.height - 1) * plane.rowBytes + plane.width * plane.bytesPerSample else {
            throw LIFRenderError.invalidPlane("inconsistent plane \(plane.width)x\(plane.height)")
        }
        // `Data(_:)` rebases the slice to startIndex 0 and copies just this plane.
        let copy = Data(plane.data)
        guard let provider = CGDataProvider(data: copy as CFData) else { throw LIFRenderError.textureFailed }
        let bits = plane.bytesPerSample * 8
        let info: CGBitmapInfo = plane.bytesPerSample == 2 ? .byteOrder16Little : []
        guard let image = CGImage(width: plane.width, height: plane.height, bitsPerComponent: bits,
                                  bitsPerPixel: bits, bytesPerRow: plane.rowBytes,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: info, provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw LIFRenderError.invalidPlane("cannot build a \(bits)-bit grey image")
        }
        return image
    }
}
