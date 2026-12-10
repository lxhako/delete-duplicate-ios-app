import SwiftUI
import Photos
import AVKit
import UserNotifications
import UIKit

@main
struct DuplicateCleanerApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

@MainActor
final class CleanerModel: ObservableObject {
    @Published var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published var options = ScanOptions() {
        didSet { if let data = try? JSONEncoder().encode(options) { UserDefaults.standard.set(data, forKey: "scanOptions") } }
    }
    @Published var protectFavorites = UserDefaults.standard.object(forKey: "protectFavorites") as? Bool ?? true {
        didSet { UserDefaults.standard.set(protectFavorites, forKey: "protectFavorites"); if protectFavorites { selected.subtract(candidates.filter { $0.favorite }.map { $0.id }) } }
    }
    @Published var battery = UIDevice.current.batteryLevel
    @Published var thermal = ProcessInfo.processInfo.thermalState
    private var backgroundID: UIBackgroundTaskIdentifier = .invalid
    private var resultURL: URL? { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("saved-results.json") }
    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        if let data = UserDefaults.standard.data(forKey: "scanOptions"), let saved = try? JSONDecoder().decode(ScanOptions.self, from: data) { options = saved }
        if canRead, let url = resultURL, let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode(ScanResult.self, from: data) {
            groups = saved.groups.filter { !$0.items.isEmpty }; progress = saved.progress; hasScanned = true
        }
    }
    func saveResults() {
        guard let url = resultURL else { return }
        do { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true); try JSONEncoder().encode(ScanResult(groups: groups, progress: progress)).write(to: url, options: .atomic) }
        catch { message = "Could not save scan results: \(error.localizedDescription)" }
    }
    func discardResults() { if let url = resultURL { try? FileManager.default.removeItem(at: url) } }
    func endBackground() { if backgroundID != .invalid { UIApplication.shared.endBackgroundTask(backgroundID); backgroundID = .invalid } }
    func refreshDevice() { battery = UIDevice.current.batteryLevel; thermal = ProcessInfo.processInfo.thermalState }
    func notifyCompleted() async {
        guard UserDefaults.standard.bool(forKey: "completionNotifications") else { return }
        let content = UNMutableNotificationContent(); content.title = "Scan complete"; content.body = "\(groups.count) duplicate groups found."
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
    @Published var progress = ScanProgress()
    @Published var groups = [DuplicateGroup]()
    @Published var selected = Set<String>()
    @Published var scanning = false
    @Published var paused = false
    @Published var deleting = false
    @Published var hasScanned = false
    @Published var message: String?
    @Published var capacity: Int64?
    @Published var available: Int64?
    @Published var lastDeletedBytes: Int64 = 0
    @Published var lastStorageChange: Int64?

    func refreshStorage() {
        let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey])
        capacity = values?.volumeTotalCapacity.map(Int64.init)
        available = values?.volumeAvailableCapacity.map(Int64.init)
    }

    func clearCache() async {
        guard !scanning, !deleting else { return }
        do { try await scanner.clearCache(); groups = []; selected = []; hasScanned = false; discardResults(); message = "Fingerprint cache cleared." }
        catch { message = error.localizedDescription }
    }
    private let scanner = LibraryScanner()
    private var task: Task<Void, Never>?

    var canRead: Bool { authorization == .authorized || authorization == .limited }
    var candidates: [MediaItem] { groups.flatMap { $0.candidates } }
    var selectedItems: [MediaItem] { candidates.filter { selected.contains($0.id) } }
    var estimatedBytes: Int64 { selectedItems.reduce(0) { $0 + ($1.bytes ?? 0) } }
    var unknownSizeCount: Int { selectedItems.filter { $0.bytes == nil }.count }

    func requestAccess() async {
        authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    func start() {
        guard canRead, !scanning, !deleting else { return }
        discardResults()
        groups = []
        selected = []
        progress = ScanProgress()
        hasScanned = false
        scanning = true
        paused = false
        let settings = options
        if UserDefaults.standard.bool(forKey: "backgroundScanning") {
            backgroundID = UIApplication.shared.beginBackgroundTask(withName: "Media scan") { [weak self] in
                Task { @MainActor in self?.cancel(); self?.endBackground() }
            }
        }
        task = Task {
            defer { scanning = false; paused = false; task = nil; endBackground() }
            do {
                let result = try await scanner.scan(options: settings) { [weak self] update in
                    await MainActor.run { self?.progress = update }
                }
                try Task.checkCancellation()
                groups = result.groups
                progress = result.progress
                hasScanned = true
                saveResults()
                await notifyCompleted()
            } catch is CancellationError {
                progress.stage = "Scan cancelled; cached fingerprints retained"
            } catch {
                message = error.localizedDescription
            }
        }
    }

    func togglePause() {
        guard scanning else { return }
        paused.toggle()
        let value = paused
        Task { await scanner.setPaused(value) }
    }

    func cancel() { task?.cancel() }

    func smartSelect(_ mode: DuplicateGroup.SelectionMode = .highConfidence) {
        guard !scanning, !deleting else { return }
        selected = DuplicateMatcher.smartSelection(groups, mode: mode, protectFavorites: protectFavorites)
    }

    func selectGroup(_ group: DuplicateGroup) {
        guard !scanning, !deleting,
              let current = groups.first(where: { $0.id == group.id }) else { return }
        let eligible = Set(current.eligible(.allSimilar, protectFavorites: protectFavorites).map { $0.id })
        if eligible.isSubset(of: selected) { selected.subtract(eligible) }
        else { selected.formUnion(eligible) }
        selected.subtract(groups.map { $0.keeper.id })
    }

    func changeKeeper(groupID: String, itemID: String) {
        guard !scanning, !deleting,
              let index = groups.firstIndex(where: { $0.id == groupID }),
              groups[index].items.contains(where: { $0.id == itemID }) else { return }
        selected.subtract(groups[index].items.map { $0.id })
        groups[index].keeperID = itemID
        saveResults()
    }

    var selectedSimilarCount: Int {
        groups.filter { $0.kind != .exact }.flatMap { $0.candidates }
            .filter { selected.contains($0.id) }.count
    }

    var potentialBytes: Int64 {
        candidates.filter { !protectFavorites || !$0.favorite }.reduce(0) { $0 + ($1.bytes ?? 0) }
    }

    func toggle(_ item: MediaItem) {
        guard !deleting, candidates.contains(where: { $0.id == item.id }) else { return }
        if selected.contains(item.id) { selected.remove(item.id) }
        else { selected.insert(item.id) }
    }

    func deleteSelected() async {
        guard !scanning, !deleting, !selected.isEmpty else { return }
        deleting = true
        defer { deleting = false }
        refreshStorage()
        let freeBefore = available
        let requested = selectedItems
        let deletedSize = estimatedBytes
        guard Set(requested.map { $0.id }).isDisjoint(with: Set(groups.map { $0.keeper.id })) else {
            message = "A protected copy was selected. Clear selection and try again."
            return
        }
        let affected = groups.filter { group in group.candidates.contains { selected.contains($0.id) } }
        let keepers = affected.map { $0.keeper }
        let expected = requested + keepers
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: expected.map { $0.id }, options: nil)
        var existing = [String: PHAsset]()
        fetched.enumerateObjects { asset, _, _ in existing[asset.localIdentifier] = asset }
        // Abort if a selected asset or its protected keeper changed or disappeared.
        guard requested.count == selected.count, expected.allSatisfy({ item in
            guard let asset = existing[item.id] else { return false }
            return asset.modificationDate == item.modified &&
                asset.pixelWidth == item.width && asset.pixelHeight == item.height &&
                asset.duration == item.duration && asset.isFavorite == item.favorite
        }) else {
            message = "The library changed since scanning. Scan again before deleting."
            return
        }
        let toDelete = PHAsset.fetchAssets(withLocalIdentifiers: requested.map { $0.id }, options: nil)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(toDelete)
            }
            lastDeletedBytes = deletedSize
            refreshStorage()
            if let before = freeBefore, let after = available { lastStorageChange = after - before }
            selected = []
            groups = []
            hasScanned = false
            discardResults()
            let defaults = UserDefaults.standard
            defaults.set(defaults.integer(forKey: "deletedCount") + requested.count, forKey: "deletedCount")
            defaults.set(defaults.double(forKey: "deletedBytes") + Double(deletedSize), forKey: "deletedBytes")
            message = "Deleted \(requested.count) items. Check Recently Deleted in Photos. Scan again to refresh results."
        } catch {
            message = "No deletion was confirmed: \(error.localizedDescription)"
        }
    }
}

