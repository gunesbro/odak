import Foundation
import LIFKit
import LIFMCP

/// The MCP tool specs (names, descriptions and JSON Schemas of the arguments) of the viewer. Handlers are
/// paired with these in `ViewerMCPHost.standardCommands` (the command registry); later tasks add entries the
/// same way.
public enum ToolCatalog {
    // MARK: Schema building

    /// A JSON Schema object with the given properties; `additionalProperties: false`, so unknown arguments are
    /// rejected (they are usually typos).
    static func object(_ properties: KeyValuePairs<String, JSONValue>, required: [String] = []) -> JSONValue {
        var props: [String: JSONValue] = [:]
        for (k, v) in properties { props[k] = v }
        return [
            "type": "object",
            "properties": .object(props),
            "required": .array(required.map(JSONValue.string)),
            "additionalProperties": false,
        ]
    }

    static func integer(_ description: String, minimum: Int? = nil, maximum: Int? = nil,
                        default value: Int? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "integer", "description": .string(description)]
        if let minimum { o["minimum"] = .int(minimum) }
        if let maximum { o["maximum"] = .int(maximum) }
        if let value { o["default"] = .int(value) }
        return .object(o)
    }

    static func number(_ description: String, minimum: Double? = nil, maximum: Double? = nil,
                       default value: Double? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "number", "description": .string(description)]
        if let minimum { o["minimum"] = .double(minimum) }
        if let maximum { o["maximum"] = .double(maximum) }
        if let value { o["default"] = .double(value) }
        return .object(o)
    }

    static func boolean(_ description: String, default value: Bool? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "boolean", "description": .string(description)]
        if let value { o["default"] = .bool(value) }
        return .object(o)
    }

    static func string(_ description: String, enum cases: [String]? = nil, default value: String? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "string", "description": .string(description)]
        if let cases { o["enum"] = .array(cases.map(JSONValue.string)) }
        if let value { o["default"] = .string(value) }
        return .object(o)
    }

    static let document = integer(
        "Document id from list_documents or open_file. Optional: when omitted, the frontmost document (the window "
            + "the user is looking at) is used.", minimum: 1)

    static let channel = integer("Channel index, 0-based (the UI calls channel 0 \"Ch1\"). See list_series.",
                                 minimum: 0)

    static let channelOrAll: JSONValue = {
        let index: JSONValue = ["type": "integer", "minimum": 0]
        let all: JSONValue = ["type": "string", "enum": ["all"]]
        return [
            "description": "Channel index (0-based), or \"all\" (default) for every channel.",
            "anyOf": .array([index, all]),
            "default": "all",
        ]
    }()

    // MARK: The tools

    public static let listDocuments = ToolSpec(
        name: "list_documents",
        description: "List the .lif files open in Odak, with their document ids, paths, series counts and which one "
            + "is frontmost (the default target of every other tool).",
        inputSchema: object([:]))

    public static let openFile = ToolSpec(
        name: "open_file",
        description: "Open a Leica .lif file in Odak (a window shows it) and make it the frontmost document. Returns "
            + "the document id, the series list and the view state. Opening a file that is already open returns its "
            + "existing document.",
        inputSchema: object([
            "path": string("Absolute path of the .lif file (\"~\" is expanded)."),
        ], required: ["path"]))

    public static let listSeries = ToolSpec(
        name: "list_series",
        description: "List the image series of a document: index (use it to address a series; names can repeat), "
            + "name, folder path, size in X/Y, depth (Z planes), frames (T), channels with LUT and bit depth, pixel "
            + "size and Z step in µm, and whether the series is readable.",
        inputSchema: object(["document": document]))

    public static let selectSeries = ToolSpec(
        name: "select_series",
        description: "Show another series of the document. Z moves to the middle plane, projection resets to "
            + "\"none\". Selecting the series already shown changes nothing (Z and projection stay). Returns the "
            + "view state.",
        inputSchema: object([
            "document": document,
            "series": integer("Series index, 0-based, as listed by list_series.", minimum: 0),
        ], required: ["series"]))

    public static let getState = ToolSpec(
        name: "get_state",
        description: "Read the view state of a document: series, Z plane (0-based), depth, projection, pixel size, "
            + "zoom, clipping overlay, solo channel, view mode (composite or split, with the split view's grayscale, "
            + "merge and tiles), whether undo/redo is available, a short summary of the series' puncta analysis when "
            + "there is one (analysis: slice, cells, yellow, red, black, yellow_red_ratio), and per channel: visible, "
            + "color, min, max, gamma and bit depth. zoom is the window's scale (screen points per image pixel; "
            + "1 = actual size), or null when no window shows the document.",
        inputSchema: object(["document": document]))

    public static let setChannel = ToolSpec(
        name: "set_channel",
        description: "Change one channel's display settings in the current series. Only the given fields change. "
            + "min/max are raw sample values (0…255 for 8-bit, 0…4095 for 12-bit data); values are clamped so that "
            + "0 ≤ min < max ≤ the bit-depth maximum. Raw data is never modified. Returns the new view state.",
        inputSchema: object([
            "document": document,
            "channel": channel,
            "visible": boolean("Show (true) or hide (false) the channel in the composite."),
            "color": string("A preset name (red, green, blue, cyan, magenta, yellow, grey) or a hex colour "
                + "\"#rrggbb\"."),
            "min": integer("Lower display limit in raw sample units (black point).", minimum: 0),
            "max": integer("Upper display limit in raw sample units (white point).", minimum: 1),
            "gamma": number("Display gamma, 0.1 to 5; 1 is linear.", minimum: 0.1, maximum: 5),
        ], required: ["channel"]))

    public static let autoContrast = ToolSpec(
        name: "auto_contrast",
        description: "Set min/max of one channel or all channels from percentiles of the histogram of what is "
            + "shown: the current Z plane, or the max projection with projection \"max\" (a percentile stretch, "
            + "matching get_histogram). Returns the new view state.",
        inputSchema: object([
            "document": document,
            "channel": channelOrAll,
            "low_pct": number("Lower percentile (0–100) that becomes min.", minimum: 0, maximum: 100, default: 0.1),
            "high_pct": number("Upper percentile (0–100) that becomes max; must be above low_pct.",
                               minimum: 0, maximum: 100, default: 99.9),
        ]))

    public static let setZ = ToolSpec(
        name: "set_z",
        description: "Show another Z plane of the current series. z is 0-based (the UI shows it 1-based: z = 0 is "
            + "\"1 / depth\"); it must be below the series depth (see get_state). Returns the new view state.",
        inputSchema: object([
            "document": document,
            "z": integer("Z plane index, 0-based: 0 … depth − 1.", minimum: 0),
        ], required: ["z"]))

    public static let setProjection = ToolSpec(
        name: "set_projection",
        description: "Switch between a single Z plane (\"none\") and the maximum-intensity projection over all Z "
            + "planes (\"max\"). Returns the new view state.",
        inputSchema: object([
            "document": document,
            "mode": string("\"none\" shows the current Z plane; \"max\" shows the max projection over Z.",
                           enum: ["none", "max"]),
        ], required: ["mode"]))

    public static let getHistogram = ToolSpec(
        name: "get_histogram",
        description: "The 256-bin histogram of one channel as shown: the current Z plane, or with projection "
            + "\"max\" the histogram of the projected image (as the channel card in the UI). Samples deeper than "
            + "8 bits are binned by their top 8 bits.",
        inputSchema: object([
            "document": document,
            "channel": channel,
        ], required: ["channel"]))

    public static let getSnapshot = ToolSpec(
        name: "get_snapshot",
        description: "A PNG image of what the user sees in the viewer (zoom, pan and the scale bar overlay), "
            + "downscaled so that its longer side is at most max_px. Without a visible window, the whole plane is "
            + "rendered instead. Use it to check the effect of a change.",
        inputSchema: object([
            "document": document,
            "max_px": integer("Longest side of the image in pixels.", minimum: 64, maximum: 4096, default: 1024),
        ]))

    public static let exportImage = ToolSpec(
        name: "export_image",
        description: "Export the current view (series, Z plane or projection, channel settings) at full "
            + "resolution, as the export sheet does; zoom and pan are ignored. path is a folder (files are named "
            + "with the app's naming template, e.g. \"<series>_z3.jpg\") or a file path whose extension matches "
            + "format. Returns the written files and their total size in bytes.",
        inputSchema: object([
            "document": document,
            "path": string("Absolute path of an existing folder, or of the file to write (its folder must exist)."),
            "format": string("\"jpeg\", \"png\" and \"tiff\" (8-bit) are rendered as shown; \"tiff_raw\" writes the "
                + "native-bit-depth samples of the visible channels without display settings (Z plane only, not a "
                + "projection).", enum: ["jpeg", "png", "tiff", "tiff_raw"], default: "jpeg"),
            "quality": integer("JPEG quality, 1–100.", minimum: 1, maximum: 100, default: 90),
            "scale_bar": boolean("Draw a scale bar (rendered formats only).", default: true),
            "channels": string("\"composite\" writes one image of all visible channels; \"separate\" writes one file "
                + "per visible channel; \"panel\" writes one montage of the channel tiles (and the merge) as the split "
                + "view shows them, honouring its grayscale, merge and labels (see set_view_mode). tiff_raw ignores "
                + "\"panel\".", enum: ["composite", "separate", "panel"], default: "composite"),
            "tint_separate": boolean("With channels \"separate\": tint each file with its channel colour instead of "
                + "greyscale.", default: false),
            "scale": integer("Resolution factor of rendered formats: 1 (native) or 2.", minimum: 1, maximum: 2,
                             default: 1),
            "embed_metadata": boolean("Write series name, objective, pixel size and channel names into the file.",
                                      default: true),
            "if_exists": string("When a target file exists: \"add_number\" writes \"name 2.jpg\", \"replace\" "
                + "overwrites it, \"skip\" leaves it and writes nothing.",
                enum: ["add_number", "replace", "skip"], default: "add_number"),
        ], required: ["path"]))

    public static let getMetadata = ToolSpec(
        name: "get_metadata",
        description: "Acquisition metadata of a series: objective, magnification, numerical aperture, zoom, "
            + "pinhole, immersion, lasers, microscope, acquisition date, pixel size and Z step in µm, and channels.",
        inputSchema: object([
            "document": document,
            "series": integer("Series index, 0-based. Optional: defaults to the series on screen.", minimum: 0),
        ]))

    public static let soloChannel = ToolSpec(
        name: "solo_channel",
        description: "Show only one channel of the current series (solo), as Option-clicking its checkbox does. "
            + "Calling it again with the same channel leaves solo and restores the visibility from before. "
            + "get_state reports the solo channel as solo_channel. Returns the new view state.",
        inputSchema: object([
            "document": document,
            "channel": channel,
        ], required: ["channel"]))

    public static let setOverlay = ToolSpec(
        name: "set_overlay",
        description: "Turn the clipping overlay on or off. With it on, pixels where a visible channel is below its "
            + "min are painted blue and pixels where one is at or above its max are painted red, so you can see "
            + "what the contrast settings cut off (get_snapshot shows it). Display only: exports never include it. "
            + "Returns the new view state.",
        inputSchema: object([
            "document": document,
            "clipping": boolean("true shows the clipping overlay, false hides it."),
        ], required: ["clipping"]))

    public static let applyPalette = ToolSpec(
        name: "apply_palette",
        description: "Recolour the visible channels of the current series in channel order: \"rgb\" (red, green, "
            + "blue), \"publication_safe\" (colour-blind safe: magenta, green, cyan, yellow; one channel grey) or "
            + "\"grey\". Hidden channels keep their colour. One undo step. Returns the new view state.",
        inputSchema: object([
            "document": document,
            "palette": string("The palette to apply.", enum: ["rgb", "publication_safe", "grey"]),
        ], required: ["palette"]))

    public static let undo = ToolSpec(
        name: "undo",
        description: "Undo the last display-settings change of a document (channel visibility, colour, min/max, "
            + "gamma, solo, palette, auto contrast) or analysis change (cell edit, red/green threshold, spot detection, "
            + "an analysis replaced by analyze_puncta or analyze_batch), made in the app or by an agent, as Edit > Undo does. Raw data is never changed. Returns what was undone and the new "
            + "view state.",
        inputSchema: object(["document": document]))

    public static let redo = ToolSpec(
        name: "redo",
        description: "Redo the display-settings change that undo last reverted, as Edit > Redo does. Returns what "
            + "was redone and the new view state.",
        inputSchema: object(["document": document]))

    public static let setViewMode = ToolSpec(
        name: "set_view_mode",
        description: "Show the channels as one composite (\"composite\") or split (\"split\"): one tile per visible "
            + "channel in channel order plus a merge tile last, sharing zoom, pan, Z and projection, as View > Split "
            + "Channels does. grayscale shows the single-channel tiles in grey (the merge stays in colour); merge shows "
            + "or hides the merge tile. Display only: not saved, not undoable. get_state reports view_mode, "
            + "split_grayscale, split_merge and split_tiles; get_snapshot shows the grid. Returns the new view state.",
        inputSchema: object([
            "document": document,
            "mode": string("\"composite\" or \"split\".", enum: ["composite", "split"]),
            "grayscale": boolean("Split view: single-channel tiles in grey (true) or in their colours (false)."),
            "merge": boolean("Split view: show the merge tile (true, the default) or not."),
        ], required: ["mode"]))

    /// Every tool, in `tools/list` order.
    public static let all: [ToolSpec] = [
        listDocuments, openFile, listSeries, selectSeries, getState, setChannel, autoContrast, setZ, setProjection,
        getHistogram, getSnapshot, exportImage, getMetadata, soloChannel, setOverlay, applyPalette, undo, redo,
        setViewMode, exportBatch, getJob, cancelJob, analyzePuncta, getAnalysis, listPresets, analyzeBatch,
    ]

    /// Argument names of a spec (its schema's `properties`).
    static func argumentNames(_ spec: ToolSpec) -> Set<String> {
        Set(spec.inputSchema["properties"]?.objectValue?.keys.map { $0 } ?? [])
    }
}
