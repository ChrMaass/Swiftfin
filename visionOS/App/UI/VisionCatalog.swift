//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//

import JellyfinAPI
import Observation
import SwiftUI

@MainActor
@Observable
final class VisionCatalog {
    let id = UUID()
    let session: VisionSession
    let artwork = VisionArtworkCache()
    private(set) var homeRevision = 0
    private(set) var favoritesRevision = 0
    var playback: VisionPlayback?
    private let onExpired: (UUID) async -> Void

    init(session: VisionSession, onExpired: @escaping (UUID) async -> Void) {
        self.session = session
        self.onExpired = onExpired
    }

    func handleExpired(_ error: Error) async -> Bool {
        guard let libraryError = error as? LibraryError, case .expired = libraryError else { return false }
        await expireSession()
        return true
    }

    func expireSession() async { await onExpired(id) }

    func play(_ media: VisionMedia, resume: Bool) {
        playback = VisionPlayback(media: media, resume: resume)
    }

    func refreshHome() { homeRevision += 1 }

    func refreshFavorites() { favoritesRevision += 1 }
}

struct VisionPlayback: Identifiable {
    let id = UUID()
    let media: VisionMedia
    let resume: Bool
}

enum VisionRoute: Hashable {
    case item(VisionMedia), info(VisionMedia), shelf(LibraryFeed)

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.item(a), .item(b)): return a.id == b.id
        case let (.info(a), .info(b)): return a.id == b.id
        case let (.shelf(a), .shelf(b)): return a == b
        default: return false
        }
    }

    func hash(into hasher: inout Hasher) {
        switch self {
        case .item(let media):
            hasher.combine(0)
            hasher.combine(media.id)
        case .shelf(let feed):
            hasher.combine(1)
            hasher.combine(feed)
        case .info(let media):
            hasher.combine(2)
            hasher.combine(media.id)
        }
    }
}

struct VisionTabs: View {
    let catalog: VisionCatalog
    let account: VisionAccount
    @Binding var showsAbout: Bool
    @State private var showsAccount = false
    @State private var pendingAccountAction: AccountAction?

    private enum AccountAction {
        case about, signOut
    }

