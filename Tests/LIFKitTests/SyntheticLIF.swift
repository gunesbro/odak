import Foundation

/// Builds minimal in-memory LIF files for tests.
enum SyntheticLIF {
    static func make(xml: String, blocks: [(name: String, bytes: Data)]) -> Data {
        var out = Data()
        let xmlUnits = Array(xml.utf16)
        out.append(int32: 0x70)
        out.append(int32: Int32(1 + 4 + xmlUnits.count * 2))
        out.append(0x2a)
        out.append(int32: Int32(xmlUnits.count))
        out.append(utf16: xmlUnits)
        for block in blocks {
            let nameUnits = Array(block.name.utf16)
            out.append(int32: 0x70)
            out.append(int32: Int32(1 + 8 + 1 + 4 + nameUnits.count * 2))
            out.append(0x2a)
            out.append(int64: Int64(block.bytes.count))
            out.append(0x2a)
            out.append(int32: Int32(nameUnits.count))
            out.append(utf16: nameUnits)
            out.append(block.bytes)
        }
        return out
    }
}

private extension Data {
    mutating func append(int32 v: Int32) {
        let u = UInt32(bitPattern: v)
        for i in 0..<4 { append(UInt8((u >> UInt32(8 * i)) & 0xff)) }
    }

    mutating func append(int64 v: Int64) {
        let u = UInt64(bitPattern: v)
        for i in 0..<8 { append(UInt8((u >> UInt64(8 * i)) & 0xff)) }
    }

    mutating func append(utf16 units: [UInt16]) {
        for u in units {
            append(UInt8(u & 0xff))
            append(UInt8(u >> 8))
        }
    }
}
