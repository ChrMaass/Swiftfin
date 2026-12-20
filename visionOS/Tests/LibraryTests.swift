//
// Swiftfin is subject to the terms of the Mozilla Public License, v2.0.
// https://mozilla.org/MPL/2.0/
//

import Foundation
import JellyfinAPI
import XCTest
@testable import SwiftfinVision

final class LibraryTests: XCTestCase {
    func testBasePathAndLocalAddresses() throws {
        let url = try VisionLogin.serverURL(" https://media.example:8443/sub%20path/jellyfin///\n")
        XCTAssertEqual(url.absoluteString, "https://media.example:8443/sub%20path/jellyfin")
        for host in ["localhost", "[::1]", "127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.254", "192.168.1.1"] {
            XCTAssertNoThrow(try VisionLogin.serverURL("http://\(host):8096/jellyfin"))
        }
    }

    func testRejectsAmbiguousAddressesAndRemoteCleartext() {
        for address in [
            "", "example.org", "file:///test", "https://", "https://example.org:65536",
            "https://name:password@example.org", "https://example.org/?token=value",
            "https://example.org/#path", "https://example.org/a/%2e%2e/b",
            "http://example.org", "http://localhost.example.org", "http://192.168.0.1.example.org",
            "http://172.15.0.1", "http://172.32.0.1", "http://10.1.2.256", "http://192.0168.0.1",
        ] {
            XCTAssertThrowsError(try VisionLogin.serverURL(address), address)
        }
    }

    func testRedirectsMustStayOnOriginalOrigin() throws {
        let policy = ServerRedirects(origin: try VisionLogin.serverURL("https://media.example/jellyfin"))
        XCTAssertTrue(policy.permits(try XCTUnwrap(URL(string: "https://MEDIA.example:443/other"))))
        for url in [
            "http://media.example/", "https://media.example:8443/", "https://other.example/",
            "https://media.example.evil.example/", "https://username@media.example/",
        ] {
            XCTAssertFalse(policy.permits(try XCTUnwrap(URL(string: url))))
        }
    }

    func testSeriesAndSeasonRequestsPreserveBasePathAndPagination() async throws {
        let session = try mockSession()
        let seasons = try await session.items(.children("show"), start: 1, limit: 1)
        XCTAssertEqual(seasons.compactMap(\.id), ["second"])
        let episodes = try await session.items(.children("second"), start: 4, limit: 2)
        XCTAssertEqual(episodes.compactMap(\.id), ["episode5", "episode6"])
    }

    func testMovieLibraryAndViewerActions() async throws {
        let session = try mockSession()
        let movies = try await session.items(.children("films"), start: 0, limit: 10)
        XCTAssertEqual(movies.compactMap(\.id), ["movie"])
        try await session.favorite("movie", value: true)
        try await session.watched("movie", value: false)
    }

    func testKnownMovieWatchStatusDoesNotReplaceProgress() throws {
        let watched = try media(#"{"Id":"movie","Type":"Movie","UserData":{"Key":"movie","Played":true}}"#)
        let unwatched = try media(
            #"{"Id":"movie","Type":"Movie","RunTimeTicks":100,"UserData":{"Key":"movie","Played":false,"PlaybackPositionTicks":25}}"#
        )
        XCTAssertEqual(watched.movieWatchStatus, true)
        XCTAssertEqual(unwatched.movieWatchStatus, false)
        XCTAssertEqual(unwatched.progress, 0.25)
    }

    func testUnknownMovieWatchStatusAndNonMoviesHaveNoMovieStatus() throws {
        for fixture in [
            #"{"Id":"movie","Type":"Movie"}"#,
            #"{"Id":"movie","Type":"Movie","UserData":{"Key":"movie","PlaybackPositionTicks":25}}"#,
            #"{"Id":"episode","Type":"Episode","UserData":{"Key":"episode","Played":true}}"#,
            #"{"Id":"folder","Type":"CollectionFolder","UserData":{"Key":"folder","Played":false}}"#,
        ] {
            XCTAssertNil(try media(fixture).movieWatchStatus, fixture)
        }
    }

    func testMovieOptionsAreAppliedToTheServerPage() async throws {
        let session = try mockSession()
        let cases: [(MovieOptions, String)] = [
            (.init(), "SortName,ProductionYear|Ascending,Ascending|all"),
            (.init(filter: .watched, sort: .added, descending: true), "DateCreated,SortName|Descending,Ascending|true"),
            (.init(filter: .unwatched, sort: .year), "ProductionYear,SortName|Ascending,Ascending|false"),
            (.init(sort: .rating, descending: true), "CommunityRating,SortName|Descending,Ascending|all"),
            (.init(sort: .runtime), "Runtime,SortName|Ascending,Ascending|all"),
        ]
        for (options, expected) in cases {
            let movies = try await session.items(.movies("cinema", options), start: 40, limit: 20)
            XCTAssertEqual(movies.first?.name, expected)
        }
    }

    func testSeasonsAreIncludedOnlyInFavorites() async throws {
        let session = try mockSession()
        let favorites = try await session.items(.favorites, start: 0, limit: 10)
        XCTAssertEqual(favorites.first?.type, .season)
        let search = try await session.items(.search("movie"), start: 0, limit: 10)
        let latest = try await session.items(.latest, start: 0, limit: 10)
        XCTAssertEqual(search.first?.type, .movie)
        XCTAssertEqual(latest.first?.type, .movie)
    }

    func testUnauthorizedResponseDoesNotExposeServerMessage() async throws {
        do {
            _ = try await mockSession().details("expired")
            XCTFail("Expected expired session")
        } catch LibraryError.expired {
            XCTAssertFalse(LibraryError.expired.localizedDescription.contains("private server message"))
        }
    }

    private func media(_ json: String) throws -> VisionMedia {
        let item = try JSONDecoder().decode(BaseItemDto.self, from: Data(json.utf8))
        return try XCTUnwrap(VisionMedia(item))
    }

    private func mockSession() throws -> VisionSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LibraryFixture.self]
        let client = JellyfinClient(
            configuration: .init(
                url: try VisionLogin.serverURL("https://media.example/jellyfin"), accessToken: "fixture",
                client: "Test", deviceName: "visionOS", deviceID: "test", version: "1"
            ),
            sessionConfiguration: configuration
        )
        return VisionSession(client: client, userID: "viewer", username: "test")
    }
}

