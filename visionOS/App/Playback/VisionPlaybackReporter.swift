//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import JellyfinAPI

// Adapted from Shared/Objects/MediaPlayerManager/MediaProgressReporter.swift.
// One serial queue orders stop/start even across dismissals and fallback players.
@MainActor
final class VisionPlaybackReportQueue {

    static let shared = VisionPlaybackReportQueue()
    private var tail: Task<Void, Never>?

    @discardableResult
    func enqueue(_ report: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        let next = Task {
            await previous?.value
            await report()
        }
        tail = next
        return next
    }

    /// Waits for every report already enqueued, including a stop from the closing cover.
    func flush() async {
        let pending = tail
        await pending?.value
    }
}

@MainActor
final class VisionPlaybackReporter {

    private let client: JellyfinClient
    private let source: VisionPlaybackSource
    private var started = false
    private var stopped = false
    private var pendingProgress = false

    init(client: JellyfinClient, source: VisionPlaybackSource) {
        self.client = client
        self.source = source
    }

    func start(position: Int) {
        guard !started, !stopped else { return }
        started = true
        let client = client
        let report = state(position: position, paused: false)
        VisionPlaybackReportQueue.shared.enqueue {
            _ = try? await client.send(Paths.reportPlaybackStart(report))
        }
    }

    func progress(position: Int, paused: Bool) {
        guard started, !stopped, !pendingProgress else { return }
        pendingProgress = true
        let report = state(position: position, paused: paused)
        VisionPlaybackReportQueue.shared.enqueue { [weak self] in
            guard let self, !self.stopped else { return }
            defer { self.pendingProgress = false }
            _ = try? await self.client.send(Paths.reportPlaybackProgress(report))
        }
    }

    func stop(position: Int, failed: Bool) {
        guard !stopped else { return }
        stopped = true
        let client = client
        guard started else {
            VisionPlaybackSource.closeLiveStreams([source.mediaSource], client: client)
            return
        }

        var report = PlaybackStopInfo()
        report.itemID = source.itemID
        report.liveStreamID = source.mediaSource.liveStreamID
        report.mediaSourceID = source.mediaSource.id ?? source.itemID
        report.playSessionID = source.playSessionID
        report.positionTicks = position
        report.isFailed = failed
        VisionPlaybackReportQueue.shared.enqueue {
            do {
                try await client.send(Paths.reportPlaybackStopped(report))
            } catch {
                VisionPlaybackSource.closeLiveStreams([self.source.mediaSource], client: client)
            }
        }
    }

    private func state(position: Int, paused: Bool) -> PlaybackStateInfo {
        var report = PlaybackStateInfo()
        report.itemID = source.itemID
        report.liveStreamID = source.mediaSource.liveStreamID
        report.mediaSourceID = source.mediaSource.id ?? source.itemID
        report.playSessionID = source.playSessionID
        report.audioStreamIndex = source.mediaSource.defaultAudioStreamIndex
        report.subtitleStreamIndex = source.mediaSource.defaultSubtitleStreamIndex
        report.playMethod = source.method
        report.canSeek = !source.isLive
        report.isPaused = paused
        report.positionTicks = position
        return report
    }
}
