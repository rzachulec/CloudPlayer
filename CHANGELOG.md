# Changelog

All notable changes to CloudPlayer are documented here and on the [GitHub Releases](../../releases) page.

Release notes for each versioned release are auto-generated from merged pull requests (configured in [`.github/release.yml`](.github/release.yml)).

## [Unreleased]

- Playlist editing: create playlists (Playlists › New, or New Playlist… from any track), edit title / description / privacy, delete, and add or remove tracks (Add to Playlist in track menus, the track page and the player bar; Remove from Playlist on your own playlists)
- Like playlists, albums and stations from their page or right-click menu; unliked ones leave the library right away
- Focus Mode: new backdrop that folds the cover's own colours into drifting regions, with boundaries that melt into blurry folds or sharpen into short crisp cuts (a single Metal shader pass, capped at 30 fps)
- Playlist / album pages and the Playlists / Albums headers fall back to icon buttons when narrow; the window's minimum width keeps the action row on one line
- In-app automatic updates: a persistent sidebar toast offers new stable/nightly builds, installed with one click (Update & Relaunch)
- PR validation on pull requests to `main`
- Rolling `nightly` staging pre-releases on pushes to `main` (`install.sh --nightly`)
- Versioned releases via `v*` tags or the **Release** workflow (`workflow_dispatch`)
