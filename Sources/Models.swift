import Foundation
import Photos

enum Similarity: String, CaseIterable, Identifiable {
    case strict = "Strict", normal = "Normal", relaxed = "Relaxed"
    var id: String { rawValue }
    var threshold: Int {
        switch self {
        case .strict: return 3
        case .normal: return 6
        case .relaxed: return 9
        }
    }
}

struct ScanOptions {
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

struct DuplicateGroup: Identifiable {
    enum Kind: String { case exact = "Exact", similar = "Similar photo" }
    let kind: Kind
    let items: [MediaItem]
    var id: String { kind.rawValue + ":" + items[0].id }
    var keeper: MediaItem { items[0] }
    var candidates: [MediaItem] { Array(items.dropFirst()) }
}

struct ScanProgress {
    var completed = 0
    var total = 0
    var unavailable = 0
    var stage = "Preparing library"
}

struct ScanResult {
    let groups: [DuplicateGroup]
    let progress: ScanProgress
}

enum DuplicateMatcher {
    static func distance(_ a: UInt64, _ b: UInt64) -> Int {
        (a ^ b).nonzeroBitCount
    }

    static func smartSelection(_ groups: [DuplicateGroup], includeSimilar: Bool = false) -> Set<String> {
        Set(groups.filter { $0.kind == .exact || includeSimilar }
            .flatMap { $0.candidates }.filter { !$0.favorite }.map { $0.id })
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
                !used.contains($0.id) && !$0.video && !$0.live && $0.visual != nil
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
                          abs(log(anchor.aspect / other.aspect)) <= 0.08 else { continue }
                    // Require a match with the keeper, not a transitive chain.
                    group.append(other)
                    used.insert(other.id)
                }
                if group.count > 1 {
                    used.insert(anchor.id)
                    result.append(DuplicateGroup(kind: .similar, items: group))
                }
            }
        }
        return result.sorted {
            if $0.kind != $1.kind { return $0.kind == .exact }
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
