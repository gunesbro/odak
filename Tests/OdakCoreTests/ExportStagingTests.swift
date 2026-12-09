import XCTest
import LIFRender
@testable import OdakCore

/// Staging folders on quit and stale left-overs (final review I3). Each test uses its own registry: the shared
/// one is shut down only when the app quits.
final class ExportStagingTests: XCTestCase {
    private var dir: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("odak-staging-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: dir)
    }

    private var plan: ExportPlan {
        ExportPlan(folder: dir, names: ["image"], fileExtension: "jpg", policy: .addNumber, options: ExportOptions())
    }

    private func names() throws -> [String] { try fm.contentsOfDirectory(atPath: dir.path).sorted() }

    private func makeFolder(_ name: String, age: TimeInterval) throws -> URL {
        let url = dir.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        try Data([1]).write(to: url.appendingPathComponent("export.jpg"))
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
        return url
    }

    func testQuitRemovesStagingOfARunningExportAndRefusesNewOnes() async throws {
        let registry = ExportStaging()
        let (started, continuation) = AsyncStream<URL>.makeStream()
        let plan = self.plan
        let run = Task {
            try await ExportRunner.run(plan: plan, staging: registry) { base in
                try Data([1]).write(to: base)
                continuation.yield(base.deletingLastPathComponent())
                try await Task.sleep(nanoseconds: 30_000_000_000)   // a long export, until cancelled
                return [base]
            }
        }
        var iterator = started.makeAsyncIterator()
        let first = await iterator.next()
        let staging = try XCTUnwrap(first)
        XCTAssertTrue(registry.isActive)
        XCTAssertTrue(staging.lastPathComponent.hasPrefix(ExportStaging.prefix))
        XCTAssertTrue(fm.fileExists(atPath: staging.path))

        // The export does not stop in time: after the bounded wait its staging folder is removed anyway.
        let removed = await registry.shutdown(timeout: 0.2)
        XCTAssertEqual(removed.map(\.lastPathComponent), [staging.lastPathComponent])
        XCTAssertFalse(fm.fileExists(atPath: staging.path))
        XCTAssertThrowsError(try registry.beginRun()) { XCTAssertTrue($0 is CancellationError) }

        run.cancel()
        do {
            _ = try await run.value
            XCTFail("the cancelled export should throw")
        } catch is CancellationError {}
        XCTAssertFalse(registry.isActive)
        XCTAssertEqual(try names(), [], "no staging folder and no half-written file")

        // Nothing new starts while quitting.
        do {
            _ = try await ExportRunner.run(plan: plan, staging: registry) { base in [base] }
            XCTFail("an export after shutdown should be refused")
        } catch is CancellationError {}
        XCTAssertEqual(try names(), [])
    }

    func testShutdownWaitsForRunsThatStop() async throws {
        let registry = ExportStaging()
        try registry.beginRun()
        let staging = try registry.create(in: dir)
        Task.detached {
            try? await Task.sleep(nanoseconds: 100_000_000)
            registry.endRun()
        }
        let start = Date()
        let removed = await registry.shutdown(timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(start), 4, "returns once the run ended, not at the timeout")
        XCTAssertEqual(removed, [staging])
        XCTAssertEqual(try names(), [])
    }

    func testNextExportSweepsStaleStagingFolders() async throws {
        let registry = ExportStaging()
        _ = try makeFolder(".odak-export-\(UUID().uuidString)", age: 2 * 3600)       // a crash's left-over
        let fresh = try makeFolder(".odak-export-\(UUID().uuidString)", age: 60)     // maybe another app instance
        let other = try makeFolder(".other", age: 2 * 3600)                          // not ours
        let live = try registry.create(in: dir)                                      // a running export's, though old
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 3600)], ofItemAtPath: live.path)

        let done = try await ExportRunner.run(plan: plan, staging: registry) { base in
            try Data([1]).write(to: base)
            return [base]
        }
        XCTAssertEqual(done.outcome.written.map(\.lastPathComponent), ["image.jpg"])
        let expected = [fresh, other, live].map(\.lastPathComponent) + ["image.jpg"]
        // The run's own staging folder is gone when it returns (no polling: a late removal would fail here).
        XCTAssertEqual(try names(), expected.sorted())
        registry.remove(live)
        XCTAssertFalse(fm.fileExists(atPath: live.path))
    }

    /// v1.1 Task D4 (the batch export's staging race): the staging folder is gone when the run returns, after a
    /// success, a failure and a cancellation, so a finished job never shows one.
    func testStagingFolderIsGoneWhenTheRunReturns() async throws {
        let registry = ExportStaging()
        let plan = self.plan
        struct Boom: Error {}
        for i in 0..<20 {
            _ = try await ExportRunner.run(plan: plan, staging: registry) { base in
                try Data([1]).write(to: base)
                return [base]
            }
            let afterSuccess = try names()
            XCTAssertFalse(afterSuccess.contains { $0.hasPrefix(ExportStaging.prefix) }, "run \(i): \(afterSuccess)")
            do {
                _ = try await ExportRunner.run(plan: plan, staging: registry) { base in
                    try Data([1]).write(to: base)
                    throw Boom()
                }
                XCTFail("the failing export should throw")
            } catch is Boom {}
            XCTAssertFalse(try names().contains { $0.hasPrefix(ExportStaging.prefix) }, "failed run \(i)")
            let started = AsyncGate()
            let cancelled = Task {
                try await ExportRunner.run(plan: plan, staging: registry) { base in
                    try Data([1]).write(to: base)
                    await started.open()
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                    return [base]
                }
            }
            // Cancel only once the run has its staging folder and a file in it.
            await started.wait()
            XCTAssertTrue(try names().contains { $0.hasPrefix(ExportStaging.prefix) }, "run \(i) is staging")
            cancelled.cancel()
            _ = try? await cancelled.value
            XCTAssertFalse(try names().contains { $0.hasPrefix(ExportStaging.prefix) }, "cancelled run \(i)")
        }
        XCTAssertEqual(try names().count, 20, "the 20 placed images only")
    }
}
