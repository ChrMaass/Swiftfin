//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import AVKit
import Combine
import JellyfinAPI
import SwiftUI

struct VisionPlayer: View {

    let session: VisionSession
    let item: BaseItemDto
    let resume: Bool
    var onSessionExpired: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var playback = VisionPlayerState()

    var body: some View {
        ZStack {
            if let player = playback.player {
                VisionPlayerSurface(player: player)
            } else if playback.hasError {
                ContentUnavailableView(
                    "Unable to Play Video",
                    systemImage: "exclamationmark.triangle",
                    description: Text("Check your connection and your Jellyfin server’s playback settings.")
                )
            } else {
                ProgressView("Loading Video…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .ornament(attachmentAnchor: .scene(.top)) {
            Button("Close Player", systemImage: "xmark") {
                closeAndDismiss()
            }
        }
        .onAppear { playback.open(session: session, item: item, resume: resume) }
        .onDisappear { playback.close() }
        .onChange(of: playback.didFinish) { _, finished in
            if finished { closeAndDismiss() }
        }
        .onChange(of: playback.sessionExpired) { _, expired in
            guard expired else { return }
            closeAndDismiss()
            onSessionExpired()
        }
    }

    private func closeAndDismiss() {
        // Enqueue the stop before onDismiss is able to flush the report queue.
        playback.close()
        dismiss()
    }
}

private struct VisionPlayerSurface: UIViewControllerRepresentable {

    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = true
        // The lifetime of this player belongs to the presenting cover.
        controller.allowsPictureInPicturePlayback = false
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: ()) {
        controller.player = nil
    }
}

@MainActor
enum VisionPlayerPreparation {

    static func prepare(_ player: AVPlayer, item: AVPlayerItem, position: Int) async throws {
        try await waitForReady(status: { item.status }) { complete in
            guard position > 0 else {
                complete(true)
                return
            }
            let time = CMTime(seconds: Duration.ticks(position).seconds, preferredTimescale: 600)
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { finished in
                Task { @MainActor in complete(finished) }
            }
        }
    }

    // The status publisher's async sequence can miss the transition to readyToPlay.
    // Read the current value and share one deadline with the optional resume seek.
    static func waitForReady(
        timeout: Duration = .seconds(30),
        status: () -> AVPlayerItem.Status,
        seek: (@escaping @MainActor (Bool) -> Void) -> Void
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var startedSeek = false
        var finishedSeek: Bool?
        while true {
            try Task.checkCancellation()
            guard clock.now < deadline else { throw VisionPlaybackSource.Failure.playerFailed }
            let current = status()
            if current == .failed { throw VisionPlaybackSource.Failure.playerFailed }
            if current == .readyToPlay, !startedSeek {
                startedSeek = true
                seek { finishedSeek = $0 }
            }
            if finishedSeek == false { throw VisionPlaybackSource.Failure.playerFailed }
            if current == .readyToPlay, finishedSeek == true { return }
            try await clock.sleep(until: min(deadline, clock.now + .milliseconds(50)))
        }
    }
}

// Adapted from Shared/Objects/MediaPlayerManager/Players/AVMediaPlayer.swift
// and MediaSession.swift. Use one player for the system controls and reporting.
@MainActor
@Observable
private final class VisionPlayerState {

    private(set) var player: AVPlayer?
    private(set) var hasError = false
    private(set) var didFinish = false
    private(set) var sessionExpired = false

    @ObservationIgnored private var activePlayer: AVPlayer?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var observations = Set<AnyCancellable>()
    @ObservationIgnored private var reporter: VisionPlaybackReporter?
    @ObservationIgnored private var lastTicks = 0
    @ObservationIgnored private var lastPaused = false
    @ObservationIgnored private var attemptID: UUID?

    func open(session: VisionSession, item: BaseItemDto, resume: Bool) {
        guard attemptID == nil, !hasError, !didFinish, !sessionExpired else { return }
        load(session: session, item: item, resume: resume)
    }

    func close() {
        clearPlayer(failed: false)
    }

