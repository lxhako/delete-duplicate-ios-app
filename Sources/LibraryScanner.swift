import Foundation
import Photos
import CryptoKit
import UIKit
import AVFoundation

// Stream original resources so large videos do not have to fit in memory.
private final class HashAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var hash = SHA256()
    private var count: Int64 = 0
    func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        hash.update(data: data)
        count += Int64(data.count)
    }
    func finish() -> (String, Int64) {
        lock.lock()
        defer { lock.unlock() }
        return (hash.finalize().map { String(format: "%02x", $0) }.joined(), count)
    }
}

enum Fingerprints {
    static func exact(_ asset: PHAsset, cloud: Bool) async throws -> (String, Int64)? {
        let resources = PHAssetResource.assetResources(for: asset)
        guard !resources.isEmpty else { return nil }
        var hashes = [String]()
        var total: Int64 = 0
        for resource in resources {
            try Task.checkCancellation()
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = cloud
            let accumulator = HashAccumulator()
            let part: (String, Int64)? = await withCheckedContinuation { continuation in
                PHAssetResourceManager.default().requestData(
                    for: resource, options: options,
                    dataReceivedHandler: { accumulator.append($0) },
                    completionHandler: { error in
                        continuation.resume(returning: error == nil ? accumulator.finish() : nil)
                    })
            }
            // Never treat a partially accessible asset as an exact duplicate.
            guard let (digest, count) = part, count > 0 else { return nil }
            hashes.append("\(resource.type.rawValue):\(digest)")
            total += count
        }
        let signature = hashes.sorted().joined(separator: "|")
        return (SHA256.hash(data: Data(signature.utf8)).map { String(format: "%02x", $0) }.joined(), total)
    }

    static func video(_ asset: PHAsset, cloud: Bool) async throws -> [Data]? {
        guard asset.duration.isFinite, asset.duration > 0 else { return nil }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = cloud
        options.version = .current
        let avAsset: AVAsset? = await withCheckedContinuation { continuation in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { value, _, _ in
                continuation.resume(returning: value)
            }
        }
        guard let avAsset else { return nil }
        let generator = AVAssetImageGenerator(asset: avAsset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 160)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)
        var frames = [Data]()
        let count = DuplicateMatcher.frameCount(asset.duration)
        for index in 0..<count {
            let fraction = 0.05 + 0.90 * Double(index) / Double(count - 1)
            try Task.checkCancellation()
            let time = CMTime(seconds: asset.duration * fraction, preferredTimescale: 600)
            guard let frame = try? await generator.image(at: time),
                  let detail = autoreleasepool(invoking: { signature(UIImage(cgImage: frame.image))?.1 }) else { return nil }
            frames.append(detail)
        }
        return frames
    }

    static func visual(_ asset: PHAsset, cloud: Bool) -> (UInt64, Data)? {
        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.isNetworkAccessAllowed = cloud
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.version = .current
        var thumbnail: UIImage?
        PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 128, height: 128),
            contentMode: .aspectFit, options: options) { image, info in
                if (info?[PHImageResultIsDegradedKey] as? Bool) != true {
                    thumbnail = image
                }
            }
        guard let thumbnail else { return nil }
        return signature(thumbnail)
    }

    private static func signature(_ thumbnail: UIImage) -> (UInt64, Data)? {
        // Render UIImage orientation before calculating a 64-bit difference hash.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let side = DuplicateMatcher.detailSide
        let rendered = UIGraphicsImageRenderer(size: CGSize(width: CGFloat(side), height: CGFloat(side)), format: format)
            .image { context in
                UIColor.white.setFill()
                context.fill(CGRect(x: 0, y: 0, width: CGFloat(side), height: CGFloat(side)))
                thumbnail.draw(in: CGRect(x: 0, y: 0, width: CGFloat(side), height: CGFloat(side)))
            }
        guard let cgImage = rendered.cgImage else { return nil }
        var pixels = [UInt8](repeating: 0, count: 72)
        let valid = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 9, height: 8,
                bitsPerComponent: 8, bytesPerRow: 9, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 9, height: 8))
            return true
        }
        guard valid else { return nil }
        var hash: UInt64 = 0
        for y in 0..<8 {
            for x in 0..<8 {
                hash <<= 1
                if pixels[y * 9 + x] > pixels[y * 9 + x + 1] { hash |= 1 }
            }
        }
        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        let rgbValid = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: buffer.baseAddress, width: side, height: side,
                    bitsPerComponent: 8, bytesPerRow: side * 4, space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(side), height: CGFloat(side)))
            return true
        }
        guard rgbValid else { return nil }
        var detail = Data(capacity: DuplicateMatcher.detailBytes)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            detail.append(rgba[i])
            detail.append(rgba[i + 1])
            detail.append(rgba[i + 2])
        }
        return (hash, detail)
    }
}

