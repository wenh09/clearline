import Foundation

/// A rolling window of aggregate byte rates. Never persist individual samples.
struct Traffic {
    struct Rate: Equatable {
        let down: Double
        let up: Double
    }

    static let capacity = 60
    private(set) var rates: [Rate] = []
    private var previous: (time: TimeInterval, down: Int64, up: Int64)?

    mutating func sample(time: TimeInterval, down: Int64, up: Int64) {
        guard down >= 0, up >= 0 else { return }
        defer { previous = (time, down, up) }
        guard let last = previous else { return }
        let dt = time - last.time
        // Ignore backlogged events after a sleep or a counter reset.
        guard dt > 0.1, dt < 5, down >= last.down, up >= last.up else {
            rates.removeAll(keepingCapacity: true)
            return
        }
        rates.append(Rate(down: Double(down - last.down) / dt, up: Double(up - last.up) / dt))
        if rates.count > Self.capacity { rates.removeFirst() }
    }
}
