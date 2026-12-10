import Foundation
import Photos

enum Similarity: String, CaseIterable, Identifiable, Codable {
    case strict = "Strict", normal = "Normal", relaxed = "Relaxed"
    var id: String { rawValue }
    var threshold: Int {
        switch self {
        case .strict: return 3
        case .normal: return 5
        case .relaxed: return 8
        }
    }
}

enum ScanScope: String, CaseIterable, Identifiable, Codable {
    case all = "All media", photos = "Photos only", videos = "Videos only"
    var id: String { rawValue }
}

struct ScanOptions: Codable, Equatable {
    var scope: ScanScope = .all
    var includeSimilarVideos = true
    var similarity: Similarity = .strict
    var includeSimilar = true
    var allowCloud = false
}

struct MediaItem: Identifiable, Codable, Equatable {
    let id: String
    let modified: Date?
    let created: Date?
    let width: Int
    let height: Int
    let duration: Double
    let favorite: Bool
    let video: Bool
    let live: Bool
    var exact: String?
    var bytes: Int64?
    var visual: UInt64?
    var visualDetail: Data?
    var videoFrames: [Data]?

    init(id: String, favorite: Bool = false, exact: String? = nil, visual: UInt64? = nil, visualDetail: Data? = nil) {
        self.id = id
        self.modified = nil
        self.created = nil
        self.width = 100
        self.height = 100
        self.duration = 0
        self.favorite = favorite
        self.video = false
        self.live = false
        self.exact = exact
        self.visual = visual
        self.visualDetail = visualDetail
    }

    init(asset: PHAsset) {
        id = asset.localIdentifier
        modified = asset.modificationDate
        created = asset.creationDate
        width = asset.pixelWidth
        height = asset.pixelHeight
        duration = asset.duration
        favorite = asset.isFavorite
        video = asset.mediaType == .video
        live = asset.mediaSubtypes.contains(.photoLive)
    }

    var pixels: Int64 { Int64(width) * Int64(height) }
    var aspect: Double { Double(width) / Double(max(1, height)) }
    func matches(_ other: MediaItem) -> Bool {
        modified != nil && modified == other.modified &&
        width == other.width && height == other.height &&
        duration == other.duration && video == other.video && live == other.live
    }

    static func preferred(_ a: MediaItem, _ b: MediaItem) -> Bool {
        if a.favorite != b.favorite { return a.favorite }
        if a.pixels != b.pixels { return a.pixels > b.pixels }
        if (a.bytes ?? 0) != (b.bytes ?? 0) { return (a.bytes ?? 0) > (b.bytes ?? 0) }
        if a.created != b.created { return (a.created ?? .distantFuture) < (b.created ?? .distantFuture) }
        return a.id < b.id
    }
}

struct DuplicateGroup: Identifiable, Codable {
    enum Kind: String, Codable { case exact = "Exact", similar = "Similar photo", similarVideo = "Similar video" }
    let kind: Kind
    let items: [MediaItem]
    var keeperID: String? = nil
    var id: String { kind.rawValue + ":" + items[0].id }
    var keeper: MediaItem { items.first { $0.id == keeperID } ?? items[0] }
    var candidates: [MediaItem] { items.filter { $0.id != keeper.id } }
    var orderedItems: [MediaItem] { [keeper] + candidates }

    enum SelectionMode {
        case exact, highConfidence, allSimilar
    }

    func eligible(_ mode: SelectionMode, protectFavorites: Bool = true) -> [MediaItem] {
        candidates.filter { item in
            guard !protectFavorites || !item.favorite else { return false }
            if kind == .exact { return true }
            switch mode {
            case .exact: return false
            case .highConfidence: return DuplicateMatcher.highConfidence(keeper, item)
            case .allSimilar: return true
            }
        }
    }
}

struct ScanProgress: Codable {
    var completed = 0
    var total = 0
    var unavailable = 0
    var stage = "Preparing library"
    var photos = 0
    var videos = 0
    var elapsed: Double = 0
}

struct ScanResult: Codable {
    let groups: [DuplicateGroup]
    let progress: ScanProgress
}

enum DuplicateMatcher {
    static func distance(_ a: UInt64, _ b: UInt64) -> Int {
        (a ^ b).nonzeroBitCount
    }

    static func smartSelection(_ groups: [DuplicateGroup], mode: DuplicateGroup.SelectionMode = .exact, protectFavorites: Bool = true) -> Set<String> {
        let protected = Set(groups.map { $0.keeper.id })
        return Set(groups.flatMap { $0.eligible(mode, protectFavorites: protectFavorites) }.map { $0.id }).subtracting(protected)
    }

