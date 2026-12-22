import MobiusCore
import SwiftUI

/// The player screen's content: video surface, details, related videos and comments. Shown inside
/// `ExpandedPlayer`; the model (and playback) is owned by `NowPlaying`, not by this view.
struct PlayerView: View {
    @ObservedObject var model: PlayerViewModel
    /// Drag-down-to-minimize offset shared with `ExpandedPlayer`.
    var dragOffset: Binding<CGFloat>?
    @State private var tab: PlayerViewModel.Tab = .related
    @State private var descriptionExpanded = false
    @State private var showingAddToPlaylist = false
    @State private var showingQueue = false
    /// Taps on the video, which toggle AVKit's controls; the previous/next buttons follow along.
    @State private var controlsTaps = 0
    @ObservedObject private var nowPlaying = NowPlaying.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var deArrow = DeArrow.shared
    @State private var votes: ReturnYouTubeDislike.Votes?

    var body: some View {
        VStack(spacing: 0) {
            playerArea
            PhaseView(phase: model.phase, retry: { [model] in await model.load() }) {
                if let streams = model.streams, let video = model.video {
                    details(streams: streams, video: video)
                }
            }
        }
        .sheet(isPresented: $showingAddToPlaylist) {
            if let video = model.video {
                AddToPlaylistSheet(video: video)
            }
        }
        .sheet(isPresented: $showingQueue) {
            QueueSheet()
        }
    }

    // MARK: Player

