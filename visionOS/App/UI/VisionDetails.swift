//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//

import JellyfinAPI
import SwiftUI

struct VisionDetails: View {
    let catalog: VisionCatalog
    let initial: VisionMedia
    @State private var loaded: VisionMedia?
    @State private var loadFailed = false
    @State private var saving = false
    @State private var saveFailed = false
    @State private var isLoading = false

    var body: some View {
        let media = loaded ?? initial
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VisionDetailBanner(catalog: catalog, media: media)
                VisionDetailActions(
                    media: media,
                    canEdit: loaded != nil && !saving && !isLoading,
                    play: { catalog.play(media, resume: false) },
                    resume: { catalog.play(media, resume: true) },
                    toggleFavorite: { Task { await update(.favorite) } },
                    toggleWatched: { Task { await update(.watched) } }
                )
                if isLoading || saving {
                    if saving { ProgressView("Saving…") } else { ProgressView("Loading details…") }
                }
                if loadFailed {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Couldn’t load all details.", systemImage: "exclamationmark.circle")
                        Button("Try Again") { Task { await load() } }
                    }
                }
                VisionDetailDescription(
                    overview: media.item.overview,
                    genres: media.item.genres ?? [],
                    hasFullDetails: loaded != nil
                )
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(media.title)
        .task(id: catalog.homeRevision) { await load() }
        .refreshable { await load() }
        .toolbar {
            ToolbarItem(placement: .secondaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } }
                    .disabled(isLoading || saving)
            }
        }
        .alert("Could Not Save Changes", isPresented: $saveFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check your connection and try again.")
        }
    }

    private func load() async {
        guard !isLoading, !saving else { return }
        isLoading = true
        loadFailed = false
        defer { isLoading = false }
        do {
            let result = try await catalog.session.details(initial.id)
            try Task.checkCancellation()
            guard let media = VisionMedia(result) else {
                loadFailed = true
                return
            }
            loaded = media
        } catch {
            if !Task.isCancelled, !(await catalog.handleExpired(error)) { loadFailed = true }
        }
    }

    private enum Change { case favorite, watched }

    private func update(_ change: Change) async {
        guard let loaded, !saving, !isLoading else { return }
        saving = true
        defer { saving = false }
        do {
            var item = loaded.item
            var userData = item.userData ?? UserItemDataDto(key: initial.id)
            switch change {
            case .favorite:
                let value = userData.isFavorite != true
                try await catalog.session.favorite(initial.id, value: value)
                userData.isFavorite = value
                catalog.refreshFavorites()
            case .watched:
                let value = userData.isPlayed != true
                try await catalog.session.watched(initial.id, value: value)
                userData.isPlayed = value
                userData.playbackPositionTicks = 0
                catalog.refreshHome()
            }
            item.userData = userData
            self.loaded = VisionMedia(item)
        } catch {
            if !(await catalog.handleExpired(error)) { saveFailed = true }
        }
    }
}

private struct VisionDetailBanner: View {
    let catalog: VisionCatalog
    let media: VisionMedia

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if media.item.type == .episode, let series = media.item.seriesName {
                Text(series)
                    .font(.headline)
                    .foregroundStyle(VisionPalette.accent)
            }
            Text(media.title)
                .font(.system(.largeTitle, design: .serif, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if !metadata.isEmpty {
                Text(metadata.joined(separator: "  ·  "))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white.opacity(0.83))
            }
        }
        .foregroundStyle(.white)
        .padding(28)
        .frame(maxWidth: .infinity, minHeight: 280, alignment: .bottomLeading)
        .background {
            VisionArtwork(catalog: catalog, requests: media.wideArt, symbol: nil)
                .overlay {
                    LinearGradient(colors: [.black.opacity(0.88), .black.opacity(0.18)], startPoint: .bottomLeading, endPoint: .topTrailing)
                }
        }
        .clipShape(.rect(cornerRadius: 26))
    }

    private var metadata: [String] {
        var values: [String] = []
        if media.item.type == .episode,
           let season = media.item.parentIndexNumber,
           let episode = media.item.indexNumber {
            // Both are media identifiers rather than quantities.
            let seasonNumber = String(season)
            let episodeNumber = String(episode)
            values.append(String(localized: "Season \(seasonNumber), Episode \(episodeNumber)"))
        } else if let year = media.item.productionYear {
            values.append(String(year))
        }
        if media.isPlayable, let ticks = media.item.runTimeTicks, ticks > 0 {
            let runtime = Duration.ticks(ticks).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
            if !runtime.isEmpty { values.append(runtime) }
        }
        if let rating = media.item.officialRating, !rating.isEmpty { values.append(rating) }
        return values
    }
}

private struct VisionDetailActions: View {
    let media: VisionMedia
    let canEdit: Bool
    let play: () -> Void
    let resume: () -> Void
    let toggleFavorite: () -> Void
    let toggleWatched: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if media.isPlayable {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { playbackButtons }
                    VStack(alignment: .leading, spacing: 8) { playbackButtons }
                }
                if let progress = media.progress {
                    ProgressView("Playback progress", value: progress)
                        .tint(VisionPalette.accent)
                        .frame(maxWidth: 320)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { statusButtons }
                VStack(alignment: .leading, spacing: 8) { statusButtons }
            }
            .disabled(!canEdit)
        }
    }

    @ViewBuilder private var playbackButtons: some View {
        if media.canResume {
            Button("Resume", systemImage: "play.fill", action: resume)
                .buttonStyle(.borderedProminent)
                .tint(VisionPalette.accent)
            Button("Play from Beginning", systemImage: "backward.end", action: play)
        } else {
            Button("Play", systemImage: "play.fill", action: play)
                .buttonStyle(.borderedProminent)
                .tint(VisionPalette.accent)
        }
    }

    @ViewBuilder private var statusButtons: some View {
        let favorite = media.item.userData?.isFavorite == true
        let watched = media.item.userData?.isPlayed == true
        let favoriteLabel: LocalizedStringKey = favorite ? "Remove from Favorites" : "Add to Favorites"
        let watchedLabel: LocalizedStringKey = watched ? "Mark as Unwatched" : "Mark as Watched"
        Button(favoriteLabel, systemImage: favorite ? "heart.fill" : "heart", action: toggleFavorite)
        if media.isPlayable {
            Button(watchedLabel, systemImage: watched ? "checkmark.circle.fill" : "checkmark.circle", action: toggleWatched)
        }
    }
}

private struct VisionDetailDescription: View {
    let overview: String?
    let genres: [String]
    let hasFullDetails: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !genres.isEmpty {
                Text(genres.formatted(.list(type: .and, width: .standard)))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let overview, !overview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("Overview")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(overview)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            } else if hasFullDetails {
                Text("No description available.")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: 710, alignment: .leading)
    }
}
