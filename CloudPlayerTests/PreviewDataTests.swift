import XCTest
@testable import CloudPlayer

/// SwiftUI previews build on `PreviewData`; if its JSON stops decoding (a model changed), every
/// preview crashes in the canvas. Catch that here instead.
@MainActor
final class PreviewDataTests: XCTestCase {
    func testSampleContentDecodes() {
        XCTAssertGreaterThanOrEqual(PreviewData.tracks.count, 6)
        XCTAssertTrue(PreviewData.tracks.allSatisfy { $0.artworkURL != nil && $0.waveformURL != nil && $0.user != nil })
        XCTAssertTrue(PreviewData.lineArtTrack.title.contains("Exhale"))
        XCTAssertGreaterThan(PreviewData.longTrack.durationSeconds, 1_800)
        XCTAssertEqual(PreviewData.comments.count, 4)
        XCTAssertNotNil(PreviewData.comments.first?.createdAt.flatMap(SCDateParser.parse))
        XCTAssertEqual(PreviewData.playlist.hydratedTracks.count, PreviewData.tracks.count)
    }

    func testPreviewControllerHasPausedQueue() {
        let app = AppController.preview()
        XCTAssertEqual(app.audio.currentTrack?.id, PreviewData.track.id)
        XCTAssertFalse(app.audio.isPlaying)
        XCTAssertEqual(app.audio.position, 95)
        XCTAssertEqual(app.audio.queue.upcomingCount, PreviewData.tracks.count - 1)

        XCTAssertNil(AppController.preview(nowPlaying: nil).audio.currentTrack)
    }
}