struct ContentView: View {
    @StateObject private var model = CleanerModel()
    @State private var showDelete = false
    @State private var showSelectAll = false
    @State private var showHighConfidence = false
    @State private var showAbout = false
    @State private var showSettings = false
    @AppStorage("appearance") private var appearance = "System"
    @AppStorage("language") private var language = "system"
    @AppStorage("resultSort") private var sort = "Storage"
    @State private var showReview = false
    @State private var filter = "All"
    @Environment(\.scenePhase) private var scenePhase
    private func metric(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.title2.bold().monospacedDigit())
            Text(title).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var visibleGroups: [DuplicateGroup] {
        let filtered = model.groups.filter { group in
            switch filter {
            case "Exact": return group.kind == .exact
            case "Similar": return group.kind != .exact
            case "Videos": return group.items[0].video
            default: return true
            }
        }
        return filtered.sorted { lhs, rhs in
            switch sort {
            case "Group size": if lhs.items.count != rhs.items.count { return lhs.items.count > rhs.items.count }
            case "Newest": if lhs.keeper.created != rhs.keeper.created { return (lhs.keeper.created ?? .distantPast) > (rhs.keeper.created ?? .distantPast) }
            default:
                let x = lhs.candidates.reduce(Int64(0)) { $0 + ($1.bytes ?? 0) }
                let y = rhs.candidates.reduce(Int64(0)) { $0 + ($1.bytes ?? 0) }
                if x != y { return x > y }
            }
            return lhs.id < rhs.id
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Image(systemName: "photo.stack")
                            .font(.system(size: 32, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true)
                        Text("Make room for memories")
                            .font(.title2.bold())
                        Text("Find extra copies and keep the photos that matter.")
                            .font(.subheadline).foregroundStyle(.secondary)
                        if model.hasScanned {
                            HStack(alignment: .top, spacing: 18) {
                                metric("Groups", value: model.groups.count.formatted())
                                metric("Extra copies", value: model.candidates.count.formatted())
                            }
                            Divider()
                            metric("Potential savings", value: ByteCountFormatter.string(fromByteCount: model.potentialBytes, countStyle: .file))
                            Text("Estimated original resource sizes; excludes favorites.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 10)
                }
                Section("Device storage") {
                    if let total = model.capacity, let free = model.available, total > 0 {
                        ProgressView(value: min(1, max(0, Double(total - free) / Double(total))))
                        LabeledContent("Capacity", value: ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
                        LabeledContent("Available", value: ByteCountFormatter.string(fromByteCount: free, countStyle: .file))
                    } else { Text("Storage information unavailable") }
                    Button("Refresh storage") { model.refreshStorage() }
                    if model.lastDeletedBytes > 0 {
                        LabeledContent("Last deleted media estimate", value: ByteCountFormatter.string(fromByteCount: model.lastDeletedBytes, countStyle: .file))
                    }
                    if model.hasScanned {
                        LabeledContent("Photo duplicate estimate", value: ByteCountFormatter.string(fromByteCount: model.candidates.filter { !$0.video }.reduce(0) { $0 + ($1.bytes ?? 0) }, countStyle: .file))
                        LabeledContent("Video duplicate estimate", value: ByteCountFormatter.string(fromByteCount: model.candidates.filter { $0.video }.reduce(0) { $0 + ($1.bytes ?? 0) }, countStyle: .file))
                    }
                    if let change = model.lastStorageChange {
                        LabeledContent("Immediate free-space change", value: ByteCountFormatter.string(fromByteCount: change, countStyle: .file))
                    }
                    Text("Device space can change independently of media deletion. Recently Deleted, iCloud and system caches affect actual recovery.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !model.canRead {
                    Section("Photo library access") {
                        Text("Allow Photos access to scan on this device. Nothing is uploaded by this app.")
                        if model.authorization == .notDetermined {
                            Button("Allow Photos access") { Task { await model.requestAccess() } }
                        } else {
                            Button("Open Settings") {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            }
                        }
                    }
                } else {
                    if model.authorization == .limited {
                        Section {
                            Text("Limited access: only the photos and videos you have shared are included. Enable full access in Settings to scan your entire library.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Section("Scan settings") {
                        Picker("Scan", selection: $model.options.scope) { ForEach(ScanScope.allCases) { Text($0.rawValue).tag($0) } }
                        Toggle("Find similar photos", isOn: $model.options.includeSimilar)
                        Toggle("Find similar videos", isOn: $model.options.includeSimilarVideos)
                        if model.options.includeSimilar || model.options.includeSimilarVideos {
                            Picker("Similarity", selection: $model.options.similarity) {
                                ForEach(Similarity.allCases) { Text($0.rawValue).tag($0) }
                            }
                        }
                        Toggle("Download iCloud originals", isOn: $model.options.allowCloud)
                        Text("Exact photos and videos are matched by original resource hashes. Similar photos require both a hash and a spatial color match. Review them individually.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }.disabled(model.scanning || model.deleting)
                    Section {
                        if model.scanning {
                            ProgressView(value: Double(model.progress.completed), total: Double(max(1, model.progress.total)))
                            Text("\(model.progress.completed.formatted()) / \(model.progress.total.formatted())")
                                .font(.headline.monospacedDigit())
                            Text("\(model.progress.photos) photos · \(model.progress.videos) videos").font(.caption)
                            if model.progress.elapsed > 0 {
                                let speed = Double(model.progress.completed) / model.progress.elapsed
                                Text(String(format: "%.1f files/s · %.0f s elapsed", speed, model.progress.elapsed)).font(.caption).monospacedDigit()
                                if speed > 0 && model.progress.completed < model.progress.total {
                                    Text(String(format: "Approx. %.0f min remaining (fingerprinting)", Double(model.progress.total - model.progress.completed) / speed / 60)).font(.caption)
                                }
                            }
                            Text(model.paused ? "Pause requested; current item may finish first." : model.progress.stage)
                            HStack {
                                Button(model.paused ? "Resume" : "Pause") { model.togglePause() }
                                Spacer()
                                Button("Cancel", role: .destructive) { model.cancel() }
                            }.buttonStyle(.borderless)
                        } else {
                            Button(model.hasScanned ? "Scan again" : "Start scan") { model.start() }
                                .frame(maxWidth: .infinity)
                        }
                        if model.progress.unavailable > 0 {
                            Text("\(model.progress.unavailable) items could not be fully fingerprinted. Some originals may be in iCloud.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if model.hasScanned {
                            Text("\(model.progress.photos) photos · \(model.progress.videos) videos scanned").font(.footnote)
                        }
                        if model.hasScanned && model.groups.isEmpty {
                            Text("No duplicate groups found in this scan.")
                        }
                    }.disabled(model.deleting)
                    if !model.groups.isEmpty {
                        Section("Results") {
                            Text("\(model.groups.count) groups · \(model.candidates.count) possible removals")
                            Picker("Filter", selection: $filter) {
                                ForEach(["All", "Exact", "Similar", "Videos"], id: \.self) { Text($0) }
                            }.pickerStyle(.segmented)
                            Button { showHighConfidence = true } label: {
                                Label("Smart Select", systemImage: "checkmark.circle.fill")
                                    .font(.headline)
                            }
                            Button { model.smartSelect(.exact) } label: {
                                Label("Select exact copies only", systemImage: "doc.on.doc")
                            }
                            Button { showSelectAll = true } label: {
                                Label("Select all suggested copies", systemImage: "square.stack")
                            }
                            Text("Selection applies to all groups, even those hidden by the filter. Review visually matched copies before deleting.")
                                .font(.footnote).foregroundStyle(.secondary)
                            Button("Clear selection") { model.selected = [] }
                            Text(model.protectFavorites ? "Favorites are never automatically selected. One preferred copy per group is always protected." : "Favorites may be selected automatically. One preferred copy per group is always protected.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        ForEach(visibleGroups) { group in
                            Section(group.kind.rawValue + (group.kind == .exact && group.keeper.video ? " video" : "")) {
                                ForEach(group.orderedItems) { item in
                                    MediaRow(item: item, keeper: item.id == group.keeper.id,
                                        selected: model.selected.contains(item.id)) {
                                        model.toggle(item)
                                    }
                                    if item.id != group.keeper.id {
                                        Button("Keep this copy instead") {
                                            model.changeKeeper(groupID: group.id, itemID: item.id)
                                        }.font(.caption)
                                    }
                                }
                                if !group.eligible(.allSimilar, protectFavorites: model.protectFavorites).isEmpty {
                                    Button(Set(group.eligible(.allSimilar, protectFavorites: model.protectFavorites).map { $0.id }).isSubset(of: model.selected)
                                           ? "Deselect group" : "Select extra copies in group") {
                                        model.selectGroup(group)
                                    }.font(.subheadline)
                                }
                            }
                        }
                    }
                }
            }
            .disabled(model.deleting)
            .listStyle(.insetGrouped)
            .navigationTitle("Duplicate Cleaner")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }.accessibilityLabel("Settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showAbout = true } label: {
                        Image(systemName: "info.circle").font(.title3)
                    }.accessibilityLabel("About Duplicate Cleaner")
                }
            }
            .sheet(isPresented: $showAbout) { AboutView() }
            .sheet(isPresented: $showSettings) { CleanerSettings(model: model, appearance: $appearance, sort: $sort) }
            .environment(\.locale, language == "system" ? .autoupdatingCurrent : Locale(identifier: language))
            .preferredColorScheme(appearance == "Dark" ? .dark : appearance == "Light" ? .light : nil)
            .task { model.refreshStorage(); model.refreshDevice() }
            .sheet(isPresented: $showReview) {
                SelectionReview(groups: model.groups, selected: model.selected) {
                    showReview = false
                    // Show confirmation in the next presentation after the review closes.
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !model.selected.isEmpty {
                    VStack(spacing: 8) {
                        HStack {
                            Text("\(model.selected.count) selected").font(.headline)
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: model.estimatedBytes, countStyle: .file))
                                .font(.headline)
                        }
                        if model.selectedSimilarCount > 0 {
                            Text("\(model.selectedSimilarCount) visually matched items selected")
                                .font(.caption).foregroundStyle(.orange)
                        }
                        Button("Review selected copies") { showReview = true }
                            .buttonStyle(.bordered)
                        Text(model.unknownSizeCount > 0 ? "Estimated size; some sizes unavailable" : "Estimated original resource size")
                            .font(.caption).foregroundStyle(.secondary)
                        Button(role: .destructive) { showDelete = true } label: {
                            Text(model.deleting ? "Deleting…" : "Review and delete selected")
                                .frame(maxWidth: .infinity)
                        }.buttonStyle(.borderedProminent).tint(.red).disabled(model.deleting)
                    }.padding().background(.regularMaterial)
                }
            }
            .confirmationDialog("Delete \(model.selected.count) selected items?", isPresented: $showDelete, titleVisibility: .visible) {
                Button("Delete selected items", role: .destructive) { Task { await model.deleteSelected() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Review your selection first. Photos will request system confirmation. Deleted items normally go to Recently Deleted and may sync across iCloud devices.")
            }
            .confirmationDialog("Select high-confidence copies?", isPresented: $showHighConfidence, titleVisibility: .visible) {
                Button("Select high-confidence copies") { model.smartSelect(.highConfidence) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Selects exact copies and very close visual matches across the library. Review visual matches before deleting. Keepers are protected. Favorites follow your settings.")
            }
            .confirmationDialog("Select all suggested copies?", isPresented: $showSelectAll, titleVisibility: .visible) {
                Button("Select all suggestions", role: .destructive) { model.smartSelect(.allSimilar) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Includes lower-confidence matches. Different photos may be selected. Review every group before deletion. Keepers are protected. Favorites follow your settings.")
            }
            .alert("Duplicate Cleaner", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
                Button("OK", role: .cancel) { model.message = nil }
            } message: { Text(model.message ?? "") }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { model.authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite); model.refreshStorage(); model.refreshDevice() }
            }
        }
    }
}

struct MediaRow: View {
    let item: MediaItem
    let keeper: Bool
    let selected: Bool
    var readOnly = false
    let toggle: () -> Void
    @State private var image: UIImage?
    @State private var preview = false

    var body: some View {
        HStack(spacing: 12) {
            Button { preview = true } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12))
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: item.video ? "video" : "photo")
                    }
                }.frame(width: 76, height: 76).clipShape(RoundedRectangle(cornerRadius: 8))
            }.buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 4) {
                Text(keeper ? "Keep this copy" : item.video ? "Video" : "Photo")
                    .font(.subheadline.weight(.semibold))
                Text("\(item.width) × \(item.height)")
                if let created = item.created { Text(created.formatted(date: .abbreviated, time: .shortened)) }
                if let bytes = item.bytes { Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) }
                if item.favorite { Label("Favorite", systemImage: "heart.fill") }
            }.font(.caption).foregroundStyle(.secondary)
            Spacer()
            if keeper { Image(systemName: "lock.fill").foregroundStyle(.green).accessibilityLabel("Protected keeper") }
            else if readOnly {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor).accessibilityLabel("Selected for deletion")
            } else {
                Button(action: toggle) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title2).foregroundStyle(selected ? Color.accentColor : .secondary)
                }.buttonStyle(.borderless).accessibilityLabel(selected ? "Deselect" : "Select for deletion")
            }
        }
        .task(id: item.id) {
            image = await loadImage(id: item.id, size: CGSize(width: 240, height: 240))
        }
        .sheet(isPresented: $preview) { MediaPreview(item: item) }
    }
}

