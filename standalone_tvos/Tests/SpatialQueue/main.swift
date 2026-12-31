import Foundation

@main
struct SpatialQueueChecks {
    static func main() async throws {
        let queue = NuvioSpatialPacketQueue()
        let first = NuvioSpatialPacketBatch(bytes: Data([1, 2]), firstTime: 1, lastTime: 1.1, count: 2)
        let second = NuvioSpatialPacketBatch(bytes: Data([3, 4]), firstTime: 2, lastTime: 2.1, count: 2)
        try await queue.append(first)
        try await queue.append(second)
        let initial = await queue.snapshot()
        precondition(initial.bytes == 4 && initial.seconds > 1)
        let a = try await queue.next()
        let b = try await queue.next()
        precondition(a?.bytes == first.bytes && b?.bytes == second.bytes)
        await queue.finish()
        let eof = try await queue.next()
        if let _ = eof { fatalError("expected EOF") }

        // Fill the time budget, confirm the producer resumes when capacity
        // becomes available, and verify every batch is still FIFO.
        let bounded = NuvioSpatialPacketQueue()
        let base = NuvioSpatialPacketBatch(bytes: Data([1]), firstTime: 0, lastTime: 0.1, count: 1)
        let far = NuvioSpatialPacketBatch(bytes: Data([2]), firstTime: 12, lastTime: 12.1, count: 1)
        try await bounded.append(base)
        try await bounded.append(far)
        let full = await bounded.snapshot()
        precondition(full.saturated)
        async let producer: Void = bounded.append(second)
        let before = try await bounded.next()
        precondition(before?.bytes == base.bytes)
        try await producer
        let after = try await bounded.next()
        let last = try await bounded.next()
        precondition(after?.bytes == far.bytes && last?.bytes == second.bytes)

        let waiting = NuvioSpatialPacketQueue()
        let reader = Task { try await waiting.next() }
        reader.cancel()
        do {
            _ = try await reader.value
            fatalError("expected cancellation")
        } catch is CancellationError {
            // Canceling a seek never strands a producer or consumer.
        }
        print("TrueHD packet queue FIFO, bounded backpressure, EOF and cancellation checks passed")
    }
}
