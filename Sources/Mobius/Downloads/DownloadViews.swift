import MobiusCore
import SwiftUI

/// "Download" menu entries for a video: qualities, or what can be done with an existing download.
struct DownloadMenu: View {
    let video: VideoInfo
    /// The video's qualities when known, best first.
    var qualities: [Int] = []
    @ObservedObject private var manager = DownloadManager.shared

    var body: some View {
        if let download = manager.download(for: video.videoId) {
            existing(download)
        } else if !video.isLive {
            Menu {
                choices
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
        }
    }

    @ViewBuilder
    private var choices: some View {
        ForEach(qualities.isEmpty ? DownloadManager.standardQualities : qualities, id: \.self) { quality in
            Button {
                manager.start(video, quality: quality, audioOnly: false)
            } label: {
                Label("\(quality)p", systemImage: "film")
            }
        }
        Button {
            manager.start(video, quality: nil, audioOnly: true)
        } label: {
            Label("Audio Only", systemImage: "headphones")
        }
    }

    @ViewBuilder
    private func existing(_ download: Download) -> some View {
        Menu {
            DownloadActions(download: download)
        } label: {
            switch download.state {
            case .waiting: Label("Waiting", systemImage: "clock")
            case .downloading: DownloadingLabel(progress: manager.progress)
            case .finished: Label("Downloaded", systemImage: "checkmark.circle.fill")
            case .failed: Label("Download Failed", systemImage: "exclamationmark.circle")
            }
        }
    }
}

/// Share, retry, cancel or delete, depending on the download's state.
struct DownloadActions: View {
    let download: Download

    var body: some View {
        let manager = DownloadManager.shared
        if let file = manager.fileURL(for: download.videoId) {
            ShareLink(item: file) {
                Label("Share File", systemImage: "square.and.arrow.up")
            }
            // Photos takes no audio files.
            if !download.audioOnly {
                Button {
                    manager.saveToPhotos(download.videoId)
                } label: {
                    Label("Save to Photos", systemImage: "photo.badge.arrow.down")
                }
            }
        }
        if case .failed(let reason) = download.state {
            Section(reason) {
                Button {
                    manager.retry(download.videoId)
                } label: {
                    Label("Try Again", systemImage: "arrow.clockwise")
                }
            }
        }
        Button(role: .destructive) {
            manager.remove(download.videoId)
        } label: {
            if download.isActive {
                Label("Cancel Download", systemImage: "xmark.circle")
            } else {
                Label("Delete Download", systemImage: "trash")
            }
        }
    }
}

private struct DownloadingLabel: View {
    @ObservedObject var progress: DownloadProgress

    var body: some View {
        Label("\(Int(progress.fraction * 100))%", systemImage: "arrow.down.circle.dotted")
            .monospacedDigit()
            .accessibilityLabel("Downloading, \(Int(progress.fraction * 100)) percent")
    }
}

/// Library › Downloads.
struct DownloadsView: View {
    @ObservedObject private var manager = DownloadManager.shared

    var body: some View {
        Group {
            if manager.downloads.isEmpty {
                ContentUnavailableView(
                    "No Downloads",
                    systemImage: "arrow.down.circle",
                    description: Text("Tap Download under a video, or touch and hold a video in a list.")
                )
            } else {
                List {
                    Section {
                        ForEach(manager.downloads) { DownloadListItem(download: $0) }
                    } footer: {
                        Text("\(Self.size(manager.totalSize)) used. Downloads pause when Mobius is in the background, unless something is playing.")
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("Downloads")
    }

    static func size(_ bytes: Int) -> String {
        Int64(bytes).formatted(.byteCount(style: .file))
    }
}

/// The newest downloads, shown right in the Library.
struct DownloadsSection: View {
    @ObservedObject private var manager = DownloadManager.shared
    private static let shown = 5

    var body: some View {
        Section("Downloads") {
            if manager.downloads.isEmpty {
                Text("Tap Download under a video to watch it offline.")
                    .foregroundStyle(.secondary)
            }
            ForEach(manager.downloads.prefix(Self.shown)) { DownloadListItem(download: $0) }
            if !manager.downloads.isEmpty {
                NavigationLink(value: Route.downloads) {
                    LabeledContent("All Downloads (\(manager.downloads.count))", value: DownloadsView.size(manager.totalSize))
                }
            }
        }
    }
}

/// A download's row: opens the video once finished; swipe to delete, touch and hold for the rest.
private struct DownloadListItem: View {
    let download: Download

    var body: some View {
        Group {
            if download.isFinished {
                NavigationLink(value: Route.video(download.videoId)) {
                    DownloadRow(download: download)
                }
            } else {
                DownloadRow(download: download)
            }
        }
        .swipeActions {
            Button("Delete", systemImage: "trash", role: .destructive) {
                withAnimation { DownloadManager.shared.remove(download.videoId) }
            }
        }
        .contextMenu { DownloadActions(download: download) }
    }
}

private struct DownloadRow: View {
    let download: Download
    @ObservedObject private var deArrow = DeArrow.shared

    private var video: VideoInfo {
        var video = VideoInfo(videoId: download.videoId, streams: download.streams)
        // The saved copy works offline.
        if let local = DownloadManager.shared.thumbnailURL(for: download.videoId) { video.thumbnail = local.absoluteString }
        return video
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VideoThumbnail(video: video)
                .frame(width: 140)
            VStack(alignment: .leading, spacing: 4) {
                Text(video.displayTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                if let uploader = video.uploaderName, !uploader.isEmpty {
                    UploaderLabel(name: uploader, verified: video.uploaderVerified)
                }
                status
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var status: some View {
        switch download.state {
        case .waiting:
            Text("Waiting").font(.caption).foregroundStyle(.secondary)
        case .downloading:
            DownloadBar(progress: DownloadManager.shared.progress)
        case .finished:
            Label(DownloadsView.size(download.fileSize ?? 0), systemImage: download.audioOnly ? "headphones" : "film")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .failed(let reason):
            Text(reason).font(.caption).foregroundStyle(.red).lineLimit(3)
            Button("Try Again") { DownloadManager.shared.retry(download.videoId) }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderless)
        }
    }
}

private struct DownloadBar: View {
    @ObservedObject var progress: DownloadProgress

    var body: some View {
        ProgressView(value: progress.fraction) {
            Text("\(Int(progress.fraction * 100))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}