private final class LibraryFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func parameter(_ key: String) -> String? { query.first { $0.name == key }?.value }
        let includesSeason = query.contains {
            $0.name == "includeItemTypes" && $0.value?.split(separator: ",").contains("Season") == true
        }
        let body: String
        var status = 200
        switch url.path {
        case "/jellyfin/Items" where parameter("isFavorite") == "true" && includesSeason:
            body = #"{"Items":[{"Id":"second","Type":"Season"}]}"#
        case "/jellyfin/Items" where parameter("searchTerm") == "movie" && !includesSeason:
            body = #"{"Items":[{"Id":"movie","Type":"Movie"}]}"#
        case "/jellyfin/Items/Latest" where !includesSeason:
            body = #"[{"Id":"movie","Type":"Movie"}]"#
        case "/jellyfin/Items/films": body = #"{"Id":"films","CollectionType":"movies","Type":"CollectionFolder"}"#
        case "/jellyfin/Items" where parameter("parentId") == "cinema" && parameter("includeItemTypes") == "Movie" &&
            parameter("recursive") == "true" && parameter("enableUserData") == "true" &&
            parameter("startIndex") == "40" && parameter("limit") == "20":
            func values(_ key: String) -> String {
                query.filter { $0.name == key }.compactMap(\.value).joined(separator: ",")
            }
            let options = [values("sortBy"), values("sortOrder"), parameter("isPlayed") ?? "all"]
            body = #"{"Items":[{"Id":"movie","Type":"Movie","Name":"\#(options.joined(separator: "|"))"}]}"#
        case "/jellyfin/Items" where parameter("parentId") == "films" && parameter("includeItemTypes") == "Movie":
            body = #"{"Items":[{"Id":"movie","Type":"Movie"}]}"#
        case "/jellyfin/UserFavoriteItems/movie" where request.httpMethod == "POST": body = #"{"Key":"movie"}"#
        case "/jellyfin/UserPlayedItems/movie" where request.httpMethod == "DELETE": body = #"{"Key":"movie"}"#
        case "/jellyfin/Items/show": body = #"{"Id":"show","Type":"Series"}"#
        case "/jellyfin/Shows/show/Seasons": body = #"{"Items":[{"Id":"first"},{"Id":"second"},{"Id":"third"}]}"#
        case "/jellyfin/Items/second": body = #"{"Id":"second","SeriesId":"show","Type":"Season"}"#
        case "/jellyfin/Shows/show/Episodes" where parameter("seasonId") == "second" &&
            parameter("startIndex") == "4" && parameter("limit") == "2":
            body = #"{"Items":[{"Id":"episode5"},{"Id":"episode6"}]}"#
        case "/jellyfin/Items/expired":
            status = 401
            body = "private server message"
        default:
            status = 404
            body = ""
        }
        if parameter("userId") != "viewer" { status = 400 }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
