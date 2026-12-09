import SwiftUI
import Photos

@main
struct DuplicateCleanerApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

@MainActor
final class CleanerModel: ObservableObject {
    @Published var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published var options = ScanOptions()
    @Published var progress = ScanProgress()
    @Published var groups = [DuplicateGroup]()
    @Published var selected = Set<String>()
    @Published var scanning = false
    @Published var paused = false
    @Published var deleting = false
    @Published var hasScanned = false
    @Published var message: String?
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
        groups = []
        selected = []
        progress = ScanProgress()
        hasScanned = false
        scanning = true
        paused = false
        let settings = options
        task = Task {
            defer { scanning = false; paused = false; task = nil }
            do {
                let result = try await scanner.scan(options: settings) { [weak self] update in
                    await MainActor.run { self?.progress = update }
                }
                try Task.checkCancellation()
                groups = result.groups
                progress = result.progress
                hasScanned = true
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

    func smartSelect(includeSimilar: Bool = false) {
        selected = DuplicateMatcher.smartSelection(groups, includeSimilar: includeSimilar)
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
        let requested = selectedItems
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
            selected = []
            groups = []
            hasScanned = false
            message = "Deleted \(requested.count) items. Check Recently Deleted in Photos. Scan again to refresh results."
        } catch {
            message = "No deletion was confirmed: \(error.localizedDescription)"
        }
    }
}

struct ContentView: View {
    @StateObject private var model = CleanerModel()
    @State private var showDelete = false
    @State private var showSimilarSelect = false
    @State private var filter = "All"
    @Environment(\.scenePhase) private var scenePhase
    private var visibleGroups: [DuplicateGroup] {
        model.groups.filter { group in
            switch filter {
            case "Exact": return group.kind == .exact
            case "Similar": return group.kind == .similar
            case "Videos": return group.items[0].video
            default: return true
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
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
                        Toggle("Find similar photos", isOn: $model.options.includeSimilar)
                        if model.options.includeSimilar {
                            Picker("Similarity", selection: $model.options.similarity) {
                                ForEach(Similarity.allCases) { Text($0.rawValue).tag($0) }
                            }
                        }
                        Toggle("Download iCloud originals", isOn: $model.options.allowCloud)
                        Text("Exact photos and videos are matched by original resource hashes. Similar photos are suggestions, not proof of duplication.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }.disabled(model.scanning || model.deleting)
                    Section {
                        if model.scanning {
                            ProgressView(value: Double(model.progress.completed), total: Double(max(1, model.progress.total)))
                            Text("\(model.progress.completed.formatted()) / \(model.progress.total.formatted())")
                                .font(.headline.monospacedDigit())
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
                            Button("Smart Select exact duplicates") { model.smartSelect() }
                            Button("Select similar suggestions too") { showSimilarSelect = true }
                            Button("Clear selection") { model.selected = [] }
                            Text("Favorites are never automatically selected. One preferred copy per group is always protected.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        ForEach(visibleGroups) { group in
                            Section(group.kind.rawValue + (group.keeper.video ? " video" : "")) {
                                ForEach(group.items) { item in
                                    MediaRow(item: item, keeper: item.id == group.keeper.id,
                                        selected: model.selected.contains(item.id)) {
                                        model.toggle(item)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .disabled(model.deleting)
            .navigationTitle("Duplicate Cleaner")
            .safeAreaInset(edge: .bottom) {
                if !model.selected.isEmpty {
                    VStack(spacing: 8) {
                        HStack {
                            Text("\(model.selected.count) selected").font(.headline)
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: model.estimatedBytes, countStyle: .file))
                                .font(.headline)
                        }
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
            .confirmationDialog("Include similar photos?", isPresented: $showSimilarSelect, titleVisibility: .visible) {
                Button("Select exact and similar candidates") { model.smartSelect(includeSimilar: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Different photos can look alike. Review every similar match before deleting.")
            }
            .alert("Duplicate Cleaner", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
                Button("OK", role: .cancel) { model.message = nil }
            } message: { Text(model.message ?? "") }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { model.authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite) }
            }
        }
    }
}

struct MediaRow: View {
    let item: MediaItem
    let keeper: Bool
    let selected: Bool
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
            else {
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
    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    Text("Preview unavailable locally").foregroundStyle(.white)
                }
            }
            .navigationTitle(item.video ? "Video frame" : "Photo preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .task { image = await loadImage(id: item.id, size: CGSize(width: 1600, height: 1600)) }
        }
    }
}
