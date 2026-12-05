import SwiftUI
import Foundation
import UIKit

private let orbitAccent = Color(red: 0.39, green: 0.48, blue: 0.94)

struct Release: Codable, Hashable {
    let version: String?
    let date: String?
    let downloadURL: String?
    let minOSVersion: String?
    let localizedDescription: String?
    var size: Int? = nil
}

struct CatalogApp: Codable, Hashable {
    let name: String
    let bundleIdentifier: String?
    let developerName: String?
    let subtitle: String?
    let localizedDescription: String?
    let iconURL: String?
    let version: String?
    let versionDate: String?
    let downloadURL: String?
    let versions: [Release]?
    let category: String?
    let patreon: PatreonRequirement?
    var size: Int? = nil
    var screenshotURLs: [String]? = nil
    var versionDescription: String? = nil
    var downloadSize: Int? { release?.size ?? size }
    var release: Release? {
        let releases = versions ?? []
        return releases.first { release in
            guard let minimum = release.minOSVersion else { return true }
            return UIDevice.current.systemVersion.compare(minimum, options: .numeric) != .orderedAscending
        }
    }
    var displayVersion: String { release?.version ?? (versions == nil ? version : nil) ?? "Unknown" }
    var date: String { release?.date ?? versionDate ?? "" }
    var ipaURL: URL? {
        guard patreon == nil, let raw = release?.downloadURL ?? (versions == nil ? downloadURL : nil),
              let url = URL(string: raw), url.scheme?.lowercased() == "https", url.host != nil else { return nil }
        return url
    }
}

struct PatreonRequirement: Codable, Hashable {
    // Preserve the presence of a gated listing even if its fields vary.
    let pledge: Double?
    let currency: String?
    init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        pledge = try? container?.decodeIfPresent(Double.self, forKey: .pledge)
        currency = try? container?.decodeIfPresent(String.self, forKey: .currency)
    }
    enum CodingKeys: String, CodingKey { case pledge, currency }
}

struct LossyApp: Decodable {
    let value: CatalogApp?
    init(from decoder: Decoder) throws { value = try? CatalogApp(from: decoder) }
}

struct Feed: Decodable {
    let name: String
    let apps: [LossyApp]
    let iconURL: String?
}

struct Source: Identifiable, Codable, Hashable {
    let url: URL
    var name: String
    var apps: [CatalogApp] = []
    var id: String { url.absoluteString }
    var refreshed: Date?
    var iconURL: String? = nil
}

struct Listing: Identifiable, Hashable {
    let app: CatalogApp
    let sourceName: String
    let sourceURL: URL
    var id: String { sourceURL.absoluteString + "|" + (app.bundleIdentifier ?? app.name) }
    var groupKey: String { app.bundleIdentifier ?? id }
}

enum CatalogError: LocalizedError {
    case invalidURL, invalidResponse, tooLarge
    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Enter a valid HTTPS source URL."
        case .invalidResponse: return "The server did not return a valid source."
        case .tooLarge: return "This source exceeds Orbit's 20 MB limit."
        }
    }
}

