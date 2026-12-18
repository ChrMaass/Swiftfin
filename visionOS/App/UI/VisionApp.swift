//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//

import Observation
import SwiftUI

@main
struct SwiftfinVisionApp: App {
    @State private var account = VisionAccount()

    var body: some Scene {
        WindowGroup("Swiftfin by Maaß IT") {
            VisionRoot(account: account)
                .frame(minWidth: 520, minHeight: 420)
        }
        .defaultSize(width: 1080, height: 720)
        .windowResizability(.contentMinSize)
    }
}

@MainActor
@Observable
final class VisionAccount {
    private(set) var catalog: VisionCatalog?
    private(set) var isRestoring = true
    private(set) var isBusy = false
    var errorMessage: String?

    func restore() {
        guard isRestoring else { return }
        defer { isRestoring = false }
        do {
            if let session = try VisionLogin.restore() {
                setSession(session)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func signIn(server: String, username: String, password: String) async {
        guard !isBusy else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            let session = try await VisionLogin.signIn(server: server, username: username, password: password)
            setSession(session)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func signOut() async {
        guard let catalog, !isBusy else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await VisionLogin.signOut(catalog.session)
            self.catalog = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func setSession(_ session: VisionSession) {
        catalog = VisionCatalog(session: session) { [weak self] expiredID in
            await self?.expire(expiredID)
        }
    }

    private func expire(_ expiredID: UUID) async {
        guard let catalog, catalog.id == expiredID, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        // The token is no longer usable. Allow a new sign-in even if clearing
        // the saved account failed; a successful sign-in replaces it.
        try? await VisionLogin.signOut(catalog.session)
        self.catalog = nil
        errorMessage = LibraryError.expired.localizedDescription
    }
}

private struct VisionRoot: View {
    let account: VisionAccount
    @State private var showsAbout = false

    var body: some View {
        Group {
            if account.isRestoring {
                ProgressView("Restoring sign-in…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let catalog = account.catalog {
                VisionTabs(catalog: catalog, account: account, showsAbout: $showsAbout)
                    .id(catalog.id)
            } else {
                VisionSignIn(account: account, showsAbout: $showsAbout)
            }
        }
        .task { account.restore() }
        .sheet(isPresented: $showsAbout) { VisionAbout() }
    }
}

private struct VisionSignIn: View {
    let account: VisionAccount
    @Binding var showsAbout: Bool
    @State private var server = ""
    @State private var username = ""
    @State private var password = ""
    @FocusState private var focused: Field?

    private enum Field { case server, username, password }

    var body: some View {
        ScrollView {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 38) {
                    VisionIdentity()
                        .frame(minWidth: 300, maxWidth: .infinity, minHeight: 420)
                    form.frame(width: 350)
                }
                VStack(spacing: 26) {
                    VisionIdentity()
                        .frame(maxWidth: .infinity, minHeight: 195)
                    form.frame(maxWidth: 420)
                }
            }
            .padding(32)
            .frame(maxWidth: 1060)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connect to Jellyfin")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Text("Sign in to your server to browse and play your media.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                Text("Server address").font(.subheadline.weight(.semibold))
                TextField("Server address", text: $server, prompt: Text(verbatim: "https://jellyfin.example.com"))
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focused, equals: .server)
                    .submitLabel(.next)
                    .onSubmit { focused = .username }
                Text("Use HTTPS for remote servers. HTTP is only supported for loopback and private local IP addresses.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("Username", text: $username)
                .textContentType(.username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused, equals: .username)
                .submitLabel(.next)
                .onSubmit { focused = .password }
            SecureField("Password", text: $password)
                .textContentType(.password)
                .focused($focused, equals: .password)
                .submitLabel(.go)
                .onSubmit(connect)

            if let message = account.errorMessage {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    signInButton
                    Button("About") { showsAbout = true }
                }
                VStack(alignment: .leading, spacing: 10) {
                    signInButton
                    Button("About") { showsAbout = true }
                }
            }
        }
    }

    private var canSignIn: Bool {
        !account.isBusy && !server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var signInButton: some View {
        Button(action: connect) {
            if account.isBusy {
                ProgressView("Signing in…")
            } else {
                Label("Sign In", systemImage: "arrow.right")
            }
        }
        .buttonStyle(.borderedProminent)
        .tint(VisionPalette.accent)
        .disabled(!canSignIn)
    }

    private func connect() {
        guard canSignIn else { return }
        focused = nil
        let submittedPassword = password
        Task {
            await account.signIn(server: server, username: username, password: submittedPassword)
            if account.catalog != nil { password = "" }
        }
    }
}

private struct VisionIdentity: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: "play.rectangle.fill")
                .font(.system(.title, design: .rounded))
                .foregroundStyle(VisionPalette.accent)
                .accessibilityHidden(true)
            Text("Swiftfin by Maaß IT")
                .font(.system(.largeTitle, design: .serif, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text("Unofficial Jellyfin client")
                .font(.headline)
                .foregroundStyle(.white.opacity(0.82))
        }
        .padding(24)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .background { VisionAtmosphere() }
        .clipShape(.rect(cornerRadius: 28))
        .overlay {
            RoundedRectangle(cornerRadius: 28)
                .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}

private struct VisionAbout: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VisionIdentity()
                        .frame(minHeight: 190)
                    Text("Swiftfin by Maaß IT is an independent fork of Swiftfin adapted for Apple Vision Pro. It is not affiliated with the Jellyfin project.")
                    Text("This app connects to a Jellyfin server you provide. It does not include movies or TV shows.")
                        .foregroundStyle(.secondary)
                    Link(
                        destination: URL(string: "https://github.com/ChrMaass/Swiftfin/tree/feature/visionos")!
                    ) {
                        Label("Source code on GitHub", systemImage: "arrow.up.right.square")
                    }
                    Link(destination: URL(string: "https://www.mozilla.org/MPL/2.0/")!) {
                        Label("Mozilla Public License 2.0", systemImage: "doc.text")
                    }
                }
                .padding(28)
                .frame(maxWidth: 580)
            }
            .navigationTitle("About")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
