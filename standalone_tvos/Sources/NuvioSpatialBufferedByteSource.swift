import Foundation
import SpatialAudioBridge

/// Coalesce the demuxer's small sequential reads, and overlap a single next
/// range with decoding the current one. Only the two 8 MiB windows are retained;
/// metadata and unusually large reads use the original exact-range behavior.
/// A generation fence prevents a canceled seek from publishing stale data.
@available(tvOS 26.0, *)
actor NuvioSpatialBufferedByteSource: MediaByteSource {
    private let upstream: HTTPByteSource
    private let windowSize: Int64 = 8 * 1024 * 1024
    private var size: Int64?
    private var latestGeneration = 0
    private var activeGeneration: Int?
    private var current: (range: Range<Int64>, data: Data)?
    private var pending: (range: Range<Int64>, task: Task<Data, Error>)?

    init(url: URL) { upstream = HTTPByteSource(url: url) }

    func length() async throws -> Int64 {
        if let size { return size }
        let result = try await upstream.length()
        size = result
        return result
    }

    func begin(generation: Int) throws {
        try Task.checkCancellation()
        guard generation > latestGeneration else { throw CancellationError() }
        latestGeneration = generation
        clear()
        activeGeneration = generation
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

    private func contains(_ outer: Range<Int64>, _ inner: Range<Int64>) -> Bool {
        outer.lowerBound <= inner.lowerBound && inner.upperBound <= outer.upperBound
    }

    private func slice(_ data: Data, from outer: Range<Int64>, for inner: Range<Int64>) -> Data {
        let start = data.startIndex + Int(inner.lowerBound - outer.lowerBound)
        return data.subdata(in: start..<(start + inner.count))
    }

    private func check(_ generation: Int) throws {
        try Task.checkCancellation()
        guard activeGeneration == generation else { throw CancellationError() }
    }

    private func startPrefetch(after end: Int64, length: Int64) {
        guard end < length, pending == nil else { return }
        let range = end..<(end + min(windowSize, length - end))
        let source = upstream
        pending = (range, Task.detached(priority: .userInitiated) {
            try await source.read(range)
        })
    }

    func read(_ range: Range<Int64>) async throws -> Data {
        try Task.checkCancellation()
        guard let generation = activeGeneration else {
            return try await upstream.read(range)
        }
        let length = try await length()
        try check(generation)
        guard range.lowerBound >= 0, range.lowerBound < length, !range.isEmpty else { return Data() }
        let requested = range.lowerBound..<min(range.upperBound, length)
        if let current, contains(current.range, requested) {
            return slice(current.data, from: current.range, for: requested)
        }
        if let next = pending, contains(next.range, requested) {
            do {
                let data = try await withTaskCancellationHandler {
                    try await next.task.value
                } onCancel: { next.task.cancel() }
                try check(generation)
                pending = nil
                if data.count == next.range.count {
                    current = (next.range, data)
                    startPrefetch(after: next.range.upperBound, length: length)
                    return slice(data, from: next.range, for: requested)
                }
            } catch {
                try check(generation)
                pending = nil
                // Retry in the foreground if prefetch was rejected or failed.
            }
        }
        pending?.task.cancel()
        pending = nil
        current = nil
        if requested.count > Int(windowSize) {
            let data = try await upstream.read(requested)
            try check(generation)
            return data
        }
        let expanded = requested.lowerBound..<(requested.lowerBound + min(windowSize, length - requested.lowerBound))
        do {
            let data = try await upstream.read(expanded)
            try check(generation)
            if data.count == expanded.count {
                current = (expanded, data)
                startPrefetch(after: expanded.upperBound, length: length)
                return slice(data, from: expanded, for: requested)
            }
        } catch {
            try check(generation)
        }
        // Some hosts reject larger ranges. Preserve compatibility with the
        // demuxer's original request rather than failing the entire stream.
        let exact = try await upstream.read(requested)
        try check(generation)
        return exact
    }
}
