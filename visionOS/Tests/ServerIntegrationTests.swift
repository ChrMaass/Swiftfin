//
// Swiftfin is subject to the terms of the Mozilla Public License, v2.0.
// https://mozilla.org/MPL/2.0/
//

import AVFoundation
import JellyfinAPI
import XCTest
@testable import SwiftfinVision

final class ServerIntegrationTests: XCTestCase {
    // Only on a disposable SwiftfinFixture-* simulator, with Tools/server_fixture.py <UDID>.
    @MainActor
    func testSignInRestorePlaybackAndSignOut() async throws {
        #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        guard environment["SIMULATOR_DEVICE_NAME"]?.hasPrefix("SwiftfinFixture-") == true,
              let id = environment["SIMULATOR_UDID"], UUID(uuidString: id) != nil
        else { throw XCTSkip("Requires a disposable SwiftfinFixture-* simulator.") }

        let server = try VisionLogin.serverURL("http://127.0.0.1:18796")
        let marker = server.appendingPathComponent("swiftfin-fixture")
        let probe = URLSession(configuration: .ephemeral, delegate: ServerRedirects(origin: server), delegateQueue: nil)
        defer { probe.invalidateAndCancel() }
        let (data, response) = try await probe.data(for: URLRequest(url: marker, timeoutInterval: 3))
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == marker,
              data == Data("SwiftfinFixture:\(id.uppercased())".utf8)
        else { return XCTFail("Fixture does not belong to this simulator.") }

        guard try VisionLogin.restore() == nil else { return XCTFail("Refusing to overwrite an existing account.") }
        let login = try await VisionLogin.signIn(server: server.absoluteString, username: "fixture", password: "")
        do {
            let restored = try XCTUnwrap(VisionLogin.restore())
            XCTAssertEqual(restored.userID, login.userID)
            XCTAssertEqual(restored.username, "fixture")
            try await playMovie(session: restored)
        } catch {
            try await VisionLogin.signOut(login)
            throw error
        }
        try await VisionLogin.signOut(login)
        XCTAssertNil(try VisionLogin.restore())
        do {
            _ = try await login.items(.search("Fixture"), start: 0, limit: 1)
            XCTFail("Fixture still accepts the signed-out session.")
        } catch LibraryError.expired {
            // The server received the logout, not just the local keychain.
        }
        #else
        throw XCTSkip("Simulator only.")
        #endif
    }

    @MainActor
    private func playMovie(session: VisionSession) async throws {
        let movies = try await session.items(.search("Fixture"), start: 0, limit: 1)
        let id = try XCTUnwrap(movies.first?.id)
        let movie = try await session.details(id)
        XCTAssertEqual(movie.name, "Fixture Movie")
        XCTAssertEqual(movie.type, .movie)
        let source = try await VisionPlaybackSource.resolve(session: session, item: movie, resume: false, forceHLS: false)
        XCTAssertEqual(source.itemID, id)
        XCTAssertEqual(source.method, .directPlay)

        let player = AVPlayer(url: source.url)
        defer { player.pause() }
        player.isMuted = true
        player.play()
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if player.status == .failed || player.currentItem?.status == .failed {
                return XCTFail("AVPlayer failed to play the fixture.")
            }
            if player.currentItem?.status == .readyToPlay, player.currentTime().seconds >= 1 { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("AVPlayer did not advance one second within 20 seconds.")
    }
}
