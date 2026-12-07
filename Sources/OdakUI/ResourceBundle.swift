import Foundation

/// Finds this module's SwiftPM resource bundle (`Odak_OdakUI.bundle`) without trapping.
///
/// SwiftPM's generated `Bundle.module` looks next to `Bundle.main.bundleURL`, which for an app is the `.app`
/// root. A signed app cannot have anything there ("unsealed contents present in the bundle root"), so the
/// packaged app keeps the bundle in `Contents/Resources`. This helper checks `Bundle.main.resourceURL` first
/// (the packaged app; for a bare executable it is the executable's folder, as with `swift run`) and falls
/// back to `Bundle.module` (tests and other development builds).
enum ResourceBundle {
    static func locate(named name: String) -> Bundle {
        for directory in [Bundle.main.resourceURL, Bundle.main.executableURL?.deletingLastPathComponent()] {
            guard let directory else { continue }
            if let bundle = Bundle(url: directory.appendingPathComponent("\(name).bundle")) { return bundle }
        }
        return Bundle.module
    }

    /// `Odak_OdakUI.bundle`: holds the String Catalog.
    static let module = locate(named: "Odak_OdakUI")
}

/// Packaging diagnostics (the app's `--self-check`).
public enum OdakUIResources {
    /// Path of the resource bundle UI strings are loaded from.
    public static var bundlePath: String { ResourceBundle.module.bundlePath }
}
