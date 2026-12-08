import Foundation
import CoreGraphics
import ImageIO
import LIFKit

public enum ExportFormat: String, Codable, CaseIterable, Sendable {
    case jpeg, png, tiff8, tiffRaw
}

public enum ExportChannels: Codable, Equatable, Sendable {
    case composite
    /// One file per visible channel.
    case separate
    /// One montage of the visible channels (and the merge), as the split view shows it (`ExportOptions.panel`).
    case panel
}

public struct ExportOptions: Codable, Equatable, Sendable {
    public var format: ExportFormat = .jpeg
    public var jpegQuality: Double = 0.9
    public var scaleBar = true
    public var scale = 1
    public var channels: ExportChannels = .composite
    public var tintSeparateChannels = false
    /// Write the descriptive metadata (series name, objective, pixel size, channel names as JSON). Off drops
    /// it; the physical calibration (DPI for rendered images, the ImageJ description and resolution for raw
    /// TIFF) is always written because it is functional, not descriptive.
    public var embedMetadata = true
    /// Grey single channels, merge tile and labels of a `.panel` export (ignored otherwise).
    public var panel = PanelStyle()

    public init(format: ExportFormat = .jpeg, jpegQuality: Double = 0.9, scaleBar: Bool = true, scale: Int = 1,
                channels: ExportChannels = .composite, tintSeparateChannels: Bool = false,
                embedMetadata: Bool = true, panel: PanelStyle = PanelStyle()) {
        self.format = format
        self.jpegQuality = jpegQuality
        self.scaleBar = scaleBar
        self.scale = scale
        self.channels = channels
        self.tintSeparateChannels = tintSeparateChannels
        self.embedMetadata = embedMetadata
        self.panel = panel
    }

    enum CodingKeys: String, CodingKey {
        case format, jpegQuality, scaleBar, scale, channels, tintSeparateChannels, embedMetadata, panel
    }

    /// Missing keys keep their defaults, so options saved before a field existed still decode
    /// (`embedMetadata` is then on).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(ExportFormat.self, forKey: .format) ?? .jpeg
        jpegQuality = try c.decodeIfPresent(Double.self, forKey: .jpegQuality) ?? 0.9
        scaleBar = try c.decodeIfPresent(Bool.self, forKey: .scaleBar) ?? true
        scale = try c.decodeIfPresent(Int.self, forKey: .scale) ?? 1
        channels = try c.decodeIfPresent(ExportChannels.self, forKey: .channels) ?? .composite
        tintSeparateChannels = try c.decodeIfPresent(Bool.self, forKey: .tintSeparateChannels) ?? false
        embedMetadata = try c.decodeIfPresent(Bool.self, forKey: .embedMetadata) ?? true
        panel = (try? c.decodeIfPresent(PanelStyle.self, forKey: .panel)) ?? PanelStyle()
    }
}

