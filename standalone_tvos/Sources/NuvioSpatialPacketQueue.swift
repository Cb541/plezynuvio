import Foundation

/// Separate the HTTP/demux producer from the sequential object decoder. Keep a
/// bounded reservoir of compressed audio, not a huge decoded PCM/video cache.
/// Backpressure never discards packets or allows concurrent decoder calls.
/// Waiting tasks are cancellation-aware, including on seeks and fallback.
actor NuvioSpatialPacketQueue {
    struct Snapshot: Sendable {
        let seconds: Double
        let bytes: Int
        let ended: Bool
        let saturated: Bool
    }
    private var batches: [NuvioSpatialPacketBatch] = []
    private var byteCount = 0
    private var ended = false
    private let maxBytes = 20 * 1024 * 1024
    private let maxBatches = 320
    private let maxSeconds = 20.0

    private var seconds: Double {
        guard let first = batches.first, let last = batches.last else { return 0 }
        return max(0, last.lastTime - first.firstTime)
    }

    private var saturated: Bool {
        byteCount >= maxBytes || batches.count >= maxBatches || seconds >= maxSeconds
    }

    func snapshot() -> Snapshot {
        Snapshot(seconds: seconds, bytes: byteCount, ended: ended, saturated: saturated)
    }

    func append(_ batch: NuvioSpatialPacketBatch) async throws {
        // A single unusually large input can occupy an empty queue, but do not
        // accept additional data until it is consumed.
        while !batches.isEmpty &&
            (saturated || batch.bytes.count > maxBytes - byteCount) {
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        try Task.checkCancellation()
        batches.append(batch)
        byteCount += batch.bytes.count
    }

    func next() async throws -> NuvioSpatialPacketBatch? {
        while batches.isEmpty && !ended {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try Task.checkCancellation()
        guard !batches.isEmpty else { return nil }
        let batch = batches.removeFirst()
        byteCount -= batch.bytes.count
        return batch
    }

    func finish() { ended = true }
}
