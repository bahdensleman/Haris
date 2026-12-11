import XCTest
@testable import BatteryBarCore

final class NetworkSpeedPolicyTests: XCTestCase {
    func testUnitsAndOptionalValuesRemainDistinct() throws {
        let time = Date(timeIntervalSince1970: 1)
        let result = try XCTUnwrap(NetworkSpeedResult.parse(Data(#"{"dl_throughput":250000000,"ul_throughput":12500000,"base_rtt":14,"responsiveness":600,"interface_name":"PRIVATE"}"#.utf8), exitCode: 0, capturedAt: time))
        XCTAssertEqual(result.downloadMbps, 250); XCTAssertEqual(result.uploadMbps, 12.5)
        XCTAssertEqual(result.latencyMS, 14); XCTAssertEqual(result.responsivenessRPM, 600); XCTAssertEqual(result.capturedAt, time)
        let optional = try XCTUnwrap(NetworkSpeedResult.parse(Data(#"{"dl_throughput":0,"ul_throughput":0}"#.utf8), exitCode: 0, capturedAt: time))
        XCTAssertNil(optional.latencyMS); XCTAssertNil(optional.responsivenessRPM)
    }
    func testMalformedMissingNegativeBooleanAndErrorsCannotSucceed() {
        for input in ["[]", "bad", #"{"dl_throughput":1}"#, #"{"dl_throughput":-1,"ul_throughput":2}"#,
                      #"{"dl_throughput":true,"ul_throughput":2}"#, #"{"dl_throughput":1,"ul_throughput":"2"}"#,
                      #"{"dl_throughput":1,"ul_throughput":2,"error_code":7}"#,
                      #"{"dl_throughput":1,"ul_throughput":2,"base_rtt":-1}"#,
                      #"{"dl_throughput":1,"ul_throughput":2,"responsiveness":1e999}"#] {
            XCTAssertNil(NetworkSpeedResult.parse(Data(input.utf8), exitCode: 0, capturedAt: Date()), input)
        }
        let valid = Data(#"{"dl_throughput":1,"ul_throughput":2}"#.utf8)
        XCTAssertNil(NetworkSpeedResult.parse(valid, exitCode: 1, capturedAt: Date()))
        XCTAssertNil(NetworkSpeedResult.parse(Data(repeating: 32, count: (1 << 20) + 1), exitCode: 0, capturedAt: Date()))
    }
}
