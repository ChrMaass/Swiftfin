//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation
import JellyfinAPI
import VideoToolbox

struct VisionPlaybackSource {

    let url: URL
    let itemID: String
    let mediaSource: MediaSourceInfo
    let playSessionID: String
    let method: PlayMethod
    let resumeTicks: Int
    let isLive: Bool

    enum Failure: Error {
        case invalidItem
        case unavailable
        case invalidStreamURL
        case playerFailed
    }

    // Adapted from Shared/Objects/MediaPlayerType/MediaPlayerType+AVPlayer.swift
    // and Shared/Objects/PlaybackCompatibility/PlaybackCompatibility+Video.swift.
    static func profile(supportsHEVC: Bool) -> DeviceProfile {
        DeviceProfile(
            directPlayProfiles: [
                DirectPlayProfile(
                    audioCodec: "aac,alac,ac3,eac3",
                    container: "mp4,m4v,mov",
                    type: .video,
                    videoCodec: supportsHEVC ? "h264,hevc" : "h264"
                ),
            ],
            maxStaticBitrate: 120_000_000,
            maxStreamingBitrate: 120_000_000,
            name: "Swiftfin visionOS",
            subtitleProfiles: [
                SubtitleProfile(format: "cc_dec", method: .embed),
                SubtitleProfile(format: "ttml", method: .embed),
                SubtitleProfile(format: "vtt", method: .hls),
            ] + ["dvbsub", "dvdsub", "pgssub", "xsub"].map {
                SubtitleProfile(format: $0, method: .encode)
            },
            transcodingProfiles: [
                TranscodingProfile(
                    protocol: .hls,
                    audioCodec: "aac",
                    container: "mp4",
                    context: .streaming,
                    enableSubtitlesInManifest: true,
                    isBreakOnNonKeyFrames: true,
                    maxAudioChannels: "2",
                    minSegments: 2,
                    type: .video,
                    videoCodec: "h264"
                ),
            ]
        )
    }

    static func startPosition(resume: Bool, position: Int?, runtime: Int?, isLive: Bool) -> Int {
        guard resume, !isLive, let position, position > 0 else { return 0 }
        if let runtime, runtime > 0, position >= runtime { return 0 }
        return position
    }

    // Adapted from Shared/Objects/MediaPlayerManager/MediaPlayerItem/MediaPlayerItemResolver.swift.
    static func resolve(
        session: VisionSession,
        item: BaseItemDto,
        resume: Bool,
        forceHLS: Bool,
        restartTicks: Int? = nil
    ) async throws -> Self {
        guard let itemID = item.id else { throw Failure.invalidItem }
        let client = session.client
        let details = try await LibraryError.perform {
            try await client.send(Paths.getItem(itemID: itemID, userID: session.userID)).value
        }
        guard details.mediaType == .video else { throw Failure.invalidItem }

        let profile = profile(supportsHEVC: VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC))
        var playbackInfo = PlaybackInfoDto()
        playbackInfo.deviceProfile = profile
        playbackInfo.userID = session.userID
        playbackInfo.maxStreamingBitrate = profile.maxStreamingBitrate
        playbackInfo.enableDirectPlay = !forceHLS
        // A Jellyfin "direct stream" can mean a raw remux. Negotiate HLS for any remux instead.
        playbackInfo.enableDirectStream = false
        playbackInfo.enableTranscoding = true
        playbackInfo.isAutoOpenLiveStream = true
        if forceHLS {
            // After a native decoder failure, don't remux the same failing tracks.
            playbackInfo.allowVideoStreamCopy = false
            playbackInfo.allowAudioStreamCopy = false
        }

