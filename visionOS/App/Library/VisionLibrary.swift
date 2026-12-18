//
// Swiftfin is subject to the terms of the Mozilla Public License, v2.0.
// https://mozilla.org/MPL/2.0/
// Adapted from Shared/Objects/Libraries/{UserView,Season,Episode}Library.swift.
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation
import JellyfinAPI

extension VisionSession {
    private static let fields: [ItemFields] = [.overview, .primaryImageAspectRatio, .childCount]
    private static let videoTypes: [BaseItemKind] = [.movie, .series, .episode, .video, .musicVideo]

    func items(_ feed: LibraryFeed, start: Int, limit: Int) async throws -> [BaseItemDto] {
        guard start >= 0, limit > 0, start <= Int.max - limit else { return [] }
        return try await LibraryError.perform {
            switch feed {
            case .libraries:
                let request = Paths.getUserViews(parameters: .init(userID: userID))
                let views = try await client.send(request).value.items ?? []
                let videoViews = views.filter {
                    switch $0.collectionType {
                    case .movies, .tvshows, .homevideos, .musicvideos, .boxsets, .folders, .unknown, nil: true
                    default: false
                    }
                }
                return Array(videoViews.dropFirst(start).prefix(limit))
            case .resume:
                let request = Paths.getResumeItems(parameters: .init(
                    userID: userID, startIndex: start, limit: limit,
                    fields: Self.fields, mediaTypes: [.video], enableUserData: true
                ))
                return try await client.send(request).value.items ?? []
            case .latest:
                // Latest supports a limit but no offset.
                let request = Paths.getLatestMedia(parameters: .init(
                    userID: userID, fields: Self.fields, includeItemTypes: Self.videoTypes,
                    enableUserData: true, limit: start + limit, isGroupItems: true
                ))
                return try await Array(client.send(request).value.dropFirst(start).prefix(limit))
            case let .children(id):
                let parent = try await details(id)
                return try await children(of: parent, start: start, limit: limit)
            case let .movies(id, options):
                guard !id.isEmpty else { throw LibraryError.request }
                let primary: ItemSortBy = switch options.sort {
                case .name: .sortName
                case .added: .dateCreated
                case .year: .productionYear
                case .rating: .communityRating
                case .runtime: .runtime
                }
                let played: Bool? = switch options.filter {
                case .all: nil
                case .watched: true
                case .unwatched: false
                }
                let request = Paths.getItems(parameters: .init(
                    userID: userID, startIndex: start, limit: limit, isRecursive: true,
                    sortOrder: [options.descending ? .descending : .ascending, .ascending],
                    parentID: id, fields: Self.fields, includeItemTypes: [.movie],
                    sortBy: [primary, primary == .sortName ? .productionYear : .sortName],
                    isPlayed: played, enableUserData: true
                ))
                return try await client.send(request).value.items ?? []
            case .favorites, .search:
                var parameters = Paths.GetItemsParameters(
                    userID: userID, startIndex: start, limit: limit, isRecursive: true,
                    fields: Self.fields, includeItemTypes: Self.videoTypes, enableUserData: true
                )
                if case let .search(text) = feed {
                    let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !term.isEmpty else { return [] }
                    parameters.searchTerm = term
                } else {
                    parameters.includeItemTypes = Self.videoTypes + [.season]
                    parameters.isFavorite = true
                    parameters.sortBy = [.sortName]
                }
                return try await client.send(Paths.getItems(parameters: parameters)).value.items ?? []
            }
        }
    }

    private func children(of parent: BaseItemDto, start: Int, limit: Int) async throws -> [BaseItemDto] {
        guard let id = parent.id, !id.isEmpty else { throw LibraryError.request }
        switch parent.type {
        case .series:
            let request = Paths.getSeasons(seriesID: id, parameters: .init(
                userID: userID, fields: Self.fields, isMissing: false, enableUserData: true
            ))
            let seasons = try await client.send(request).value.items ?? []
            return Array(seasons.dropFirst(start).prefix(limit))
        case .season:
            guard let series = parent.seriesID ?? parent.parentID else { throw LibraryError.request }
            let request = Paths.getEpisodes(seriesID: series, parameters: .init(
                userID: userID, fields: Self.fields, seasonID: id, isMissing: false,
                startIndex: start, limit: limit, enableUserData: true
            ))
            return try await client.send(request).value.items ?? []
        default:
            var parameters = Paths.GetItemsParameters(
                userID: userID, startIndex: start, limit: limit, isRecursive: false,
                parentID: id, fields: Self.fields, sortBy: [.sortName], enableUserData: true
            )
            switch parent.collectionType {
            case .movies: parameters.includeItemTypes = [.movie]
            case .tvshows: parameters.includeItemTypes = [.series]
            default: break
            }
            parameters.isRecursive = parameters.includeItemTypes != nil
            return try await client.send(Paths.getItems(parameters: parameters)).value.items ?? []
        }
    }

    func details(_ id: String) async throws -> BaseItemDto {
        try await LibraryError.perform {
            try await client.send(Paths.getItem(itemID: id, userID: userID)).value
        }
    }

    func favorite(_ id: String, value: Bool) async throws {
        let request = value ? Paths.markFavoriteItem(itemID: id, userID: userID)
            : Paths.unmarkFavoriteItem(itemID: id, userID: userID)
        try await LibraryError.perform { _ = try await client.send(request) }
    }

    func watched(_ id: String, value: Bool) async throws {
        let request = value ? Paths.markPlayedItem(itemID: id, userID: userID)
            : Paths.markUnplayedItem(itemID: id, userID: userID)
        try await LibraryError.perform { _ = try await client.send(request) }
    }

    func image(_ id: String, backdrop: Bool) async throws -> Data {
        let request = Paths.getItemImage(
            itemID: id, imageType: (backdrop ? ImageType.backdrop : .primary).rawValue,
            parameters: .init(maxWidth: backdrop ? 1920 : 640, quality: 90)
        )
        return try await LibraryError.perform { try await client.data(for: request).value }
    }
}
