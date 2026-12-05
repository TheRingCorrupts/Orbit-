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
}

struct Source: Identifiable, Codable, Hashable {
    let url: URL
    var name: String
    var apps: [CatalogApp] = []
    var id: String { url.absoluteString }
    var refreshed: Date?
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
    }

    var listings: [Listing] {
        sources.flatMap { source in
            source.apps.map { Listing(app: $0, sourceName: source.name, sourceURL: source.url) }
        }.sorted { $0.app.name.localizedCaseInsensitiveCompare($1.app.name) == .orderedAscending }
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
        await refreshAll()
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
            if !sources.contains(where: { $0.url == url }) { sources.append(newSource); persist() }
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
        persist()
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
        return Source(url: url, name: feed.name, apps: valid, refreshed: Date())
    }
}

@main
struct OrbitApp: App {
    @StateObject private var catalog = CatalogStore()
    var body: some Scene {
        WindowGroup {
            RootView().environmentObject(catalog).tint(orbitAccent)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var catalog: CatalogStore
    var body: some View {
        TabView {
            NavigationStack { DiscoverView() }
                .tabItem { Label("Discover", systemImage: "safari") }
            NavigationStack { SourcesView() }
                .tabItem { Label("Sources", systemImage: "square.stack.3d.up") }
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
    var size: CGFloat = 56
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

struct AppRow: View {
    let listing: Listing
    var body: some View {
        NavigationLink {
            AppDetail(listing: listing)
        } label: {
            HStack(spacing: 12) {
                AppIcon(app: listing.app)
                VStack(alignment: .leading, spacing: 4) {
                    Text(listing.app.name).font(.headline).lineLimit(1)
                    Text(listing.app.developerName ?? listing.sourceName)
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    Text(listing.app.subtitle ?? listing.sourceName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Text(listing.sourceName).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Text(listing.app.displayVersion).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct DiscoverView: View {
    @EnvironmentObject private var catalog: CatalogStore
    @State private var search = ""
    @State private var recent = false
    @State private var showDuplicates = false
    private var filtered: [Listing] {
        let base = showDuplicates ? catalog.listings : catalog.uniqueListings
        let result = base.filter { listing in
            search.isEmpty || [listing.app.name, listing.app.developerName ?? "", listing.app.subtitle ?? "", listing.app.category ?? "", listing.sourceName].contains { $0.localizedCaseInsensitiveContains(search) }
        }
        return recent ? result.sorted { $0.app.date > $1.app.date } : result
    }
    var body: some View {
        List {
            if search.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: "sparkle").font(.title2)
                        Text("Your apps.\nYour universe.").font(.largeTitle.bold())
                        Text("\(catalog.uniqueListings.count) apps across \(catalog.sources.count) \(catalog.sources.count == 1 ? "source" : "sources")").font(.subheadline)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(22)
                    .background(LinearGradient(colors: [Color(red: 0.10, green: 0.13, blue: 0.27), orbitAccent], startPoint: .bottomLeading, endPoint: .topTrailing), in: RoundedRectangle(cornerRadius: 22))
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }
            Section(recent ? "Recently updated" : "All apps") {
                if filtered.isEmpty {
                    ContentUnavailableView(search.isEmpty ? "No apps yet" : "No results", systemImage: "magnifyingglass", description: Text(search.isEmpty ? "Add a source or pull down to refresh." : "Try another search."))
                }
                ForEach(filtered) { AppRow(listing: $0) }
            }
        }
        .navigationTitle("Orbit")
        .searchable(text: $search, prompt: "Search apps and sources")
        .refreshable { await catalog.refreshAll() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Toggle("Recently updated", isOn: $recent)
                    Toggle("Show duplicate listings", isOn: $showDuplicates)
                } label: { Label("Sort and filter", systemImage: "line.3.horizontal.decrease.circle") }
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
    var id: String { url }
}
struct SourceDirectory: Codable {
    let schemaVersion: Int
    let sources: [DirectoryEntry]
    var spotlight: [SpotlightApp]? = nil
}

struct CommunityDirectoryView: View {
    @EnvironmentObject private var catalog: CatalogStore
    @State private var entries = DirectoryEntry.starter
    @State private var spotlight: [SpotlightApp] = []
    @State private var section = "Apps"
    @State private var removing: Source?
    @State private var previews: [String: Source] = [:]
    @State private var query = ""
    @State private var adding = Set<String>()
    @State private var loading = false
    @State private var status = ""
    @State private var selected: DirectoryEntry?
    private let directoryURL = URL(string: "https://raw.githubusercontent.com/TheRingCorrupts/Orbit-/main/directory.json")!
    private let submissionURL = URL(string: "https://github.com/TheRingCorrupts/Orbit-/issues/new?template=source-submission.yml")!
    private var filtered: [DirectoryEntry] {
        entries.filter { item in
            query.isEmpty || [item.name, item.category, item.summary, item.developer ?? "", item.maintainer ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Find your next favourite app", systemImage: "sparkles").font(.headline)
                    Text("Explore independent developers and community suggestions. Add only the sources you want.").font(.subheadline).foregroundStyle(.secondary)
                }.padding(.vertical, 8)
                Link(destination: submissionURL) { Label("Submit a source", systemImage: "person.crop.circle.badge.plus") }
                if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
                if loading { ProgressView("Refreshing directory…") }
            }
            Section {
                Picker("Browse", selection: $section) {
                    Text("Apps").tag("Apps")
                    Text("Sources").tag("Sources")
                    Text("Developers").tag("Developers")
                }.pickerStyle(.segmented)
            }
            if section == "Apps" {
                Section("Featured apps") {
                    ForEach(spotlight.filter { query.isEmpty || [$0.name, $0.developer, $0.category].contains { $0.localizedCaseInsensitiveContains(query) } }) { app in
                        NavigationLink {
                            VStack(alignment: .leading, spacing: 18) {
                                Label(app.name, systemImage: app.symbol).font(.largeTitle.bold())
                                Text(app.developer).foregroundStyle(.secondary)
                                Text(app.summary)
                                if let url = URL(string: app.url), url.scheme == "https" {
                                    Link("Open " + app.channel, destination: url).buttonStyle(.borderedProminent)
                                }
                                Text("This listing opens the original distribution channel, not an Orbit-hosted IPA.").font(.footnote).foregroundStyle(.secondary)
                                Spacer()
                            }.padding().navigationTitle(app.name)
                        } label: {
                            HStack {
                                Image(systemName: app.symbol).font(.title2).foregroundStyle(orbitAccent).frame(width: 44)
                                VStack(alignment: .leading) {
                                    Text(app.name).font(.headline)
                                    Text(app.developer).font(.subheadline).foregroundStyle(.secondary)
                                    Text(app.channel).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                Section("Apps from community feeds") {
                    if previews.isEmpty { Text("Open a source to preview its apps, or add it to your catalog.").foregroundStyle(.secondary) }
                    ForEach(filtered) { entry in
                        DisclosureGroup {
                            if let source = catalog.sources.first(where: { $0.url.absoluteString == entry.url }) ?? previews[entry.id] {
                                ForEach(source.apps.map { Listing(app: $0, sourceName: source.name, sourceURL: source.url) }) { AppRow(listing: $0) }
                                if source.apps.isEmpty { Text("No compatible apps found.").foregroundStyle(.secondary) }
                            } else {
                                Button("Load apps") { Task { if let source = await catalog.preview(entry.url) { previews[entry.id] = source } } }
                            }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(entry.name)
                                Text(entry.developer ?? entry.origin).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } else {
                ForEach(Array(Set(filtered.map { section == "Developers" ? ($0.developer ?? $0.name) : $0.category })).sorted(), id: \.self) { group in
                    Section(group) {
                        ForEach(filtered.filter { (section == "Developers" ? ($0.developer ?? $0.name) : $0.category) == group }) { entry in
                            VStack(alignment: .leading, spacing: 9) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(entry.name).font(.headline)
                                        Text(entry.developer ?? entry.origin).font(.subheadline).foregroundStyle(.secondary)
                                        if let maintainer = entry.maintainer { Text("Feed by " + maintainer).font(.caption).foregroundStyle(.secondary) }
                                    }
                                    Spacer()
                                    if let source = catalog.sources.first(where: { $0.url.absoluteString == entry.url }) {
                                        Button("Remove", role: .destructive) { removing = source }.buttonStyle(.bordered)
                                    } else if adding.contains(entry.id) {
                                        ProgressView()
                                    } else {
                                        Button("Add") { selected = entry }.buttonStyle(.bordered).tint(orbitAccent)
                                    }
                                }
                                Text(entry.summary).font(.subheadline).foregroundStyle(.secondary)
                                if let url = URL(string: entry.website), url.scheme == "https" {
                                    Link("Developer website", destination: url).font(.caption)
                                }
                                if let url = URL(string: entry.url), url.scheme == "https" {
                                    ShareLink(item: url) { Label("Share source", systemImage: "square.and.arrow.up").font(.caption) }
                                }
                            }.padding(.vertical, 4)
                        }
                    }
                }
            }
            Section {
                Text("Listings are suggestions, not malware certification. Community submissions are reviewed by maintainers before publication. Source contents can change; install only apps you trust and are entitled to use.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Community")
        .searchable(text: $query, prompt: "Search the directory")
        .task { await reload() }
        .refreshable { await reload() }
        .confirmationDialog("Remove source?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { source in
            Button("Remove " + source.name, role: .destructive) { catalog.remove(source) }
        } message: { _ in Text("This removes its apps from your catalog. You can add the source again later.") }
        .confirmationDialog("Add this source?", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }), titleVisibility: .visible, presenting: selected) { entry in
            Button("Add " + entry.name) {
                adding.insert(entry.id)
                Task {
                    _ = await catalog.add(entry.url)
                    adding.remove(entry.id)
                }
            }
        } message: { entry in
            Text(entry.url + "\n\nThis feed is hosted by a third party.")
        }
    }

    private func reload() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let key = "orbit.directory.v1"
        if let cache = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode(SourceDirectory.self, from: cache), saved.schemaVersion == 1 {
            entries = saved.sources
            spotlight = saved.spotlight ?? []
        }
        do {
            var request = URLRequest(url: directoryURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  http.url?.scheme == "https", data.count < 2 * 1024 * 1024 else { throw CatalogError.invalidResponse }
            let directory = try JSONDecoder().decode(SourceDirectory.self, from: data)
            guard directory.schemaVersion == 1 else { throw CatalogError.invalidResponse }
            var seen = Set<String>()
            entries = directory.sources.filter { item in
                guard let url = URL(string: item.url), url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else { return false }
                return seen.insert(item.id).inserted
            }
            spotlight = (directory.spotlight ?? []).filter { URL(string: $0.url)?.scheme == "https" }
            if let clean = try? JSONEncoder().encode(SourceDirectory(schemaVersion: 1, sources: entries, spotlight: spotlight)) {
                UserDefaults.standard.set(clean, forKey: key)
            }
            status = "\(entries.count) suggested sources"
        } catch { status = "Directory unavailable. Showing saved or bundled suggestions." }
    }
}

struct SourcesView: View {
    @EnvironmentObject private var catalog: CatalogStore
    @State private var adding = false
    @State private var removing: Source?
    var body: some View {
        List {
            Section("Your sources") {
                if catalog.sources.isEmpty { Text("Add an AltStore-compatible source to get started.").foregroundStyle(.secondary) }
                ForEach(catalog.sources) { source in
                    NavigationLink {
                        List {
                            Section("Source") {
                                Text(source.url.absoluteString).font(.footnote).textSelection(.enabled)
                                if let date = source.refreshed { LabeledContent("Updated", value: date.formatted(date: .abbreviated, time: .shortened)) }
                                Button("Refresh source") { Task { await catalog.refresh(source) } }
                                ShareLink(item: source.url) { Label("Share source", systemImage: "square.and.arrow.up") }
                                Button("Remove source", role: .destructive) { removing = source }
                            }
                            Section("Apps") {
                                ForEach(catalog.listings.filter { $0.sourceURL == source.url }) { AppRow(listing: $0) }
                            }
                        }.navigationTitle(source.name)
                    } label: {
                        HStack {
                            Image(systemName: "square.stack").font(.title2).foregroundStyle(orbitAccent)
                            VStack(alignment: .leading) {
                                Text(source.name).font(.headline)
                                Text("\(source.apps.count) apps").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if catalog.busy.contains(source.id) { ProgressView() }
                        }
                    }
                    .swipeActions(allowsFullSwipe: false) { Button("Remove", role: .destructive) { removing = source } }
                    .contextMenu { Button("Remove source", role: .destructive) { removing = source }; ShareLink(item: source.url) }
                }
            }
            Section("Explore") {
                NavigationLink { CommunityDirectoryView() } label: { Label("Explore community sources", systemImage: "globe.americas") }
                Link(destination: URL(string: "https://github.com/TheRingCorrupts/Orbit-/issues/new?template=source-submission.yml")!) { Label("Submit a source", systemImage: "person.crop.circle.badge.plus") }
            }
            Section("Add a source") {
                Button { adding = true } label: { Label("Enter source URL", systemImage: "plus.circle") }
                Button("Add Orbit's original catalog") {
                    Task { _ = await catalog.add("https://raw.githubusercontent.com/TheRingCorrupts/Orbit-/main/source.json") }
                }
            }
        }
        .navigationTitle("Sources")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Add", systemImage: "plus") { adding = true } } }
        .refreshable { await catalog.refreshAll() }
        .sheet(isPresented: $adding) { AddSourceView() }
        .confirmationDialog("Remove source?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { source in
            Button("Remove " + source.name, role: .destructive) { catalog.remove(source) }
        } message: { _ in Text("This removes the source and its apps from your catalog.") }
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
                    TextField("https://example.com/apps.json", text: $input)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                } footer: {
                    Text("Only add repositories you trust. Orbit does not verify the integrity or licensing of third-party apps.")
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

struct AppDetail: View {
    @EnvironmentObject private var catalog: CatalogStore
    @Environment(\.openURL) private var openURL
    @State private var confirmInstall = false
    @State private var downloading = false
    @State private var localIPA: URL?
    let listing: Listing
    var app: CatalogApp { listing.app }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 16) {
                    AppIcon(app: app, size: 88)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(app.name).font(.title2.bold())
                        Text(app.developerName ?? listing.sourceName).foregroundStyle(.secondary)
                        Text(app.displayVersion).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                if app.ipaURL != nil {
                    Button { confirmInstall = true } label: {
                        Label("Install app", systemImage: "arrow.down.circle.fill").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).controlSize(.large)
                    if let url = app.ipaURL {
                        ShareLink(item: url) { Label("Share download link", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity) }
                            .buttonStyle(.bordered)
                        Link(destination: url) { Label("Open download link", systemImage: "arrow.up.right.square") }
                        if let localIPA { ShareLink(item: localIPA) { Label("Share IPA to another installer", systemImage: "square.and.arrow.up") } }
                        else { Button { Task { await downloadIPA() } } label: { if downloading { ProgressView() } else { Label("Download IPA for other installers", systemImage: "arrow.down.to.line") } }.disabled(downloading) }
                    }
                } else {
                    Text(app.patreon != nil ? "This listing requires access through its original source." : "No compatible HTTPS download is available.").foregroundStyle(.secondary)
                }
                Divider()
                Text("About").font(.title2.bold())
                Text(app.localizedDescription ?? app.subtitle ?? "No description provided.")
                Divider()
                Text("Source").font(.headline)
                Link(listing.sourceName, destination: listing.sourceURL)
                Text(listing.sourceURL.host ?? "").font(.caption).foregroundStyle(.secondary)
                if let versions = app.versions, !versions.isEmpty {
                    Divider()
                    Text("Version history").font(.headline)
                    ForEach(Array(versions.enumerated()), id: \.offset) { _, version in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(version.version ?? "Unknown").font(.subheadline.bold())
                            if let date = version.date { Text(date).font(.caption).foregroundStyle(.secondary) }
                            if let notes = version.localizedDescription { Text(notes).font(.subheadline) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Text("Third-party listings are not verified by Orbit. Install only software you are entitled to use and from developers you trust.")
                    .font(.footnote).foregroundStyle(.secondary)
            }.padding()
        }
        .navigationTitle(app.name).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { catalog.toggle(listing) } label: {
                    Image(systemName: catalog.saved.contains(listing.id) ? "bookmark.fill" : "bookmark")
                }.accessibilityLabel(catalog.saved.contains(listing.id) ? "Remove saved app" : "Save app")
            }
        }
        .confirmationDialog("Choose installer", isPresented: $confirmInstall, titleVisibility: .visible) {
            Button("SideStore") { install("sidestore", name: "SideStore") }
            Button("AltStore Classic") { install("altstore-classic", name: "AltStore Classic") }
            Button("Download for LiveContainer / Feather / other") { Task { await downloadIPA() } }
        } message: {
            Text("Download provided by \(listing.sourceName). The chosen installer handles signing. AltStore PAL requires its own notarized distribution.")
        }
    }
    private func install(_ scheme: String, name: String) {
        guard let ipa = app.ipaURL else { return }
        var components = URLComponents()
        components.scheme = scheme
        components.host = "install"
        components.queryItems = [URLQueryItem(name: "url", value: ipa.absoluteString)]
        // Encode nested query separators as well as literal plus characters.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { return }
        openURL(url) { accepted in
            if !accepted && scheme == "altstore-classic" { install("altstore", name: name) }
            else if !accepted { catalog.error = name + " could not be opened. Download the IPA and share it to your installer instead." }
        }
    }
    private func downloadIPA() async {
        guard let url = app.ipaURL, !downloading else { return }
        downloading = true
        defer { downloading = false }
        do {
            let (temporary, response) = try await URLSession.shared.download(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), http.url?.scheme == "https" else { throw CatalogError.invalidResponse }
            let handle = try FileHandle(forReadingFrom: temporary)
            let prefix = try handle.read(upToCount: 4)
            try handle.close()
            guard prefix == Data([0x50, 0x4b, 0x03, 0x04]) else { throw CatalogError.invalidResponse }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Orbit-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let dest = folder.appendingPathComponent("App.ipa")
            try FileManager.default.moveItem(at: temporary, to: dest)
            localIPA = dest
        } catch { catalog.error = "Download failed: " + error.localizedDescription }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var catalog: CatalogStore
    var body: some View {
        List {
            Section("Catalog") {
                Button { Task { await catalog.refreshAll() } } label: { Label("Refresh all sources", systemImage: "arrow.clockwise") }
                LabeledContent("Sources", value: String(catalog.sources.count))
                LabeledContent("Unique apps", value: String(catalog.uniqueListings.count))
            }
            Section("About Orbit") {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown")
                Link("GitHub repository", destination: URL(string: "https://github.com/TheRingCorrupts/Orbit-")!)
                Link("SideStore documentation", destination: URL(string: "https://docs.sidestore.io")!)
                Text("Orbit is a source browser, not a signing service. Only install software you trust and are authorized to use.").font(.footnote).foregroundStyle(.secondary)
            }
        }.navigationTitle("Settings")
    }
}
