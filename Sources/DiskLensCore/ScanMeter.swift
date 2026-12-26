import Foundation

/// Turns running scan totals into a speed and an idle time.
public struct ScanMeter: Sendable {
    private var samples: [(time: TimeInterval, items: Int)] = []
    private var lastChange: TimeInterval?
    private let window: TimeInterval

    /// Files and folders per second over the last few seconds.
    public private(set) var rate = 0.0
    /// Seconds since the totals last changed.
    public private(set) var idle: TimeInterval = 0

    public init(window: TimeInterval = 5) { self.window = window }

    public mutating func update(items: Int, at time: TimeInterval) {
        if samples.last?.items != items || lastChange == nil { lastChange = time }
        samples.append((time, items))
        // Keep one sample at or beyond the window so the rate always spans it.
        while samples.count > 2, samples[1].time <= time - window { samples.removeFirst() }
        idle = time - (lastChange ?? time)
        let first = samples[0]
        rate = time > first.time ? Double(items - first.items) / (time - first.time) : 0
    }

    /// Share of the volume's used space measured so far. An estimate, so it stops short of 100%.
    public static func fraction(measured: Int64, used: Int64) -> Double? {
        guard used > 0 else { return nil }
        return min(0.99, max(0, Double(measured) / Double(used)))
    }
}