actor LibraryScanner {
    private var paused = false
    private let cacheURL: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("duplicate-fingerprints-v1.json")

    func setPaused(_ value: Bool) { paused = value }
    func clearCache() throws {
        if let url = cacheURL, FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    func scan(options: ScanOptions,
              progress: @escaping @Sendable (ScanProgress) async -> Void) async throws -> ScanResult {
        paused = false
        let fetchOptions = PHFetchOptions()
        fetchOptions.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
            PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        if options.scope == .photos { fetchOptions.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue) }
        if options.scope == .videos { fetchOptions.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue) }
        let assets = PHAsset.fetchAssets(with: fetchOptions)
        let started = Date()
        var state = ScanProgress(total: assets.count, stage: "Scanning photos and videos")
        var cache = [String: MediaItem]()
        if let url = cacheURL, let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: MediaItem].self, from: data) {
            cache = decoded
        }
        var current = [MediaItem]()
        defer {
            if let url = cacheURL, let data = try? JSONEncoder().encode(cache) {
                try? data.write(to: url, options: .atomic)
            }
        }
        await progress(state)
        for index in 0..<assets.count {
            try Task.checkCancellation()
            while paused {
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            let asset = assets.object(at: index)
            var item = MediaItem(asset: asset)
            if let old = cache[item.id], item.matches(old) {
                item.exact = old.exact
                item.bytes = old.bytes
                item.visual = old.visual
                item.visualDetail = old.visualDetail
                item.videoFrames = old.videoFrames
            }
            if item.exact == nil, let (digest, bytes) = try await Fingerprints.exact(asset, cloud: options.allowCloud) {
                item.exact = digest
                item.bytes = bytes
            }
            if options.includeSimilar && !item.video && !item.live &&
                (item.visual == nil || item.visualDetail?.count != DuplicateMatcher.detailBytes) {
                // Legacy cache contains the exact hash but not the new RGB signature.
                item.visual = nil
                item.visualDetail = nil
                if let (hash, detail) = autoreleasepool(invoking: { Fingerprints.visual(asset, cloud: options.allowCloud) }) {
                    item.visual = hash
                    item.visualDetail = detail
                }
            }
            if item.video && options.includeSimilarVideos && item.videoFrames?.count != DuplicateMatcher.frameCount(item.duration) {
                item.videoFrames = try await Fingerprints.video(asset, cloud: options.allowCloud)
            }
            if item.video { state.videos += 1 } else { state.photos += 1 }
            if (item.video && options.includeSimilarVideos && item.videoFrames?.count != DuplicateMatcher.frameCount(item.duration)) || item.exact == nil || (options.includeSimilar && !item.video && !item.live &&
                (item.visual == nil || item.visualDetail?.count != DuplicateMatcher.detailBytes)) {
                state.unavailable += 1
            }
            cache[item.id] = item
            current.append(item)
            state.completed = index + 1
            state.elapsed = Date().timeIntervalSince(started)
            if index % 10 == 0 || state.completed == state.total { await progress(state) }
            if index % 100 == 0, let url = cacheURL, let data = try? JSONEncoder().encode(cache) {
                try? data.write(to: url, options: .atomic)
            }
        }
        if options.scope == .all { cache = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) }) }
        try Task.checkCancellation()
        state.stage = "Grouping duplicates"
        await progress(state)
        let groups = try DuplicateMatcher.groups(current, options: options)
        state.stage = "Scan complete"
        state.elapsed = Date().timeIntervalSince(started)
        await progress(state)
        return ScanResult(groups: groups, progress: state)
    }
}
