//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//

import ImageIO
import JellyfinAPI
import SwiftUI
import UIKit

enum VisionPalette {
    static let accent = Color(red: 0.62, green: 0.85, blue: 1)
    static let ink = Color(red: 0.07, green: 0.09, blue: 0.16)
    static let twilight = Color(red: 0.24, green: 0.30, blue: 0.49)
}

struct VisionMedia: Identifiable {
    let id: String
    let item: BaseItemDto

    init?(_ item: BaseItemDto) {
        guard let id = item.id, !id.isEmpty else { return nil }
        self.id = id
        self.item = item
    }

    var title: String { item.name ?? String(localized: "Untitled") }

    var isContainer: Bool {
        switch item.type {
        case .series, .season, .collectionFolder, .userView, .folder, .aggregateFolder, .boxSet, .playlist:
            return true
        default:
            return item.isFolder == true
        }
    }

    var isPlayable: Bool {
        guard !isContainer, item.isPlaceHolder != true else { return false }
        switch item.type {
        case .movie, .episode, .video, .musicVideo, .trailer, .recording:
            return true
        default:
            return item.mediaType == .video
        }
    }

    var canResume: Bool { isPlayable && (item.userData?.playbackPositionTicks ?? 0) > 0 }

    var movieWatchStatus: Bool? {
        guard item.type == .movie else { return nil }
        return item.userData?.isPlayed
    }

    var progress: Double? {
        guard canResume, let position = item.userData?.playbackPositionTicks,
              let runtime = item.runTimeTicks, runtime > 0 else { return nil }
        return min(1, Double(position) / Double(runtime))
    }

    var context: String? {
        if item.type == .episode { return item.seriesName }
        if item.type == .season { return item.seriesName }
        return item.productionYear.map { String($0) }
    }

    var icon: String {
        switch item.type {
        case .series: return "tv"
        case .season: return "rectangle.stack"
        default: return isContainer ? "folder" : "film"
        }
    }

    var primaryArt: VisionImageRequest {
        if item.imageTags?["Primary"] == nil {
            if let parent = item.parentPrimaryImageItemID {
                return VisionImageRequest(id: parent, backdrop: false)
            }
            if let series = item.seriesID, item.seriesPrimaryImageTag != nil {
                return VisionImageRequest(id: series, backdrop: false)
            }
        }
        return VisionImageRequest(id: id, backdrop: false)
    }

    var wideArt: [VisionImageRequest] {
        let ownBackdrop = VisionImageRequest(id: id, backdrop: true)
        if item.backdropImageTags?.isEmpty == false { return [ownBackdrop, primaryArt] }
        if item.type == .episode && item.imageTags?["Primary"] != nil {
            return [primaryArt]
        }
        if let parent = item.parentBackdropItemID, parent != id {
            return [VisionImageRequest(id: parent, backdrop: true), primaryArt]
        }
        return [ownBackdrop, primaryArt]
    }
}

struct VisionImageRequest: Hashable {
    let id: String
    let backdrop: Bool
}

@MainActor
final class VisionArtworkCache {
    private let images = NSCache<NSString, UIImage>()

    init() { images.totalCostLimit = 72 * 1024 * 1024 }

    func image(_ request: VisionImageRequest, session: VisionSession) async throws -> UIImage? {
        let key = "\(request.id):\(request.backdrop)" as NSString
        if let cached = images.object(forKey: key) { return cached }
        let data = try await session.image(request.id, backdrop: request.backdrop)
        try Task.checkCancellation()
        let decoded = await Task.detached(priority: .utility) {
            Self.decode(data, maxDimension: request.backdrop ? 1600 : 760)
        }.value
        try Task.checkCancellation()
        if let decoded, let bitmap = decoded.cgImage {
            images.setObject(decoded, forKey: key, cost: bitmap.bytesPerRow * bitmap.height)
        }
        return decoded
    }

    private nonisolated static func decode(_ data: Data, maxDimension: Int) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        let imageOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, imageOptions as CFDictionary)
        else { return nil }
        return UIImage(cgImage: bitmap)
    }
}

struct VisionAtmosphere: View {
    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            ZStack {
                VisionPalette.ink
                RadialGradient(
                    colors: [VisionPalette.twilight, VisionPalette.ink],
                    center: .topTrailing,
                    startRadius: 0,
                    endRadius: max(width, height)
                )
                ForEach(0 ..< 7) { ring in
                    let inset = CGFloat(ring) * 22
                    Ellipse()
                        .strokeBorder(VisionPalette.accent.opacity(0.20 - Double(ring) * 0.019), lineWidth: 1)
                        .frame(width: width * 0.92 + inset, height: height * 0.66 + inset)
                        .rotationEffect(.degrees(-26))
                        .position(x: width * 0.86, y: height * 0.15)
                }
            }
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

struct VisionArtwork: View {
    let catalog: VisionCatalog
    let requests: [VisionImageRequest]
    let symbol: String?
    @State private var displayed: UIImage?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VisionAtmosphere()
            .overlay {
                if let displayed {
                    GeometryReader { proxy in
                        Image(uiImage: displayed)
                            .resizable()
                            .scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                    }
                    .transition(.opacity)
                } else if let symbol {
                    Image(systemName: symbol)
                        .font(.system(.title2, design: .rounded))
                        .foregroundStyle(VisionPalette.accent.opacity(0.65))
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: requests) {
                displayed = nil
                for request in requests {
                    do {
                        guard let art = try await catalog.artwork.image(request, session: catalog.session) else { continue }
                        try Task.checkCancellation()
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.26)) { displayed = art }
                        return
                    } catch {
                        if Task.isCancelled { return }
                        // Missing artwork is common; try the remaining candidates.
                    }
                }
            }
    }
}

struct VisionCard: View {
    let catalog: VisionCatalog
    let media: VisionMedia
    var wide = false

    var body: some View {
        NavigationLink(value: VisionRoute.item(media)) {
            VStack(alignment: .leading, spacing: 8) {
                Color.clear
                    .aspectRatio(wide ? 16.0 / 9 : 2.0 / 3, contentMode: .fit)
                    .overlay {
                        VisionArtwork(catalog: catalog, requests: wide ? media.wideArt : [media.primaryArt], symbol: media.icon)
                    }
                    .overlay(alignment: .topTrailing) {
                        if let watched = media.movieWatchStatus {
                            Image(systemName: watched ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(watched ? VisionPalette.accent : .white)
                                .frame(width: 28, height: 28)
                                .background(VisionPalette.ink, in: Circle())
                                .padding(8)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if let progress = media.progress {
                            ProgressView(value: progress)
                                .tint(VisionPalette.accent)
                                .padding(9)
                                .background(.black.opacity(0.65))
                                .accessibilityHidden(true)
                        }
                    }
                    .clipShape(.rect(cornerRadius: 13))
                Text(media.title)
                    .font(.headline)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let context = media.context {
                    Text(context)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(8)
            .contentShape(.rect(cornerRadius: 20))
            .hoverEffect()
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(accessibilityPlaybackStatus)
    }

    private var accessibilityPlaybackStatus: Text {
        let progress = media.progress.map { Text($0, format: .percent.precision(.fractionLength(0))) }
        if let watched = media.movieWatchStatus {
            let status = watched ? Text("Watched") : Text("Unwatched")
            if let progress { return Text("\(status), \(progress)") }
            return status
        }
        if let progress { return progress }
        if media.item.userData?.isPlayed == true { return Text("Watched") }
        return Text("")
    }
}