@MainActor
func loadImage(id: String, size: CGSize) async -> UIImage? {
    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
    let options = PHImageRequestOptions()
    options.deliveryMode = .highQualityFormat
    options.resizeMode = .exact
    options.isNetworkAccessAllowed = false
    return await withCheckedContinuation { continuation in
        PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: .aspectFit, options: options) { image, info in
            if (info?[PHImageResultIsDegradedKey] as? Bool) != true {
                continuation.resume(returning: image)
            }
        }
    }
}

struct MediaPreview: View {
    let item: MediaItem
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var player: AVPlayer?
    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let player {
                    VideoPlayer(player: player)
                } else if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    Text("Preview unavailable locally").foregroundStyle(.white)
                }
            }
            .navigationTitle(item.video ? "Video preview" : "Photo preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .task {
                if item.video, let asset = PHAsset.fetchAssets(withLocalIdentifiers: [item.id], options: nil).firstObject {
                    let options = PHVideoRequestOptions()
                    options.isNetworkAccessAllowed = false
                    let playable: AVPlayerItem? = await withCheckedContinuation { continuation in
                        PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { value, _ in
                            continuation.resume(returning: value)
                        }
                    }
                    if let playable, !Task.isCancelled { player = AVPlayer(playerItem: playable) }
                } else { image = await loadImage(id: item.id, size: CGSize(width: 1600, height: 1600)) }
            }
            .onDisappear { player?.pause(); player = nil }
        }
    }
}