    var body: some View {
        @Bindable var catalog = catalog
        TabView {
            Tab("Home", systemImage: "house") {
                VisionNavigation(catalog: catalog) {
                    VisionHome(catalog: catalog)
                        .toolbar {
                            ToolbarItem(placement: .primaryAction) {
                                Button("Account", systemImage: "person.crop.circle") {
                                    showsAccount = true
                                }
                                .disabled(account.isBusy)
                            }
                        }
                }
            }
            Tab("Libraries", systemImage: "books.vertical") {
                VisionNavigation(catalog: catalog) {
                    VisionBrowse(catalog: catalog, feed: .libraries, heading: Text("Libraries"), landscape: true)
                }
            }
            Tab("Favorites", systemImage: "heart") {
                VisionNavigation(catalog: catalog) {
                    VisionBrowse(catalog: catalog, feed: .favorites, heading: Text("Favorites"), revision: catalog.favoritesRevision)
                }
            }
            Tab("Search", systemImage: "magnifyingglass") {
                VisionNavigation(catalog: catalog) {
                    VisionSearch(catalog: catalog)
                }
            }
        }
        .fullScreenCover(item: $catalog.playback, onDismiss: {
            Task {
                await VisionPlaybackReportQueue.shared.flush()
                catalog.refreshHome()
            }
        }) { request in
            VisionPlayer(session: catalog.session, item: request.media.item, resume: request.resume) {
                Task { await catalog.expireSession() }
            }
        }
        .sheet(isPresented: $showsAccount, onDismiss: performPendingAccountAction) {
            AccountSheet(username: catalog.session.username, isBusy: account.isBusy) { action in
                pendingAccountAction = action
                showsAccount = false
            }
            .presentationSizing(.form)
        }
        .alert("Could Not Sign Out", isPresented: Binding(
            get: { account.errorMessage != nil },
            set: { if !$0 { account.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(account.errorMessage ?? "")
        }
    }

    private func performPendingAccountAction() {
        let action = pendingAccountAction
        pendingAccountAction = nil
        // About is presented by VisionRoot. A sign-out error may present an alert here.
        // Start either action only after the account sheet has finished dismissing.
        switch action {
        case .about:
            showsAbout = true
        case .signOut:
            Task { await account.signOut() }
        case nil:
            break
        }
    }

    private struct AccountSheet: View {
        @Environment(\.dismiss) private var dismiss
        @State private var confirmsSignOut = false
        let username: String
        let isBusy: Bool
        let select: (AccountAction) -> Void

        var body: some View {
            let title: LocalizedStringKey = confirmsSignOut ? "Sign out of Jellyfin?" : "Account"
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(title)
                            .font(.title2.bold())
                            .accessibilityAddTraits(.isHeader)
                        Text(verbatim: username)
                            .foregroundStyle(.secondary)

                        if !confirmsSignOut {
                            VStack(alignment: .leading, spacing: 12) {
                                Button("About", systemImage: "info.circle") { select(.about) }
                                Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                                    confirmsSignOut = true
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(isBusy)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(24)
                }

                Divider()

                HStack(spacing: 12) {
                    Spacer(minLength: 0)
                    if confirmsSignOut {
                        Button("Cancel", role: .cancel) { confirmsSignOut = false }
                        Button("Sign Out", role: .destructive) { select(.signOut) }
                            .buttonStyle(.borderedProminent)
                            .disabled(isBusy)
                    } else {
                        Button("Done") { dismiss() }
                    }
                }
                .buttonStyle(.bordered)
                .padding(24)
                .layoutPriority(1)
            }
        }
    }
}

private struct VisionNavigation<Root: View>: View {
    let catalog: VisionCatalog
    @ViewBuilder let root: () -> Root

    var body: some View {
        NavigationStack {
            root()
                .navigationDestination(for: VisionRoute.self) { route in
                    switch route {
                    case .item(let media):
                        if media.isContainer, media.item.collectionType == .movies {
                            VisionMovieLibrary(catalog: catalog, collection: media)
                        } else if media.isContainer {
                            VisionBrowse(
                                catalog: catalog,
                                feed: .children(media.id),
                                heading: Text(media.title),
                                landscape: media.item.type == .season,
                                collection: media
                            )
                        } else {
                            VisionDetails(catalog: catalog, initial: media)
                        }
                    case .info(let media):
                        VisionDetails(catalog: catalog, initial: media)
                    case .shelf(let feed):
                        switch feed {
                        case .resume:
                            VisionBrowse(
                                catalog: catalog, feed: feed, heading: Text("Continue Watching"),
                                landscape: true, revision: catalog.homeRevision
                            )
                        case .latest:
                            VisionBrowse(catalog: catalog, feed: feed, heading: Text("Recently Added"))
                        default:
                            VisionBrowse(catalog: catalog, feed: feed, heading: Text("Browse"))
                        }
                    }
                }
        }
    }
}

@MainActor
@Observable
private final class VisionPage {
    private(set) var items: [VisionMedia] = []
    private(set) var isLoading = false
    private(set) var failure = false
    private(set) var retryRestarts = false
    private(set) var more = true
    private var offset = 0
    private var loaded = false
    private var request = UUID()
    private let limit: Int

    init(limit: Int = 36) { self.limit = limit }

    func load(catalog: VisionCatalog, feed: LibraryFeed, restart: Bool = false) async {
        guard restart || (!isLoading && more) else { return }
        let token = UUID()
        request = token
        let start = restart ? 0 : offset
        let target = restart ? max(offset, limit) : start + limit
        isLoading = true
        failure = false
        defer { if token == request { isLoading = false } }
        do {
            var seen = Set(restart ? [] : items.map(\.id))
            var media: [VisionMedia] = []
            var next = start
            var hasMore = true
            // Revalidate all loaded pages on refresh without replacing the
            // visible grid or dropping the scroll anchor mid-request.
            repeat {
                let result = try await catalog.session.items(feed, start: next, limit: limit)
                try Task.checkCancellation()
                guard token == request else { return }
                let batch = result.compactMap(VisionMedia.init).filter { seen.insert($0.id).inserted }
                media.append(contentsOf: batch)
                next += result.count
                hasMore = result.count >= limit && !batch.isEmpty
            } while restart && hasMore && next < target
            if restart { items = media } else { items.append(contentsOf: media) }
            offset = next
            more = hasMore
            loaded = true
        } catch {
            guard !Task.isCancelled, !(await catalog.handleExpired(error)), token == request else { return }
            failure = true
            retryRestarts = restart
        }
    }

    var isInitial: Bool { !loaded && !failure }
}

private struct VisionSearch: View {
    let catalog: VisionCatalog
    @State private var query = ""

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        Group {
            if term.isEmpty {
                ContentUnavailableView(
                    "Find Something to Watch",
                    systemImage: "magnifyingglass",
                    description: Text("Search your Jellyfin libraries by title.")
                )
            } else {
                VisionBrowse(catalog: catalog, feed: .search(term), heading: Text("Search"), embedsNavigation: false)
                    .id(term)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Search")
        .searchable(text: $query, prompt: "Movies, shows, and more")
    }
}

private struct VisionBrowse: View {
    let catalog: VisionCatalog
    let feed: LibraryFeed
    let heading: Text
    var landscape = false
    var collection: VisionMedia?
    var revision = 0
    var embedsNavigation = true
    var clearMovieFilter: (() -> Void)?
    @State private var page = VisionPage()
    @State private var loadedRevision: Int?

    var body: some View {
        let content = ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let collection, collection.item.type == .series || collection.item.type == .season {
                    VisionCollectionBanner(catalog: catalog, media: collection)
                }
                if page.items.isEmpty {
                    VStack(spacing: 12) {
                        VisionFeedState(
                            isLoading: page.isInitial || page.isLoading,
                            failure: page.failure,
                            empty: emptyMessage,
                            retry: { Task { await reload() } }
                        )
                        if !page.isInitial, !page.isLoading, !page.failure, let clearMovieFilter {
                            Button("Show All Movies", action: clearMovieFilter)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 230)
                } else {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: landscape ? 226 : 144, maximum: landscape ? 350 : 221), spacing: 14, alignment: .top)],
                        alignment: .leading, spacing: 20
                    ) {
                        ForEach(page.items) { media in
                            VisionCard(catalog: catalog, media: media, wide: landscape)
                        }
                    }
                    VisionPageFooter(page: page, next: {
                        Task { await page.load(catalog: catalog, feed: feed) }
                    }, reload: { Task { await reload() } })
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: 1540)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .task(id: revision) {
            guard loadedRevision != revision || page.isInitial else { return }
            if case .search = feed, page.isInitial {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
            await reload()
            if !Task.isCancelled { loadedRevision = revision }
        }
        .refreshable { await reload() }
        .toolbar {
            ToolbarItem(placement: .secondaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await reload() } }
                    .disabled(page.isLoading)
            }
        }
        if embedsNavigation { content.navigationTitle(heading) } else { content }
    }