@MainActor
final class CatalogStore: ObservableObject {
    @Published private(set) var sources: [Source] = []
    @Published private(set) var communitySources: [Source] = []
    @Published private(set) var directoryEntries: [DirectoryEntry] = DirectoryEntry.starter
    @Published private(set) var spotlightApps: [SpotlightApp] = []
    @Published private(set) var hiddenCommunity: Set<String> = []
    @Published private(set) var refreshingDirectory = false
    @Published private(set) var directoryNotice = ""
    @Published private(set) var failedFeeds: Set<String> = []
    @Published private(set) var saved: Set<String> = []
    @Published private(set) var busy: Set<String> = []
    @Published var error: String?
    private let defaults = UserDefaults.standard
    private let session: URLSession
    private let starterURL = URL(string: "https://community-apps.sidestore.io/sidecommunity.json")!
    private var started = false

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        session = URLSession(configuration: config)
        if let data = defaults.data(forKey: "orbit.sources.v1"),
           let decoded = try? JSONDecoder().decode([Source].self, from: data) {
            sources = decoded
        } else {
            sources = [Source(url: starterURL, name: "SideStore Community")]
        }
        saved = Set(defaults.stringArray(forKey: "orbit.saved.v1") ?? [])
        hiddenCommunity = Set(defaults.stringArray(forKey: "orbit.hiddenCommunity.v1") ?? [])
        if let data = defaults.data(forKey: "orbit.communityFeeds.v1"), let decoded = try? JSONDecoder().decode([Source].self, from: data) { communitySources = decoded }
        if let data = defaults.data(forKey: "orbit.directory.v1"), let decoded = try? JSONDecoder().decode(SourceDirectory.self, from: data), decoded.schemaVersion == 1 { directoryEntries = decoded.sources; spotlightApps = decoded.spotlight ?? [] }
    }

    var listings: [Listing] {
        var seen = Set<String>()
        return allSources.flatMap { source in
            source.apps.map { Listing(app: $0, sourceName: source.name, sourceURL: source.url) }
        }.filter { seen.insert($0.id).inserted }.sorted { $0.app.name.localizedCaseInsensitiveCompare($1.app.name) == .orderedAscending }
    }

    var allSources: [Source] {
        let local = Set(sources.map(\.id))
        return sources + communitySources.filter { !local.contains($0.id) && !hiddenCommunity.contains($0.id) }
    }

    var uniqueListings: [Listing] {
        var seen = Set<String>()
        return listings.filter { seen.insert($0.groupKey).inserted }
    }

    var favourites: [Listing] { listings.filter { saved.contains($0.id) } }

    func toggle(_ listing: Listing) {
        if saved.contains(listing.id) { saved.remove(listing.id) } else { saved.insert(listing.id) }
        defaults.set(Array(saved), forKey: "orbit.saved.v1")
    }

    func start() async {
        guard !started else { return }
        started = true
        async let personal: Void = refreshAll()
        await refreshDirectory()
        await personal
    }

    func add(_ input: String) async -> Bool {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var url = URL(string: raw)
        if let value = url, ["altstore", "altstore-classic", "sidestore"].contains(value.scheme?.lowercased() ?? ""),
           let nested = URLComponents(url: value, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value {
            url = URL(string: nested)
        }
        guard let url, url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil else {
            error = CatalogError.invalidURL.localizedDescription
            return false
        }
        if sources.contains(where: { $0.url == url }) { error = "This source is already added."; return false }
        do {
            let newSource = try await load(url)
            if !sources.contains(where: { $0.url == url }) { sources.append(newSource); hiddenCommunity.remove(url.absoluteString); saveHidden(); persist() }
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    func refresh(_ source: Source) async {
        guard !busy.contains(source.id) else { return }
        busy.insert(source.id)
        defer { busy.remove(source.id) }
        do {
            let updated = try await load(source.url)
            if let index = sources.firstIndex(where: { $0.id == source.id }) {
                sources[index] = updated; persist()
            }
        } catch { self.error = "\(source.name): \(error.localizedDescription)" }
    }

    func refreshAll() async {
        for source in sources { await refresh(source) }
    }

    func remove(_ source: Source) {
        sources.removeAll { $0.id == source.id }
        if directoryEntries.contains(where: { $0.url == source.id }) { hiddenCommunity.insert(source.id); saveHidden() }
        persist()
    }

    private func saveHidden() { defaults.set(Array(hiddenCommunity), forKey: "orbit.hiddenCommunity.v1") }

    func setCommunityVisible(_ entry: DirectoryEntry, visible: Bool) {
        if visible { hiddenCommunity.remove(entry.url) }
        else { hiddenCommunity.insert(entry.url); sources.removeAll { $0.id == entry.url }; persist() }
        saveHidden()
        if visible { Task { await refreshDirectory() } }
    }

    func refreshEverything() async {
        async let personal: Void = refreshAll()
        await refreshDirectory()
        await personal
    }

    func refreshDirectory() async {
        guard !refreshingDirectory else { return }
        refreshingDirectory = true
        defer { refreshingDirectory = false }
        do {
            let url = URL(string: "https://raw.githubusercontent.com/TheRingCorrupts/Orbit-/main/directory.json")!
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), http.url?.scheme == "https", data.count < 2 * 1024 * 1024 else { throw CatalogError.invalidResponse }
            let directory = try JSONDecoder().decode(SourceDirectory.self, from: data)
            guard directory.schemaVersion == 1 else { throw CatalogError.invalidResponse }
            var seen = Set<String>()
            directoryEntries = directory.sources.filter { entry in
                guard let url = URL(string: entry.url), url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else { return false }
                return seen.insert(entry.url).inserted
            }
            spotlightApps = (directory.spotlight ?? []).filter { URL(string: $0.url)?.scheme == "https" }
            let clean = SourceDirectory(schemaVersion: 1, sources: directoryEntries, spotlight: spotlightApps)
            if let data = try? JSONEncoder().encode(clean) { defaults.set(data, forKey: "orbit.directory.v1") }
            let allowed = Set(directoryEntries.map(\.url))
            communitySources.removeAll { !allowed.contains($0.id) }
            directoryNotice = ""
        } catch { directoryNotice = "Using cached or bundled directory." }
        // Fetch independently: one broken source must not prevent the others from loading.
        let subscribed = Set(sources.map(\.id))
        let targets = directoryEntries.filter { !hiddenCommunity.contains($0.url) && !subscribed.contains($0.url) }
        var failures = Set<String>()
        for start in stride(from: 0, to: targets.count, by: 4) {
            let batch = Array(targets[start..<min(start + 4, targets.count)])
            await withTaskGroup(of: (String, Source?).self) { group in
                for entry in batch {
                    group.addTask { [self] in
                        guard let url = URL(string: entry.url) else { return (entry.url, nil) }
                        return (entry.url, try? await self.load(url))
                    }
                }
                for await (id, result) in group {
                    if let result {
                        communitySources.removeAll { $0.id == id }
                        communitySources.append(result)
                    } else { failures.insert(id) }
                }
            }
        }
        if let data = try? JSONEncoder().encode(communitySources) { defaults.set(data, forKey: "orbit.communityFeeds.v1") }
        failedFeeds = failures
        if !failures.isEmpty { directoryNotice = "\(failures.count) sources unavailable" }
    }

    func preview(_ raw: String) async -> Source? {
        guard let url = URL(string: raw), url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else { return nil }
        do { return try await load(url) } catch { self.error = error.localizedDescription; return nil }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(sources) { defaults.set(data, forKey: "orbit.sources.v1") }
    }

    private func load(_ url: URL) async throws -> Source {
        var request = URLRequest(url: url)
        request.setValue("application/json, */*;q=0.8", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.url?.scheme?.lowercased() == "https" else { throw CatalogError.invalidResponse }
        guard data.count <= 20 * 1024 * 1024 else { throw CatalogError.tooLarge }
        let feed = try JSONDecoder().decode(Feed.self, from: data)
        let valid = feed.apps.compactMap(\.value)
        if valid.isEmpty && !feed.apps.isEmpty { throw CatalogError.invalidResponse }
        return Source(url: url, name: feed.name, apps: valid, refreshed: Date(), iconURL: feed.iconURL)
    }
}

@main
struct OrbitApp: App {
    @StateObject private var catalog = CatalogStore()
    @AppStorage("orbit.appearance") private var appearance = "System"
    var body: some Scene {
        WindowGroup {
            RootView().environmentObject(catalog).tint(orbitAccent).preferredColorScheme(appearance == "Dark" ? .dark : appearance == "Light" ? .light : nil)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var catalog: CatalogStore
    var body: some View {
        TabView {
            NavigationStack { DiscoverView() }
                .tabItem { Label("Discover", systemImage: "safari") }
            NavigationStack { CommunityDirectoryView() }
                .tabItem { Label("Community", systemImage: "person.2.fill") }
            NavigationStack { SavedView() }
                .tabItem { Label("Saved", systemImage: "bookmark") }
            NavigationStack { SettingsView() }
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .task { await catalog.start() }
        .alert("Orbit", isPresented: Binding(get: { catalog.error != nil }, set: { if !$0 { catalog.error = nil } })) {
            Button("OK", role: .cancel) { catalog.error = nil }
        } message: { Text(catalog.error ?? "") }
    }
}

struct AppIcon: View {
    let app: CatalogApp
    var size: CGFloat = 46
    var body: some View {
        AsyncImage(url: app.iconURL.flatMap { raw in
            guard let url = URL(string: raw), url.scheme == "https" else { return nil as URL? }
            return url
        }) { phase in
            if let image = phase.image { image.resizable().scaledToFill() }
            else {
                RoundedRectangle(cornerRadius: size * 0.23)
                    .fill(orbitAccent.opacity(0.15))
                    .overlay { Image(systemName: "app.dashed").font(.system(size: size * 0.4)).foregroundStyle(orbitAccent) }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.23))
        .accessibilityHidden(true)
    }
}

enum OrbitInstaller: String, CaseIterable, Identifiable {
    case sideStore = "SideStore"
    case altStore = "AltStore Classic"
    case liveContainer = "LiveContainer"
    case feather = "Feather"
    case file = "Save IPA"
    var id: String { rawValue }
    var usesHandoff: Bool { self == .sideStore || self == .altStore }
}

struct AppRow: View {
    let listing: Listing
    var body: some View {
        HStack(spacing: 10) {
            NavigationLink {
                AppDetail(listing: listing)
            } label: {
                HStack(spacing: 10) {
                    AppIcon(app: listing.app)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(listing.app.name).font(.headline).lineLimit(1)
                        Text(listing.app.developerName ?? listing.sourceName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            if listing.app.ipaURL != nil {
                InstallControl(listing: listing, compact: true)
            } else {
                Text(listing.app.displayVersion).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

struct DiscoverView: View {
    @EnvironmentObject private var catalog: CatalogStore
    @State private var search = ""
    @State private var recent = true
    @State private var showDuplicates = false
    @State private var category = "All"
    @State private var onlyInstallable = true
    private func appCategory(_ listing: Listing) -> String {
        if let category = listing.app.category, !category.isEmpty { return category.capitalized }
        return catalog.directoryEntries.first(where: { $0.url == listing.sourceURL.absoluteString })?.category ?? "Other"
    }
    private var categories: [String] {
        ["All"] + Array(Set(catalog.uniqueListings.map { appCategory($0) })).filter { $0 != "All" }.sorted()
    }
    private var filtered: [Listing] {
        let base = showDuplicates ? catalog.listings : catalog.uniqueListings
        let result = base.filter { listing in
            (category == "All" || appCategory(listing) == category) &&
            (!onlyInstallable || listing.app.ipaURL != nil) &&
            (search.isEmpty || [listing.app.name, listing.app.developerName ?? "", listing.app.subtitle ?? "", appCategory(listing), listing.sourceName].contains { $0.localizedCaseInsensitiveContains(search) })
        }
        return recent ? result.sorted { $0.app.date == $1.app.date ? $0.app.name.localizedCaseInsensitiveCompare($1.app.name) == .orderedAscending : $0.app.date > $1.app.date } : result
    }
    var body: some View {
        List {
            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(categories, id: \.self) { name in
                            Button { category = name } label: {
                                Text(name).font(.subheadline.weight(.medium))
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                    .background(category == name ? orbitAccent.opacity(0.23) : Color.secondary.opacity(0.10), in: Capsule())
                            }.buttonStyle(.plain)
                        }
                    }
                }.listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16)).listRowBackground(Color.clear)
                HStack {
                    Text("\(filtered.count) apps").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if catalog.refreshingDirectory { ProgressView().controlSize(.small) }
                }.listRowBackground(Color.clear)
            }
            Section(recent ? "Recently updated" : "Apps") {
                if filtered.isEmpty {
                    if catalog.refreshingDirectory { ProgressView("Loading…") }
                    else { Text("No apps found").foregroundStyle(.secondary) }
                }
                ForEach(filtered) { AppRow(listing: $0) }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Discover")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search apps")
        .refreshable { await catalog.refreshEverything() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Toggle("Recently updated", isOn: $recent)
                    Toggle("Show duplicates", isOn: $showDuplicates)
                    Toggle("Downloads only", isOn: $onlyInstallable)
                } label: { Label("Filter", systemImage: "line.3.horizontal.decrease.circle") }
            }
        }
    }
}

struct DirectoryEntry: Codable, Identifiable, Hashable {
    let name: String
    let url: String
    let category: String
    let summary: String
    let website: String
    let origin: String
    var developer: String? = nil
    var maintainer: String? = nil
    var id: String { url }
    static let starter: [DirectoryEntry] = [
        DirectoryEntry(name: "iSH", url: "https://ish.app/altstore.json", category: "Developer tools", summary: "Linux shell environment for iOS.", website: "https://ish.app/", origin: "Developer"),
        DirectoryEntry(name: "UTM", url: "https://alt.getutm.app/", category: "Utilities", summary: "Run virtual machines and classic operating systems.", website: "https://getutm.app/", origin: "Developer"),
        DirectoryEntry(name: "Provenance", url: "https://provenance-emu.com/apps.json", category: "Emulation", summary: "Multi-system retro game emulators.", website: "https://provenance-emu.com/apps/", origin: "Developer"),
        DirectoryEntry(name: "Flycast", url: "https://flyinghead.github.io/flycast-builds/altstore.json", category: "Emulation", summary: "Dreamcast and arcade emulator.", website: "https://github.com/flyinghead/flycast", origin: "Developer"),
        DirectoryEntry(name: "DolphiniOS", url: "https://altstore.oatmealdome.me/", category: "Emulation", summary: "GameCube and Wii emulator; may require JIT.", website: "https://dolphinios.oatmealdome.me/", origin: "Developer"),
        DirectoryEntry(name: "Yattee", url: "https://dl.yattee.stream/altstore.json", category: "Entertainment", summary: "Open-source video player for compatible content sources.", website: "https://docs.yattee.stream/docs/app/altstore", origin: "Developer")
    ]
}

struct SpotlightApp: Codable, Identifiable {
    let name: String
    let developer: String
    let category: String
    let summary: String
    let url: String
    let channel: String
    let symbol: String
    var iconURL: String? = nil
    var appStoreID: Int? = nil
    var id: String { url }
}
struct SourceDirectory: Codable {
    let schemaVersion: Int
    let sources: [DirectoryEntry]
    var spotlight: [SpotlightApp]? = nil
}

struct FeedIcon: View {
    let source: Source?
    var body: some View {
        if let source, let raw = source.iconURL, let url = URL(string: raw), url.scheme == "https" {
            AsyncImage(url: url) { phase in
                if let image = phase.image { image.resizable().scaledToFill() }
                else { Image(systemName: "square.stack").foregroundStyle(orbitAccent) }
            }.frame(width: 38, height: 38).clipShape(RoundedRectangle(cornerRadius: 9))
        } else if let app = source?.apps.first {
            AppIcon(app: app, size: 38)
        } else {
            Image(systemName: "square.stack").foregroundStyle(orbitAccent).frame(width: 38, height: 38)
        }
    }
}

struct SourceInfoView: View {
    @EnvironmentObject private var catalog: CatalogStore
    let url: URL
    let name: String
    let entry: DirectoryEntry?
    private var source: Source? { catalog.allSources.first { $0.url == url } }
    var body: some View {
        List {
            Section {
                if let entry { Text(entry.summary); LabeledContent("Developer", value: entry.developer ?? entry.name) }
                Text(url.absoluteString).font(.caption).textSelection(.enabled)
                ShareLink(item: url) { Label("Share source", systemImage: "square.and.arrow.up") }
                if let entry, let website = URL(string: entry.website), website.scheme == "https" { Link("Website", destination: website) }
            }
            Section("Apps") {
                ForEach(catalog.listings.filter { $0.sourceURL == url }) { AppRow(listing: $0) }
                if source == nil { Text("Source unavailable or disabled").foregroundStyle(.secondary) }
            }
        }.navigationTitle(name).navigationBarTitleDisplayMode(.inline)
    }
}

struct CommunityDirectoryView: View {
    @EnvironmentObject private var catalog: CatalogStore
    @State private var query = ""
    @State private var adding = false
    @State private var removing: Source?
    private var custom: [Source] {
        let directory = Set(catalog.directoryEntries.map(\.url))
        return catalog.sources.filter { !directory.contains($0.id) && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
    }
    private var entries: [DirectoryEntry] {
        catalog.directoryEntries.filter { query.isEmpty || [$0.name, $0.developer ?? "", $0.category].contains { $0.localizedCaseInsensitiveContains(query) } }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
    var body: some View {
        List {
            Section("My sources") {
                ForEach(custom) { source in
                    HStack(spacing: 10) {
                        NavigationLink { SourceInfoView(url: source.url, name: source.name, entry: nil) } label: {
                            HStack {
                                FeedIcon(source: source)
                                VStack(alignment: .leading) {
                                    Text(source.name).font(.headline)
                                    Text("\(source.apps.count) apps").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Button("Remove", role: .destructive) { removing = source }.font(.caption.weight(.medium)).buttonStyle(.borderless)
                    }
                }
                if custom.isEmpty && query.isEmpty { Text("No custom sources").font(.subheadline).foregroundStyle(.secondary) }
            }
            Section("Community sources") {
                ForEach(entries) { entry in
                    if let url = URL(string: entry.url) {
                        let source = catalog.allSources.first { $0.id == entry.url }
                        let enabled = !catalog.hiddenCommunity.contains(entry.url)
                        HStack(spacing: 10) {
                            NavigationLink { SourceInfoView(url: url, name: entry.name, entry: entry) } label: {
                                HStack {
                                    FeedIcon(source: source)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(entry.name).font(.headline)
                                        Text(entry.developer ?? entry.category).font(.caption).foregroundStyle(.secondary)
                                        if enabled {
                                            Text(catalog.failedFeeds.contains(entry.url) ? (source == nil ? "Unavailable" : "Cached") : (source.map { "\($0.apps.count) apps" } ?? "Loading…")).font(.caption2).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                            Button(enabled ? "Remove" : "Add") { catalog.setCommunityVisible(entry, visible: !enabled) }
                                .buttonStyle(.borderless).font(.caption.weight(.medium)).foregroundStyle(enabled ? Color.secondary : orbitAccent)
                        }
                    }
                }
            }
            Section {
                Link("Submit source", destination: URL(string: "https://github.com/TheRingCorrupts/Orbit-/issues/new?template=source-submission.yml")!)
                if !catalog.directoryNotice.isEmpty { Text(catalog.directoryNotice).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Community")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Search sources")
        .refreshable { await catalog.refreshEverything() }
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Add source", systemImage: "plus") { adding = true } } }
        .sheet(isPresented: $adding) { AddSourceView() }
        .confirmationDialog("Remove source?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { source in
            Button("Remove", role: .destructive) { catalog.remove(source) }
        } message: { source in Text(source.name) }
    }
}

struct AddSourceView: View {
    @EnvironmentObject private var catalog: CatalogStore
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var loading = false
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Source URL", text: $input)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                } footer: {
                    Text("Only add sources you trust.")
                }
                if loading { ProgressView("Loading source…") }
                if let error = catalog.error { Text(error).font(.footnote).foregroundStyle(.red) }
            }
            .navigationTitle("Add source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        loading = true
                        Task {
                            let success = await catalog.add(input)
                            loading = false
                            if success { dismiss() }
                        }
                    }.disabled(loading || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

struct SavedView: View {
    @EnvironmentObject private var catalog: CatalogStore
    var body: some View {
        List {
            if catalog.favourites.isEmpty {
                ContentUnavailableView("No saved apps", systemImage: "bookmark", description: Text("Save an app from its details to find it here."))
            }
            ForEach(catalog.favourites) { AppRow(listing: $0) }
        }.navigationTitle("Saved")
    }
}

struct IPAExport: Identifiable {
    let url: URL
    var id: URL { url }
}
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
struct InstallControl: View {
    @EnvironmentObject private var catalog: CatalogStore
    @Environment(\.openURL) private var openURL
    @AppStorage("orbit.installer") private var installerRaw = OrbitInstaller.sideStore.rawValue
    @State private var working = false
    @State private var export: IPAExport?
    @State private var confirm = false
    let listing: Listing
    var compact = false
    var installer: OrbitInstaller { OrbitInstaller(rawValue: installerRaw) ?? .sideStore }
    var body: some View {
        Button {
            confirm = true
        } label: {
            if working { ProgressView().controlSize(.small) }
            else {
                Text(compact ? "Get" : (installer.usesHandoff ? "Install" : "Download")).font(.subheadline.weight(.semibold))
                    .frame(maxWidth: compact ? nil : .infinity).padding(.horizontal, compact ? 3 : 0)
            }
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .controlSize(compact ? .small : .large)
        .disabled(working || listing.app.ipaURL == nil)
        .confirmationDialog("Install from \(listing.sourceName)?", isPresented: $confirm, titleVisibility: .visible) {
            Button(installer.usesHandoff ? "Open " + installer.rawValue : "Download IPA") { run() }
        } message: { Text("Only install apps you trust.") }
        .sheet(item: $export, onDismiss: { export = nil }) { item in ShareSheet(url: item.url) }
    }
    private func run() {
        switch installer {
        case .sideStore: handoff("sidestore")
        case .altStore: handoff("altstore-classic")
        case .liveContainer, .feather, .file: Task { await download() }
        }
    }
    private func handoff(_ scheme: String) {
        guard let ipa = listing.app.ipaURL else { return }
        var c = URLComponents()
        c.scheme = scheme
        c.host = "install"
        c.queryItems = [URLQueryItem(name: "url", value: ipa.absoluteString)]
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = c.url else { return }
        openURL(url) { accepted in
            if !accepted && scheme == "altstore-classic" { handoff("altstore") }
            else if !accepted { catalog.error = "Installer unavailable. Select Save IPA in Settings." }
        }
    }
    private func download() async {
        guard let url = listing.app.ipaURL, !working else { return }
        working = true
        defer { working = false }
        do {
            let (temporary, response) = try await URLSession.shared.download(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), http.url?.scheme == "https" else { throw CatalogError.invalidResponse }
            let handle = try FileHandle(forReadingFrom: temporary)
            let prefix = try handle.read(upToCount: 4)
            try handle.close()
            guard prefix == Data([0x50, 0x4b, 0x03, 0x04]) else { throw CatalogError.invalidResponse }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Orbit-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let safe = listing.app.name.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: "-")
            let destination = folder.appendingPathComponent((safe.isEmpty ? "App" : String(safe.prefix(80))) + ".ipa")
            try FileManager.default.moveItem(at: temporary, to: destination)
            export = IPAExport(url: destination)
        } catch { catalog.error = "Download failed: " + error.localizedDescription }
    }
}

struct AppDetail: View {
    @EnvironmentObject private var catalog: CatalogStore
    let listing: Listing
    var app: CatalogApp { listing.app }
    private var screenshots: [URL] {
        (app.screenshotURLs ?? []).compactMap { URL(string: $0) }.filter { $0.scheme == "https" }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    AppIcon(app: app, size: 78)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(app.name).font(.title2.bold())
                        Text(app.developerName ?? listing.sourceName).foregroundStyle(.secondary)
                        Text(app.displayVersion).font(.caption).foregroundStyle(.secondary)
                        if let size = app.downloadSize, size > 0 { Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength: 0)
                }
                if app.ipaURL != nil { InstallControl(listing: listing) }
                else { Text("Download unavailable").font(.subheadline).foregroundStyle(.secondary) }
                if !screenshots.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(screenshots, id: \.self) { url in
                                AsyncImage(url: url) { phase in
                                    if let image = phase.image { image.resizable().scaledToFit() }
                                    else if phase.error == nil { ProgressView().frame(width: 120) }
                                }.frame(height: 230).clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                        }
                    }
                }
                if let description = app.localizedDescription ?? app.subtitle, !description.isEmpty {
                    Divider()
                    Text("About").font(.headline)
                    Text(description).font(.subheadline)
                }
                if let notes = app.release?.localizedDescription ?? app.versionDescription, !notes.isEmpty {
                    Divider()
                    Text("What's new").font(.headline)
                    Text(notes).font(.subheadline)
                }
                if let versions = app.versions, !versions.isEmpty {
                    Divider()
                    DisclosureGroup("Version history") {
                        ForEach(Array(versions.enumerated()), id: \.offset) { _, version in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(version.version ?? "Unknown").font(.subheadline.bold())
                                if let date = version.date { Text(date).font(.caption).foregroundStyle(.secondary) }
                                if let notes = version.localizedDescription { Text(notes).font(.subheadline) }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                        }
                    }.font(.headline)
                }
            }.padding()
        }
        .navigationTitle(app.name).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(catalog.saved.contains(listing.id) ? "Remove from Saved" : "Save", systemImage: "bookmark") { catalog.toggle(listing) }
                    if let url = app.ipaURL {
                        Button("Copy download link", systemImage: "doc.on.doc") { UIPasteboard.general.url = url }
                        ShareLink(item: url) { Label("Share download link", systemImage: "square.and.arrow.up") }
                    }
                    Button("Copy source URL", systemImage: "link") { UIPasteboard.general.url = listing.sourceURL }
                    NavigationLink { SourceInfoView(url: listing.sourceURL, name: listing.sourceName, entry: catalog.directoryEntries.first { $0.url == listing.sourceURL.absoluteString }) } label: { Label("Source", systemImage: "square.stack") }
                } label: { Label("More", systemImage: "ellipsis.circle") }
            }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var catalog: CatalogStore
    @AppStorage("orbit.installer") private var installer = OrbitInstaller.sideStore.rawValue
    @AppStorage("orbit.appearance") private var appearance = "System"
    var body: some View {
        List {
            Section("Downloads") {
                Picker("Installer", selection: $installer) {
                    ForEach(OrbitInstaller.allCases) { item in Text(item.rawValue).tag(item.rawValue) }
                }
                if installer == OrbitInstaller.liveContainer.rawValue || installer == OrbitInstaller.feather.rawValue {
                    Text("Downloads open the iOS share sheet. Choose your installer.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Appearance") {
                Picker("Theme", selection: $appearance) {
                    ForEach(["System", "Light", "Dark"], id: \.self) { Text($0) }
                }
            }
            Section("Catalog") {
                Button("Refresh sources", systemImage: "arrow.clockwise") { Task { await catalog.refreshEverything() } }
                LabeledContent("Apps", value: String(catalog.uniqueListings.count))
            }
            Section("About") {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown")
                Link("Updates", destination: URL(string: "https://github.com/TheRingCorrupts/Orbit-/releases")!)
                Link("GitHub", destination: URL(string: "https://github.com/TheRingCorrupts/Orbit-")!)
            }
        }.navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
    }
}
