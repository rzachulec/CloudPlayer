import NukeUI
import SwiftUI

struct iOSRootView: View {
    let controller: AppController

    @State private var nav = iOSNavCoordinator()

    var body: some View {
        Group {
            switch controller.sessionStore.state {
            case .unknown:
                ProgressView("Loading…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .signedOut:
                iOSLoginView(errorMessage: controller.lastError) { session in
                    controller.handleAuthenticated(session)
                }
            case .signedIn:
                signedInTabs
                    .task(id: controller.audio.currentTrack?.id) {
                        iOSFoldBackdropRenderer.prewarm(
                            artworkURL: controller.audio.currentTrack?.resolvedArtworkURL(size: .large)
                        )
                    }
            }
        }
        .overlay(alignment: .top) {
            if let toast = controller.toast {
                toastView(toast)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: controller.toast)
        .fullScreenCover(isPresented: $nav.showNowPlaying) {
            iOSNowPlayingSheet(controller: controller, nav: nav)
                .presentationBackground(.clear)
        }
        .sheet(isPresented: $nav.showSettings) {
            iOSSettingsView(controller: controller)
        }
        .sheet(item: $nav.addToPlaylistTrack) { track in
            iOSAddToPlaylistSheet(controller: controller, track: track)
        }
        .sheet(item: Binding(
            get: { controller.playlistEditor },
            set: { controller.playlistEditor = $0 }
        )) { request in
            iOSPlaylistEditorSheet(controller: controller, request: request)
        }
    }

    @ViewBuilder
    private var signedInTabs: some View {
        if #available(iOS 26.1, *) {
            baseTabs
                .tabBarMinimizeBehavior(.onScrollDown)
                .tabViewBottomAccessory(isEnabled: controller.audio.hasTrack) {
                    if let track = controller.audio.currentTrack {
                        iOSMiniPlayerContent(controller: controller, track: track, usesNativeGlass: true) {
                            nav.showNowPlaying = true
                        }
                    }
                }
        } else if #available(iOS 26.0, *) {
            baseTabs
                .tabBarMinimizeBehavior(.onScrollDown)
                .tabViewBottomAccessory {
                    if let track = controller.audio.currentTrack {
                        iOSMiniPlayerContent(controller: controller, track: track, usesNativeGlass: true) {
                            nav.showNowPlaying = true
                        }
                    }
                }
        } else {
            baseTabs
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if let track = controller.audio.currentTrack {
                        iOSMiniPlayerContent(controller: controller, track: track, usesNativeGlass: false) {
                            nav.showNowPlaying = true
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 54)
                    }
                }
        }
    }

    private var baseTabs: some View {
        TabView(selection: $nav.selectedTab) {
            iOSHomeView(controller: controller, nav: nav)
                .tabItem { Label("Home", systemImage: "house") }
                .tag(iOSTab.home)

            iOSLikesView(controller: controller, nav: nav)
                .tabItem { Label("Likes", systemImage: "heart") }
                .tag(iOSTab.likes)

            iOSLibraryView(controller: controller, nav: nav)
                .tabItem { Label("Library", systemImage: "music.note.list") }
                .tag(iOSTab.library)

            iOSSearchView(controller: controller, nav: nav)
                .tabItem { Label("Search", systemImage: "magnifyingglass") }
                .tag(iOSTab.search)

            iOSDownloadsView(controller: controller, nav: nav)
                .tabItem { Label("Downloads", systemImage: "arrow.down.circle") }
                .badge(controller.downloads.activeDownloadCount)
                .tag(iOSTab.downloads)
        }
    }

    private func toastView(_ toast: NativeToast) -> some View {
        HStack(spacing: 10) {
            if let url = toast.artworkURL {
                LazyImage(url: url) { state in
                    if let image = state.image {
                        image.resizable().scaledToFill()
                    } else {
                        Color.secondary.opacity(0.2)
                    }
                }
                .frame(width: 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            Text(toast.text)
                .font(.footnote.weight(.medium))
                .lineLimit(2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .iOSGlassCapsule(interactive: true)
        .onTapGesture {
            controller.dismissToast()
        }
    }
}

private struct iOSMiniPlayerContent: View {
    let controller: AppController
    let track: SCTrack
    let usesNativeGlass: Bool
    let onTap: () -> Void

    @State private var dragOffset: CGFloat = 0

    var body: some View {
        let audio = controller.audio

        let row = HStack(spacing: 10) {
            iOSArtworkThumb(url: track.resolvedArtworkURL(size: .small), size: usesNativeGlass ? 36 : 42, cornerRadius: 6)

            VStack(alignment: .leading, spacing: 1) {
                Text(track.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(track.artistName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if audio.isBuffering {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 36, height: 36)
            } else {
                Button {
                    iOSHaptics.light()
                    audio.togglePlayPause()
                } label: {
                    Image(systemName: audio.isPlaying ? "pause.fill" : "play.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Button {
                iOSHaptics.light()
                audio.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, usesNativeGlass ? 14 : 16)
        .padding(.vertical, usesNativeGlass ? 6 : 8)

        Group {
            if usesNativeGlass {
                row
            } else {
                let progress = audio.duration > 0 ? min(max(audio.position / audio.duration, 0), 1) : 0
                VStack(spacing: 0) {
                    row
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color.primary.opacity(0.08))
                            Rectangle()
                                .fill(Color.accentColor)
                                .frame(width: geo.size.width * progress)
                        }
                    }
                    .frame(height: 2)
                }
                .clipShape(Capsule())
                .iOSGlassCapsule(interactive: true)
            }
        }
        .offset(x: dragOffset * 0.35)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .gesture(
            DragGesture(minimumDistance: 24)
                .onChanged { value in
                    if abs(value.translation.width) > abs(value.translation.height) {
                        dragOffset = value.translation.width
                    }
                }
                .onEnded { value in
                    let dx = value.translation.width
                    withAnimation(.spring(duration: 0.25)) { dragOffset = 0 }
                    if dx < -55 {
                        iOSHaptics.medium()
                        audio.next()
                    } else if dx > 55 {
                        iOSHaptics.medium()
                        audio.previous()
                    }
                }
        )
    }
}