    private var emptyMessage: LocalizedStringKey {
        switch feed {
        case .search: return "No results found"
        case .favorites: return "No favorites yet"
        case .libraries: return "No libraries available"
        case .resume: return "Nothing to continue yet"
        case .movies(_, let options):
            switch options.filter {
            case .all: return "No titles here yet"
            case .watched: return "No watched movies"
            case .unwatched: return "No unwatched movies"
            }
        default: return "No titles here yet"
        }
    }

    private func reload() async { await page.load(catalog: catalog, feed: feed, restart: true) }
}

private struct VisionMovieLibrary: View {
    let catalog: VisionCatalog
    let collection: VisionMedia
    @State private var options = MovieOptions()
    @State private var presentedOptions: VisionMovieOptionsSheet.Kind?

    var body: some View {
        let feed = LibraryFeed.movies(collection.id, options)
        VStack(spacing: 0) {
            VisionMovieControls(options: options) { presentedOptions = $0 }
            VisionBrowse(
                catalog: catalog,
                feed: feed,
                heading: Text(collection.title),
                revision: catalog.homeRevision,
                embedsNavigation: false,
                clearMovieFilter: options.filter == .all ? nil : { options.filter = .all }
            )
            // Restart the grid on a new query without replacing the controls or sheet host.
            .id(feed)
        }
        .navigationTitle(collection.title)
        .sheet(item: $presentedOptions) { kind in
            VisionMovieOptionsSheet(kind: kind, options: options) { options = $0 }
                .presentationSizing(.form)
        }
    }
}

