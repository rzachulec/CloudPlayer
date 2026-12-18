import AppKit
import Foundation
import XCTest
@testable import CloudPlayer

final class CacheAndRouterTests: XCTestCase {
    func testAPICacheMemoryAndDiskRoundTrip() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cloudplayer-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = APICache(directory: dir)
        let tracks = [SCTrack(id: 1, title: "Alpha", duration: 100_000), SCTrack(id: 2, title: "Beta", duration: 200_000)]

        await cache.save(tracks, key: "likes:42")
        let loaded = await cache.load([SCTrack].self, key: "likes:42")
        XCTAssertEqual(loaded?.map(\.id), [1, 2])

        // Re-instantiate pointing at same disk dir to verify disk persistence
        let coldCache = APICache(directory: dir)
        let fromDisk = await coldCache.load([SCTrack].self, key: "likes:42")
        XCTAssertEqual(fromDisk?.map(\.title), ["Alpha", "Beta"])

        await coldCache.clearAll()
        let afterClear = await coldCache.load([SCTrack].self, key: "likes:42")
        XCTAssertNil(afterClear)
    }

    func testWaveformDownsampling() {
        let wf = SCWaveform(width: 1800, height: 140, samples: Array(repeating: 70, count: 1000))
        let bars = wf.normalizedBars(count: 100)
        XCTAssertEqual(bars.count, 100)
        XCTAssertEqual(bars[0], 0.5, accuracy: 0.001)
    }

    @MainActor
    func testAppRouterNavigationStack() {
        let router = AppRouter(initial: .likes)
        XCTAssertFalse(router.canGoBack)
        XCTAssertFalse(router.canGoForward)
        XCTAssertEqual(router.selectedSidebar, .likes)

        router.selectSidebar(.home)
        XCTAssertEqual(router.current, .home)
        XCTAssertTrue(router.canGoBack)

        router.search("dnb")
        XCTAssertEqual(router.current, .search("dnb"))
        XCTAssertNil(router.selectedSidebar)

        router.goBack()
        XCTAssertEqual(router.current, .home)
        XCTAssertTrue(router.canGoForward)

        router.goForward()
        XCTAssertEqual(router.current, .search("dnb"))
        XCTAssertFalse(router.canGoForward)

        // Navigating to a new route clears forward stack
        router.goBack()
        router.selectSidebar(.history)
        XCTAssertFalse(router.canGoForward)
        XCTAssertEqual(router.current, .history)
    }

    @MainActor
    func testHashtagNormalizationAndSearchRouting() {
        XCTAssertEqual(HashtagButton.normalize("Electronic"), "Electronic")
        XCTAssertEqual(HashtagButton.normalize("#Drum & Bass"), "Drum & Bass")
        XCTAssertEqual(HashtagButton.normalize("  ##ambient  "), "ambient")
        XCTAssertEqual(HashtagButton.normalize("  #  "), "")
        XCTAssertEqual(HashtagButton.normalize(""), "")

        let router = AppRouter(initial: .likes)
        router.search(HashtagButton.normalize("#Deep House"))
        XCTAssertEqual(router.current, .search("Deep House"))
        XCTAssertTrue(router.canGoBack)
    }

    @MainActor
    func testFocusBackdropCacheStoresAndClearsCoverAtlas() async {
        let cache = FocusBackdropCache()
        let url = URL(string: "https://example.com/art-\(UUID().uuidString).jpg")!
        XCTAssertNil(cache.cachedAtlas(for: url))

        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 64 * 4,
            space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let cg = ctx.makeImage()!
        let image = NSImage(cgImage: cg, size: NSSize(width: 64, height: 64))

        let built = await cache.atlas(for: url, source: image)
        XCTAssertNotNil(built)
        XCTAssertEqual(built?.width, 64)
        XCTAssertNotNil(cache.cachedAtlas(for: url))
        XCTAssertEqual(cache.cachedAtlas(for: url)?.width, built?.width)

        cache.removeAll()
        XCTAssertNil(cache.cachedAtlas(for: url))
    }
}
