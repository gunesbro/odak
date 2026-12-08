// odak-analyze: Odak's analysis (LIFAnalysis) on the validation fixtures, for `.github/workflows/validate-analysis.yml`.
// Not shipped in the app.
//
//   odak-analyze generate <dir>             writes the synthetic fixtures (16-bit and 8-bit) into <dir>/<name>/
//   odak-analyze analyze <fixture> <out>    runs puncta + nuclei + cells on one fixture, writes <out>/odak-*
//
// The fixture format is documented in Tests/Fixtures/analysis/README.md.
import Foundation

enum OdakAnalyze {
    static func main(_ args: [String]) -> Int32 {
        do {
            switch args.count >= 2 ? args[1] : "" {
            case "generate" where args.count == 3:
                let root = URL(fileURLWithPath: args[2])
                let real8 = FixtureGenerator.real8Specs.map { FixtureGenerator.makeReal8($0) }
                let real12 = real8.filter { $0.manifest.name == "real8-clump" }.map { FixtureGenerator.makeReal12(fromClump: $0) }
                let outputs = try FixtureGenerator.specs.map { try FixtureGenerator.make($0) } + real8 + real12
                for output in outputs {
                    let name = output.manifest.name
                    try FixtureGenerator.write(output, to: root.appendingPathComponent(name))
                    let kinds = FixtureGenerator.EngineeredKind.allCases.compactMap { k -> String? in
                        let n = output.engineered.filter { $0.kind == k }.count
                        return n > 0 ? "\(k.rawValue) \(n)" : nil
                    }
                    print("\(name): \(output.manifest.width)x\(output.manifest.height) \(output.manifest.bitsPerSample)-bit, "
                          + "\(Set(output.cellLabels.filter { $0 > 0 }).count) cells"
                          + (kinds.isEmpty ? "" : "; engineered: " + kinds.joined(separator: ", ")))
                    if let spec = FixtureGenerator.real8Specs.first(where: { $0.name == name.replacingOccurrences(of: "real12", with: "real8") }) {
                        print("  " + FixtureGenerator.real8Statistics(output))
                        // Plateau placement is best effort: report placed vs asked for, per kind.
                        let cells = Set(output.cellLabels.filter { $0 > 0 }).count
                        var asked: [FixtureGenerator.EngineeredKind: Int] = [:]
                        for p in spec.plateaus { asked[p.kind, default: 0] += cells }
                        let placement = FixtureGenerator.EngineeredKind.allCases.compactMap { k -> String? in
                            guard let n = asked[k] else { return nil }
                            return "\(k.rawValue) \(output.engineered.filter { $0.kind == k }.count)/\(n)"
                        }
                        print("  plateaus placed/asked: " + placement.joined(separator: ", "))
                    }
                }
                return 0
            case "analyze" where args.count == 4:
                let result = try AnalyzeCommand.run(fixture: URL(fileURLWithPath: args[2]))
                try AnalyzeCommand.write(result, to: URL(fileURLWithPath: args[3]))
                print(result.info, terminator: "")
                return 0
            default:
                FileHandle.standardError.write(Data("usage: odak-analyze generate <dir> | analyze <fixture> <out>\n".utf8))
                return 2
            }
        } catch {
            FileHandle.standardError.write(Data("odak-analyze: \(error)\n".utf8))
            return 1
        }
    }
}

exit(OdakAnalyze.main(ProcessInfo.processInfo.arguments))
