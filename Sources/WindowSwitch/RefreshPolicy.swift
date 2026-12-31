// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import Foundation

/// Notifications always bypass the idle delay. Polling remains a fallback for incomplete AX implementations.
struct RefreshPolicy {
    private(set) var interval: TimeInterval = 3

    mutating func didScan(unchanged: Bool, reliable: Bool) {
        interval = unchanged && reliable ? min(12, interval * 2) : 3
    }
}

/// Compare the payload without its timestamp. Retry a failed write on the next scan.
struct ScanDiagnostics {
    private var lastPayload: NSArray?
    private var lastWrite: TimeInterval = 0

    mutating func write(_ apps: [[String: Any]], to directory: URL, now: TimeInterval) throws {
        let target = directory.appendingPathComponent("last-scan.json")
        let payload = apps as NSArray
        guard lastPayload != payload || now - lastWrite >= 60 || !FileManager.default.fileExists(atPath: target.path) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: [
            "scannedAt": ISO8601DateFormatter().string(from: Date()), "applications": apps
        ], options: [.prettyPrinted, .sortedKeys])
        try data.write(to: target, options: .atomic)
        lastPayload = payload
        lastWrite = now
    }
}