private struct VisionMovieControls: View {
    let options: MovieOptions
    let show: (VisionMovieOptionsSheet.Kind) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button {
                show(.filter)
            } label: {
                Label(
                    "Filter",
                    systemImage: options.filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill"
                )
            }
            .accessibilityValue(Text(options.filter.title))

            Button("Sort", systemImage: "arrow.up.arrow.down") { show(.sort) }
                .accessibilityValue(
                    Text("\(Text(options.sort.title)), \(Text(options.sort.directionLabel(descending: options.descending)))")
                )
        }
        .buttonStyle(.bordered)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .frame(maxWidth: 1540)
        .frame(maxWidth: .infinity)
    }
}

private struct VisionMovieOptionsSheet: View {
    enum Kind: Identifiable {
        case filter, sort

        var id: Self { self }
        var title: LocalizedStringKey { self == .filter ? "Filter" : "Sort" }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var draft: MovieOptions
    let kind: Kind
    let apply: (MovieOptions) -> Void

    init(kind: Kind, options: MovieOptions, apply: @escaping (MovieOptions) -> Void) {
        self.kind = kind
        self.apply = apply
        _draft = State(initialValue: options)
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(kind.title)
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
                .layoutPriority(1)

            VisionMovieOptionsList(kind: kind, draft: $draft)

            Divider()

            VisionMovieOptionsActions(cancel: { dismiss() }, apply: {
                apply(draft)
                dismiss()
            })
            .layoutPriority(1)
        }
    }
}

private struct VisionMovieOptionsList: View {
    let kind: VisionMovieOptionsSheet.Kind
    @Binding var draft: MovieOptions

    var body: some View {
        let defaults = MovieOptions()
        List {
            switch kind {
            case .filter:
                ForEach([MovieOptions.Filter.all, .watched, .unwatched], id: \.self) { filter in
                    VisionMovieOptionRow(title: filter.title, isSelected: draft.filter == filter) {
                        draft.filter = filter
                    }
                }
            case .sort:
                Section("Sort by") {
                    ForEach([MovieOptions.Sort.name, .added, .year, .rating, .runtime], id: \.self) { sort in
                        VisionMovieOptionRow(title: sort.title, isSelected: draft.sort == sort) {
                            draft.sortSelection = sort
                        }
                    }
                }
                Section("Sort order") {
                    ForEach([false, true], id: \.self) { descending in
                        VisionMovieOptionRow(
                            title: draft.sort.directionLabel(descending: descending),
                            isSelected: draft.descending == descending
                        ) {
                            draft.descending = descending
                        }
                    }
                }
                Section {
                    Button("Reset Sort", systemImage: "arrow.counterclockwise") {
                        draft.sort = defaults.sort
                        draft.descending = defaults.descending
                    }
                    .disabled(draft.sort == defaults.sort && draft.descending == defaults.descending)
                }
            }
        }
    }
}

private struct VisionMovieOptionRow: View {
    let title: LocalizedStringKey
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Text(title)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(VisionPalette.accent)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .hoverEffect()
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct VisionMovieOptionsActions: View {
    let cancel: () -> Void
    let apply: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Spacer(minLength: 0)
            Button("Cancel", role: .cancel, action: cancel)
                .buttonStyle(.bordered)
            Button("Apply", action: apply)
                .buttonStyle(.borderedProminent)
                .tint(VisionPalette.accent)
        }
        .padding(24)
    }
}

