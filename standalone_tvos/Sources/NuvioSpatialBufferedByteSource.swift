import Foundation
import SpatialAudioBridge

/// Bounded byte windows over a validated HTTP source. Retry transient failures
/// at the exact same offset so the decoder never sees missing or repeated data.
/// Adapt the window down when a provider rejects large reads.
@available(tvOS 26.0, *)
actor NuvioSpatialBufferedByteSource: MediaByteSource {
    private let upstream: NuvioSpatialHTTPRangeReader
    private var windowSize: Int64 = 8 * 1024 * 1024
    private let minimumWindow: Int64 = 2 * 1024 * 1024
    private var quickWindows = 0
    private var preferredWindow: Int64 {
        // A near-immediate seek should not wait for a whole 8 MiB range
        // before the first audio packet can be passed to the decoder.
        min(windowSize, quickWindows >= 2 ? minimumWindow :
                (quickWindows == 1 ? minimumWindow * 2 : windowSize))
    }

    private func advanceQuickWindow() { quickWindows = max(0, quickWindows - 1) }
    private var size: Int64?
    private var latestGeneration = 0
    private var activeGeneration: Int?
    private var current: (range: Range<Int64>, data: Data)?
    private var pending: (range: Range<Int64>, task: Task<NuvioSpatialHTTPRangeReader.Result, Error>)?

    init(url: URL) { upstream = NuvioSpatialHTTPRangeReader(url: url) }

    private func check(_ generation: Int?) throws {
        try Task.checkCancellation()
        if let generation, activeGeneration != generation { throw CancellationError() }
    }

    private func checked(_ response: NuvioSpatialHTTPRangeReader.Result) throws -> Data {
        if let size, response.total != size { throw NuvioSpatialRangeIssue.resourceChanged }
        return response.data
    }

    /// Foreground exact reads may retry twice; speculative larger reads make
    /// only one attempt, then shrink back toward the original demux range.
    private func fetch(_ range: Range<Int64>, retries: Int, generation: Int?) async throws -> NuvioSpatialHTTPRangeReader.Result {
        var attempt = 0
        while true {
            try check(generation)
            do {
                let result = try await upstream.read(range)
                try check(generation)
                let initial = try checked(result)
                let expectedEnd = min(range.upperBound, result.total)
                guard expectedEnd > range.lowerBound else { throw NuvioSpatialRangeIssue.invalidRange }
                if initial.count == Int(expectedEnd - range.lowerBound) { return result }
                // Some origins deliberately cap the size of a range. Assemble
                // contiguous exact subranges for foreground reads, never pass
                // an incomplete range into the demuxer.
                guard retries > 0, !initial.isEmpty else { throw NuvioSpatialRangeIssue.shortRead }
                var data = initial
                var parts = 1
                while Int64(data.count) < expectedEnd - range.lowerBound && parts < 24 {
                    try check(generation)
                    let offset = range.lowerBound + Int64(data.count)
                    let next = try await upstream.read(offset..<expectedEnd)
                    try check(generation)
                    guard next.total == result.total else { throw NuvioSpatialRangeIssue.resourceChanged }
                    guard !next.data.isEmpty else { throw NuvioSpatialRangeIssue.shortRead }
                    data.append(next.data)
                    parts += 1
                }
                guard Int64(data.count) == expectedEnd - range.lowerBound else { throw NuvioSpatialRangeIssue.shortRead }
                return NuvioSpatialHTTPRangeReader.Result(data: data, total: result.total)
            } catch let issue as NuvioSpatialRangeIssue {
                try check(generation)
                guard issue.retryable, attempt < retries else { throw issue }
                attempt += 1
                let delay: UInt64 = issue == .http(429) ? UInt64(attempt) * 1_500_000_000 :
                    (attempt == 1 ? 450_000_000 : 1_200_000_000)
                try await Task.sleep(nanoseconds: delay)
            }
        }
    }

    func length() async throws -> Int64 {
        if let size { return size }
        let result: NuvioSpatialHTTPRangeReader.Result
        do {
            result = try await fetch(0..<1, retries: 2, generation: nil)
        } catch let issue as NuvioSpatialRangeIssue {
            // A few media hosts reject tiny probes even when normal range
            // requests work. Test a small real range before declaring failure.
            guard issue == .http(400) || issue == .http(416) || issue == .invalidRange else { throw issue }
            result = try await fetch(0..<65_536, retries: 2, generation: nil)
        }
        try Task.checkCancellation()
        size = result.total
        return result.total
    }

    func begin(generation: Int, fastSeek: Bool) throws {
        try Task.checkCancellation()
        guard generation > latestGeneration else { throw CancellationError() }
        latestGeneration = generation
        clear()
        activeGeneration = generation
        quickWindows = fastSeek ? 2 : 0
    }

    func cancel(generation: Int) {
        guard generation >= latestGeneration else { return }
        latestGeneration = generation
        activeGeneration = nil
        clear()
    }

    private func clear() {
        pending?.task.cancel()
        pending = nil
        current = nil
    }

    private func shrink() {
        windowSize = max(minimumWindow, windowSize / 2)
    }

    private func contains(_ outer: Range<Int64>, _ inner: Range<Int64>) -> Bool {
        outer.lowerBound <= inner.lowerBound && inner.upperBound <= outer.upperBound
    }

    private func slice(_ data: Data, from outer: Range<Int64>, for inner: Range<Int64>) -> Data {
        let start = data.startIndex + Int(inner.lowerBound - outer.lowerBound)
        return data.subdata(in: start..<(start + inner.count))
    }

    private func startPrefetch(after end: Int64, length: Int64) {
        guard end < length, pending == nil else { return }
        let range = end..<(end + min(preferredWindow, length - end))
        let source = upstream
        pending = (range, Task.detached(priority: .userInitiated) {
            try await source.read(range)
        })
    }

    func read(_ range: Range<Int64>) async throws -> Data {
        try Task.checkCancellation()
        let generation = activeGeneration
        let length = try await length()
        try check(generation)
        guard range.lowerBound >= 0, range.lowerBound < length, !range.isEmpty else { return Data() }
        let requested = range.lowerBound..<min(range.upperBound, length)
        guard let generation else {
            // Metadata opens and cues are random-access, not speculative.
            return try await fetch(requested, retries: 2, generation: nil).data
        }
        if let current, contains(current.range, requested) {
            return slice(current.data, from: current.range, for: requested)
        }
        // Reuse an adjacent prefetched window even when a parser read
        // straddles the boundary. Otherwise every crossing cancels the
        // next transfer and downloads already cached interleaved video.
        let prefix: (range: Range<Int64>, data: Data)? = current.flatMap { cached in
            guard let next = pending, cached.range.upperBound == next.range.lowerBound,
                  requested.lowerBound >= cached.range.lowerBound,
                  requested.lowerBound < cached.range.upperBound,
                  requested.upperBound > cached.range.upperBound,
                  requested.upperBound <= next.range.upperBound else { return nil }
            let part = requested.lowerBound..<cached.range.upperBound
            return (part, slice(cached.data, from: cached.range, for: part))
        }
        if let next = pending, contains(next.range, requested) || prefix != nil {
            do {
                let response = try await withTaskCancellationHandler {
                    try await next.task.value
                } onCancel: { next.task.cancel() }
                try check(generation)
                pending = nil
                let data = try checked(response)
                guard data.count == next.range.count else { throw NuvioSpatialRangeIssue.shortRead }
                current = (next.range, data)
                advanceQuickWindow()
                startPrefetch(after: next.range.upperBound, length: length)
                if let prefix {
                    var joined = prefix.data
                    joined.append(slice(data, from: next.range,
                                        for: prefix.range.upperBound..<requested.upperBound))
                    return joined
                }
                return slice(data, from: next.range, for: requested)
            } catch let issue as NuvioSpatialRangeIssue {
                try check(generation)
                pending = nil
                if issue.terminal { throw issue }
                shrink()
            } catch {
                try check(generation)
                pending = nil
                shrink()
            }
        }
        pending?.task.cancel()
        pending = nil
        current = nil
        let expanded = requested.lowerBound..<(requested.lowerBound + min(preferredWindow, length - requested.lowerBound))
        if contains(expanded, requested) && expanded != requested {
            do {
                let data = try await fetch(expanded, retries: 0, generation: generation).data
                try check(generation)
                current = (expanded, data)
                advanceQuickWindow()
                startPrefetch(after: expanded.upperBound, length: length)
                return slice(data, from: expanded, for: requested)
            } catch let issue as NuvioSpatialRangeIssue {
                try check(generation)
                if issue.terminal { throw issue }
                shrink()
            }
        }
        let exact = try await fetch(requested, retries: 2, generation: generation).data
        try check(generation)
        // Continue in a smaller window after a host rejects large ranges.
        current = (requested, exact)
        advanceQuickWindow()
        if requested.count <= Int(windowSize) {
            startPrefetch(after: requested.upperBound, length: length)
        }
        return exact
    }
}