    private func load(session: VisionSession, item: BaseItemDto, resume: Bool, restartTicks: Int? = nil) {
        let id = UUID()
        attemptID = id
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let source = try await VisionPlaybackSource.resolve(
                    session: session, item: item, resume: resume,
                    forceHLS: restartTicks != nil, restartTicks: restartTicks
                )
                guard attemptID == id, !Task.isCancelled else {
                    VisionPlaybackSource.closeLiveStreams([source.mediaSource], client: session.client)
                    return
                }

                let avItem = AVPlayerItem(url: source.url)
                let avPlayer = AVPlayer(playerItem: avItem)
                activePlayer = avPlayer
                lastTicks = source.resumeTicks
                reporter = VisionPlaybackReporter(client: session.client, source: source)

                do {
                    try await VisionPlayerPreparation.prepare(avPlayer, item: avItem, position: source.resumeTicks)
                    guard attemptID == id, !Task.isCancelled else { return }
                    avPlayer.play()
                    reporter?.start(position: position())
                    observe(avPlayer, item: avItem, id: id) { [weak self] in
                        self?.failed(id: id, source: source, session: session, item: item, resume: resume)
                    }
                    player = avPlayer
                } catch {
                    failed(id: id, source: source, session: session, item: item, resume: resume)
                }
            } catch LibraryError.expired {
                guard attemptID == id, !Task.isCancelled else { return }
                clearPlayer(failed: false)
                sessionExpired = true
            } catch {
                guard attemptID == id, !Task.isCancelled else { return }
                clearPlayer(failed: true)
                hasError = true
            }
        }
    }

    private func observe(_ player: AVPlayer, item: AVPlayerItem, id: UUID, onFailure: @escaping @MainActor () -> Void) {
        player.publisher(for: \.timeControlStatus, options: [.new])
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.attemptID == id else { return }
                    let paused = self.isPaused
                    guard self.lastPaused != paused else { return }
                    self.lastPaused = paused
                    self.reportProgress()
                }
            }
            .store(in: &observations)

        Timer.publish(every: 5, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self, self.attemptID == id else { return }
                self.reportProgress()
            }
            .store(in: &observations)

        item.publisher(for: \.status, options: [.initial, .new])
            .filter { $0 == .failed }
            .sink { _ in
                Task { @MainActor in onFailure() }
            }
            .store(in: &observations)

        NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item)
            .sink { _ in Task { @MainActor in onFailure() } }
            .store(in: &observations)

        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime, object: item)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.attemptID == id else { return }
                    self.clearPlayer(failed: false, finalPosition: Self.ticks(item.duration))
                    self.didFinish = true
                }
            }
            .store(in: &observations)
    }

    private func failed(id: UUID, source: VisionPlaybackSource, session: VisionSession, item: BaseItemDto, resume: Bool) {
        guard attemptID == id, !Task.isCancelled else { return }
        let fallbackPosition = player == nil ? source.resumeTicks : (Self.ticks(activePlayer?.currentTime()) ?? lastTicks)
        clearPlayer(failed: true)
        if source.method == .directPlay {
            load(session: session, item: item, resume: resume, restartTicks: fallbackPosition)
        } else {
            hasError = true
        }
    }

    private var isPaused: Bool { activePlayer?.timeControlStatus == .paused }

    private func reportProgress() {
        reporter?.progress(position: position(), paused: isPaused)
    }

    private func position() -> Int {
        if let current = Self.ticks(activePlayer?.currentTime()) { lastTicks = current }
        return lastTicks
    }

    private static func ticks(_ time: CMTime?) -> Int? {
        guard let time, time.isNumeric, time.seconds.isFinite, time.seconds >= 0,
              time.seconds < Double(Int.max) / 10_000_000 else { return nil }
        return Duration.seconds(time.seconds).ticks
    }

    private func clearPlayer(failed: Bool, finalPosition: Int? = nil) {
        attemptID = nil
        loadTask?.cancel()
        loadTask = nil
        observations.removeAll()
        if let reporter {
            reporter.stop(position: finalPosition ?? (player == nil ? lastTicks : position()), failed: failed)
        }
        reporter = nil
        activePlayer?.pause()
        activePlayer?.currentItem?.cancelPendingSeeks()
        activePlayer?.replaceCurrentItem(with: nil)
        activePlayer = nil
        player = nil
        lastTicks = 0
        lastPaused = false
    }
}
