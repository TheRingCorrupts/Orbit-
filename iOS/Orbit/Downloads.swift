import SwiftUI
import Foundation

struct DownloadRecord: Codable, Identifiable {
    let id: UUID
    let name: String
    let version: String
    let url: URL
    var state: String
    var progress: Double
    var message: String?
    var fileName: String?
}

@MainActor
final class DownloadManager: ObservableObject {
    @Published private(set) var records: [DownloadRecord] = []
    private var tasks: [UUID: URLSessionDownloadTask] = [:]
    private var observations: [UUID: NSKeyValueObservation] = [:]
    private let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("OrbitDownloads", isDirectory: true)
    private let key = "orbit.downloads.v1"

    init() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = UserDefaults.standard.data(forKey: key), let cached = try? JSONDecoder().decode([DownloadRecord].self, from: data) {
            records = cached.map { record in
                var item = record
                if item.state == "Downloading" { item.state = "Interrupted"; item.message = "Retry to resume from the beginning." }
                return item
            }
        }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(records) { UserDefaults.standard.set(data, forKey: key) }
    }

    func file(_ item: DownloadRecord) -> URL? {
        guard let name = item.fileName else { return nil }
        let url = folder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func start(name: String, version: String, url: URL) {
        if records.contains(where: { $0.url == url && ($0.state == "Downloading" || ($0.state == "Completed" && file($0) != nil)) }) { return }
        let item = DownloadRecord(id: UUID(), name: name, version: version, url: url, state: "Pending", progress: 0)
        records.insert(item, at: 0)
        retry(item)
    }

    func retry(_ item: DownloadRecord) {
        guard tasks[item.id] == nil, let index = records.firstIndex(where: { $0.id == item.id }) else { return }
        records[index].state = "Downloading"
        records[index].progress = 0
        records[index].message = nil
        persist()
        let id = item.id
        let safe = item.name.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: "-")
        let name = (safe.isEmpty ? "App" : String(safe.prefix(70))) + "-" + id.uuidString + ".ipa"
        let target = folder.appendingPathComponent(name)
        let task = URLSession.shared.downloadTask(with: item.url) { [weak self] temporary, response, error in
            var failure: String?
            var completed = false
            if let error {
                let ns = error as NSError
                if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { failure = "Cancelled" }
                else { failure = error.localizedDescription }
            } else if let http = response as? HTTPURLResponse {
                if !(200..<300).contains(http.statusCode) { failure = "HTTP \(http.statusCode)" }
                else if http.url?.scheme != "https" { failure = "Insecure redirect" }
                else if let temporary {
                    do {
                        let handle = try FileHandle(forReadingFrom: temporary)
                        let prefix = try handle.read(upToCount: 4)
                        try handle.close()
                        guard prefix == Data([0x50, 0x4b, 0x03, 0x04]) else { throw CocoaError(.fileReadCorruptFile) }
                        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
                        try FileManager.default.moveItem(at: temporary, to: target)
                        completed = true
                    } catch { failure = error.localizedDescription }
                } else { failure = "Empty response" }
            } else { failure = "Invalid response" }
            let finalFailure = failure
            let success = completed
            Task { @MainActor in
                self?.finish(id: id, name: name, success: success, failure: finalFailure)
            }
        }
        tasks[id] = task
        observations[id] = task.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] progress, _ in
            let value = progress.fractionCompleted
            Task { @MainActor in
                guard let self, let i = self.records.firstIndex(where: { $0.id == id }), self.records[i].state == "Downloading" else { return }
                self.records[i].progress = value.isFinite ? min(1, max(0, value)) : 0
            }
        }
        task.resume()
    }

    private func finish(id: UUID, name: String, success: Bool, failure: String?) {
        tasks.removeValue(forKey: id)
        observations.removeValue(forKey: id)
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            if success { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            return
        }
        records[index].state = success ? "Completed" : (failure == "Cancelled" ? "Cancelled" : "Failed")
        records[index].progress = success ? 1 : 0
        records[index].fileName = success ? name : nil
        records[index].message = failure
        persist()
    }

    func cancel(_ item: DownloadRecord) { tasks[item.id]?.cancel() }
    func remove(_ item: DownloadRecord) {
        tasks[item.id]?.cancel()
        if let file = file(item) { try? FileManager.default.removeItem(at: file) }
        records.removeAll { $0.id == item.id }
        persist()
    }
}

struct DownloadsView: View {
    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        List {
            if manager.records.isEmpty { Text("No downloads").foregroundStyle(.secondary) }
            ForEach(manager.records) { item in
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).font(.headline)
                            Text(item.version + " · " + item.state).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if item.state == "Downloading" { Button("Cancel") { manager.cancel(item) }.buttonStyle(.borderless) }
                        else if let file = manager.file(item) { ShareLink(item: file) { Image(systemName: "square.and.arrow.up") }.buttonStyle(.borderless) }
                        else { Button("Retry") { manager.retry(item) }.buttonStyle(.borderless) }
                    }
                    if item.state == "Downloading" { ProgressView(value: item.progress) }
                    if let message = item.message { Text("Download: " + message).font(.caption).foregroundStyle(.secondary) }
                }
                .swipeActions { Button("Delete", role: .destructive) { manager.remove(item) } }
            }
        }
        .navigationTitle("Downloads")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
}
