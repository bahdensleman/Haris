import XCTest
@testable import BatteryBarCore

// Mutable test input for later injected clock closures; never reads the host clock.
final class ManualTestClock {
    var now: Double

    init(now: Double = 0) {
        self.now = now
    }
}

// Records values supplied by the implementation under test; computes no domain results.
final class CompletionRecorder<Value> {
    private(set) var values: [Value] = []

    func receive(_ value: Value) {
        values.append(value)
    }
}

final class CoreModuleBoundaryTests: XCTestCase {
    func testCoreIsImportableAsAnIndependentModule() {
        // Referencing an internal Core symbol exercises the real target/import boundary.
        // This test target depends only on Core, so it cannot import executable startup.
        let qualifiedType = String(reflecting: CoreTargetAnchor.self)
        XCTAssertEqual(qualifiedType.split(separator: ".").first.map(String.init), "BatteryBarCore")
    }
}
