import AppKit
import NukeUI
import SwiftUI

/// Native macOS Liquid Glass sheet for saving an individual track or a full playlist as audio files to disk.
struct ExportSheet: View {
    let request: ExportRequest
    @Bindable var app: AppController
    @Environment(\.dismiss) private var dismiss

    @State private var format: ExportAudioFormat = ExportOptions.defaultFormat
    @State private var destinationURL: URL = ExportOptions.defaultDestinationURL
    @State private var createSubfolder = true
    @State private var numberTracks = true

    @State private var isExporting = false
    @State private var progress: ExportProgress?
    @State private var summary: ExportSummary?
    @State private var errorMessage: String?
    @State private var exportTask: Task<Void, Never>?

    private var isPlaylist: Bool {
        if case .playlist = request { return true }
        return false
    }

    private var subtitleText: String {
        switch request {
        case .track(let track):
            return "\(track.artistName) · \(formatTime(track.durationSeconds))"
        case .playlist(let playlist, let tracks):
            let count = tracks?.count ?? playlist.trackCount ?? 0
            return count > 0 ? "\(count) tracks" : "Playlist"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            heroBanner

            Group {
                if let summary {
                    completedView(summary)
                } else if isExporting {
                    progressView
                } else {
                    optionsView
                }
            }
            .transition(.opacity.combined(with: .scale(scale: 0.98)))

            if let errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.red)
                    Text(errorMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.red.opacity(0.22), lineWidth: 0.5)
                )
            }

            footerButtons
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .frame(width: 460)
        .animation(.spring(response: 0.3, dampingFraction: 0.86), value: isExporting)
        .animation(.spring(response: 0.3, dampingFraction: 0.86), value: summary != nil)
        .onDisappear {
            exportTask?.cancel()
        }
    }

    // MARK: - Blurred Artwork Hero Header

    private var heroBanner: some View {
        HStack(spacing: 14) {
            CachedArtwork(url: request.artworkURL, size: 56, cornerRadius: 10)
                .shadow(color: .black.opacity(0.32), radius: 10, y: 4)

            VStack(alignment: .leading, spacing: 3) {
                Text(isPlaylist ? "SAVE PLAYLIST TO DISK" : "SAVE AUDIO FILE")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(.bannerInk.opacity(0.72))
                Text(request.title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.bannerInk)
                    .lineLimit(1)
                Text(subtitleText)
                    .font(.system(size: 12))
                    .foregroundStyle(.bannerInk.opacity(0.78))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background {
            LazyImage(url: request.artworkURL) { state in
                if let image = state.image {
                    image.resizable().aspectRatio(contentMode: .fill)
                } else {
                    Color.accentColor.opacity(0.26)
                }
            }
            .blur(radius: 36)
            .scaleEffect(1.3)
            .overlay(BannerWash(top: 0.34, bottom: 0.66))
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.bannerInk.opacity(0.12), lineWidth: 0.5)
        )
    }

    // MARK: - Options State

    private var optionsView: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("Format")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    LiquidSegmentedPicker(
                        options: ExportAudioFormat.allCases,
                        selection: $format,
                        title: \.shortLabel
                    )
                }

                Text(formatHelpText)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .padding(13)
            .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
            )

            VStack(alignment: .leading, spacing: 8) {
                Text("Destination")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.tint)
                    Text(displayPath(destinationURL))
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Choose…", action: chooseDestination)
                        .liquidGlassButton()
                        .controlSize(.small)
                }
            }
            .padding(13)
            .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
            )

            if isPlaylist {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Create subfolder for playlist", isOn: $createSubfolder)
                        .toggleStyle(.checkbox)
                    Toggle("Number tracks (01, 02…)", isOn: $numberTracks)
                        .toggleStyle(.checkbox)
                }
                .font(.system(size: 12.5))
                .padding(.horizontal, 4)
            }
        }
    }

    // MARK: - Progress State

    private var progressView: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let p = progress {
                HStack {
                    Text(p.totalCount > 1
                         ? "Saving track \(min(p.completedCount + 1, p.totalCount)) of \(p.totalCount)"
                         : "Saving audio file…")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text("\(Int(p.overallFraction * 100))%")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.tint)
                }
                ProgressView(value: p.overallFraction)
                    .tint(.accentColor)
                Text(p.currentTrackTitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Preparing download…")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    // MARK: - Completed State

    private func completedView(_ summary: ExportSummary) -> some View {
        let allSucceeded = summary.failedTracks.isEmpty
        let accent: Color = allSucceeded ? .green : .orange

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.16))
                        .frame(width: 36, height: 36)
                    Image(systemName: allSucceeded ? "checkmark" : "exclamationmark")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(accent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(summary.exportedFiles.count == 1
                             ? "Saved audio file"
                             : "Saved \(summary.exportedFiles.count) audio files")
                            .font(.system(size: 13.5, weight: .semibold))

                        if let badge = exportedFileBadge(summary) {
                            Text(badge)
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.quaternary.opacity(0.8), in: Capsule())
                        }
                    }

                    Text(displayPath(summary.outputURL))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }

            if !summary.failedTracks.isEmpty {
                Divider().opacity(0.5)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(summary.failedTracks.count) track\(summary.failedTracks.count == 1 ? "" : "s") couldn't be saved:")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    ForEach(Array(summary.failedTracks.prefix(4).enumerated()), id: \.offset) { _, item in
                        Text("• \(item.title): \(item.reason)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(accent.opacity(0.22), lineWidth: 0.5)
        )
    }

    // MARK: - Footer

    private var footerButtons: some View {
        HStack(spacing: 10) {
            if let summary {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([summary.outputURL])
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .liquidGlassButton()
                .controlSize(.large)

                Spacer()

                Button("Done") { dismiss() }
                    .liquidGlassButton(prominent: true)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            } else if isExporting {
                Spacer()
                Button("Cancel", role: .cancel) {
                    exportTask?.cancel()
                    isExporting = false
                }
                .liquidGlassButton()
                .controlSize(.large)
                .keyboardShortcut(.cancelAction)
            } else {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .liquidGlassButton()
                    .controlSize(.large)
                    .keyboardShortcut(.cancelAction)

                Button(isPlaylist ? "Save Playlist" : "Save File", action: startExport)
                    .liquidGlassButton(prominent: true)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: - Actions & Helpers

    private func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = destinationURL
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            destinationURL = url
        }
    }

    private func startExport() {
        UserDefaults.standard.set(format.rawValue, forKey: ExportOptions.defaultFormatKey)
        UserDefaults.standard.set(destinationURL.path, forKey: ExportOptions.defaultDestinationKey)

        isExporting = true
        errorMessage = nil
        progress = nil

        let options = ExportOptions(
            destinationDirectory: destinationURL,
            format: format,
            createPlaylistSubfolder: createSubfolder,
            numberPlaylistTracks: numberTracks
        )
        let exporter = app.exporter
        let downloads = app.downloads

        exportTask = Task {
            do {
                let result: ExportSummary
                switch request {
                case .track(let track):
                    result = try await exporter.exportTrack(
                        track,
                        options: options,
                        localFileProvider: { id in
                            await MainActor.run { downloads.localAudioURL(for: id) }
                        },
                        onProgress: { p in
                            Task { @MainActor in progress = p }
                        }
                    )
                case .playlist(let playlist, let tracks):
                    let offlineFallback = downloads.offlineTracks(for: playlist)
                    let seedTracks = (tracks?.isEmpty == false) ? tracks : (offlineFallback.isEmpty ? nil : offlineFallback)
                    result = try await exporter.exportPlaylist(
                        playlist,
                        resolvedTracks: seedTracks,
                        options: options,
                        localFileProvider: { id in
                            await MainActor.run { downloads.localAudioURL(for: id) }
                        },
                        onProgress: { p in
                            Task { @MainActor in progress = p }
                        }
                    )
                }

                guard !Task.isCancelled else { return }
                isExporting = false
                summary = result
                app.showToast(
                    result.exportedFiles.count == 1
                        ? "Saved “\(request.title)” to disk"
                        : "Saved \(result.exportedFiles.count) tracks to disk",
                    artworkURL: request.artworkURL
                )
            } catch is CancellationError {
                isExporting = false
            } catch {
                isExporting = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private func exportedFileBadge(_ summary: ExportSummary) -> String? {
        let totalBytes: Int64 = summary.exportedFiles.reduce(0) { sum, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sum + Int64(size)
        }
        let sizeText = totalBytes > 0 ? ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file) : nil
        if summary.exportedFiles.count == 1, let ext = summary.exportedFiles.first?.pathExtension.uppercased(), !ext.isEmpty {
            return sizeText.map { "\(ext) · \($0)" } ?? ext
        }
        return sizeText
    }

    private var formatHelpText: String {
        switch format {
        case .original: "Saves the native MP3 or M4A stream without re-encoding."
        case .mp3: "Prefers an MP3 stream when available."
        case .m4a: "Saves as M4A (AAC) with title and artist metadata."
        }
    }

    private func displayPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = url.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