public struct ExportDescription: Codable, Sendable {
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
    /// (25400 / pixel size in µm). With `embedMetadata` false no JSON, EXIF comment or PNG description is
    /// written; the DPI is kept, because it is the image's calibration rather than descriptive metadata.
    public static func writeRendered(_ image: CGImage, to url: URL, format: ExportFormat, quality: Double,
                                     description: ExportDescription, embedMetadata: Bool = true) throws {
        HeavyWorkProbe.note("export")
        let uti: String
        switch format {
        case .jpeg: uti = "public.jpeg"
        case .png: uti = "public.png"
        case .tiff8, .tiffRaw: uti = "public.tiff"
        }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, uti as CFString, 1, nil) else {
            throw LIFRenderError.exportFailed("cannot create \(uti) destination at \(url.path)")
        }
        let json: String? = try embedMetadata ? descriptionJSON(description) : nil
        var properties: [CFString: Any] = [:]
        if description.pixelSizeMicrons > 0, description.pixelSizeMicrons.isFinite {
            let dpi = 25400 / description.pixelSizeMicrons
            properties[kCGImagePropertyDPIWidth] = dpi
            properties[kCGImagePropertyDPIHeight] = dpi
        }
        switch format {
        case .jpeg:
            properties[kCGImageDestinationLossyCompressionQuality] = min(1, max(0, quality))
            if let json {
                properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFImageDescription: json]
                properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifUserComment: json]
            }
        case .png:
            if let json { properties[kCGImagePropertyPNGDictionary] = [kCGImagePropertyPNGDescription: json] }
        case .tiff8, .tiffRaw:
            if let json {
                properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFImageDescription: json]
                properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifUserComment: json]
            }
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: url)
            throw LIFRenderError.exportFailed("could not write \(url.lastPathComponent)")
        }
    }

    /// Writes a multi-page TIFF with one grey page per plane at native bit depth.
    /// 8-bit planes become 8-bit pages; 12/16-bit planes become 16-bit little-endian pages with the
    /// sample values stored as-is (a 12-bit value 4095 stays 4095, i.e. not rescaled to 65535).
    /// Pages read straight from each plane's (typically memory-mapped) bytes, with no copy.
    /// X/YResolution is written as pixels per µm (1 / pixel size), which is what ImageJ expects together
    /// with the `unit=micron` ImageJ-style description on the first page (`spacing=<z step>`). ImageIO
    /// chooses the ResolutionUnit tag itself (inch), so non-ImageJ readers will see a meaningless dpi.
    ///
    /// Metadata: with `embedMetadata` the description JSON goes into the first page's EXIF UserComment (the
    /// ImageDescription must stay ImageJ's own text). With it off the JSON is dropped, but the ImageJ
    /// description (`unit=micron`, `spacing=`) and the resolution stay: they are the calibration Fiji and QuPath
    /// measure with, i.e. functional, not descriptive metadata.
    public static func writeRawTIFF(planes: [LIFPlane], to url: URL, description: ExportDescription,
                                    embedMetadata: Bool = true) throws {
        HeavyWorkProbe.note("export")
        guard !planes.isEmpty else { throw LIFRenderError.invalidPlane("no planes to export") }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.tiff" as CFString,
                                                                planes.count, nil) else {
            throw LIFRenderError.exportFailed("cannot create TIFF destination at \(url.path)")
        }
        let pixelsPerMicron = description.pixelSizeMicrons > 0 && description.pixelSizeMicrons.isFinite
            ? 1 / description.pixelSizeMicrons : nil
        // No `images=`/`slices=`: ImageJ would then assume N contiguous planes after the first strip, but
        // ImageIO interleaves IFDs and strips. Without them ImageJ walks every IFD as the stack.
        var imageJ = "ImageJ=1.54\nchannels=\(planes.count)\nhyperstack=true\nmode=grayscale\nunit=micron\n"
        if let z = description.zStepMicrons { imageJ += "spacing=\(z)\n" }
        let json: String? = try embedMetadata ? descriptionJSON(description) : nil

        for (index, plane) in planes.enumerated() {
            let image = try greyImage(plane.packed())  // interleaved channels are written as packed planes
            var tiff: [CFString: Any] = [:]
            var page: [CFString: Any] = [:]
            if let perMicron = pixelsPerMicron {
                // ImageIO derives the TIFF X/YResolution tags from the DPI properties (it ignores
                // XResolution and ResolutionUnit in the TIFF dictionary), so the value is passed as
                // "DPI". ImageJ reads X/YResolution as pixels per `unit=` of the ImageDescription.
                page[kCGImagePropertyDPIWidth] = perMicron
                page[kCGImagePropertyDPIHeight] = perMicron
            }
            if index == 0 {
                tiff[kCGImagePropertyTIFFImageDescription] = imageJ
                if let json { page[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifUserComment: json] }
            }
            page[kCGImagePropertyTIFFDictionary] = tiff
            CGImageDestinationAddImage(destination, image, page as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: url)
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
        var used = Set<String>()
        return channelNames.map { name in
            var safe = String(name.unicodeScalars.map { scalar -> Character in
                scalar == "/" || scalar == "\\" || scalar == ":" || scalar.value == 0
                    || CharacterSet.whitespacesAndNewlines.contains(scalar) ? "-" : Character(scalar)
            })
            if safe.hasPrefix(".") { safe = "_" + safe.dropFirst() }
            if safe.isEmpty { safe = "channel" }
            var unique = safe
            var n = 2
            while used.contains(unique) { unique = "\(safe)-\(n)"; n += 1 }
            used.insert(unique)
            return URL(fileURLWithPath: stem.path + "-" + unique).appendingPathExtension(ext)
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
        do {
            guard let json = String(data: try encoder.encode(description), encoding: .utf8) else {
                throw LIFRenderError.exportFailed("description is not valid UTF-8")
            }
            return json
        } catch let error as LIFRenderError {
            throw error
        } catch {
            throw LIFRenderError.exportFailed("cannot encode description: \(error)")
        }
    }

    private static func greyImage(_ plane: LIFPlane) throws -> CGImage {
        guard plane.width > 0, plane.height > 0, plane.bytesPerSample == 1 || plane.bytesPerSample == 2,
              plane.rowBytes >= plane.width * plane.bytesPerSample,
              plane.data.count >= (plane.height - 1) * plane.rowBytes + plane.width * plane.bytesPerSample else {
            throw LIFRenderError.invalidPlane("inconsistent plane \(plane.width)x\(plane.height)")
        }
        // No copy: a sequential provider reads on demand from the plane's own bytes, so the (mapped)
        // file pages are not duplicated and ImageIO retaining every page until finalize costs no extra
        // memory. `withUnsafeBytes` starts at the slice's first byte, as `rowBytes` rows require.
        guard let provider = PlaneBytes(plane).makeProvider() else {
            throw LIFRenderError.exportFailed("cannot create data provider")
        }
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

/// Serves a plane's bytes (`rowBytes * height`, zero-padded past the end of the last short row)
/// to a `CGDataProvider` without copying them.
private final class PlaneBytes {
    let data: Data
    let total: Int
    var position = 0

    init(_ plane: LIFPlane) {
        data = plane.data
        total = plane.rowBytes * plane.height
    }

    func makeProvider() -> CGDataProvider? {
        var callbacks = CGDataProviderSequentialCallbacks(
            version: 0,
            getBytes: { info, buffer, count in
                let box = Unmanaged<PlaneBytes>.fromOpaque(info!).takeUnretainedValue()
                let n = max(0, min(count, box.total - box.position))
                let available = max(0, min(n, box.data.count - box.position))
                box.data.withUnsafeBytes { raw in
                    if available > 0 {
                        buffer.copyMemory(from: raw.baseAddress! + box.position, byteCount: available)
                    }
                }
                if n > available { (buffer + available).initializeMemory(as: UInt8.self, repeating: 0, count: n - available) }
                box.position += n
                return n
            },
            skipForward: { info, count in
                let box = Unmanaged<PlaneBytes>.fromOpaque(info!).takeUnretainedValue()
                let n = max(0, min(Int(count), box.total - box.position))
                box.position += n
                return off_t(n)
            },
            rewind: { info in
                Unmanaged<PlaneBytes>.fromOpaque(info!).takeUnretainedValue().position = 0
            },
            releaseInfo: { info in
                Unmanaged<PlaneBytes>.fromOpaque(info!).release()
            })
        return CGDataProvider(sequentialInfo: Unmanaged.passRetained(self).toOpaque(), callbacks: &callbacks)
    }
}
