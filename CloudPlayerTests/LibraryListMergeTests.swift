import XCTest
@testable import CloudPlayer

final class LibraryListMergeTests: XCTestCase {
    private struct Item: Identifiable, Equatable { let id: Int }
    private func items(_ ids: [Int]) -> [Item] { ids.map(Item.init) }

    /// Issue #18: unliking left the track in Likes because a shorter fresh list was merged into the cache.
    func testRemovedItemDoesNotSurviveRefreshWhenListIsComplete() {
        let merged = LibraryListMerge.refreshTop(cached: items([1, 2, 3, 4]), fresh: items([1, 2, 4]), hasMorePages: false)
        XCTAssertEqual(merged, items([1, 2, 4]))
    }

    func testRemovedItemInsideFreshRangeIsDroppedButDeeperCacheKept() {
        // Fresh first page covers 1...5 with 3 unliked; 6...8 only exist in the cache so far.
        let merged = LibraryListMerge.refreshTop(cached: items([1, 2, 3, 4, 5, 6, 7, 8]), fresh: items([1, 2, 4, 5, 6]), hasMorePages: true)
        XCTAssertEqual(merged, items([1, 2, 4, 5, 6, 7, 8]))
    }

    func testNewItemsAtTopArePrepended() {
        let merged = LibraryListMerge.refreshTop(cached: items([1, 2, 3, 4]), fresh: items([9, 1, 2]), hasMorePages: true)
        XCTAssertEqual(merged, items([9, 1, 2, 3, 4]))
    }

    func testNoOverlapKeepsCacheAsTail() {
        let merged = LibraryListMerge.refreshTop(cached: items([1, 2]), fresh: items([7, 8]), hasMorePages: true)
        XCTAssertEqual(merged, items([7, 8, 1, 2]))
    }
}
