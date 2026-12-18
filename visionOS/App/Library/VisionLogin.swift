//
// Swiftfin is subject to the terms of the Mozilla Public License, v2.0.
// https://mozilla.org/MPL/2.0/
// Adapted from Shared/Extensions/JellyfinAPI/JellyfinClient.swift.
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation
import Get
import JellyfinAPI
import Security

enum LibraryError: LocalizedError {
    case address, insecure, credentials, storage, request, expired

    var errorDescription: String? {
        switch self {
        case .address: String(localized: "Enter a valid server address, including https://.")
        case .insecure: String(localized: "Use HTTPS for remote servers.")
        case .credentials: String(localized: "Check your username and password.")
        case .storage: String(localized: "Could not securely access the saved sign-in.")
        case .request: String(localized: "Could not complete the request. Check your connection and server address.")
        case .expired: String(localized: "Your session has expired. Sign in again.")
        }
    }

    static func perform<T>(signingIn: Bool = false, _ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch let error as LibraryError {
            throw error
        } catch APIError.unacceptableStatusCode(let status) where status == 401 || (signingIn && status == 403) {
            throw signingIn ? LibraryError.credentials : LibraryError.expired
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            throw LibraryError.request
        }
    }
}

enum VisionLogin {
    private struct Account: Codable {
        let server: String
        let userID: String
        let username: String
        let token: String
    }

    static func serverURL(_ input: String) throws -> URL {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.contains("\\"),
              var parts = URLComponents(string: raw, encodingInvalidCharacters: false),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !(parts.port.map { !(1...65535).contains($0) } ?? false),
              !parts.path.contains("\\"),
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { throw LibraryError.address }
        if scheme == "http", !localHost(host) { throw LibraryError.insecure }
        parts.scheme = scheme
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        guard let url = parts.url else { throw LibraryError.address }
        return url
    }

    private static func localHost(_ host: String) -> Bool {
        if ["localhost", "[::1]", "::1"].contains(host) { return true }
        let pieces = host.split(separator: ".", omittingEmptySubsequences: false)
        let bytes = pieces.compactMap { UInt8($0) }
        guard bytes.count == 4, bytes.map(String.init).joined(separator: ".") == host else { return false }
        return bytes[0] == 127 || bytes[0] == 10 ||
            (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 192 && bytes[1] == 168)
    }

    private static func client(url: URL, token: String? = nil) throws -> JellyfinClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 20
        return try JellyfinClient(
            configuration: .init(
                // The SDK interpolates these values directly into the HTTP Authorization header.
                url: url, accessToken: token, client: "Swiftfin by Maass IT", deviceName: "visionOS",
                deviceID: SignInStore.deviceID(),
                version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
            ),
            sessionConfiguration: configuration,
            sessionDelegate: ServerRedirects(origin: url)
        )
    }

    static func signIn(server: String, username: String, password: String) async throws -> VisionSession {
        let url = try serverURL(server)
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw LibraryError.credentials }
        let client = try client(url: url)
        let result = try await LibraryError.perform(signingIn: true) {
            try await client.signIn(username: name, password: password)
        }
        do {
            guard let token = result.accessToken, !token.isEmpty, let id = result.user?.id, !id.isEmpty
            else { throw LibraryError.request }
            let account = Account(server: url.absoluteString, userID: id, username: result.user?.name ?? name, token: token)
            try Task.checkCancellation()
            try SignInStore.save(account, key: "account")
            return VisionSession(client: client, userID: id, username: account.username)
        } catch {
            try? await client.signOut()
            throw error
        }
    }

    static func restore() throws -> VisionSession? {
        guard let account: Account = try SignInStore.read("account") else { return nil }
        let client = try client(url: serverURL(account.server), token: account.token)
        return VisionSession(client: client, userID: account.userID, username: account.username)
    }

    static func signOut(_ session: VisionSession) async throws {
        // Local sign-out must succeed even when the server is offline or the token expired.
        // Don't mutate the client while outstanding artwork requests may still be using it.
        try SignInStore.removeAccount()
        _ = try? await session.client.send(Paths.reportSessionEnded) { $0.timeoutInterval = 5 }
    }
}

final class ServerRedirects: NSObject, URLSessionTaskDelegate {
    private let origin: URL

    init(origin: URL) { self.origin = origin }

    func permits(_ url: URL) -> Bool {
        func port(_ url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
        return url.user == nil && url.password == nil &&
            url.scheme?.lowercased() == origin.scheme?.lowercased() &&
            url.host?.lowercased() == origin.host?.lowercased() && port(url) == port(origin)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(request.url.map(permits) == true ? request : nil)
    }
}

private enum SignInStore {
    private static let lock = NSLock()

    static func deviceID() throws -> String {
        lock.lock()
        defer { lock.unlock() }
        if let id: String = try read("device") { return id }
        let id = UUID().uuidString
        try save(id, key: "device")
        return id
    }

    private static func query(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "SwiftfinVision") + ".login",
            kSecAttrAccount as String: key,
        ]
    }

    static func read<T: Decodable>(_ key: String) throws -> T? {
        var attributes = query(key)
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let value = try? JSONDecoder().decode(T.self, from: data)
        else { throw LibraryError.storage }
        return value
    }

    static func save<T: Encodable>(_ value: T, key: String) throws {
        guard let data = try? JSONEncoder().encode(value) else { throw LibraryError.storage }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let match = query(key)
        var status = SecItemUpdate(match as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(match.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw LibraryError.storage }
    }

    static func removeAccount() throws {
        let status = SecItemDelete(query("account") as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw LibraryError.storage }
    }
}
