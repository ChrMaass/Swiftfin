# Swiftfin by Maaß IT

An independent visionOS adaptation of [Swiftfin](https://github.com/jellyfin/Swiftfin).
The app uses SwiftUI, Jellyfin's Swift SDK and the system video player, not a web view.
It has its own Xcode project so the iOS and tvOS targets do not need visionOS versions
of their casting and media-player dependencies.

## Use

Enter the Jellyfin server root (for example `https://media.example.org/jellyfin`),
not the `/web` login page. Use your Jellyfin username and password. The app keeps
one session in the device Keychain, not your password. Prefer HTTPS. Plain HTTP is
limited to loopback and private IPv4 addresses and does not protect credentials or
media on the network.

Browse video libraries, search, continue watching, open seasons and episodes, or
change favorites and watched status. Above the movie grid, choose Filter to show
all, watched or unwatched movies, or Sort to order by name, date added, release
year, community rating or runtime in either direction. Select Apply to confirm.
Jellyfin applies these settings to the
whole library before returning each page. A checkmark on a movie poster means
watched, an open circle means unwatched. No badge means the server didn't
provide a watched status. The bar at the bottom shows playback progress.

Playback negotiates a direct stream or HLS
with Jellyfin. Unsupported formats may need server-side transcoding and permission
to use it. The player reports progress back to Jellyfin.

This version does not include Swiftfin's MPV engine, offline downloads, casting,
Quick Connect or multiple saved accounts. It uses standard visionOS windows and
system playback, not a custom immersive cinema.

## Build and test

Open `SwiftfinVision.xcodeproj`, choose the **SwiftfinVision** scheme and an Apple
Vision Pro simulator, and run. The deployment target is visionOS 2.0. To install
on a device, select your own signing team and a unique bundle identifier.
For project changes, edit `project.yml` and run `xcodegen generate` in this directory.
The generated project and Swift package lockfile are checked in.

Run the scheme's tests with Product → Test. The loopback integration test is opt-in:
create an empty Apple Vision Pro simulator named `SwiftfinFixture-QA`, run
`python3 Tools/server_fixture.py <simulator-UDID>` with `ffmpeg` available, and
run the tests on that simulator with parallel testing disabled. Stop the fixture
with Ctrl-C. It serves a generated MP4, not a real Jellyfin installation.

On a test server, verify a cold start
after login, a paginated movie library, a series and its episodes, search, toggling
both item flags, and signing out while offline. In a short movie library window,
open the filter and sort controls. Verify that every choice and the dismissal
button remain reachable, including with larger text. Change the
sort order after loading a second page. Check that the list starts over and that
marking an unwatched movie as watched removes it from the unwatched list.
In All Movies, verify the badge changes after returning from the detail view.
Open Account from Home, check About, then cancel sign-out and verify that
the session remains active.
Test a direct-play MP4 and a title
requiring transcoding. Pause, seek, dismiss and reopen each to check the saved
position on another client. Test both narrow and wide windows and German and English.

## Source and licenses

The [fork source](https://github.com/ChrMaass/Swiftfin/tree/feature/visionos) is
available under the [Mozilla Public License 2.0](../LICENSE.md). This target shares
Swiftfin's duration helpers and adapts its library, session, AVPlayer profile and
progress reporting logic. The icon is layered from the existing Swiftfin artwork.
See [third-party notices](Resources/ThirdPartyNotices.txt) for package licenses.
