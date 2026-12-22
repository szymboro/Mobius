import AVFoundation
import MobiusCore
import Photos
import SwiftUI

/// A video saved (or being saved) on the device.
struct Download: Codable, Identifiable, Hashable {
    enum State: Codable, Hashable {
        case waiting
        case downloading
        case finished
        case failed(String)
    }

    let videoId: String
    /// "720p" as 720: the best quality to download; nil = the best there is.
    let quality: Int?
    let audioOnly: Bool
    let added: Date
    var state: State
    /// Title, channel, chapters etc., so the video opens without a connection. No stream URLs.
    var streams: Streams
    /// Relative to the download's folder: the app's container moves when it is updated.
    var fileName: String?
    var fileSize: Int?

    var id: String { videoId }
    var isFinished: Bool { state == .finished }
    var isActive: Bool { state == .waiting || state == .downloading }
}

/// Changes often, so it's apart from `DownloadManager`: only views showing progress re-render.
@MainActor
final class DownloadProgress: ObservableObject {
    @Published fileprivate(set) var fraction = 0.0
}

/// Downloads videos one at a time into Application Support/Downloads/<video id>/.
@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()

    /// Offered when the video's own qualities aren't known (it isn't open in the player).
    static let standardQualities = [1080, 720, 480, 360]

    /// Newest first.
    @Published private(set) var downloads: [Download] = []
    /// Result of saving to Photos, shown as an alert by `RootView`.
    @Published var notice: String?
    /// Of the download in the `.downloading` state.
    let progress = DownloadProgress()

    private let folder: URL
    private var task: Task<Void, Never>?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    private init() {
        folder = URL.applicationSupportDirectory.appending(path: "Downloads", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Can be downloaded again, so keep it out of iCloud backups.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = folder
        try? url.setResourceValues(values)
        load()
    }

    // MARK: Lookup

    func download(for videoId: String) -> Download? {
        downloads.first { $0.videoId == videoId }
    }

    /// The saved file, if the download is finished and the file is still there.
    func fileURL(for videoId: String) -> URL? {
        guard let download = download(for: videoId), download.isFinished, let name = download.fileName else { return nil }
        let url = directory(videoId).appending(path: name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func thumbnailURL(for videoId: String) -> URL? {
        let url = directory(videoId).appending(path: "thumbnail.jpg")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var totalSize: Int { downloads.reduce(0) { $0 + ($1.fileSize ?? 0) } }

    private func directory(_ videoId: String) -> URL {
        folder.appending(path: videoId, directoryHint: .isDirectory)
    }

    // MARK: Actions

    func start(_ video: VideoInfo, quality: Int?, audioOnly: Bool) {
        guard !video.videoId.isEmpty, download(for: video.videoId)?.isActive != true else { return }
        remove(video.videoId)
        let streams = Streams(
            title: video.title, uploader: video.uploaderName ?? "", uploaderUrl: video.uploaderUrl,
            uploaderAvatar: video.uploaderAvatar, thumbnailUrl: video.thumbnail ?? "",
            uploaderVerified: video.uploaderVerified, duration: video.duration ?? 0)
        downloads.insert(
            Download(videoId: video.videoId, quality: quality, audioOnly: audioOnly, added: .now,
                     state: .waiting, streams: streams),
            at: 0)
        save()
        startNext()
    }

    func retry(_ videoId: String) {
        guard let download = download(for: videoId), !download.isActive else { return }
        update(videoId) { $0.state = .waiting }
        startNext()
    }

    /// Cancels the download if it is running and deletes its files.
    func remove(_ videoId: String) {
        guard let download = download(for: videoId) else { return }
        downloads.removeAll { $0.videoId == videoId }
        if download.state == .downloading { task?.cancel() }
        try? FileManager.default.removeItem(at: directory(videoId))
        save()
    }

    /// Copies the video to the photo library; the download stays in the app.
    func saveToPhotos(_ videoId: String) {
        guard let file = fileURL(for: videoId) else { return }
        Task {
            do {
                try await PhotoLibrary.save(video: file)
                notice = "Saved to Photos."
            } catch {
                PlaybackLog.shared.add("saving \(videoId) to Photos failed: \(error)", "download")
                notice = error.localizedDescription
            }
        }
    }

    // MARK: Queue

    private func startNext() {
        guard task == nil, let next = downloads.last(where: { $0.state == .waiting }) else {
            if task == nil { setKeepsRunning(false) }
            return
        }
        setKeepsRunning(true)
        progress.fraction = 0
        update(next.videoId) { $0.state = .downloading }
        task = Task {
            let work = FileManager.default.temporaryDirectory
                .appending(path: "download-\(UUID().uuidString)", directoryHint: .isDirectory)
            do {
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                try await run(next, in: work)
            } catch {
                // Cancelled only by `remove`, which already took it off the list.
                if !Task.isCancelled {
                    PlaybackLog.shared.add("\(next.videoId) failed: \(error)", "download")
                    update(next.videoId) { $0.state = .failed(error.localizedDescription) }
                }
            }
            try? FileManager.default.removeItem(at: work)
            task = nil
            startNext()
        }
    }

    private func run(_ download: Download, in work: URL) async throws {
        let videoId = download.videoId
        let settings = AppSettings.shared
        let source = settings.streamSource
        PlaybackLog.shared.add("\(videoId) started: \(source.rawValue), \(download.audioOnly ? "audio" : PlayerViewModel.qualityLabel(download.quality))", "download")
        let streams = try await settings.streams(videoId: videoId)
        guard !streams.isLive else { throw MediaDownloadError.liveStream }

        let video = work.appending(path: "video.mp4"), audio = work.appending(path: "audio.m4a")
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.report(fraction, for: videoId) }
        }
        let files: [URL]
        switch source {
        case .onDevice:
            files = download.audioOnly ? [audio] : [video, audio]
            let quality = download.quality, audioOnly = download.audioOnly
            try await MediaDownload.sabr(videoId: videoId, files: files, select: { formats in
                guard let audio = SabrHLSServer.pickAudio(formats) else { throw MediaDownloadError.noCompatibleStreams }
                if audioOnly { return [audio] }
                let videos = SabrHLSServer.pickVideos(formats)
                let fitting = quality.flatMap { max in videos.first { SabrHLSServer.quality(of: $0) <= max } ?? videos.last }
                guard let video = fitting ?? videos.first else { throw MediaDownloadError.noCompatibleStreams }
                return [video, audio]
            }, progress: report)
        case .piped:
            let picked = try MediaDownload.pipedStreams(streams, maxQuality: download.quality, audioOnly: download.audioOnly)
            files = download.audioOnly ? [audio] : Array([video, audio].prefix(picked.count))
            let sources = zip(picked, files).compactMap { stream, file in
                stream.url.flatMap { URL(string: $0) }.map { (url: $0, file: file) }
            }
            guard sources.count == files.count else { throw MediaDownloadError.noCompatibleStreams }
            try await MediaDownload.files(sources, progress: report)
        }

        try Task.checkCancellation()
        let output = work.appending(path: download.audioOnly ? "output.m4a" : "output.mp4")
        try await MediaJoiner.join(files, to: output, expectedDuration: Double(streams.duration))
        try Task.checkCancellation()

        // Last, and optional: the thumbnail for the offline list.
        var thumbnail: Data?
        if let url = RemoteImage.resolve(streams.thumbnailUrl), let (data, response) = try? await URLSession.shared.data(from: url),
           (response as? HTTPURLResponse)?.statusCode == 200 {
            thumbnail = data
        }
        try Task.checkCancellation()

        let target = directory(videoId)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        // Named after the video, which is what the share sheet and Files show.
        let name = Self.fileName(for: streams.title, fallback: videoId) + (download.audioOnly ? ".m4a" : ".mp4")
        try FileManager.default.moveItem(at: output, to: target.appending(path: name))
        try? thumbnail?.write(to: target.appending(path: "thumbnail.jpg"))
        let size = try? target.appending(path: name).resourceValues(forKeys: [.fileSizeKey]).fileSize

        var details = streams
        details.hls = nil
        details.dash = nil
        details.audioStreams = []
        details.videoStreams = []
        details.relatedStreams = []
        update(videoId) {
            $0.streams = details
            $0.fileName = name
            $0.fileSize = size
            $0.state = .finished
        }
        PlaybackLog.shared.add("\(videoId) finished: \(size ?? 0) B", "download")
    }

    private func report(_ fraction: Double, for videoId: String) {
        // Skip changes too small to see.
        guard download(for: videoId)?.state == .downloading, fraction - progress.fraction >= 0.005 || fraction >= 1 else { return }
        progress.fraction = min(fraction, 1)
    }

    static func fileName(for title: String, fallback: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        let cleaned = title.components(separatedBy: forbidden).joined(separator: " ")
            .split(separator: " ").joined(separator: " ")
        // File names are limited to 255 bytes; leave room for the extension.
        var name = ""
        for character in cleaned where name.utf8.count + String(character).utf8.count <= 200 { name.append(character) }
        while name.hasPrefix(".") { name.removeFirst() }
        return name.isEmpty ? fallback : name
    }

    // MARK: Staying awake

    /// Keeps the screen from locking while downloading, and asks iOS for the short extra time it
    /// allows in the background. After that the download pauses until the app is opened again
    /// (unless something is playing, which keeps the app running).
    private func setKeepsRunning(_ on: Bool) {
        UIApplication.shared.isIdleTimerDisabled = on
        if on { beginBackgroundTask() } else { endBackgroundTask() }
    }

    /// The extra time is used up once per trip to the background, so it's renewed on return.
    func appDidBecomeActive() {
        if task != nil { beginBackgroundTask() }
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Download") { [weak self] in
            MainActor.assumeIsolated { self?.endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: Storage

    private var listURL: URL { folder.appending(path: "downloads.json") }

    private func update(_ videoId: String, _ change: (inout Download) -> Void) {
        guard let index = downloads.firstIndex(where: { $0.videoId == videoId }) else { return }
        change(&downloads[index])
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: listURL),
              var stored = try? JSONDecoder().decode([Download].self, from: data) else { return }
        // The app was closed meanwhile; what was downloaded so far is gone.
        for i in stored.indices where stored[i].isActive { stored[i].state = .failed("Interrupted") }
        downloads = stored
    }

    private func save() {
        do {
            try JSONEncoder().encode(downloads).write(to: listURL, options: .atomic)
        } catch {
            PlaybackLog.shared.add("couldn't save the list: \(error.localizedDescription)", "download")
        }
    }
}

/// Not on the main actor: Photos runs the change block on its own queue.
enum PhotoLibrary {
    struct AccessDenied: Error, LocalizedError {
        var errorDescription: String? { "Allow Mobius to add to Photos in the Settings app, then try again." }
    }

    static func save(video file: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw AccessDenied() }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: file, options: nil)
        }
    }
}

