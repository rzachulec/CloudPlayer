import AppKit

/// Unit tests are hosted inside the app. When XCTest launches us, run a bare NSApplication: no
/// windows, status item, WebKit sign-in sheet or network, so the test runner can attach quickly
/// (on slower CI runners the full UI launch made it time out with "test runner hung").
private let isHostingUnitTests: Bool = {
    let env = ProcessInfo.processInfo.environment
    return env["XCTestConfigurationFilePath"] != nil
        || env["XCTestBundlePath"] != nil
        || env["XCTestSessionIdentifier"] != nil
}()

/// Xcode's preview canvas, should it launch the app itself (with the debug dylib it shouldn't):
/// no app delegate, so no sign-in, restored playback, windows or status item behind the previews.
private let isRunningForPreviews = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"

MainActor.assumeIsolated {
    let app = NSApplication.shared
    if isHostingUnitTests {
        app.setActivationPolicy(.prohibited)
        app.run()
    } else if isRunningForPreviews {
        app.run()
    } else {
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}
