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

    func testNearestRankAndRollingWindowIgnoreMissingSamples() {
        var timings = SwitchStatistics.Durations()
        timings.record(nil)
        timings.record(-5)
        timings.record(.infinity)
        XCTAssertNil(timings.p95)
        for i in 1...20 { timings.record(Double(i)) }
        XCTAssertEqual(timings.p95, 19)
        for i in 21...144 { timings.record(Double(i)) }
        XCTAssertEqual(timings.samples.count, 100)
        XCTAssertEqual(timings.p95, 139)
    }

    func testExistingCountersDecodeAndEachPhaseHasItsOwnPopulation() throws {
        let old = Data(#"{"since":0,"today":0,"todaySwitches":1,"switches":22,"reopens":2,"automaticReturns":1,"totalMilliseconds":1100}"#.utf8)
        var snapshot = try JSONDecoder().decode(SwitchStatistics.Snapshot.self, from: old)
        XCTAssertEqual(snapshot.switches, 22)
        XCTAssertEqual(snapshot.averageMilliseconds, 50)
        XCTAssertNil(snapshot.timings)
        snapshot.recordDurations(total: 80, panel: 5, activation: 20, focus: 80)
        snapshot.recordDurations(total: 500, panel: nil, activation: nil, focus: nil)
        let saved = try JSONEncoder().encode(snapshot)
        let loaded = try JSONDecoder().decode(SwitchStatistics.Snapshot.self, from: saved)
        XCTAssertEqual(loaded.timings?.total.p95, 500)
        XCTAssertEqual(loaded.timings?.panel.p95, 5)
        XCTAssertEqual(loaded.timings?.activation.samples, [20])
        XCTAssertEqual(loaded.timings?.focus.samples, [80])
        XCTAssertEqual(loaded.automaticReturns, 1)
    }

    func testEffectsUseConservativeBoundedDefaults() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let initial = PanelAppearance(defaults: prefs)
        XCTAssertFalse(initial.glass)
        XCTAssertTrue(initial.magnify)
        XCTAssertEqual(initial.transparency, 60)
        prefs.set(-10, forKey: PanelAppearance.transparencyKey)
        XCTAssertEqual(PanelAppearance(defaults: prefs).transparency, 0)
        prefs.set(101, forKey: PanelAppearance.transparencyKey)
        XCTAssertEqual(PanelAppearance(defaults: prefs).transparency, 85)
    }
}
