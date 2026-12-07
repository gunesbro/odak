import Foundation
import os
import LIFKit
import LIFRender

/// An error as people see it: a short, localized sentence for the failure banner and the render pill.
/// The raw description stays in the log (and in `OpenDocument.lastRenderError` for MCP); only the UI words
/// errors this way.
public enum UserFacingError: Equatable, Sendable {
    case notALIF
    case truncated
    case damaged
    case missingData
    case unreadableDescription
    case notInFile
    case noGraphics
    case graphicsFailed
    case unsupportedData
    case saveFailed
    case fileNotFound
    case noPermission
    /// A plane wider or taller than the canvas can show in one piece (no tiling yet).
    case planeTooLarge(width: Int, height: Int)
    /// An export target folder that cannot be written (permissions, read-only volume, gone).
    case cannotWriteFolder
    /// The export ran out of disk space.
    case diskFull
    /// Export refused: every channel is hidden.
    case noVisibleChannels
    /// Export refused: raw data of a max projection.
    case rawNeedsSlice
    /// Export refused: another export of this window is still running.
    case exportRunning
    case unknown

    /// Classifies any error the viewer can meet.
    public init(_ error: any Error) {
        switch error {
        case let error as LIFError: self = Self(lif: error)
        case let error as LIFRenderError: self = Self(render: error)
        case let error as CocoaError:
            switch error.code {
            case .fileNoSuchFile, .fileReadNoSuchFile: self = .fileNotFound
            case .fileReadNoPermission: self = .noPermission
            default: self = .unknown
            }
        default:
            let ns = error as NSError
            if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOENT) {
                self = .fileNotFound
            } else if ns.domain == NSPOSIXErrorDomain, ns.code == Int(EACCES) || ns.code == Int(EPERM) {
                self = .noPermission
            } else {
                self = .unknown
            }
        }
    }

    public init(lif error: LIFError) {
        switch error {
        case .notALIF: self = .notALIF
        case .truncated: self = .truncated
        case .badBlockHeader: self = .damaged
        case .missingBlock: self = .missingData
        case .badXML: self = .unreadableDescription
        case .outOfRange: self = .notInFile
        }
    }

    public init(render error: LIFRenderError) {
        switch error {
        case .noDevice: self = .noGraphics
        case .shaderLibraryUnavailable, .pipelineFailed, .textureFailed, .encodeFailed: self = .graphicsFailed
        case .invalidPlane: self = .unsupportedData
        case .exportFailed: self = .saveFailed
        }
    }

    /// The sentence shown to people, in the UI language.
    public func message(_ l10n: L10n) -> String {
        switch self {
        case .notALIF: return l10n["This file isn’t a Leica LIF file."]
        case .truncated: return l10n["The file ends early. It may be incomplete or still copying."]
        case .damaged: return l10n["Part of the file is damaged."]
        case .missingData: return l10n["Image data is missing from the file. It may be incomplete."]
        case .unreadableDescription: return l10n["The file’s description of its images can’t be read."]
        case .notInFile: return l10n["The requested image isn’t in this file."]
        case .noGraphics: return l10n["This Mac has no graphics processor Odak can use."]
        case .graphicsFailed: return l10n["The graphics processor couldn’t draw this image."]
        case .unsupportedData: return l10n["This series stores its image data in a way Odak can’t read."]
        case .saveFailed: return l10n["The image couldn’t be saved."]
        case .fileNotFound: return l10n["The file can’t be found. It may have been moved or deleted."]
        case .noPermission: return l10n["Odak doesn’t have permission to read this file."]
        case .planeTooLarge(let width, let height):
            // Plain digits, like the "1024 × 1024" sizes elsewhere (no grouping separators).
            return l10n.format("This image is %@ × %@ pixels. Odak can show images up to %@ pixels on a side.",
                               String(width), String(height), String(CanvasModel.maxPlaneSide))
        case .cannotWriteFolder: return l10n["Odak can’t save to this folder. Choose another destination."]
        case .diskFull: return l10n["There isn’t enough free space to save the export."]
        case .noVisibleChannels: return l10n["Turn on at least one channel to export."]
        case .rawNeedsSlice: return l10n["Raw data is exported per slice. Switch to Slice to export it."]
        case .exportRunning: return l10n["An export is already running."]
        case .unknown: return l10n["Something went wrong while reading this file."]
        }
    }
}

extension Logger {
    /// UI-side log: raw error descriptions go here, never into the UI.
    static let ui = Logger(subsystem: "app.odak", category: "ui")
}
