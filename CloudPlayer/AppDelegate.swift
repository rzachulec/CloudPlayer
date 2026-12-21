import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSMenuItemValidation {
    let app = AppController()
    private var mainWindow: NSWindow!
    private var focusWindow: FocusOverlayWindow?
    private var miniPanel: NSPanel!
    private var statusItem: NSStatusItem!
    private var keyMonitor: Any?
    /// Set while leaving fullscreen on the way into the mini player; finished in `windowDidExitFullScreen`.
    private var miniAfterFullScreenExit = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildMainMenu()
        buildMainWindow()
        buildMiniPanel()
        buildStatusItem()
        installSpacebarShortcut()
        app.onFocusOverlayChanged = { [weak self] visible in
            if visible {
                self?.showFocusOverlay()
            } else {
                self?.hideFocusOverlay()
            }
        }
        app.start()
        showMain()
    }

    private func installSpacebarShortcut() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  self.app.sessionStore.state == .signedIn else {
                return event
            }
            if event.keyCode == 53, self.app.isFocusMode { // Escape exits Focus Mode
                self.app.exitFocusMode()
                return nil
            }
            guard event.keyCode == 49 else { return event } // Space
            if let responder = event.window?.firstResponder, responder is NSTextView || responder is NSTextField {
                return event
            }
            self.app.audio.togglePlayPause()
            return nil
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !mainWindow.isVisible { exitMini() }
        return true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === mainWindow {
            NSApp.terminate(nil)
        } else {
            sender.orderOut(nil)
            if sender === miniPanel {
                miniPanel.contentView = nil
            }
        }
        return false
    }

    func windowDidMiniaturize(_ notification: Notification) {
        if notification.object as? NSWindow === mainWindow {
            syncMainWindowVisibility()
        }
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        if notification.object as? NSWindow === mainWindow {
            syncMainWindowVisibility()
        }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if notification.object as? NSWindow === mainWindow {
            syncMainWindowVisibility()
        } else if notification.object as? NSWindow === miniPanel {
            syncMiniPanelVisibility()
        }
    }

    func applicationDidHide(_ notification: Notification) {
        app.isMainWindowVisible = false
        app.isMiniPanelVisible = false
    }

    func applicationDidUnhide(_ notification: Notification) {
        syncMainWindowVisibility()
        syncMiniPanelVisibility()
    }

    private func syncMainWindowVisibility() {
        let visible = mainWindow.isVisible
            && !mainWindow.isMiniaturized
            && mainWindow.occlusionState.contains(.visible)
        if app.isMainWindowVisible != visible {
            app.isMainWindowVisible = visible
        }
    }

    private func syncMiniPanelVisibility() {
        let visible = miniPanel.isVisible && miniPanel.occlusionState.contains(.visible)
        if app.isMiniPanelVisible != visible {
            app.isMiniPanelVisible = visible
        }
    }

    func windowDidResize(_ notification: Notification) {
        guard notification.object as? NSWindow === mainWindow,
              let fw = focusWindow, fw.isVisible else { return }
        fw.setFrame(mainWindow.frame, display: true)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        if let fw = focusWindow, fw.isVisible {
            fw.setFrame(mainWindow.frame, display: true)
        }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        if let fw = focusWindow, fw.isVisible {
            fw.setFrame(mainWindow.frame, display: true)
        }
        if miniAfterFullScreenExit {
            miniAfterFullScreenExit = false
            enterMini()
        }
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        miniAfterFullScreenExit = false
    }

    func applicationWillTerminate(_ notification: Notification) {
        app.shutdown()
    }

    // MARK: Windows

    private func buildMainWindow() {
        let root = NativeRootView(
            app: app,
            onMini: { [weak self] in self?.enterMini() },
            onSignOut: { [weak self] in self?.signOut(nil) }
        )
        let host = NSHostingController(rootView: root)
        host.sceneBridgingOptions = [.toolbars]
        host.sizingOptions = [.minSize]

        let w = NSWindow(contentViewController: host)
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        w.title = "CloudPlayer"
        w.titleVisibility = .hidden
        w.toolbarStyle = .unified
        w.setContentSize(Self.standardContentSize)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        w.setFrameAutosaveName("MainWindowNative")
        mainWindow = w
    }

    static let standardContentSize = NSSize(width: 1120, height: 760)

    private func buildMiniPanel() {
        let p = NativeMiniPanel(
            contentRect: NSRect(x: 0, y: 0, width: NativeMiniPlayerView.width, height: 150),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isMovableByWindowBackground = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.delegate = self

        p.setContentSize(NativeMiniPlayerView.size(cover: UserDefaults.standard.bool(forKey: "miniPlayerCoverMode")))
        p.invalidateShadow()

        if !p.setFrameUsingName("MiniPlayerV2"), let screen = NSScreen.main?.visibleFrame {
            p.setFrameOrigin(NSPoint(x: screen.maxX - p.frame.width - 16, y: screen.maxY - p.frame.height - 16))
        }
        p.setFrameAutosaveName("MiniPlayerV2")
        miniPanel = p
    }

    private func mountMiniContentIfNeeded() {
        guard !(miniPanel.contentView is NSHostingView<NativeMiniPlayerView>) else { return }
        let host = NSHostingView(rootView: NativeMiniPlayerView(
            app: app,
            onExpand: { [weak self] in self?.exitMini() },
            onFocus: { [weak self] in self?.enterFocusFromMini() },
            onResize: { [weak self] size in self?.resizeMini(to: size) }
        ))
        // The view sizes the panel itself (compact ↔ cover), keeping the top edge in place.
        host.sizingOptions = []
        miniPanel.contentView = host
        miniPanel.invalidateShadow()
    }

    /// Resizes the mini panel to `size`, growing / shrinking downward from its top edge
    /// and nudged back on screen if the cover layout would spill off the bottom.
    private func resizeMini(to size: CGSize) {
        guard let p = miniPanel else { return }
        var frame = p.frame
        if frame.size != size {
            frame.origin.y = frame.maxY - size.height
            frame.size = size
            if let visible = (p.screen ?? NSScreen.main)?.visibleFrame, frame.minY < visible.minY {
                frame.origin.y = visible.minY
            }
            p.setFrame(frame, display: true)
        }
        p.invalidateShadow()
    }

    private func showFocusOverlay() {
        let isFullScreen = mainWindow.styleMask.contains(.fullScreen)
        let fw: FocusOverlayWindow
        if let existing = focusWindow {
            fw = existing
        } else {
            fw = FocusOverlayWindow(
                contentRect: mainWindow.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            fw.isOpaque = false
            fw.backgroundColor = .clear
            fw.hasShadow = false
            fw.isReleasedWhenClosed = false
            fw.isMovableByWindowBackground = true
            fw.collectionBehavior = [.fullScreenAuxiliary]
            focusWindow = fw
        }
        let cornerRadius: CGFloat = isFullScreen ? 0 : 16
        fw.contentView = NSHostingView(rootView: FocusModeView(
            app: app,
            cornerRadius: cornerRadius,
            hostWindow: mainWindow,
            onMini: { [weak self] in self?.enterMini() }
        ))
        fw.setFrame(mainWindow.frame, display: true)
        if fw.parent !== mainWindow {
            mainWindow.addChildWindow(fw, ordered: .above)
        }
        fw.makeKeyAndOrderFront(nil)
    }

    private func hideFocusOverlay() {
        guard let fw = focusWindow else { return }
        if fw.parent === mainWindow {
            mainWindow.removeChildWindow(fw)
        }
        fw.orderOut(nil)
        fw.contentView = nil
        if mainWindow.isVisible {
            mainWindow.makeKeyAndOrderFront(nil)
        }
    }

    private func enterMini() {
        app.exitFocusMode(immediate: true)
        hideFocusOverlay()
        // Hiding a fullscreen window would leave an empty fullscreen Space behind,
        // so leave fullscreen first and switch to the mini player once that finishes.
        if mainWindow.styleMask.contains(.fullScreen) {
            guard !miniAfterFullScreenExit else { return }
            miniAfterFullScreenExit = true
            mainWindow.toggleFullScreen(nil)
            return
        }
        app.isMainWindowVisible = false
        mainWindow.orderOut(nil)
        app.isMiniPanelVisible = true
        mountMiniContentIfNeeded()
        miniPanel.orderFrontRegardless()
    }

    private func exitMini() {
        app.isMiniPanelVisible = false
        miniPanel.orderOut(nil)
        miniPanel.contentView = nil
        showMain()
    }

    private func enterFocusFromMini() {
        guard app.audio.hasTrack else { return }
        app.isMiniPanelVisible = false
        miniPanel.orderOut(nil)
        miniPanel.contentView = nil
        app.isMainWindowVisible = true
        mainWindow.orderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        app.enterFocusMode()
    }

    // MARK: Actions

    @objc func toggleFocus(_ sender: Any?) {
        if app.isFocusMode {
            app.exitFocusMode()
        } else if miniPanel.isVisible {
            enterFocusFromMini()
        } else {
            app.enterFocusMode()
        }
    }
    @objc func toggleMini(_ sender: Any?) { miniPanel.isVisible ? exitMini() : enterMini() }
    @objc func showMain(_ sender: Any? = nil) {
        if app.isFocusMode {
            app.exitFocusMode()
        }
        if miniPanel.isVisible {
            app.isMiniPanelVisible = false
            miniPanel.orderOut(nil)
            miniPanel.contentView = nil
        }
        app.isMainWindowVisible = true
        mainWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc func playPause(_ sender: Any?) { app.audio.togglePlayPause() }
    @objc func nextTrack(_ sender: Any?) { app.audio.next() }
    @objc func previousTrack(_ sender: Any?) { app.audio.previous() }
    @objc func toggleLike(_ sender: Any?) { app.toggleLikeCurrentTrack() }
    @objc func toggleShuffle(_ sender: Any?) { app.audio.toggleShuffle() }
    @objc func cycleRepeat(_ sender: Any?) { app.audio.cycleRepeat() }
    @objc func back(_ sender: Any?) { app.router.goBack() }
    @objc func forward(_ sender: Any?) { app.router.goForward() }
    @objc func openSettings(_ sender: Any?) {
        showMain()
        app.router.navigate(to: .settings)
    }

    @objc func checkForUpdates(_ sender: Any?) {
        showMain()
        let updater = app.updater
        guard updater.isSupported else {
            showUpdateAlert("Updates aren't available for this build",
                            "This is a development build. Install CloudPlayer with install.sh to get automatic updates.")
            return
        }
        Task {
            await updater.check(userInitiated: true)
            // An available update shows in the sidebar toast; otherwise say what happened.
            switch updater.phase {
            case .upToDate:
                showUpdateAlert("CloudPlayer is up to date", "You're running \(updater.build.displayVersion).")
            case .failed(let message):
                showUpdateAlert("Couldn't check for updates", message)
            default:
                break
            }
        }
    }

    private func showUpdateAlert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    @objc func toggleSidebarColumn(_ sender: Any?) {
        showMain()
        NotificationCenter.default.post(name: .cpToggleSidebar, object: nil)
    }

    @objc func focusSearch(_ sender: Any?) {
        showMain()
        NotificationCenter.default.post(name: .cpFocusSearch, object: nil)
    }

    @objc func goToSection(_ sender: NSMenuItem) {
        showMain()
        let items = NativeSidebarItem.allCases
        if items.indices.contains(sender.tag) {
            app.router.selectSidebar(items[sender.tag])
        }
    }

    @objc func signOut(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Sign out of SoundCloud?"
        alert.informativeText = "This clears CloudPlayer's saved SoundCloud session."
        alert.addButton(withTitle: "Sign Out")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            if miniPanel.isVisible { exitMini() }
            app.signOut()
        }
    }

    // MARK: Menus

    private func item(
        _ title: String,
        _ action: Selector?,
        _ key: String = "",
        _ mods: NSEvent.ModifierFlags = .command,
        target: AnyObject? = nil
    ) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        i.target = target
        return i
    }

    private func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let m = NSMenu(title: title)
        items.forEach(m.addItem)
        top.submenu = m
        return top
    }

    private func buildMainMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(submenu("CloudPlayer", [
            item("About CloudPlayer", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("Check for Updates…", #selector(checkForUpdates(_:)), target: self),
            .separator(),
            item("Settings…", #selector(openSettings(_:)), ",", target: self),
            item("Sign Out…", #selector(signOut(_:)), target: self),
            .separator(),
            item("Hide CloudPlayer", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit CloudPlayer", #selector(NSApplication.terminate(_:)), "q"),
        ]))
        menu.addItem(submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            item("Search", #selector(focusSearch(_:)), "f", target: self),
        ]))
        menu.addItem(submenu("View", [
            item("Toggle Sidebar", #selector(toggleSidebarColumn(_:)), "s", [.command, .control], target: self),
            .separator(),
            item("Focus Mode", #selector(toggleFocus(_:)), "f", [.command, .shift], target: self),
            item("Mini Player", #selector(toggleMini(_:)), "m", [.command, .shift], target: self),
        ]))
        var go: [NSMenuItem] = [
            item("Back", #selector(back(_:)), "[", target: self),
            item("Forward", #selector(forward(_:)), "]", target: self),
            .separator(),
        ]
        for (i, section) in NativeSidebarItem.allCases.enumerated() {
            let mi = item(section.title, #selector(goToSection(_:)), "\(i + 1)", target: self)
            mi.tag = i
            go.append(mi)
        }
        menu.addItem(submenu("Go", go))
        menu.addItem(submenu("Controls", [
            item("Play/Pause", #selector(playPause(_:)), "p", target: self),
            item("Next", #selector(nextTrack(_:)), String(UnicodeScalar(NSRightArrowFunctionKey)!), [.command, .option], target: self),
            item("Previous", #selector(previousTrack(_:)), String(UnicodeScalar(NSLeftArrowFunctionKey)!), [.command, .option], target: self),
            item("Like", #selector(toggleLike(_:)), "l", target: self),
            .separator(),
            item("Shuffle", #selector(toggleShuffle(_:)), "s", [.command, .option], target: self),
            item("Repeat", #selector(cycleRepeat(_:)), "r", [.command, .option], target: self),
        ]))
        let window = submenu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
            .separator(),
            item("Show Main Window", #selector(showMain(_:)), "0", target: self),
        ])
        NSApp.windowsMenu = window.submenu
        menu.addItem(window)
        return menu
    }

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "music.note", accessibilityDescription: "CloudPlayer")
        let m = NSMenu()
        m.delegate = self
        statusItem.menu = m
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleFocus(_:)) {
            menuItem.title = app.isFocusMode ? "Exit Focus Mode" : "Focus Mode"
            return app.sessionStore.state == .signedIn && (app.isFocusMode || app.audio.hasTrack)
        }
        return true
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusItem.menu else { return }
        menu.removeAllItems()
        let audio = app.audio
        if let track = audio.currentTrack {
            let now = NSMenuItem(title: "\(track.title) — \(track.artistName)", action: nil, keyEquivalent: "")
            now.isEnabled = false
            menu.addItem(now)
            menu.addItem(.separator())
        }
        menu.addItem(item(audio.isPlaying ? "Pause" : "Play", #selector(playPause(_:)), target: self))
        menu.addItem(item("Next", #selector(nextTrack(_:)), target: self))
        menu.addItem(item("Previous", #selector(previousTrack(_:)), target: self))
        menu.addItem(item(app.isCurrentTrackLiked() ? "Unlike" : "Like", #selector(toggleLike(_:)), target: self))
        menu.addItem(.separator())
        menu.addItem(item(app.isFocusMode ? "Exit Focus Mode" : "Focus Mode", #selector(toggleFocus(_:)), target: self))
        menu.addItem(item(miniPanel.isVisible ? "Hide Mini Player" : "Mini Player", #selector(toggleMini(_:)), target: self))
        menu.addItem(item("Show Main Window", #selector(showMain(_:)), target: self))
        menu.addItem(.separator())
        menu.addItem(item("Quit", #selector(NSApplication.terminate(_:))))
    }
}

private final class NativeMiniPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    /// The panel is non-activating, so a click alone leaves another app's menu bar up.
    /// Activate CloudPlayer on any click so its menu bar comes back; the click itself
    /// still goes through to the control underneath, so play/skip work on the first click.
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if !NSApp.isActive {
                NSApp.activate()
                makeKey()
            }
        default:
            break
        }
        super.sendEvent(event)
    }
}

private final class FocusOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
