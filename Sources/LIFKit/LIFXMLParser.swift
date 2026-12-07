import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

public enum LIFXMLParser {
    public static func series(from xml: String) throws -> [LIFSeries] {
        let delegate = SeriesBuilder()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.delegate = delegate
        let ok = parser.parse()
        if !ok || delegate.failure != nil || delegate.unbalanced {
            let msg = parser.parserError?.localizedDescription ?? delegate.failure ?? "mismatched or unclosed tags"
            throw LIFError.badXML(msg)
        }
        return delegate.result
    }
}

private final class SeriesBuilder: NSObject, XMLParserDelegate {
    private struct Frame {
        var name: String
        var depth: Int          // tag-stack count right after the Element tag was pushed
        var path: [String]
        var memoryName = ""
        var memorySize = 0
        var hasImage = false
        var channels: [LIFChannel] = []
        var dims: [LIFDimension] = []
        var meta = LIFMetadata()
        var sawSettings = false
    }

    private(set) var result: [LIFSeries] = []
    private(set) var failure: String?
    private(set) var mismatched = false
    var unbalanced: Bool { mismatched || !tags.isEmpty }
    private var tags: [String] = []
    private var frames: [Frame] = []
    private var nextID = 0

    private static let imagePath = ["Data", "Image", "ImageDescription"]

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes a: [String: String] = [:]) {
        tags.append(elementName)
        let c = tags.count

        if elementName == "Element" {
            if frames.isEmpty {
                if c <= 2 { frames.append(Frame(name: a["Name"] ?? "", depth: c, path: [])) }
            } else if let f = frames.last, f.depth == c - 2, tags[c - 2] == "Children" {
                // Path excludes the document's outermost Element.
                var path = f.path
                if frames.count > 1 { path.append(f.name) }
                frames.append(Frame(name: a["Name"] ?? "", depth: c, path: path))
            }
            return
        }

        guard var f = frames.last else { return }
        let rel = c - f.depth
        defer { frames[frames.count - 1] = f }

        if let model = a["MicroscopeModel"], !model.isEmpty, f.meta.microscopeModel == nil {
            f.meta.microscopeModel = model
        }

        if let sys = a["SystemTypeName"], !sys.isEmpty, f.meta.systemType == nil {
            f.meta.systemType = sys
        }

        switch elementName {
        case "Memory" where rel == 1:
            f.memoryName = a["MemoryBlockID"] ?? ""
            f.memorySize = Int(a["Size"] ?? "") ?? 0
        case "Image" where rel == 2 && tags[f.depth] == "Data":
            f.hasImage = true
        case "ChannelDescription" where rel == 5 && Array(tags[f.depth..<(c - 2)]) == Self.imagePath:
            let bits = Int(a["Resolution"] ?? "") ?? 8
            let tag = Int(a["ChannelTag"] ?? "") ?? 0
            let lut = a["LUTName"] ?? ""
            let index = f.channels.count
            f.channels.append(LIFChannel(
                index: index, bitDepth: bits, bytesPerSample: (bits + 7) / 8,
                bytesInc: Int(a["BytesInc"] ?? "") ?? 0, tag: tag, lutName: lut,
                defaultLUT: Self.preset(lutName: lut, tag: tag, index: index)))
        case "DimensionDescription" where rel == 5 && Array(tags[f.depth..<(c - 2)]) == Self.imagePath:
            if let idRaw = Int(a["DimID"] ?? ""), let id = LIFDimensionID(rawValue: idRaw) {
                f.dims.append(LIFDimension(
                    id: id, count: Int(a["NumberOfElements"] ?? "") ?? 0,
                    length: Double(a["Length"] ?? "") ?? 0, bytesInc: Int(a["BytesInc"] ?? "") ?? 0))
            }
        case "ATLConfocalSettingDefinition" where !f.sawSettings:
            f.sawSettings = true
            f.meta.objective = a["ObjectiveName"]
            f.meta.magnification = a["Magnification"].flatMap(Double.init)
            f.meta.numericalAperture = a["NumericalAperture"].flatMap(Double.init)
            f.meta.zoom = a["Zoom"].flatMap(Double.init)
            f.meta.pinholeAiry = (a["PinholeAiry"] ?? a["Pinhole"]).flatMap(Double.init)
            if let immersion = a["Immersion"]?.trimmingCharacters(in: .whitespaces), !immersion.isEmpty {
                f.meta.immersion = immersion
            }
        case "Laser":
            if let n = a["LaserName"], !n.isEmpty, !f.meta.lasers.contains(n) {
                f.meta.lasers.append(n)
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        failure = parseError.localizedDescription
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        defer { if !tags.isEmpty { tags.removeLast() } }
        if tags.last != elementName { mismatched = true; return }
        guard elementName == "Element", let f = frames.last, f.depth == tags.count else { return }
        frames.removeLast()
        guard f.hasImage,
              let x = f.dims.first(where: { $0.id == .x }),
              let y = f.dims.first(where: { $0.id == .y }) else { return }
        let z = f.dims.first(where: { $0.id == .z })
        let t = f.dims.first(where: { $0.id == .t })
        let m = f.dims.first(where: { $0.id == .mosaic })
        result.append(LIFSeries(
            id: nextID, name: f.name, path: f.path,
            memoryBlockName: f.memoryName, memorySize: f.memorySize,
            width: x.count, height: y.count,
            depth: max(z?.count ?? 1, 1), frames: max(t?.count ?? 1, 1), tiles: max(m?.count ?? 1, 1),
            channels: f.channels, dimensions: f.dims,
            pixelSizeMicrons: PixelSize(x: Self.micronsPerStep(x), y: Self.micronsPerStep(y)),
            zStepMicrons: (z?.count ?? 0) > 1 ? z.map(Self.micronsPerStep) : nil,
            metadata: f.meta))
        nextID += 1
    }

    /// Leica `Length` spans first-to-last pixel centre, so step = length / (count - 1).
    private static func micronsPerStep(_ d: LIFDimension) -> Double {
        (d.count > 1 ? d.length / Double(d.count - 1) : d.length) * 1e6
    }

    private static func preset(lutName: String, tag: Int, index: Int) -> LUTPreset {
        let n = lutName.trimmingCharacters(in: .whitespaces).lowercased()
        if n == "gray" { return .grey }
        if let p = LUTPreset(rawValue: n) { return p }
        switch tag {
        case 1: return .red
        case 2: return .green
        case 3: return .blue
        default:
            let cycle: [LUTPreset] = [.red, .green, .blue, .cyan, .magenta, .yellow, .grey]
            return cycle[index % cycle.count]
        }
    }
}
