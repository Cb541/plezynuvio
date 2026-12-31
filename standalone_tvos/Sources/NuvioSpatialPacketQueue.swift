import Foundation

/// Separate HTTP/demux from the sequential decoder. Keep the existing bounded
/// 20-second forward reservoir plus a modest rolling compressed history.
/// A cached seek moves the consumer to an actual TrueHD major sync; the
/// existing producer keeps reading without reopening or rescanning the MKV.
actor NuvioSpatialPacketQueue {
    struct Snapshot: Sendable {
        let seconds: Double
        let bytes: Int
        let ended: Bool
        let saturated: Bool
    }
    private var batches: [NuvioSpatialPacketBatch] = []
    private var cursor = 0
    private var firstOverride: NuvioSpatialPacketBatch?
    private var byteCount = 0
    private var historyBytes = 0
    private var ended = false
    private var failure: Error?
    private var consumer = 0
    private let maxBytes = 20 * 1024 * 1024
    private let maxBatches = 320
    private let maxSeconds = 20.0
    private let maxHistoryBytes = 16 * 1024 * 1024
    private let maxHistoryBatches = 320
    private let maxHistorySeconds = 24.0

    private var seconds: Double {
        guard cursor < batches.count, let last = batches.last else { return 0 }
        return max(0, last.lastTime - (firstOverride?.firstTime ?? batches[cursor].firstTime))
    }

    private var saturated: Bool {
        byteCount >= maxBytes || batches.count - cursor >= maxBatches || seconds >= maxSeconds
    }

    func snapshot() -> Snapshot {
        Snapshot(seconds: seconds, bytes: byteCount, ended: ended, saturated: saturated)
    }

    func append(_ batch: NuvioSpatialPacketBatch) async throws {
        while cursor < batches.count &&
            (saturated || batch.bytes.count > maxBytes - byteCount) {
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        try Task.checkCancellation()
        batches.append(batch)
        byteCount += batch.bytes.count
    }

    /// Invalidate any suspended old consumers (including an enqueue racing a
    /// seek). A new consumer may read only its own epoch.
    func newConsumer() -> Int {
        consumer += 1
        return consumer
    }

    /// Reuse only contiguous cached packets from a real major sync immediately
    /// before the destination. Require a small amount of audio beyond it
    /// unless demux has reached EOF. A cache miss leaves the queue unchanged.
    func seek(to time: Double) -> Int? {
        guard time.isFinite, failure == nil, let last = batches.last,
              last.lastTime >= time + (ended ? 0 : 0.65) else { return nil }
        var match: (Int, NuvioSpatialPacketSync)?
        for (index, batch) in batches.enumerated() where batch.firstTime <= time {
            for sync in batch.syncPoints where sync.time <= time {
                if match == nil || sync.time >= match!.1.time { match = (index, sync) }
            }
        }
        guard let (index, sync) = match, time - sync.time <= 1.0 else { return nil }
        let first = batches[index].starting(at: sync)
        cursor = index
        firstOverride = first
        historyBytes = batches[..<index].reduce(0) { $0 + $1.bytes.count }
        byteCount = first.bytes.count + batches[(index + 1)...].reduce(0) { $0 + $1.bytes.count }
        pruneHistory()
        consumer += 1
        return consumer
    }

    func next(consumer epoch: Int? = nil) async throws -> NuvioSpatialPacketBatch? {
        while cursor >= batches.count && !ended {
            if let epoch, epoch != consumer { throw CancellationError() }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try Task.checkCancellation()
        if let epoch, epoch != consumer { throw CancellationError() }
        guard cursor < batches.count else {
            if let failure { throw failure }
            return nil
        }
        let original = batches[cursor]
        let batch = firstOverride ?? original
        firstOverride = nil
        cursor += 1
        byteCount -= batch.bytes.count
        historyBytes += original.bytes.count
        pruneHistory()
        return batch
    }

    private func pruneHistory() {
        // Keep only compressed packets; retain neither decoded PCM nor
        // interleaved video. Never trim anything still needed by the reader.
        while cursor > 0 {
            let latest = batches[cursor - 1].lastTime
            guard cursor > maxHistoryBatches || historyBytes > maxHistoryBytes ||
                    latest - batches[0].firstTime > maxHistorySeconds else { break }
            historyBytes -= batches.removeFirst().bytes.count
            cursor -= 1
        }
    }

    func finish(error: Error? = nil) {
        failure = error
        ended = true
    }
}