private extension MovieOptions {
    var sortSelection: Sort {
        get { sort }
        set {
            guard sort != newValue else { return }
            sort = newValue
            switch newValue {
            case .name, .runtime: descending = false
            case .added, .year, .rating: descending = true
            }
        }
    }
}

private extension MovieOptions.Filter {
    var title: LocalizedStringKey {
        switch self {
        case .all: "All Movies"
        case .watched: "Watched"
        case .unwatched: "Unwatched"
        }
    }
}

private extension MovieOptions.Sort {
    var title: LocalizedStringKey {
        switch self {
        case .name: "Name"
        case .added: "Date Added"
        case .year: "Release Year"
        case .rating: "Rating"
        case .runtime: "Runtime"
        }
    }

    func directionLabel(descending: Bool) -> LocalizedStringKey {
        switch self {
        case .name: descending ? "Z to A" : "A to Z"
        case .added, .year: descending ? "Newest First" : "Oldest First"
        case .rating: descending ? "Highest Rated First" : "Lowest Rated First"
        case .runtime: descending ? "Longest First" : "Shortest First"
        }
    }
}

private struct VisionPageFooter: View {
    let page: VisionPage
    let next: () -> Void
    let reload: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            if page.isLoading {
                ProgressView("Loading…")
            } else if page.failure {
                Text("Couldn’t load titles. Check your connection and try again.")
                    .font(.callout)
                Button("Try Again", action: page.retryRestarts ? reload : next)
            } else if page.more {
                Button("Load More", systemImage: "plus", action: next)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }
}

struct VisionFeedState: View {
    let isLoading: Bool
    let failure: Bool
    let empty: LocalizedStringKey
    let retry: () -> Void

    var body: some View {
        if isLoading {
            ProgressView("Loading…")
        } else if failure {
            VStack(spacing: 12) {
                Label("Couldn’t load titles", systemImage: "exclamationmark.circle")
                    .font(.headline)
                Text("Check your connection and try again.")
                    .foregroundStyle(.secondary)
                Button("Try Again", action: retry)
            }
            .multilineTextAlignment(.center)
        } else {
            Label(empty, systemImage: "rectangle.stack")
                .font(.headline)
                .foregroundStyle(.secondary)
        }
    }
}

private struct VisionCollectionBanner: View {
    let catalog: VisionCatalog
    let media: VisionMedia

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if media.item.type == .season, let context = media.context {
                Text(context)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(VisionPalette.accent)
            }
            Text(media.title)
                .font(.system(.largeTitle, design: .serif, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            NavigationLink(value: VisionRoute.info(media)) {
                Label("Details", systemImage: "info.circle")
            }
            .buttonStyle(.bordered)
        }
        .foregroundStyle(.white)
        .padding(24)
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .bottomLeading)
        .background {
            VisionArtwork(catalog: catalog, requests: media.wideArt, symbol: nil)
                .overlay {
                    LinearGradient(colors: [.black.opacity(0.82), .black.opacity(0.30)], startPoint: .bottomLeading, endPoint: .topTrailing)
                }
        }
        .clipShape(.rect(cornerRadius: 24))
    }
}

private struct VisionHome: View {
    let catalog: VisionCatalog
    @State private var resume = VisionPage(limit: 12)
    @State private var latest = VisionPage(limit: 12)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 23) {
                if let feature = resume.items.first ?? latest.items.first {
                    VisionFeature(catalog: catalog, media: feature, continuing: !resume.items.isEmpty)
                        .padding(.horizontal, 24)
                } else {
                    VisionHomeIntro(username: catalog.session.username)
                        .padding(.horizontal, 24)
                }
                VisionShelf(catalog: catalog, page: resume, feed: .resume, title: "Continue Watching", empty: "Nothing to continue yet", wide: true)
                VisionShelf(catalog: catalog, page: latest, feed: .latest, title: "Recently Added", empty: "No titles here yet", wide: false)
            }
            .padding(.vertical, 16)
            .frame(maxWidth: 1540)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Swiftfin by Maaß IT")
        .toolbar {
            ToolbarItem(placement: .secondaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await reload() } }
                    .disabled(resume.isLoading || latest.isLoading)
            }
        }
        .task(id: catalog.homeRevision) { await reload() }
        .refreshable { await reload() }
    }

    private func reload() async {
        async let pendingResume: Void = resume.load(catalog: catalog, feed: .resume, restart: true)
        async let pendingLatest: Void = latest.load(catalog: catalog, feed: .latest, restart: true)
        _ = await (pendingResume, pendingLatest)
    }
}

