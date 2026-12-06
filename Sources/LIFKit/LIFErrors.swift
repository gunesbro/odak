import Foundation

public enum LIFError: Error, Equatable, Sendable {
    case notALIF
    case truncated(at: Int)
    case badBlockHeader(at: Int)
    case missingBlock(String)
    case badXML(String)
    case outOfRange(String)
}