struct AboutView: View {
    @Environment(\.dismiss) private var dismiss
    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
    }
    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown"
    }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.stack")
                            .font(.system(size: 52, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true)
                        Text("Duplicate Cleaner").font(.title2.bold())
                        Text("Version \(version) (\(build))")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity).padding(.vertical, 20)
                }
                Section("App information") {
                    LabeledContent("Version", value: version)
                    LabeledContent("Build", value: build)
                    LabeledContent("Developer", value: "Learmond Xhako")
                }
                Section("Privacy") {
                    Label("Matching runs on your device", systemImage: "lock.shield")
                    Text("No analytics or subscriptions. Optional iCloud downloads use Apple's Photos services.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Matching and safety") {
                    Text("Exact matches compare original resource hashes. High-confidence and similar matches use visual heuristics and can be wrong. Review before deleting. One keeper per group is protected.")
                        .font(.subheadline)
                }
            }.listStyle(.insetGrouped)
                .navigationTitle("About")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }.fontWeight(.semibold)
                    }
                }
        }
    }
}

struct SelectionReview: View {
    let groups: [DuplicateGroup]
    let selected: Set<String>
    let close: () -> Void
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Compare the protected copy with the selected copies. Close this review to change selections before deleting.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(groups.filter { group in group.candidates.contains { selected.contains($0.id) } }) { group in
                    Section(group.kind.rawValue) {
                        MediaRow(item: group.keeper, keeper: true, selected: false, toggle: {})
                        ForEach(group.candidates.filter { selected.contains($0.id) }) { item in
                            MediaRow(item: item, keeper: false, selected: true, readOnly: true, toggle: {})
                        }
                    }
                }
            }.listStyle(.insetGrouped)
                .navigationTitle("Review selection")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) } }
        }
    }
}