/// Joins the downloaded tracks into one regular MP4/M4A, without re-encoding.
enum MediaJoiner {
    enum JoinError: Error, LocalizedError {
        case unreadable
        case incomplete
        case exportFailed(String)

        var errorDescription: String? {
            switch self {
            case .unreadable: "The downloaded file couldn't be read."
            case .incomplete: "The downloaded file is incomplete."
            case .exportFailed(let reason): "Couldn't save the video: \(reason)"
            }
        }
    }

    static func join(_ files: [URL], to output: URL, expectedDuration: Double) async throws {
        let composition = AVMutableComposition()
        var assets: [AVURLAsset] = [] // the composition needs them until the export is done
        for file in files {
            let asset = AVURLAsset(url: file, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            assets.append(asset)
            let tracks = try await asset.load(.tracks).filter { $0.mediaType == .video || $0.mediaType == .audio }
            guard !tracks.isEmpty else { throw JoinError.unreadable }
            for track in tracks {
                let (range, transform) = try await track.load(.timeRange, .preferredTransform)
                if expectedDuration > 0, range.duration.seconds < expectedDuration * 0.95 - 2 { throw JoinError.incomplete }
                guard let target = composition.addMutableTrack(withMediaType: track.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)
                else { throw JoinError.unreadable }
                try target.insertTimeRange(range, of: track, at: range.start)
                if track.mediaType == .video { target.preferredTransform = transform }
            }
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw JoinError.exportFailed("export unavailable")
        }
        export.outputURL = output
        export.outputFileType = output.pathExtension == "m4a" ? .m4a : .mp4
        export.shouldOptimizeForNetworkUse = true
        await export.export()
        withExtendedLifetime(assets) {}
        guard export.status == .completed else {
            let error = export.error as NSError?
            throw JoinError.exportFailed(error.map { "\($0.localizedDescription) (\($0.domain) \($0.code))" } ?? "unknown error")
        }
    }
}