        // Resume by seeking the AVPlayer timeline, not by also offsetting the manifest.
        let request = Paths.getPostedPlaybackInfo(itemID: itemID, playbackInfo)
        try Task.checkCancellation()
        // Let the response arrive even if the cover closes: the server may
        // already have allocated a live stream which we need to release.
        let response = try await Task {
            try await LibraryError.perform { try await client.send(request).value }
        }.value
        let sources = response.mediaSources ?? []
        do {
            try Task.checkCancellation()
            guard response.errorCode == nil, let playSessionID = response.playSessionID,
                  let source = sources.first(where: { source in
                      (!forceHLS && source.isSupportsDirectPlay == true) || source.transcodingURL != nil
                  }) else { throw Failure.unavailable }

            let method: PlayMethod
            let url: URL
            if !forceHLS, source.isSupportsDirectPlay == true {
                method = .directPlay
                let parameters = Paths.GetVideoStreamParameters(
                    isStatic: true,
                    tag: source.eTag ?? details.etag,
                    playSessionID: playSessionID,
                    mediaSourceID: source.id ?? itemID,
                    liveStreamID: source.liveStreamID
                )
                let request = Paths.getVideoStream(itemID: itemID, parameters: parameters)
                guard let direct = client.url(with: request),
                      let authenticated = VisionStreamURL.authenticated(
                          direct.absoluteString, server: client.configuration.url, token: client.accessToken
                      )
                else { throw Failure.invalidStreamURL }
                url = authenticated
            } else {
                method = .transcode
                guard let path = source.transcodingURL,
                      let authenticated = VisionStreamURL.authenticated(
                          path, server: client.configuration.url, token: client.accessToken
                      ),
                      authenticated.pathExtension.lowercased() == "m3u8"
                else { throw Failure.invalidStreamURL }
                url = authenticated
            }

            let isLive = source.isInfiniteStream == true || details.channelType != nil || details.type == .tvChannel
            let position = startPosition(
                resume: resume || restartTicks != nil,
                position: restartTicks ?? details.userData?.playbackPositionTicks ?? item.userData?.playbackPositionTicks,
                runtime: source.runTimeTicks ?? details.runTimeTicks,
                isLive: isLive
            )
            closeLiveStreams(sources, except: source.liveStreamID, client: client)
            return Self(
                url: url, itemID: itemID, mediaSource: source, playSessionID: playSessionID,
                method: method, resumeTicks: position, isLive: isLive
            )
        } catch {
            closeLiveStreams(sources, client: client)
            throw error
        }
    }

    static func closeLiveStreams(_ sources: [MediaSourceInfo], except retainedID: String? = nil, client: JellyfinClient) {
        let ids = Set(sources.compactMap(\.liveStreamID)).filter { $0 != retainedID }
        guard !ids.isEmpty else { return }
        Task.detached {
            for id in ids {
                _ = try? await LibraryError.perform {
                    try await client.send(Paths.closeLiveStream(liveStreamID: id))
                }
            }
        }
    }
}

enum VisionStreamURL {

    // Adapted from RemotePlaybackURL.swift. Unlike URL(relativeTo:), a leading
    // slash in a Jellyfin stream path doesn't discard the reverse proxy prefix.
    static func authenticated(_ path: String, server: URL, token: String?) -> URL? {
        guard let token, !token.isEmpty,
              var base = URLComponents(url: server, resolvingAgainstBaseURL: false),
              let scheme = base.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = base.host?.lowercased(), !host.isEmpty,
              base.user == nil, base.password == nil,
              !path.contains("\\"),
              let stream = URLComponents(string: path), stream.user == nil, stream.password == nil,
              stream.fragment == nil, !stream.percentEncodedPath.isEmpty
        else { return nil }

        if stream.scheme != nil || stream.host != nil {
            guard (stream.scheme?.lowercased() ?? scheme) == scheme,
                  stream.host?.lowercased() == host,
                  (stream.port ?? defaultPort(scheme)) == (base.port ?? defaultPort(scheme))
            else { return nil }
        }

        let segments = stream.percentEncodedPath.split(separator: "/")
        guard segments.allSatisfy({ segment in
            guard let decoded = segment.removingPercentEncoding else { return false }
            return decoded != "." && decoded != ".." && !decoded.contains("/") && !decoded.contains("\\")
        }) else { return nil }

        let path = "/" + segments.joined(separator: "/")
        let prefix = "/" + base.percentEncodedPath.split(separator: "/").joined(separator: "/")
        base.percentEncodedPath = prefix == "/" || path == prefix || path.hasPrefix(prefix + "/") ? path : prefix + path
        let streamQuery = stream.queryItems ?? []
        let names = Set(streamQuery.map(\.name))
        let sharedQuery = (base.queryItems ?? []).filter { !names.contains($0.name) }
        base.queryItems = (sharedQuery + streamQuery).filter {
            !["api_key", "apikey", "access_token", "x-emby-token"].contains($0.name.lowercased())
        } + [URLQueryItem(name: "ApiKey", value: token)]
        base.percentEncodedQuery = base.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        base.fragment = nil
        return base.url
    }

    private static func defaultPort(_ scheme: String) -> Int {
        scheme == "https" ? 443 : 80
    }
}