    private var playerArea: some View {
        ZStack {
            Color.black
            if let player = model.player {
                PlayerController(player: player, model: model,
                                 artwork: model.video?.thumbnail, isAudioOnly: model.isAudioOnly)
            } else if let error = model.playbackError {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title)
                    Text(error)
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.white)
                .padding()
            } else if model.phase == .loading {
                ProgressView().tint(.white)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .overlay {
            if model.player != nil {
                PreviousNextOverlay(model: model, clock: model.clock, tapCount: controlsTaps)
            }
        }
        .simultaneousGesture(TapGesture().onEnded { controlsTaps += 1 })
        .simultaneousGesture(dragOffset.map { offset in
            MinimizeDrag.gesture(offset: offset) { [model] in model.enterFullScreen() }
        })
        .overlay(alignment: .topLeading) {
            if let notice = model.skipNotice {
                Text(notice)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.7), in: Capsule())
                    .padding(8)
                    .transition(.opacity)
            }
        }
        .animation(.default, value: model.skipNotice)
    }

    // MARK: Details

    private func details(streams: Streams, video: VideoInfo) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                titleSection(streams: streams, video: video)
                actions(video: video)
                uploaderSection(streams: streams, video: video)
                descriptionSection(streams: streams)
                chaptersSection(streams: streams)

                Picker("Section", selection: $tab) {
                    ForEach(PlayerViewModel.Tab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)

                switch tab {
                case .related: relatedSection
                case .comments: CommentsSection(model: model)
                }
            }
            .padding()
        }
    }

    private func titleSection(streams: Streams, video: VideoInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(video.displayTitle)
                .font(.title3.bold())
                .textSelection(.enabled)
            HStack(spacing: 12) {
                if let views = video.views {
                    Label(Formatters.compactCount(views), systemImage: "eye")
                }
                if let likes = intValue(streams.likes).flatMap({ $0 > 0 ? $0 : nil }) ?? votes?.likes, likes > 0 {
                    Label(Formatters.compactCount(likes), systemImage: "hand.thumbsup")
                }
                if settings.returnYouTubeDislike, let dislikes = votes?.dislikes {
                    Label(Formatters.compactCount(dislikes), systemImage: "hand.thumbsdown")
                }
                if let uploaded = TextFormatting.relativeTime(millis: video.uploadedMillis, fallback: nil) {
                    Label(uploaded, systemImage: "calendar")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .task(id: "\(video.videoId)|\(settings.deArrowTitles)") {
            await deArrow.load(videoId: video.videoId)
        }
        .task(id: "\(video.videoId)|\(settings.returnYouTubeDislike)") {
            votes = nil
            guard settings.returnYouTubeDislike else { return }
            votes = try? await ReturnYouTubeDislike.votes(videoId: video.videoId)
        }
    }

    private func actions(video: VideoInfo) -> some View {
        // Scrolls sideways when the buttons don't fit (small iPhones, large text).
        ScrollView(.horizontal, showsIndicators: false) {
            actionButtons(video: video)
        }
    }

    private func actionButtons(video: VideoInfo) -> some View {
        HStack(spacing: 12) {
            Button {
                showingAddToPlaylist = true
            } label: {
                Label("Save", systemImage: "text.badge.plus")
            }
            if let url = video.shareURL {
                ShareLink(item: url) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            }
            Button {
                showingQueue = true
            } label: {
                Label(nowPlaying.queue.isEmpty ? "Queue" : "Queue (\(nowPlaying.queue.count))",
                      systemImage: "list.bullet")
            }
            QualityMenu(model: model)
            DownloadMenu(video: video, qualities: model.downloadQualities)
            Button {
                model.setAudioOnly(!model.isAudioOnly)
            } label: {
                Label("Audio Only", systemImage: model.isAudioOnly ? "headphones.circle.fill" : "headphones")
            }
            .tint(model.isAudioOnly ? .accentColor : nil)
            .accessibilityLabel("Audio Only")
            .accessibilityValue(model.isAudioOnly ? "On" : "Off")
        }
        .buttonStyle(.bordered)
        .font(.subheadline)
    }

    private func uploaderSection(streams: Streams, video: VideoInfo) -> some View {
        HStack(spacing: 12) {
            if let channelId = video.channelId {
                // The player isn't in a tab's NavigationStack: minimize and push on the selected tab.
                Button {
                    NowPlaying.shared.show(.channel(channelId))
                } label: {
                    uploaderLabel(streams: streams, video: video)
                }
                .buttonStyle(.plain)
            } else {
                uploaderLabel(streams: streams, video: video)
            }
            Spacer(minLength: 0)
            SubscribeButton(
                channelId: video.channelId ?? "",
                name: video.uploaderName ?? "",
                avatar: video.uploaderAvatar,
                verified: video.uploaderVerified
            )
        }
    }

    private func uploaderLabel(streams: Streams, video: VideoInfo) -> some View {
        HStack(spacing: 10) {
            Avatar(url: video.uploaderAvatar, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(video.uploaderName ?? "").font(.subheadline.weight(.semibold)).lineLimit(1)
                    if video.uploaderVerified {
                        Image(systemName: "checkmark.seal.fill")
                            .imageScale(.small)
                            .foregroundStyle(.secondary)
                    }
                }
                if let subscribers = intValue(streams.uploaderSubscriberCount), subscribers > 0 {
                    Text("\(Formatters.compactCount(subscribers)) subscribers")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func descriptionSection(streams: Streams) -> some View {
        let description = TextFormatting.plainText(fromHTML: optional(streams.description) ?? "")
        if !description.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(description)
                    .font(.footnote)
                    .lineLimit(descriptionExpanded ? nil : 3)
                    .textSelection(.enabled)
                Button(descriptionExpanded ? "Show less" : "Show more") {
                    withAnimation { descriptionExpanded.toggle() }
                }
                .font(.footnote.weight(.semibold))
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    @ViewBuilder
    private func chaptersSection(streams: Streams) -> some View {
        let chapters = optional(streams.chapters) ?? []
        if !chapters.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Chapters").font(.headline)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(chapters) { chapter in
                            let start = intValue(chapter.start) ?? 0
                            Button {
                                model.seek(to: Double(start))
                                model.player?.play()
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Color.clear
                                        .aspectRatio(16 / 9, contentMode: .fit)
                                        .overlay { RemoteImage(url: optional(chapter.image)) }
                                        .clipShape(RoundedRectangle(cornerRadius: 6))
                                    Text(optional(chapter.title) ?? "")
                                        .font(.caption.weight(.medium))
                                        .lineLimit(2)
                                    Text(Formatters.duration(start))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .frame(width: 140)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var relatedSection: some View {
        Toggle(isOn: $settings.autoplay) {
            Label("Autoplay", systemImage: "play.square.stack")
                .font(.subheadline.weight(.semibold))
        }
        if let upNext = nowPlaying.queue.first {
            Button {
                showingQueue = true
            } label: {
                HStack {
                    Label {
                        Text("Up next: \(upNext.displayTitle)").lineLimit(1)
                    } icon: {
                        Image(systemName: "list.bullet")
                    }
                    Spacer(minLength: 4)
                    if nowPlaying.queue.count > 1 {
                        Text("+\(nowPlaying.queue.count - 1)").foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }
                .font(.subheadline)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        if model.related.isEmpty {
            Text("No related videos.")
                .foregroundStyle(.secondary)
        }
        ForEach(model.related.hidingShorts(in: .related)) { video in
            // Replaces the current video in place (NowPlaying tears the old one down).
            Button {
                NowPlaying.shared.open(videoId: video.videoId)
            } label: {
                VideoRow(video: video)
            }
            .buttonStyle(.plain)
        }
    }
}

/// YouTube-style previous / next buttons at the sides of the video. AVKit has no API for extra
/// controls or for its controls' visibility, so these show and hide with taps on the video (as
/// AVKit's do), stay up while paused, and fade out after a few seconds of playback.
private struct PreviousNextOverlay: View {
    @ObservedObject var model: PlayerViewModel
    @ObservedObject var clock: PlaybackClock
    let tapCount: Int
    @ObservedObject private var nowPlaying = NowPlaying.shared
    @State private var visible = false
    @State private var lastTapCount = 0

    var body: some View {
        let shown = visible || !clock.isPlaying
        HStack {
            control("backward.end.fill", label: "Previous Video") { nowPlaying.playPrevious() }
            Spacer()
            control("forward.end.fill", label: "Next Video") { nowPlaying.playNext() }
                .disabled(nowPlaying.upNext == nil)
        }
        .padding(.horizontal, 14)
        .opacity(shown ? 1 : 0)
        .allowsHitTesting(shown)
        .animation(.easeInOut(duration: 0.2), value: shown)
        .onChange(of: tapCount) { _, count in
            guard count != lastTapCount else { return }
            lastTapCount = count
            visible.toggle()
        }
        .task(id: "\(visible)|\(clock.isPlaying)|\(tapCount)") {
            guard visible, clock.isPlaying else { return }
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            visible = false
        }
    }

    private func control(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            visible = true
        } label: {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.35), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Comments are loaded lazily, the first time this section appears.
private struct CommentsSection: View {
    @ObservedObject var model: PlayerViewModel

    var body: some View {
        Group {
            switch model.commentsPhase {
            case .loading, nil:
                ProgressView().frame(maxWidth: .infinity).padding()
            case .failed(let message):
                ErrorView(message: message, retry: { [model] in await model.reloadComments() })
                    .frame(minHeight: 240)
            case .loaded:
                if model.commentsDisabled {
                    ContentUnavailableView("Comments Are Turned Off", systemImage: "text.bubble")
                } else if model.comments.isEmpty {
                    ContentUnavailableView("No Comments", systemImage: "text.bubble")
                } else {
                    ForEach(model.comments) { comment in
                        CommentRow(comment: comment)
                        Divider()
                    }
                    LoadMoreView(token: model.commentsNextPage) { [model] in await model.loadMoreComments() }
                }
            }
        }
        .task { await model.loadComments() }
    }
}

private struct CommentRow: View {
    let comment: Comment

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Avatar(url: optional(comment.thumbnail), size: 32)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(optional(comment.author) ?? "")
                        .font(.caption.weight(.semibold))
                    if optional(comment.verified) ?? false {
                        Image(systemName: "checkmark.seal.fill").imageScale(.small)
                    }
                    if optional(comment.pinned) ?? false {
                        Image(systemName: "pin.fill").imageScale(.small)
                    }
                    Text(optional(comment.commentedTime) ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(TextFormatting.plainText(fromHTML: optional(comment.commentText) ?? ""))
                    .font(.subheadline)
                    .textSelection(.enabled)
                HStack(spacing: 12) {
                    if let likes = intValue(comment.likeCount), likes > 0 {
                        Label(Formatters.compactCount(likes), systemImage: "hand.thumbsup")
                    }
                    if optional(comment.hearted) ?? false {
                        Image(systemName: "heart.fill").foregroundStyle(.red)
                    }
                    if let replies = intValue(comment.replyCount), replies > 0 {
                        Text("\(replies) replies")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }
}

/// Shows `PlaybackLog` so playback problems can be copied and reported.
struct PlaybackLogView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = PlaybackLog.shared.text
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(text.isEmpty ? "Nothing logged yet." : text)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                    Color.clear.frame(height: 1).id("end")
                }
                .onAppear { proxy.scrollTo("end") }
            }
            .navigationTitle("Playback Log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { text = PlaybackLog.shared.text } label: { Image(systemName: "arrow.clockwise") }
                    ShareLink(item: text) { Image(systemName: "square.and.arrow.up") }
                    Button(copied ? "Copied" : "Copy") {
                        UIPasteboard.general.string = text
                        copied = true
                    }
                }
            }
        }
    }
}
