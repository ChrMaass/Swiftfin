//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//

import AVFoundation
import Foundation
import JellyfinAPI
import XCTest
@testable import SwiftfinVision

final class PlaybackTests: XCTestCase {

    @MainActor
    func testPreparationReadsReadyWithoutNotificationAndSeeksOnce() async throws {
        var reads = 0
        var seeks = 0
        var finish: (@MainActor (Bool) -> Void)?
        try await VisionPlayerPreparation.waitForReady(timeout: .seconds(2), status: {
            reads += 1
            if reads == 3 { finish?(true) }
            return reads == 1 ? .unknown : .readyToPlay
        }) { complete in
            XCTAssertEqual(reads, 2)
            seeks += 1
            finish = complete
        }
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(seeks, 1)
    }

    @MainActor
    func testPreparationTimesOutForUnknownStatusAndPendingSeek() async throws {
        for status in [AVPlayerItem.Status.unknown, .readyToPlay] {
            var seeks = 0
            do {
                try await VisionPlayerPreparation.waitForReady(timeout: .milliseconds(120), status: { status }) { _ in
                    seeks += 1
                }
                XCTFail("Preparation returned without readiness or a completed seek")
            } catch VisionPlaybackSource.Failure.playerFailed {
                XCTAssertEqual(seeks, status == .readyToPlay ? 1 : 0)
            }
        }
    }

    @MainActor
    func testPreparationRejectsFailedItemAndInterruptedSeek() async throws {
        for status in [AVPlayerItem.Status.failed, .readyToPlay] {
            do {
                try await VisionPlayerPreparation.waitForReady(timeout: .seconds(1), status: { status }) { complete in
                    XCTAssertEqual(status, .readyToPlay)
                    complete(false)
                }
                XCTFail("Preparation ignored playback failure")
            } catch VisionPlaybackSource.Failure.playerFailed {}
        }
    }

    @MainActor
    func testCancellationDuringSeekDoesNotTriggerPlaybackFailure() async throws {
        let task = Task { @MainActor in
            try await VisionPlayerPreparation.waitForReady(status: { .readyToPlay }) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            try await task.value
            XCTFail("Preparation ignored cancellation")
        } catch is CancellationError {}
    }