    // A conservative heuristic, not proof of identical image content.
    static func highConfidence(_ a: MediaItem, _ b: MediaItem) -> Bool {
        guard !a.video, !b.video, !a.live, !b.live,
              visuallyMatches(a, b, mode: .strict),
              let ha = a.visual, let hb = b.visual, distance(ha, hb) <= 1,
              let x = a.visualDetail, let y = b.visualDetail,
              abs(log(a.aspect / b.aspect)) <= 0.015 else { return false }
        var total = 0
        var maximum = 0
        for (left, right) in zip(x, y) {
            let delta = abs(Int(left) - Int(right))
            total += delta
            maximum = max(maximum, delta)
        }
        return Double(total) / Double(detailBytes) <= 1.5 && maximum <= 16
    }

    // A hash hit is a candidate, never enough evidence on its own.
    static let detailSide = 24
    static let detailBytes = detailSide * detailSide * 3

    static func detailMatches(_ a: Data, _ b: Data, mode: Similarity) -> Bool {
        guard a.count == detailBytes, b.count == detailBytes else { return false }
        let meanLimit: Double
        let tileLimit: Double
        let changedLimit: Double
        switch mode {
        case .strict: (meanLimit, tileLimit, changedLimit) = (3.0, 10.0, 0.025)
        case .normal: (meanLimit, tileLimit, changedLimit) = (6.0, 18.0, 0.07)
        case .relaxed: (meanLimit, tileLimit, changedLimit) = (11.0, 30.0, 0.15)
        }
        return a.withUnsafeBytes { (left: UnsafeRawBufferPointer) in
            b.withUnsafeBytes { (right: UnsafeRawBufferPointer) in
                let x = left.bindMemory(to: UInt8.self)
                let y = right.bindMemory(to: UInt8.self)
                var total = 0
                var changed = 0
                // Check small spatial regions as well as the global average.
                // This catches different subjects on a nearly identical background.
                for tileY in stride(from: 0, to: detailSide, by: 4) {
                    for tileX in stride(from: 0, to: detailSide, by: 4) {
                        var tile = 0
                        for row in tileY..<(tileY + 4) {
                            for col in tileX..<(tileX + 4) {
                                let i = (row * detailSide + col) * 3
                                let red = abs(Int(x[i]) - Int(y[i]))
                                let green = abs(Int(x[i + 1]) - Int(y[i + 1]))
                                let blue = abs(Int(x[i + 2]) - Int(y[i + 2]))
                                tile += red + green + blue
                                if max(red, max(green, blue)) > 24 { changed += 1 }
                            }
                        }
                        if Double(tile) / 48.0 > tileLimit { return false }
                        total += tile
                    }
                }
                return Double(total) / Double(detailBytes) <= meanLimit &&
                    Double(changed) / Double(detailSide * detailSide) <= changedLimit
            }
        }
    }

    static func visuallyMatches(_ a: MediaItem, _ b: MediaItem, mode: Similarity) -> Bool {
        guard let ha = a.visual, let hb = b.visual,
              let da = a.visualDetail, let db = b.visualDetail,
              a.aspect > 0, b.aspect > 0,
              abs(log(a.aspect / b.aspect)) <= 0.04,
              distance(ha, hb) <= mode.threshold else { return false }
        return detailMatches(da, db, mode: mode)
    }

    static func frameCount(_ duration: Double) -> Int {
        // Nested sampling tiers preserve comparable timestamps across duration boundaries.
        if duration < 30 { return 7 }
        if duration < 120 { return 13 }
        return 25
    }

    static func videoMatches(_ a: MediaItem, _ b: MediaItem, mode: Similarity) -> Bool {
        guard a.video, b.video, a.duration.isFinite, b.duration.isFinite,
              a.duration > 0, b.duration > 0,
              abs(a.duration - b.duration) <= min(0.5, max(0.15, max(a.duration,b.duration) * 0.01)),
              a.aspect > 0, b.aspect > 0, abs(log(a.aspect / b.aspect)) <= 0.04,
              let x = a.videoFrames, let y = b.videoFrames,
              [7,13,25].contains(x.count), [7,13,25].contains(y.count) else { return false }
        let n = min(x.count, y.count)
        let stepX = (x.count - 1) / (n - 1)
        let stepY = (y.count - 1) / (n - 1)
        return (0..<n).allSatisfy { detailMatches(x[$0 * stepX], y[$0 * stepY], mode: mode) }
    }

