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
        let far = NuvioSpatialPacketBatch(bytes: Data([2]), firstTime: 20, lastTime: 20.1, count: 1)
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

        // Seek into already consumed history and unread forward packets.
        // A new decoder must begin at a verified major sync byte offset.
        let cached = NuvioSpatialPacketQueue()
        var batcher = NuvioSpatialBatcher()
        precondition(batcher.append(Data([10]), at: 10, syncPoint: true) == nil)
        precondition(batcher.append(Data([11]), at: 10.04) == nil)
        precondition(batcher.append(Data([12, 13]), at: 10.08, syncPoint: true) == nil)
        let mixed = batcher.finish()!
        precondition(mixed.syncPoints.count == 2 && mixed.syncPoints[1].offset == 2)
        try await cached.append(mixed)
        let following = NuvioSpatialPacketBatch(bytes: Data([14, 15]), firstTime: 10.15, lastTime: 10.9, count: 2,
            syncPoints: [.init(offset: 0, time: 10.15, packetIndex: 0)])
        try await cached.append(following)
        let farAhead = NuvioSpatialPacketBatch(bytes: Data([16]), firstTime: 11, lastTime: 11.2, count: 1,
            syncPoints: [.init(offset: 0, time: 11, packetIndex: 0)])
        try await cached.append(farAhead)
        let originalEpoch = await cached.newConsumer()
        let consumed = try await cached.next(consumer: originalEpoch)
        precondition(consumed?.bytes == mixed.bytes)
        let miss = await cached.seek(to: 30)
        precondition(miss == nil)
        let rewound = await cached.seek(to: 10.1)
        precondition(rewound != nil)
        do {
            _ = try await cached.next(consumer: originalEpoch)
            fatalError("obsolete consumer read the new timeline")
        } catch is CancellationError {}
        let trimmed = try await cached.next(consumer: rewound!)
        precondition(trimmed?.bytes == Data([12, 13]) && trimmed?.firstTime == 10.08)
        let followingAgain = try await cached.next(consumer: rewound!)
        precondition(followingAgain?.bytes == following.bytes)
        let forward = await cached.seek(to: 10.2)
        precondition(forward != nil)
        let forwardStart = try await cached.next(consumer: forward!)
        precondition(forwardStart?.bytes == following.bytes)
        let forwardEnd = try await cached.next(consumer: forward!)
        precondition(forwardEnd?.bytes == farAhead.bytes)
        let snapshot = await cached.snapshot()
        precondition(snapshot.bytes == 0)
        // Unread packets need a sync too: text or arbitrary packet boundaries
        // are not sufficient proof a TrueHD decoder can restart.
        let noSync = NuvioSpatialPacketQueue()
        try await noSync.append(first)
        try await noSync.append(second)
        let noSyncSeek = await noSync.seek(to: 1.1)
        precondition(noSyncSeek == nil)
        // Retired history is bounded, even across long sessions.
        let rolling = NuvioSpatialPacketQueue()
        for i in 0..<40 {
            let frame = NuvioSpatialPacketBatch(bytes: Data([UInt8(i)]), firstTime: Double(i), lastTime: Double(i) + 0.1,
                count: 1, syncPoints: [.init(offset: 0, time: Double(i), packetIndex: 0)])
            try await rolling.append(frame)
            _ = try await rolling.next()
        }
        let evicted = await rolling.seek(to: 2)
        precondition(evicted == nil)
        let recent = await rolling.seek(to: 30)
        precondition(recent != nil)
        let waiting = NuvioSpatialPacketQueue()
        let reader = Task { try await waiting.next() }
        reader.cancel()
        do {
            _ = try await reader.value
            fatalError("expected cancellation")
        } catch is CancellationError {
            // Canceling a seek never strands a producer or consumer.
        }
        print("TrueHD packet queue FIFO, bounded history, sync-point cached seeking, epoch isolation, EOF and cancellation checks passed")
    }
}
