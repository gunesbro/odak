// odak-analyze: Odak's analysis (LIFAnalysis) on the validation fixtures, for `.github/workflows/validate-analysis.yml`.
// Not shipped in the app.
//
//   odak-analyze generate <dir>             writes the four synthetic fixtures into <dir>/<name>/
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
                for spec in FixtureGenerator.specs {
                    let output = try FixtureGenerator.make(spec)
                    try FixtureGenerator.write(output, to: root.appendingPathComponent(spec.name))
                    let kinds = FixtureGenerator.EngineeredKind.allCases.compactMap { k -> String? in
                        let n = output.engineered.filter { $0.kind == k }.count
                        return n > 0 ? "\(k.rawValue) \(n)" : nil
                    }
                    print("\(spec.name): \(output.manifest.width)x\(output.manifest.height), "
                          + "\(Set(output.cellLabels.filter { $0 > 0 }).count) cells"
                          + (kinds.isEmpty ? "" : "; engineered: " + kinds.joined(separator: ", ")))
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
