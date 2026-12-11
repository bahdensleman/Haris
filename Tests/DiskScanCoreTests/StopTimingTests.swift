import XCTest
@testable import DiskScanCore

/// SC-007: after Stop, every worker thread returns within 100 ms on a
/// synthetic tree (a read blocked inside the file system is the documented limit).
final class StopTimingTests: XCTestCase {
    func testEveryWorkerReturnsWithin100MillisecondsOfAStop() throws {
        let listing = FakeListing()
        listing.root("/S")
        listing.readTime = 0.001
        listing.folder("/S", (0..<2_000).map { listing.dir("d\($0)") })
        for folder in 0..<2_000 {
            listing.folder("/S/d\(folder)", (0..<200).map { listing.file("f\($0)", 4096) })
        }
        var stops: [Double] = [], attempts = 0
        while stops.count < 5, attempts < 20 {
            attempts += 1
            let scan = DiskScanner(listing: listing, workers: 4).start(DiskScope(root: "/S", devices: [1]))
            XCTAssertTrue(eventually { scan.progress.folders > 200 })
            // Measured from the stop to the moment the last worker returned, on the
            // monotonic clock, so a slow test thread doesn't count against the workers.
            let start = DispatchTime.now().uptimeNanoseconds
            scan.stop()
            XCTAssertTrue(eventually(1) { scan.runningWorkers == 0 }, "Every worker returns")
            let ended = try XCTUnwrap(scan.workersEnded, "The moment the last worker returned is known")
            // A scan that finished on its own before the stop tells nothing: not counted.
            guard scan.progress.state == .stopped, ended >= start else { continue }
            stops.append(Double(ended - start) / 1e9)
        }
        XCTAssertEqual(stops.count, 5, "Five scans were really stopped while running")
        XCTAssertLessThan(stops.max() ?? 1, 0.1, "Slowest of 5 stops: \(stops.max() ?? 1) s")
    }
}
