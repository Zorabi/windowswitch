// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import CoreGraphics
import Foundation

/// WindowServer supplies the on-screen list in front-to-back order.
enum WindowOrder {
    case clear, covered, missing

    static func current(pid: pid_t, id: CGWindowID) -> Self {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [[String: Any]] ?? []
        return observe(pid: pid, id: id, in: rows)
    }

    static func observe(pid: pid_t, id: CGWindowID, in rows: [[String: Any]]) -> Self {
        func visibleBounds(_ row: [String: Any]) -> CGRect? {
            guard (row[kCGWindowIsOnscreen as String] as? Bool) != false,
                  (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0.05,
                  let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  !rect.isEmpty else { return nil }
            return rect
        }

        guard let index = rows.firstIndex(where: {
            ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id &&
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
        }), let target = visibleBounds(rows[index]) else { return .missing }
        let covered = rows[..<index].contains { row in
            guard (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let rect = visibleBounds(row), rect.width >= 70, rect.height >= 70 else { return false }
            return !rect.intersection(target).isEmpty
        }
        return covered ? .covered : .clear
    }
}

enum WindowFocusVerification {
    case initial, retry, afterRaise

    enum Action { case confirm, retry, raise, unconfirmed }

    static let raiseDeadline: TimeInterval = 0.35
    static let verificationDeadline: TimeInterval = 0.6

    var delay: TimeInterval {
        // A previous window can move back above the key window just after activation.
        switch self {
        case .initial: return 0.09
        case .retry: return 0.1
        case .afterRaise: return 0.05
        }
    }

    /// A nil order is the AX-only path when the system provides no window ID.
    func action(isFrontmost: Bool, focused: Bool, order: WindowOrder?, age: TimeInterval) -> Action {
        guard isFrontmost, focused, order != .missing else {
            return self == .initial && age < Self.verificationDeadline ? .retry : .unconfirmed
        }
        if order == .covered {
            return self != .afterRaise && age < Self.raiseDeadline ? .raise : .unconfirmed
        }
        return .confirm
    }
}
