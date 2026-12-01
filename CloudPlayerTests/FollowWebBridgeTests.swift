import WebKit
import XCTest
@testable import CloudPlayer

final class FollowWebBridgeTests: XCTestCase {
    /// WebKit's content-blocker regex dialect is restrictive (no `|`, limited quantifiers). A rule it
    /// rejects makes the whole list fail to compile and the bridge silently loads unfiltered.
    @MainActor
    func testContentRuleListCompiles() async throws {
        let store = try XCTUnwrap(WKContentRuleListStore.default())
        let id = "cp-follow-bridge-rules-test-\(UUID().uuidString)"
        let list = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: FollowWebBridge.ruleListJSON)
        XCTAssertNotNil(list)
        try? await store.removeContentRuleList(forIdentifier: id)
    }
}