    func testStreamURLKeepsProxyPrefixAndEncodesToken() throws {
        let server = try XCTUnwrap(URL(string: "https://media.example:8443/reverse%20proxy/jellyfin/"))
        for path in [
            "/Videos/movie/master.m3u8",
            "Videos/movie/master.m3u8",
            "/reverse%20proxy/jellyfin/Videos/movie/master.m3u8",
            "https://MEDIA.example:8443/reverse%20proxy/jellyfin/Videos/movie/master.m3u8",
        ] {
            let url = try XCTUnwrap(VisionStreamURL.authenticated(
                path + "?MediaSourceId=a%2Bb&API_KEY=old&ApiKey=duplicate", server: server, token: "new+token="
            ))
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.percentEncodedPath, "/reverse%20proxy/jellyfin/Videos/movie/master.m3u8", path)
            XCTAssertEqual(components.queryItems, [
                URLQueryItem(name: "MediaSourceId", value: "a+b"),
                URLQueryItem(name: "ApiKey", value: "new+token="),
            ])
            XCTAssertTrue(url.absoluteString.contains("ApiKey=new%2Btoken"))
        }
    }

    func testRejectsForeignAndUnsafeStreamURLsBeforeAddingToken() throws {
        let server = try XCTUnwrap(URL(string: "https://media.example/jellyfin"))
        for path in [
            "//elsewhere.example/master.m3u8",
            "https://media.example.elsewhere.example/master.m3u8",
            "http://media.example/master.m3u8",
            "https://media.example:444/master.m3u8",
            "https://name@media.example/master.m3u8",
            "file:///master.m3u8",
            "/%2e%2e/master.m3u8",
            "/%2Felsewhere.example/master.m3u8",
        ] {
            XCTAssertNil(VisionStreamURL.authenticated(path, server: server, token: "fixture"), path)
        }
        XCTAssertNotNil(VisionStreamURL.authenticated(
            "https://MEDIA.example:443/jellyfin/master.m3u8", server: server, token: "fixture"
        ))
        XCTAssertNil(VisionStreamURL.authenticated("/Videos/movie/stream", server: server, token: nil))
    }

    func testResumeOnlyUsesAPlayableSavedPosition() {
        XCTAssertEqual(VisionPlaybackSource.startPosition(
            resume: true, position: 235_000_000, runtime: 1_000_000_000, isLive: false
        ), 235_000_000)
        for (resume, position, runtime, live) in [
            (false, 700, 1000, false),
            (true, 700, 1000, true),
            (true, -50, 1000, false),
            (true, 1200, 1000, false),
        ] {
            XCTAssertEqual(VisionPlaybackSource.startPosition(
                resume: resume, position: position, runtime: runtime, isLive: live
            ), 0)
        }
    }

    func testProfileHasBoundedDirectPlayAndHLSFallback() throws {
        let profile = VisionPlaybackSource.profile(supportsHEVC: false)
        let direct = try XCTUnwrap(profile.directPlayProfiles?.first)
        XCTAssertEqual(direct.container, "mp4,m4v,mov")
        XCTAssertEqual(direct.videoCodec, "h264")
        let fallback = try XCTUnwrap(profile.transcodingProfiles?.first)
        XCTAssertEqual(fallback.protocol, .hls)
        XCTAssertEqual(fallback.videoCodec, "h264")
        XCTAssertEqual(fallback.audioCodec, "aac")
        XCTAssertTrue(fallback.enableSubtitlesInManifest)
    }

    func testNegotiationSelectsStaticOrHLSToMatchServerResponse() async throws {
        let session = try mockSession()
        let item = BaseItemDto(id: "movie")

        let direct = try await VisionPlaybackSource.resolve(session: session, item: item, resume: true, forceHLS: false)
        XCTAssertEqual(direct.method, .directPlay)
        XCTAssertEqual(direct.url.path, "/jellyfin/Videos/movie/stream")
        XCTAssertEqual(direct.resumeTicks, 250_000_000)
        XCTAssertTrue(direct.url.absoluteString.contains("ApiKey=fixture"))

        let fallback = try await VisionPlaybackSource.resolve(
            session: session, item: item, resume: false, forceHLS: true, restartTicks: 150_000_000
        )
        XCTAssertEqual(fallback.method, .transcode)
        XCTAssertEqual(fallback.url.path, "/jellyfin/Videos/movie/master.m3u8")
        XCTAssertEqual(fallback.resumeTicks, 150_000_000)
        XCTAssertTrue(fallback.url.absoluteString.contains("ApiKey=fixture"))
        XCTAssertEqual(fallback.playSessionID, "play")
    }

    func testNegotiationMapsUnauthorizedMetadataAndPlaybackInfoToExpiredSession() async throws {
        let session = try mockSession()
        for id in ["expired-metadata", "expired-playback"] {
            do {
                _ = try await VisionPlaybackSource.resolve(
                    session: session, item: BaseItemDto(id: id), resume: false, forceHLS: false
                )
                XCTFail("Expected expired session for \(id)")
            } catch LibraryError.expired {
                continue
            }
        }
    }

    @MainActor
    func testReportQueueOrdersRequestsAcrossSessions() async {
        let queue = VisionPlaybackReportQueue()
        var reports = [String]()
        queue.enqueue {
            await Task.yield()
            reports.append("start A")
        }
        queue.enqueue { reports.append("progress A") }
        queue.enqueue { reports.append("stop A") }
        let last = queue.enqueue { reports.append("start B") }
        await last.value
        XCTAssertEqual(reports, ["start A", "progress A", "stop A", "start B"])
    }

    @MainActor
    func testFlushWaitsForInFlightStopBeforeRefresh() async {
        let queue = VisionPlaybackReportQueue()
        let (stopStarted, started) = AsyncStream<Void>.makeStream()
        let (allowStop, release) = AsyncStream<Void>.makeStream()
        var reports = [String]()
        queue.enqueue {
            reports.append("stop started")
            started.finish()
            for await _ in allowStop {}
            reports.append("stop finished")
        }
        for await _ in stopStarted {}
        XCTAssertEqual(reports, ["stop started"])

        Task { @MainActor in release.finish() }
        await queue.flush()
        reports.append("refresh")
        XCTAssertEqual(reports, ["stop started", "stop finished", "refresh"])
    }

    private func mockSession() throws -> VisionSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlaybackFixture.self]
        let client = JellyfinClient(
            configuration: .init(
                url: try XCTUnwrap(URL(string: "https://media.example/jellyfin")),
                accessToken: "fixture", client: "Test", deviceName: "visionOS", deviceID: "test", version: "1"
            ),
            sessionConfiguration: configuration
        )
        return VisionSession(client: client, userID: "viewer", username: "test")
    }
}

private final class PlaybackFixture: URLProtocol {

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        var status = 200
        let body: String
        switch (request.httpMethod, url.path) {
        case ("GET", "/jellyfin/Items/movie"):
            body = #"{"Id":"movie","MediaType":"Video","UserData":{"Key":"movie","PlaybackPositionTicks":250000000}}"#
        case ("GET", "/jellyfin/Items/expired-playback"):
            body = #"{"Id":"expired-playback","MediaType":"Video"}"#
        case ("GET", "/jellyfin/Items/expired-metadata"), ("POST", "/jellyfin/Items/expired-playback/PlaybackInfo"):
            status = 401
            body = "private server message"
        case ("POST", "/jellyfin/Items/movie/PlaybackInfo"):
            body = """
            {"PlaySessionId":"play","MediaSources":[{"Id":"source","SupportsDirectPlay":true,
            "TranscodingUrl":"/Videos/movie/master.m3u8?MediaSourceId=source&PlaySessionId=play"}]}
            """
        default:
            status = 404
            body = "{}"
        }
        if request.value(forHTTPHeaderField: "Authorization")?.contains("Token=fixture") != true {
            status = 401
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