struct CleanerSettings: View {
    @ObservedObject var model: CleanerModel
    @Binding var appearance: String
    @Binding var sort: String
    @Environment(\.dismiss) private var dismiss
    @State private var confirmCache = false
    @AppStorage("language") private var language = "system"
    @AppStorage("backgroundScanning") private var backgroundScanning = true
    @AppStorage("completionNotifications") private var completionNotifications = false
    @AppStorage("deletedCount") private var deletedCount = 0
    @AppStorage("deletedBytes") private var deletedBytes = 0.0
    private var thermalLabel: String {
        switch model.thermal { case .nominal: return "Normal"; case .fair: return "Warm"; case .serious: return "High"; case .critical: return "Critical"; @unknown default: return "Unknown" }
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("General") {
                    Picker("Language", selection: $language) {
                        Text("Match System").tag("system")
                        Text("English").tag("en")
                        Text("Deutsch").tag("de")
                    }
                    Toggle("Scan completion notifications", isOn: $completionNotifications)
                        .onChange(of: completionNotifications) { _, value in
                            if value {
                                Task {
                                    let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
                                    if !granted { completionNotifications = false }
                                }
                            }
                        }
                }
                Section("Background processing") {
                    Toggle("Allow limited background scanning", isOn: $backgroundScanning)
                        .disabled(model.scanning)
                    Text("iOS may suspend or stop the scan. Restart Scan to reuse saved fingerprints. Continuous background processing is not guaranteed.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Safety and device") {
                    Toggle("Protect favorites in bulk selection", isOn: $model.protectFavorites)
                        .disabled(model.deleting)
                    if model.battery >= 0 { LabeledContent("Battery", value: "\(Int(model.battery * 100))%") }
                    LabeledContent("Thermal state", value: thermalLabel)
                    Button("Refresh device status") { model.refreshDevice() }
                }
                Section("Cleanup history") {
                    LabeledContent("Items deleted", value: deletedCount.formatted())
                    LabeledContent("Original resource estimate", value: ByteCountFormatter.string(fromByteCount: Int64(deletedBytes), countStyle: .file))
                }
                Section("Display") {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(["System","Light","Dark"], id: \.self) { Text($0) }
                    }
                    Picker("Sort groups", selection: $sort) {
                        ForEach(["Storage","Group size","Newest"], id: \.self) { Text($0) }
                    }
                }
                Section("Cache") {
                    Button("Clear fingerprint cache", role: .destructive) { confirmCache = true }
                        .disabled(model.scanning || model.deleting)
                    Text("Does not delete photos. The next scan recalculates fingerprints.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Video safety") {
                    Text("Similar videos compare 7, 13 or 25 sampled frames and duration, not audio or every frame. Review playback before bulk deletion.")
                        .font(.footnote)
                }
                Section("Information") {
                    NavigationLink("About Duplicate Cleaner") { AboutView() }
                }
            }.navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
                .confirmationDialog("Clear fingerprint cache?", isPresented: $confirmCache) {
                    Button("Clear cache", role: .destructive) { Task { await model.clearCache(); dismiss() } }
                    Button("Cancel", role: .cancel) {}
                }
        }
    }
}
