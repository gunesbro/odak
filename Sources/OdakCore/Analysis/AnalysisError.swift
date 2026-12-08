import Foundation
import LIFAnalysis

/// Why an analysis, a re-classification or a cell edit was refused. `message` is an English sentence (agents get
/// it as an MCP `isError` text; the UI words its own messages per language from the case).
public enum AnalysisError: Error, LocalizedError, Equatable, Sendable {
    /// No channel has this role (red or green).
    case missingRole(ChannelRoles.Role)
    /// Automatic cells need a nuclear channel.
    case noNuclearChannel
    case roleOutOfRange(ChannelRoles.Role, channel: Int, channelCount: Int)
    /// Two roles name the same channel.
    case duplicateRole(channel: Int)
    case nonSquarePixels(x: Double, y: Double)
    case invalidPixelSize(Double)
    case invalidParameter(name: String, value: Double)
    /// The document shows the max projection.
    case maxProjection
    case sliceOutOfRange(z: Int, depth: Int)
    case seriesOutOfRange(series: Int, count: Int)
    case unreadableSeries(series: Int)
    /// `.existing` cells were asked for, but there are none.
    case noCells
    case noAnalysis(series: Int)
    /// The stored analysis no longer fits the file (its slice does not exist).
    case staleAnalysis(series: Int)
    /// Spot size or spot sensitivity changed: spots must be detected again (re-classification is not enough).
    case needsRedetection
    case unknownCell(Int)
    /// A click on the background or inside another cell grew no cell.
    case noCellAtPoint(x: Int, y: Int)
    /// A drawn outline covers no free pixel.
    case emptyOutline
    case presetNotFound(String)
    case channelSizeMismatch

    public var message: String {
        switch self {
        case .missingRole(let role):
            return "No \(role.name) channel is assigned. Counting needs an mRFP and a GFP channel to tell yellow from "
                + "red-only puncta; choose the channel roles first."
        case .noNuclearChannel:
            return "Finding cells automatically needs a nuclear channel (DAPI or Hoechst), and none is assigned. Mark the "
                + "cells by clicking inside them or drawing around them, then count with the existing cells."
        case let .roleOutOfRange(role, channel, count):
            return "The \(role.name) channel \(channel) doesn't exist: this series has \(count) channel"
                + (count == 1 ? " (index 0)." : "s (indices 0–\(count - 1)).")
        case .duplicateRole(let channel):
            return "Channel \(channel) is assigned to two roles. The nuclear, mRFP and GFP channels must be different."
        case let .nonSquarePixels(x, y):
            return "Puncta analysis needs square pixels; this series has \(x) × \(y) µm pixels."
        case .invalidPixelSize(let v):
            return "The pixel size \(v) µm of this series is not a positive number, so spot sizes in µm can't be used."
        case let .invalidParameter(name, value):
            return "The parameter \(name) = \(value) is out of range."
        case .maxProjection:
            return "Analysis runs on a single slice — switch to Slice."
        case let .sliceOutOfRange(z, depth):
            return "Slice \(z) doesn't exist: the series has \(depth) slice" + (depth == 1 ? " (index 0)." : "s (indices 0–\(depth - 1)).")
        case let .seriesOutOfRange(series, count):
            return "Series \(series) doesn't exist: this file has \(count) series (indices 0–\(max(count - 1, 0)))."
        case .unreadableSeries(let series):
            return "Series \(series) can't be read, so it can't be analysed."
        case .noCells:
            return "There are no cells to count in. Find cells from the nuclei, or mark them by clicking inside them or "
                + "drawing around them."
        case .noAnalysis(let series):
            return "Series \(series) has not been analysed yet."
        case .staleAnalysis(let series):
            return "The analysis of series \(series) was made on a slice this file no longer has. Analyse it again."
        case .needsRedetection:
            return "Spot size and spot sensitivity change which spots are found, so the analysis must run again; only "
                + "the red/green threshold and the dim-spot cutoff can be changed without it."
        case .unknownCell(let id):
            return "There is no cell \(id) in this analysis."
        case let .noCellAtPoint(x, y):
            return "No cell could be outlined from the point (\(x), \(y)): it is on the background, outside the image or "
                + "inside another cell."
        case .emptyOutline:
            return "The outline covers no pixel that isn't already part of another cell."
        case .presetNotFound(let name):
            return "There is no preset named \"\(name)\". Call list_presets to see the presets."
        case .channelSizeMismatch:
            return "The mRFP and GFP planes have different sizes."
        }
    }

    public var errorDescription: String? { message }

    /// The LIFAnalysis refusal as an analysis error.
    init(_ error: PunctaError) {
        switch error {
        case .channelSizeMismatch: self = .channelSizeMismatch
        case let .nonSquarePixels(w, h): self = .nonSquarePixels(x: w, y: h)
        case .invalidPixelSize(let v): self = .invalidPixelSize(v)
        case let .invalidParameter(name, value): self = .invalidParameter(name: name, value: value)
        }
    }
}
