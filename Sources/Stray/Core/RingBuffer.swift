import Foundation

/// Ring buffer for one process's time series.
///
/// The name is a commitment: the first version did `removeFirst`, i.e. shifted the whole
/// array on every append. With 765 processes × 120 samples that is ~92 thousand
/// element moves on every tick — in a tool that brags about its own
/// CPU usage. Now we overwrite in place, in constant time.
struct RingBuffer<T> {
    private var storage: [T?]
    private var head = 0        // where the next element goes
    private var filled = 0

    init(capacity: Int) { storage = Array(repeating: nil, count: max(1, capacity)) }

    mutating func append(_ value: T) {
        storage[head] = value
        head = (head + 1) % storage.count
        if filled < storage.count { filled += 1 }
    }

    /// Returns the samples in chronological order.
    var values: [T] {
        guard filled > 0 else { return [] }
        let start = filled == storage.count ? head : 0
        return (0..<filled).compactMap { storage[(start + $0) % storage.count] }
    }

    var count: Int { filled }

    /// The latest sample in constant time.
    ///
    /// `values.last` looked innocent, but it copied the WHOLE buffer — up to 120 elements
    /// plus an array allocation — just to read one. Called for each of the 500 processes
    /// on every tick, twice.
    var last: T? {
        guard filled > 0 else { return nil }
        return storage[(head - 1 + storage.count) % storage.count]
    }

    /// The last two samples without copying the whole history — for the pre-filter
    /// that runs over every process on every tick.
    var lastTwo: (T?, T?) {
        guard filled > 0 else { return (nil, nil) }
        let last = (head - 1 + storage.count) % storage.count
        let prev = (head - 2 + storage.count) % storage.count
        return (filled > 1 ? storage[prev] : nil, storage[last])
    }
}