    static func groups(_ items: [MediaItem], options: ScanOptions) throws -> [DuplicateGroup] {
        var exactBuckets = [String: [MediaItem]]()
        for item in items {
            if let hash = item.exact {
                exactBuckets[(item.video ? "v:" : "p:") + hash, default: []].append(item)
            }
        }
        var used = Set<String>()
        var result = [DuplicateGroup]()
        for bucket in exactBuckets.values where bucket.count > 1 {
            let sorted = bucket.sorted(by: MediaItem.preferred)
            used.formUnion(sorted.map { $0.id })
            result.append(DuplicateGroup(kind: .exact, items: sorted))
        }
        if options.includeSimilar {
            // Index only still photos with successful local fingerprints.
            // Exact groups and similar groups are intentionally disjoint.
            let candidates = items.filter {
                !used.contains($0.id) && !$0.video && !$0.live && $0.visual != nil && $0.visualDetail?.count == detailBytes
            }.sorted(by: MediaItem.preferred)
            let tree = HammingIndex()
            for (index, item) in candidates.enumerated() {
                if let hash = item.visual { tree.insert(hash, index: index) }
            }
            for (index, anchor) in candidates.enumerated() {
                try Task.checkCancellation()
                guard !used.contains(anchor.id), let hash = anchor.visual else { continue }
                let neighbors = tree.search(hash, radius: options.similarity.threshold)
                    .filter { $0 > index }.sorted()
                var group = [anchor]
                for otherIndex in neighbors {
                    let other = candidates[otherIndex]
                    guard !used.contains(other.id),
                          visuallyMatches(anchor, other, mode: options.similarity) else { continue }
                    // Every pair must pass, not just the keeper-to-candidate comparison.
                    // Identical detail vectors need no repeated expensive comparison.
                    guard group.dropFirst().allSatisfy({ member in
                        if member.visual == anchor.visual && member.visualDetail == anchor.visualDetail && member.width == anchor.width && member.height == anchor.height { return true }
                        return visuallyMatches(member, other, mode: options.similarity)
                    }) else { continue }
                    try Task.checkCancellation()
                    group.append(other)
                    used.insert(other.id)
                }
                if group.count > 1 {
                    used.insert(anchor.id)
                    result.append(DuplicateGroup(kind: .similar, items: group))
                }
            }
        }
        if options.includeSimilarVideos {
            let videos = items.filter { $0.video && !used.contains($0.id) && ($0.videoFrames?.count ?? 0) >= 7 }
                .sorted { $0.duration < $1.duration }
            for i in videos.indices {
                try Task.checkCancellation()
                let first = videos[i]
                guard !used.contains(first.id) else { continue }
                var members = [first]
                for j in (i + 1)..<videos.count {
                    let other = videos[j]
                    if other.duration - first.duration > 0.5 { break }
                    guard !used.contains(other.id),
                          members.allSatisfy({ videoMatches($0, other, mode: options.similarity) }) else { continue }
                    members.append(other)
                    used.insert(other.id)
                }
                if members.count > 1 {
                    used.insert(first.id)
                    result.append(DuplicateGroup(kind: .similarVideo, items: members.sorted(by: MediaItem.preferred)))
                }
            }
        }
        return result.sorted {
            if $0.kind != $1.kind { return $0.kind == .exact || ($0.kind == .similar && $1.kind == .similarVideo) }
            if $0.items.count != $1.items.count { return $0.items.count > $1.items.count }
            return $0.id < $1.id
        }
    }
}

// BK-tree: exact Hamming-radius queries without comparing every pair in typical libraries.
final class HammingIndex {
    private final class Node {
        let hash: UInt64
        var indices: [Int]
        var children = [Int: Node]()
        init(_ hash: UInt64, _ index: Int) {
            self.hash = hash
            indices = [index]
        }
    }
    private var root: Node?

    func insert(_ hash: UInt64, index: Int) {
        guard var node = root else { root = Node(hash, index); return }
        while true {
            let d = DuplicateMatcher.distance(hash, node.hash)
            if d == 0 { node.indices.append(index); return }
            if let next = node.children[d] { node = next }
            else { node.children[d] = Node(hash, index); return }
        }
    }

    func search(_ hash: UInt64, radius: Int) -> [Int] {
        guard let root = root else { return [] }
        var stack = [root]
        var result = [Int]()
        while let node = stack.popLast() {
            let d = DuplicateMatcher.distance(hash, node.hash)
            if d <= radius { result.append(contentsOf: node.indices) }
            for (edge, child) in node.children where abs(edge - d) <= radius {
                stack.append(child)
            }
        }
        return result
    }
}
