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

    func testThresholdOrder() {
        XCTAssertLessThan(Similarity.strict.threshold, Similarity.normal.threshold)
        XCTAssertLessThan(Similarity.normal.threshold, Similarity.relaxed.threshold)
    }
}
