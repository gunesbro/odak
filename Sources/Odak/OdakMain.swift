import Foundation
import Metal
import LIFRender
import OdakUI

/// Entry point. `Odak --self-check` (hidden; used by CI and `Scripts/make-app.sh`) checks the packaging and
/// exits without showing any UI; every other launch starts the SwiftUI app.
@main
enum OdakMain {
    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().contains("--self-check") {
            exit(SelfCheck.run())
        }
        OdakApp.main()
    }
}

/// Loads both resource bundles, the String Catalog and compiles the Metal shader. Prints one line per check
/// to stderr and "OK" to stdout when all pass; returns the exit status.
enum SelfCheck {
    static func run() -> Int32 {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            FileHandle.standardError.write(Data("self-check: \(ok ? "pass" : "FAIL") \(name): \(detail)\n".utf8))
            if !ok { failures += 1 }
        }

        let app = Bundle.main.bundleURL
        let inApp = app.pathExtension == "app"
        check("main bundle", true, "\(app.path) (\(Bundle.main.bundleIdentifier ?? "no bundle id"))")

        // In a packaged app both bundles must come from Contents/Resources, never from the build folder the
        // generated `Bundle.module` accessor remembers.
        let resources = (Bundle.main.resourceURL?.standardizedFileURL.path ?? "") + "/"
        for (name, path) in [("Odak_OdakUI.bundle", OdakUIResources.bundlePath),
                             ("Odak_LIFRender.bundle", LIFRenderResources.bundlePath)] {
            let ok = !inApp || URL(fileURLWithPath: path).standardizedFileURL.path.hasPrefix(resources)
            check(name, ok, path)
        }

        let tr = L10n(code: "tr")
        let translated = tr["%@ gamma"]
        check("string catalog", translated != "%@ gamma",
              "tr \"%@ gamma\" → \"\(translated)\" (compiled table: \(tr.usesCompiledTable))")

        if let device = MTLCreateSystemDefaultDevice() {
            do {
                _ = try CompositeRenderer(device: device)
                check("metal shader", true, "compiled on \(device.name)")
            } catch {
                check("metal shader", false, "\(error)")
            }
        } else {
            check("metal shader", false, "no Metal device")
        }

        if failures == 0 {
            print("OK")
            return 0
        }
        print("FAILED (\(failures))")
        return 1
    }
}