private struct VisionHomeIntro: View {
    let username: String

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Welcome, \(username)")
                .font(.system(.largeTitle, design: .serif, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text("Your Jellyfin library, ready when you are.")
                .foregroundStyle(.white.opacity(0.82))
        }
        .foregroundStyle(.white)
        .padding(28)
        .frame(maxWidth: .infinity, minHeight: 180, alignment: .bottomLeading)
        .background { VisionAtmosphere() }
        .clipShape(.rect(cornerRadius: 26))
    }
}

private struct VisionFeature: View {
    let catalog: VisionCatalog
    let media: VisionMedia
    let continuing: Bool

    var body: some View {
        let eyebrow: LocalizedStringKey = continuing ? "Up Next for You" : "From Your Library"
        VStack(alignment: .leading, spacing: 10) {
            Text(eyebrow)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(VisionPalette.accent)
            Text(media.title)
                .font(.system(.largeTitle, design: .serif, weight: .semibold))
                .lineLimit(3)
                .accessibilityAddTraits(.isHeader)
            if let context = media.context {
                Text(context)
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.78))
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    if continuing && media.canResume { resumeButton }
                    detailsLink
                }
                VStack(alignment: .leading, spacing: 8) {
                    if continuing && media.canResume { resumeButton }
                    detailsLink
                }
            }
            .padding(.top, 5)
        }
        .foregroundStyle(.white)
        .padding(28)
        .frame(maxWidth: .infinity, minHeight: 270, alignment: .bottomLeading)
        .background {
            VisionArtwork(catalog: catalog, requests: media.wideArt, symbol: nil)
                .overlay {
                    LinearGradient(
                        stops: [.init(color: .black.opacity(0.91), location: 0), .init(color: .black.opacity(0.65), location: 0.50),
                                .init(color: .black.opacity(0.16), location: 1)],
                        startPoint: .bottomLeading, endPoint: .topTrailing
                    )
                }
        }
        .clipShape(.rect(cornerRadius: 26))
        .overlay {
            RoundedRectangle(cornerRadius: 26)
                .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var resumeButton: some View {
        Button("Resume", systemImage: "play.fill") { catalog.play(media, resume: true) }
            .buttonStyle(.borderedProminent)
            .tint(VisionPalette.accent)
    }

    private var detailsLink: some View {
        NavigationLink(value: VisionRoute.item(media)) { Label("Details", systemImage: "info.circle") }
            .buttonStyle(.bordered)
    }
}

private struct VisionShelf: View {
    let catalog: VisionCatalog
    let page: VisionPage
    let feed: LibraryFeed
    let title: LocalizedStringKey
    let empty: LocalizedStringKey
    let wide: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if !page.items.isEmpty {
                    NavigationLink(value: VisionRoute.shelf(feed)) {
                        Label("See All", systemImage: "chevron.forward")
                    }
                    .accessibilityLabel(Text("See all in \(Text(title))"))
                }
            }
            .padding(.horizontal, 24)
            if !page.items.isEmpty {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 8) {
                        ForEach(page.items) { media in
                            VisionCard(catalog: catalog, media: media, wide: wide)
                                .frame(width: wide ? 232 : 156)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 8)
                }
            }
            if page.items.isEmpty || page.failure {
                VisionFeedState(isLoading: page.isInitial || page.isLoading, failure: page.failure, empty: empty) {
                    Task { await page.load(catalog: catalog, feed: feed, restart: true) }
                }
                .frame(maxWidth: .infinity, minHeight: 100)
                .padding(.horizontal, 24)
            }
        }
    }
}
