// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import Foundation
import XCTest
@testable import WindowSwitch

final class RefreshAndTimingsTests: XCTestCase {
    func testIdleDelayIsBoundedAndResetsAfterChangeOrUnreliableScan() {
        var policy = RefreshPolicy()
        XCTAssertEqual(policy.interval, 3)
        policy.didScan(unchanged: true, reliable: true)
        XCTAssertEqual(policy.interval, 6)
        for _ in 0..<10 { policy.didScan(unchanged: true, reliable: true) }
        XCTAssertEqual(policy.interval, 12)
        policy.didScan(unchanged: false, reliable: true)
        XCTAssertEqual(policy.interval, 3)
        policy.didScan(unchanged: true, reliable: true)
        policy.didScan(unchanged: true, reliable: false)
        XCTAssertEqual(policy.interval, 3)
    }

    func testScanDiagnosticsDoesNotReplaceUnchangedFileEveryScan() throws {
        var writer = ScanDiagnostics()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("last-scan.json")
        let apps: [[String: Any]] = [["pid": Int32(4), "windows": [["id": UInt32(7), "width": 120.0]]]]
        try writer.write(apps, to: directory, now: 0)
        let marker = Data("probe".utf8)
        try marker.write(to: file)
        try writer.write(apps, to: directory, now: 10)
        XCTAssertEqual(try Data(contentsOf: file), marker)
        try writer.write(apps, to: directory, now: 61)
        XCTAssertNotEqual(try Data(contentsOf: file), marker)
        try writer.write([], to: directory, now: 62)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual((json["applications"] as? [Any])?.count, 0)
    }
}
