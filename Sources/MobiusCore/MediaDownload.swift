import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum MediaDownloadError: Error, Sendable, LocalizedError {
    case noCompatibleStreams
    case liveStream
    case http(Int)

    public var errorDescription: String? {
        switch self {
        case .noCompatibleStreams: "No H.264/AAC streams to download were found."
        case .liveStream: "Livestreams can't be downloaded."
        case .http(let code): "The download failed (HTTP \(code))"
        }
    }
}

/// Saves a video's tracks to files; the app then joins them into one MP4.
public enum MediaDownload {
    /// Failed attempts in a row, without any new data, before giving up.
    private static let maxFailures = 4

    // MARK: SABR (on-device source)

    /// One track being written; survives a new SABR session, so an interrupted download carries on.
    private struct TrackFile {
        let url: URL
        var format: SabrFormat?
        var nextSegment = 1
        var length: UInt64 = 0
    }

    /// Downloads the formats picked by `select`, each to the file at the same position in `files`, as
    /// fragmented MP4. Starts a new session when YouTube ends one, continuing after the last segment.
    /// - Parameter progress: called with 0...1, off the main thread.
    public static func sabr(
        videoId: String, files: [URL],
        select: @Sendable ([SabrFormat]) throws -> [SabrFormat],
        progress: @Sendable (Double) -> Void
    ) async throws {
        var tracks = files.map { TrackFile(url: $0) }
        var failures = 0
        while true {
            var gotData = false
            do {
                let manifest = try await YouTubeExtractor.sabrManifest(videoId: videoId)
                let formats = try select(manifest.formats)
                guard formats.count == tracks.count else { throw MediaDownloadError.noCompatibleStreams }
                let session = SabrSession(manifest: manifest)
                // Progress by bitrate, which is close to the share of the total size.
                let total = Double(max(formats.reduce(0) { $0 + max($1.bitrate, 1) }, 1))
                var before = 0.0
                for (i, format) in formats.enumerated() {
                    let weight = Double(max(format.bitrate, 1)) / total
                    try await download(format, session: session, to: &tracks[i]) { fraction in
                        gotData = true
                        progress(before + weight * fraction)
                    }
                    before += weight
                }
                return
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if error is MediaDownloadError || error is ExtractorError { throw error }
                failures = gotData ? 1 : failures + 1
                PlaybackLog.shared.add("\(videoId) interrupted (\(failures)): \(error.localizedDescription)", "download")
                guard failures < maxFailures else { throw error }
                try await Task.sleep(nanoseconds: UInt64(failures) * 2_000_000_000)
            }
        }
    }

    private static func download(
        _ format: SabrFormat, session: SabrSession, to track: inout TrackFile, progress: (Double) -> Void
    ) async throws {
        let index = try await session.index(for: format)
        let count = index.segmentDurations.count
        // A re-encoded format (or another one) doesn't fit what's already written.
        if track.format?.itag != format.itag || track.format?.lastModified != format.lastModified
            || track.format?.xtags != format.xtags {
            try index.initSegment.write(to: track.url)
            track.format = format
            track.nextSegment = 1
            track.length = UInt64(index.initSegment.count)
        }
        let handle = try FileHandle(forWritingTo: track.url)
        defer { try? handle.close() }
        // Drops a segment that was only partly written.
        try handle.truncate(atOffset: track.length)
        try handle.seek(toOffset: track.length)
        while track.nextSegment <= count {
            try Task.checkCancellation()
            let data = try await session.segment(track.nextSegment, of: format)
            try handle.write(contentsOf: data)
            await session.discardSegments(through: track.nextSegment, of: format)
            track.length += UInt64(data.count)
            track.nextSegment += 1
            progress(Double(track.nextSegment - 1) / Double(count))
        }
    }

    // MARK: Plain files (Piped source)

    /// The files to download from a Piped `/streams` response, video first: separate H.264 and AAC tracks,
    /// else a file with both. `maxQuality` is the "720p" height; the lowest is used when all are above it.
    public static func pipedStreams(_ streams: Streams, maxQuality: Int?, audioOnly: Bool) throws -> [PipedStream] {
        guard !streams.isLive else { throw MediaDownloadError.liveStream }
        func pick(_ videos: [PipedStream]) -> PipedStream? {
            func rank(_ s: PipedStream) -> (Int, Int, Int) { (s.resolution ?? 0, s.fps ?? 0, s.bitrate ?? 0) }
            let sorted = videos.sorted { rank($0) > rank($1) }
            guard let maxQuality else { return sorted.first }
            return sorted.first { ($0.resolution ?? 0) <= maxQuality } ?? sorted.last
        }
        func rank(_ s: PipedStream) -> (Int, Int) {
            (s.audioTrackType == nil || s.audioTrackType == "ORIGINAL" ? 1 : 0, s.bitrate ?? 0)
        }
        let audio = streams.audioStreams
            .filter { $0.url != nil && $0.mimeType == "audio/mp4" && ($0.codec ?? "mp4a").hasPrefix("mp4a") }
            .max { rank($0) < rank($1) }
        if audioOnly {
            guard let audio else { throw MediaDownloadError.noCompatibleStreams }
            return [audio]
        }
        let videos = streams.videoStreams.filter { $0.url != nil && $0.mimeType == "video/mp4" }
        if let audio, let video = pick(videos.filter { $0.videoOnly == true && ($0.codec ?? "").hasPrefix("avc1") }) {
            return [video, audio]
        }
        guard let muxed = pick(videos.filter { $0.videoOnly != true }) else { throw MediaDownloadError.noCompatibleStreams }
        return [muxed]
    }

    /// Downloads plain files in ranges (YouTube throttles whole-file requests), one after the other.
    public static func files(
        _ sources: [(url: URL, file: URL)], session: URLSession = .shared, progress: @Sendable (Double) -> Void
    ) async throws {
        for (i, source) in sources.enumerated() {
            try await file(source.url, to: source.file, session: session) { fraction in
                progress((Double(i) + fraction) / Double(sources.count))
            }
        }
    }

    private static func file(_ url: URL, to file: URL, session: URLSession, progress: (Double) -> Void) async throws {
        let chunk = 4 << 20
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var offset = 0
        var total: Int?
        var failures = 0
        while total.map({ offset < $0 }) ?? true {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.setValue("bytes=\(offset)-\(offset + chunk - 1)", forHTTPHeaderField: "Range")
            do {
                let (data, response) = try await session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                switch status {
                case 206:
                    // "bytes 0-4194303/123456"
                    let range = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range")
                    total = range?.split(separator: "/").last.flatMap { Int($0) } ?? total
                    // Without a total, a short chunk is the last one.
                    if total == nil, data.count < chunk { total = offset + data.count }
                    guard !data.isEmpty else { throw URLError(.networkConnectionLost) }
                case 200 where offset == 0:
                    total = data.count // the server ignores ranges and sent everything
                default:
                    throw MediaDownloadError.http(status)
                }
                try handle.write(contentsOf: data)
                offset += data.count
                failures = 0
                if let total, total > 0 { progress(min(Double(offset) / Double(total), 1)) }
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if case MediaDownloadError.http(let code) = error, code < 500 { throw error }
                failures += 1
                guard failures < maxFailures else { throw error }
                try handle.truncate(atOffset: UInt64(offset))
                try handle.seek(toOffset: UInt64(offset))
                try await Task.sleep(nanoseconds: UInt64(failures) * 2_000_000_000)
            }
        }
    }
}
