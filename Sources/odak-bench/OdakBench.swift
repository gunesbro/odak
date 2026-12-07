import Foundation
import LIFKit
import OdakCore

/// Performance probe for a large .lif (see `.github/workflows/perf.yml`). Not part of the app bundle.
///
///   odak-bench <file.lif>
///
/// Drives the same code the app uses (`LIFFile`, `ViewerState.open`, `OpenDocument.renderCurrent` through
/// `RenderService`) and prints a Markdown table.
@main
enum OdakBench {
    @MainActor static func main() async {
        guard CommandLine.arguments.count == 2 else {
            FileHandle.standardError.write(Data("usage: odak-bench <file.lif>\n".utf8))
            exit(2)
        }
        do {
            try await run(URL(fileURLWithPath: CommandLine.arguments[1]))
        } catch {
            FileHandle.standardError.write(Data("odak-bench: \(error)\n".utf8))
            exit(1)
        }
    }

    @MainActor static func run(_ url: URL) async throws {
        var rows: [(String, String, String)] = []
        func row(_ metric: String, _ value: String, _ target: String = "") {
            rows.append((metric, value, target))
            FileHandle.standardError.write(Data("bench: \(metric) = \(value)\n".utf8))
        }
        let fileBytes = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        row("File", String(format: "%.2f GB (%@)", Double(fileBytes) / 1e9, url.lastPathComponent))

        // Open: parsing the header (LIFFile) and the full ViewerState.open path the app uses.
        var t = now()
        let probe = try LIFFile(url: url)
        row("LIFFile init", ms(since: t))
        row("Series", "\(probe.series.count)")

        let viewer = ViewerState(autoContrastOnOpen: true)   // as the app (zero-friction open)
        viewer.sidecarEnabled = false
        t = now()
        let doc = try await viewer.open(url: url)
        let openTime = seconds(since: t)
        row("Open (ViewerState.open)", String(format: "%.0f ms", openTime * 1000), "< 1000 ms")
        let first = try await doc.renderCurrent()
        row("Open → first image", ms(since: t))
        row("First image size", "\(first.image.width) × \(first.image.height)")
        let afterOpen = memory()
        row("RSS after open", mb(afterOpen.resident), "< 400 MB")
        row("Footprint after open", mb(afterOpen.footprint))

        // Middle slice of every series.
        let count = doc.file.series.count
        t = now()
        for s in 0..<count {
            try doc.selectSeries(s)
            _ = try await doc.renderCurrent()
        }
        let everySeries = seconds(since: t)
        row("Middle slice of every series", String(format: "%.2f s total, %.1f ms each", everySeries,
                                                    everySeries * 1000 / Double(max(count, 1))))
        let afterAll = memory()
        row("RSS after every series", mb(afterAll.resident), "< 400 MB")
        row("Footprint after every series", mb(afterAll.footprint))
        row("Texture cache", mb(UInt64(await viewer.renderService.cachedTextureBytes())))

        // Z steps on one 1024² × 3-channel series. First visit of each plane (cold: file pages + upload), then
        // 200 steps back and forth (the Z slider being scrubbed).
        try doc.selectSeries(min(1, count - 1))
        let depth = doc.seriesInfo.depth
        var cold: [Double] = []
        for z in 0..<depth where z != depth / 2 {
            t = now()
            try doc.setZ(z)
            _ = try await doc.renderCurrent()
            cold.append(seconds(since: t) * 1000)
        }
        if !cold.isEmpty {
            row("Z step, first visit (p50 / max)", String(format: "%.1f / %.1f ms", percentile(cold, 0.5), cold.max()!))
        }
        try doc.selectSeries(0)
        var steps: [Double] = []
        var z = depth / 2, direction = 1
        for _ in 0..<200 {
            if depth > 1 {
                if z + direction < 0 || z + direction >= depth { direction = -direction }
                z += direction
            }
            t = now()
            try doc.setZ(z)
            _ = try await doc.renderCurrent()
            steps.append(seconds(since: t) * 1000)
        }
        row("Z step, 200 steps p50", String(format: "%.1f ms", percentile(steps, 0.5)))
        row("Z step, 200 steps p95", String(format: "%.1f ms", percentile(steps, 0.95)), "≤ 16 ms (60 fps)")
        row("Z step, 200 steps max", String(format: "%.1f ms", steps.max() ?? 0))

        // Max projection of a stack not visited yet.
        try doc.selectSeries(min(2, count - 1))
        doc.setProjection(.max)
        t = now()
        _ = try await doc.renderCurrent()
        row("Max projection, \(doc.seriesInfo.depth) slices (cold)", ms(since: t))
        t = now()
        _ = try await doc.renderCurrent()
        row("Max projection again (cached)", ms(since: t))

        // Idle: nothing scheduled after a render.
        let before = cpuSeconds()
        try await Task.sleep(nanoseconds: 5_000_000_000)
        let idle = (cpuSeconds() - before) / 5 * 100
        row("CPU while idle 5 s after a render", String(format: "%.2f %%", idle), "≈ 0 %")
        let end = memory()
        row("RSS at end", mb(end.resident))

        print("| Metric | Value | Target |")
        print("|---|---|---|")
        for (metric, value, target) in rows { print("| \(metric) | \(value) | \(target) |") }
    }

    // MARK: Measurements

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    static func seconds(since start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9 }
    static func ms(since start: UInt64) -> String { String(format: "%.1f ms", seconds(since: start) * 1000) }
    static func mb(_ bytes: UInt64) -> String { String(format: "%.0f MB", Double(bytes) / 1_048_576) }

    static func percentile(_ values: [Double], _ q: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * q).rounded()))]
    }

    /// Resident size and physical footprint (what Activity Monitor shows as Memory) of this process.
    static func memory() -> (resident: UInt64, footprint: UInt64) {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return status == 0 ? (info.ri_resident_size, info.ri_phys_footprint) : (0, 0)
    }

    /// User + system CPU time of this process.
    static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func secs(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return secs(usage.ru_utime) + secs(usage.ru_stime)
    }
}
