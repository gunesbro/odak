import Foundation
import LIFKit
import LIFMCP
import LIFRender
import LIFAnalysis

/// An operational failure the model should read and recover from (file not found, z out of range, unwritable
/// folder, …). `ViewerMCPHost` returns it as `ToolResult(isError: true)` with `message`, a clear English
/// sentence; protocol problems (malformed arguments) are `MCPError`s instead.
public struct ToolFailure: Error, LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// English sentences for the errors the viewer can meet, for agents (always English, whatever the UI
/// language). Never `String(describing:)` of an internal type: the raw detail is not part of the sentence.
public enum ToolErrorText {
    public static func sentence(for error: any Error) -> String {
        switch error {
        case let failure as ToolFailure: return failure.message
        case let error as AnalysisError: return error.message
        case let error as PunctaError: return AnalysisError(error).message
        case let error as LIFError: return lif(error)
        case let error as LIFRenderError: return render(error)
        case let error as ViewerError:
            switch error {
            case .noDocument: return noDocument
            case .unknownDocument(let id): return unknownDocument(id)
            }
        case let error as ExportRunError:
            switch error {
            case .folderMissing(let url): return "The folder \(url.path) doesn't exist. Give an existing folder."
            }
        case is CancellationError: return "The request was cancelled before it finished."
        default: return fileSystem(error) ?? "Something went wrong in Odak, and the operation was not completed."
        }
    }

    static let noDocument = "No file is open. Call open_file first."

    static func unknownDocument(_ id: DocumentID) -> String {
        "There is no open document with id \(id). Call list_documents to see the open documents."
    }

    /// File problems, worded like the UI's `UserFacingError` messages.
    public static func lif(_ error: LIFError) -> String {
        switch error {
        case .notALIF: return "This file isn't a Leica LIF file."
        case .truncated: return "The file ends early. It may be incomplete or still copying."
        case .badBlockHeader: return "Part of the file is damaged."
        case .missingBlock: return "Image data is missing from the file. It may be incomplete."
        case .badXML: return "The file's description of its images can't be read."
        case .outOfRange: return "The requested image isn't in this file."
        }
    }

    public static func render(_ error: LIFRenderError) -> String {
        switch error {
        case .noDevice: return "This Mac has no graphics processor Odak can use."
        case .shaderLibraryUnavailable, .pipelineFailed, .textureFailed, .encodeFailed:
            return "The graphics processor couldn't draw this image."
        case .invalidPlane: return "This series stores its image data in a way Odak can't read."
        case .exportFailed: return "The image couldn't be saved."
        }
    }

    /// Cocoa and POSIX file errors (reading or writing), or nil for anything else.
    static func fileSystem(_ error: any Error, folder: URL? = nil) -> String? {
        let place = folder.map { "the folder \($0.path)" } ?? "this folder"
        let ns = error as NSError
        let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        if [ns, underlying].contains(where: { $0?.domain == NSPOSIXErrorDomain && $0?.code == Int(ENAMETOOLONG) }) {
            return "The file name or path is too long for the disk. Use a shorter name or a folder closer to the top."
        }
        if let cocoa = error as? CocoaError {
            switch cocoa.code {
            case .fileWriteNoPermission, .fileWriteVolumeReadOnly, .fileWriteInvalidFileName:
                return "Odak can't write to \(place). Choose another folder."
            case .fileWriteOutOfSpace: return "There isn't enough free space to save the export."
            case .fileNoSuchFile, .fileReadNoSuchFile: return "The file or folder can't be found. It may have been moved or deleted."
            case .fileReadNoPermission: return "Odak doesn't have permission to read this file."
            default: break
            }
        }
        if ns.domain == NSPOSIXErrorDomain {
            switch Int32(ns.code) {
            case EACCES, EPERM, EROFS: return "Odak can't write to \(place) (permission denied). Choose another folder."
            case ENOSPC: return "There isn't enough free space to save the export."
            case ENOENT: return "The file or folder can't be found. It may have been moved or deleted."
            default: break
            }
        }
        return nil
    }

    /// An export failure: write problems name the folder.
    static func export(_ error: any Error, folder: URL) -> String {
        if let message = fileSystem(error, folder: folder) { return message }
        return sentence(for: error)
    }
}
