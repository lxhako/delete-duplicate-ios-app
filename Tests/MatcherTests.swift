import XCTest
@testable import DuplicateCleaner

final class MatcherTests: XCTestCase {
    func testDistance() {
        XCTAssertEqual(DuplicateMatcher.distance(0, UInt64.max), 64)
        XCTAssertEqual(DuplicateMatcher.distance(0b1010, 0b1110), 1)
        XCTAssertEqual(DuplicateMatcher.distance(42, 42), 0)
    }

    func testIndexMatchesBruteForce() {
        let hashes: [UInt64] = [0, 1, 2, 3, 7, 15, 255, 255, UInt64.max]
        let index = HammingIndex()
        for (i, hash) in hashes.enumerated() { index.insert(hash, index: i) }
        for target in hashes {
            for radius in 0...9 {
                let expected = hashes.indices.filter { DuplicateMatcher.distance(hashes[$0], target) <= radius }
                XCTAssertEqual(index.search(target, radius: radius).sorted(), expected)
            }
        }
    }

    func testIdenticalAndMinorColorChangesPassStrict() {
        let original = Data(repeating: 100, count: DuplicateMatcher.detailBytes)
        let compressed = Data(repeating: 102, count: DuplicateMatcher.detailBytes)
        XCTAssertTrue(DuplicateMatcher.detailMatches(original, original, mode: .strict))
        XCTAssertTrue(DuplicateMatcher.detailMatches(original, compressed, mode: .strict))
    }

    func testIdenticalBrightnessPatternsButDifferentColorsAreRejected() {
        let red = Data((0..<(DuplicateMatcher.detailSide * DuplicateMatcher.detailSide)).flatMap { _ in [UInt8(180), 40, 40] })
        let blue = Data((0..<(DuplicateMatcher.detailSide * DuplicateMatcher.detailSide)).flatMap { _ in [UInt8(40), 40, 180] })
        for mode in Similarity.allCases {
            XCTAssertFalse(DuplicateMatcher.detailMatches(red, blue, mode: mode))
        }
    }

    func testLocalSubjectDifferenceFailsStrictEvenWithSmallGlobalAverage() {
        let original = Data(repeating: 100, count: DuplicateMatcher.detailBytes)
        var changed = original
        for y in 8..<12 {
            for x in 8..<12 {
                let offset = (y * DuplicateMatcher.detailSide + x) * 3
                for channel in 0..<3 { changed[offset + channel] = 180 }
            }
        }
        XCTAssertFalse(DuplicateMatcher.detailMatches(original, changed, mode: .strict))
    }

    func testMissingDetailNeverMatches() {
        XCTAssertFalse(DuplicateMatcher.detailMatches(Data(), Data(), mode: .strict))
    }

    func testSelectionModesAndKeeperProtection() {
        let rgb = Data(repeating: 100, count: DuplicateMatcher.detailBytes)
        let close = Data(repeating: 101, count: DuplicateMatcher.detailBytes)
        let weaker = Data(repeating: 103, count: DuplicateMatcher.detailBytes)
        let keeper = MediaItem(id: "keep", visual: 0, visualDetail: rgb)
        let good = MediaItem(id: "good", visual: 0, visualDetail: close)
        let low = MediaItem(id: "low", visual: 0, visualDetail: weaker)
        let favorite = MediaItem(id: "favorite", favorite: true, visual: 0, visualDetail: rgb)
        var group = DuplicateGroup(kind: .similar, items: [keeper, good, low, favorite])
        XCTAssertEqual(DuplicateMatcher.smartSelection([group], mode: .exact), [])
        XCTAssertEqual(DuplicateMatcher.smartSelection([group], mode: .highConfidence), ["good"])
        XCTAssertEqual(DuplicateMatcher.smartSelection([group], mode: .allSimilar), ["good", "low"])
        group.keeperID = "good"
        XCTAssertEqual(DuplicateMatcher.smartSelection([group], mode: .allSimilar), ["keep", "low"])
        XCTAssertEqual(group.id, "Similar photo:keep")
    }

    func testExactSelectionProtectsFavorites() {
        let group = DuplicateGroup(kind: .exact, items: [
            MediaItem(id: "keeper", exact: "hash"),
            MediaItem(id: "favorite", favorite: true, exact: "hash"),
            MediaItem(id: "copy", exact: "hash")
        ])
        XCTAssertEqual(DuplicateMatcher.smartSelection([group], mode: .highConfidence), ["copy"])
    }

    func testSimilarVideoBulkSelection() {
        let group = DuplicateGroup(kind: .similarVideo, items: [
            MediaItem(id: "keeper"), MediaItem(id: "copy"), MediaItem(id: "favorite", favorite: true)
        ])
        XCTAssertEqual(DuplicateMatcher.smartSelection([group], mode: .allSimilar), ["copy"])
        XCTAssertEqual(DuplicateMatcher.smartSelection([group], mode: .allSimilar, protectFavorites: false), ["copy", "favorite"])
        XCTAssertEqual(DuplicateMatcher.smartSelection([group], mode: .exact), [])
        XCTAssertEqual(DuplicateMatcher.frameCount(5), 7)
        XCTAssertEqual(DuplicateMatcher.frameCount(60), 13)
        XCTAssertEqual(DuplicateMatcher.frameCount(180), 25)
    }

    func testThresholdOrder() {
        XCTAssertLessThan(Similarity.strict.threshold, Similarity.normal.threshold)
        XCTAssertLessThan(Similarity.normal.threshold, Similarity.relaxed.threshold)
    }
}
