import Foundation

public struct LIFMemoryBlock: Equatable, Sendable {
    public let name: String
    public let offset: Int
    public let size: Int

    public init(name: String, offset: Int, size: Int) {
        self.name = name
        self.offset = offset
        self.size = size
    }
}

public struct LIFContainer {
    public let headerXML: String
    /// Memory blocks keyed by name. Offsets are relative to the start of the parsed `Data`.
    public let blocks: [String: LIFMemoryBlock]

    private static let magic: UInt8 = 0x70
    private static let marker: UInt8 = 0x2a

    /// Parses the container structure. Payload bytes are not copied; only offsets and sizes are recorded.
    public static func parse(_ data: Data) throws -> LIFContainer {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> LIFContainer in
            var r = Reader(raw)

            // Header: Int32 0x70, Int32 length, 0x2a, Int32 nChars, UTF-16LE XML.
            guard raw.count >= 9, r.peekInt32(at: 0) == Int32(magic) else { throw LIFError.notALIF }
            r.pos = 4
            _ = try r.readInt32()  // block length (unused)
            guard try r.readByte() == marker else { throw LIFError.notALIF }
            let xmlChars = try r.readInt32()
            guard xmlChars >= 0 else { throw LIFError.badBlockHeader(at: r.pos - 4) }
            let xml = try r.readUTF16(codeUnits: Int(xmlChars))

            // A file cut short (an interrupted copy) keeps every block before the cut: an incomplete trailing
            // block header ends the list, and a payload that runs past the end is recorded with the bytes that
            // are there, so `LIFFile` reports only the affected series as truncated (Review Focus 4).
            var blocks: [String: LIFMemoryBlock] = [:]
            scan: while r.pos < raw.count {
                let start = r.pos
                let name: String, size: Int64
                do {
                    guard try r.readInt32() == Int32(magic) else { throw LIFError.badBlockHeader(at: start) }
                    _ = try r.readInt32()  // block length (unused)
                    guard try r.readByte() == marker else { throw LIFError.badBlockHeader(at: start) }
                    size = try r.readInt64()
                    guard size >= 0, size <= Int64(Int.max) else { throw LIFError.badBlockHeader(at: start) }
                    guard try r.readByte() == marker else { throw LIFError.badBlockHeader(at: start) }
                    let nameChars = try r.readInt32()
                    guard nameChars >= 0 else { throw LIFError.badBlockHeader(at: start) }
                    name = try r.readUTF16(codeUnits: Int(nameChars))
                } catch LIFError.truncated(at: _) {
                    break scan
                }
                let payloadOffset = r.pos
                let present = min(Int(size), raw.count - payloadOffset)
                r.pos += present
                blocks[name] = LIFMemoryBlock(name: name, offset: payloadOffset, size: present)
            }
            return LIFContainer(headerXML: xml, blocks: blocks)
        }
    }
}

private struct Reader {
    let buf: UnsafeRawBufferPointer
    var pos = 0

    init(_ buf: UnsafeRawBufferPointer) { self.buf = buf }

    private func need(_ n: Int) throws {
        guard n >= 0, n <= buf.count - pos else { throw LIFError.truncated(at: pos) }
    }

    func peekInt32(at offset: Int) -> Int32? {
        guard offset >= 0, offset + 4 <= buf.count else { return nil }
        return Int32(bitPattern: UInt32(buf[offset])
            | UInt32(buf[offset + 1]) << 8
            | UInt32(buf[offset + 2]) << 16
            | UInt32(buf[offset + 3]) << 24)
    }

    mutating func readByte() throws -> UInt8 {
        try need(1)
        defer { pos += 1 }
        return buf[pos]
    }

    mutating func readInt32() throws -> Int32 {
        try need(4)
        defer { pos += 4 }
        return peekInt32(at: pos)!
    }

    mutating func readInt64() throws -> Int64 {
        try need(8)
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(buf[pos + i]) << UInt64(8 * i) }
        pos += 8
        return Int64(bitPattern: v)
    }

    mutating func readUTF16(codeUnits: Int) throws -> String {
        guard codeUnits <= (buf.count - pos) / 2 else { throw LIFError.truncated(at: pos) }
        var units = [UInt16]()
        units.reserveCapacity(codeUnits)
        for i in 0..<codeUnits {
            units.append(UInt16(buf[pos + 2 * i]) | UInt16(buf[pos + 2 * i + 1]) << 8)
        }
        pos += codeUnits * 2
        return String(decoding: units, as: UTF16.self)
    }
}
