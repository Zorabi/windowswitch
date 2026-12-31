// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import Foundation

enum WindowFocusOrigin: String {
    case switcher, automaticReturn
}

/// No app, title or timestamp accompanies the bounded, independently sampled durations.
final class SwitchStatistics {
    static let shared = SwitchStatistics()

    struct Durations: Codable {
        private(set) var samples: [Double] = []

        mutating func record(_ value: Double?) {
            guard let value, value.isFinite, value >= 0 else { return }
            samples.append(value)
            if samples.count > 100 { samples.removeFirst(samples.count - 100) }
        }

        var p95: Double? {
            guard !samples.isEmpty else { return nil }
            return samples.sorted()[(95 * samples.count - 1) / 100]
        }
    }

    struct Timings: Codable {
        var total = Durations()
        var panel = Durations()
        var activation = Durations()
        var focus = Durations()
    }

    struct Snapshot: Codable {
        var since = Date()
        var today = Date()
        var todaySwitches = 0
        var switches = 0
        var reopens = 0
        var automaticReturns = 0
        private var storedAutomaticReturnFailures: Int?
        var automaticReturnFailures: Int { storedAutomaticReturnFailures ?? 0 }

        mutating func recordAutomaticReturnFailure() {
            storedAutomaticReturnFailures = automaticReturnFailures + 1
        }
        var totalMilliseconds: Double = 0
        var lastMilliseconds: Double?
        var longestMilliseconds: Double?
        // Optional for counters persisted before phase timings were introduced.
        var timings: Timings?

        mutating func recordDurations(total: Double, panel: Double?, activation: Double?, focus: Double?) {
            if timings == nil { timings = Timings() }
            timings?.total.record(total)
            timings?.panel.record(panel)
            timings?.activation.record(activation)
            timings?.focus.record(focus)
        }

        var averageMilliseconds: Double? {
            switches == 0 ? nil : totalMilliseconds / Double(switches)
        }

        mutating func updateDay(_ now: Date) {
            if !Calendar.current.isDate(today, inSameDayAs: now) {
                today = now
                todaySwitches = 0
            }
        }
    }

    private let queue = DispatchQueue(label: "dongx.windowswitch.statistics", qos: .utility)
    private let key = "switchStatistics.v1"
    private var state: Snapshot

    private init() {
        state = UserDefaults.standard.data(forKey: key)
            .flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) } ?? Snapshot()
    }

    func record(origin: WindowFocusOrigin, isReopen: Bool, outcome: String, milliseconds: Double,
                panel: Double? = nil, activation: Double? = nil) {
        let succeeded = outcome == "confirmed" || outcome == "application_opened"
        let failedReturn = origin == .automaticReturn && outcome != "cancelled" && outcome != "foreground_changed"
        guard (succeeded || failedReturn), milliseconds.isFinite, milliseconds >= 0 else { return }
        let finishedAt = Date()
        queue.async { [self] in
            state.updateDay(Date())
            switch origin {
            case .switcher:
                state.switches += 1
                if Calendar.current.isDate(finishedAt, inSameDayAs: state.today) { state.todaySwitches += 1 }
                if isReopen { state.reopens += 1 }
                state.recordDurations(total: milliseconds, panel: panel, activation: activation,
                                      focus: outcome == "confirmed" ? milliseconds : nil)
                state.totalMilliseconds += milliseconds
                state.lastMilliseconds = milliseconds
                state.longestMilliseconds = max(state.longestMilliseconds ?? 0, milliseconds)
            case .automaticReturn:
                if succeeded { state.automaticReturns += 1 }
                else { state.recordAutomaticReturnFailure() }
            }
            persist()
        }
    }

    func snapshot(_ completion: @escaping (Snapshot) -> Void) {
        queue.async { [self] in
            state.updateDay(Date())
            let snapshot = state
            DispatchQueue.main.async { completion(snapshot) }
        }
    }

    func reset(_ completion: @escaping () -> Void) {
        queue.async { [self] in
            state = Snapshot()
            persist()
            DispatchQueue.main.async { completion() }
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(state) { UserDefaults.standard.set(data, forKey: key) }
    }
}
