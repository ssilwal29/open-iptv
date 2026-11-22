# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code
in this repository.

## Project Overview

OpenIPTV is a **free, open-source tvOS 26 IPTV client** (Swift 5 / SwiftUI) for the
Xtream Codes Player API. It is a deliberately minimal **bootstrap**: auth, sync,
browse, and playback with no paywall, subscriptions, analytics, or accounts beyond
a single on-device profile.

Each **Profile** (one Xtream account; several can be added and switched in
Settings) feeds an on-device library of VOD movies, TV series, and live channels
grouped by category. The app is SwiftData-backed: API
responses are decoded into `Codables/`, then persisted into `@Model` entities so
subsequent launches render instantly from disk and only sync deltas.

## Build & Run

Run `./scripts/fetch-vlckit.sh` once after cloning (and whenever its pin
changes), then open `OpenIPTV.xcodeproj` in Xcode and run on a tvOS simulator or
Apple TV. Files are added to the project via explicit references in
`project.pbxproj` (no synchronized folder groups). CI (`.github/workflows/ci.yml`)
fetches VLCKit (cached by the script's hash), then runs `xcodebuild build` and
`xcodebuild test` on a tvOS simulator.

Targets:
- **OpenIPTV** — the app.
- **OpenIPTVTopShelf** — TV Services extension (Top Shelf "Continue Watching"),
  embedded in the app. Shares `Support/TopShelfShared.swift` with the app and reads a
  JSON snapshot from the `group.io.OpenIPTV` App Group (both targets carry that
  entitlement; unsigned builds just skip Top Shelf).
- **OpenIPTVTests** — Swift Testing unit tests hosted in the app (`@testable import
  OpenIPTV`). Run with ⌘U.

**Dependencies:**
- [Nuke / NukeUI](https://github.com/kean/Nuke) (SPM) for image loading.
- **TVVLCKit 3.7.4** (VideoLAN's official binary, LGPL-2.1) for containers AVPlayer
  can't open. ~600 MB unpacked, so not committed: `scripts/fetch-vlckit.sh`
  downloads it, verifies the SHA-256 and unpacks it into git-ignored
  `Vendor/TVVLCKit/`. The app target links and embeds the dynamic
  `TVVLCKit.xcframework` directly ("Embed Frameworks" phase), not via SPM:
  stable VLCKit 3.x ships only as a `.tar.xz` pod, and the SPM-packaged 4.0 is
  alpha. Keep it dynamic and embedded (LGPL relinking). To upgrade, take
  `source.http`/`sha256` from the TVVLCKit podspec on the CocoaPods CDN.

## Architecture

### App Entry & State Gate

`OpenIPTVApp` attaches `PersistenceController.shared` as the model container and
renders `RootView`. `RootView` queries `[Profile]`; `isConfigured = !profiles.isEmpty`
gates the app:
- **Not configured** → `SetupView` (credential entry + Xtream auth, persists `Profile`
  + `Server`).
- **Configured** → `ContentView`, which reads `\.iptvRepository` from the environment
  (an `XtreamAPIService` built from the active `Profile`) and runs
  `ContentViewModel.bootstrap(...)` to show the cached library immediately or run an
  initial sync.

### Data Flow

1. `XtreamAPIService` (conforms to `IPTVRepository`) is the only network layer. All
   endpoints are `async throws` over `URLSession`, with HTTPS-first + HTTP fallback
   and exponential-backoff retry. It falls back on TLS/connection failures, HTTP
   5xx (e.g. a Cloudflare 521 when only one scheme reaches the panel) and on a
   web page where JSON was expected (`AppError.unexpectedContent`, e.g. an ISP
   block page or captive portal).
2. `PlaylistSyncService` (a `@ModelActor`) orchestrates batch sync: fetches categories
   + content, upserts `CategoryEntity`/`MovieEntity`/`SerieEntity`/`LiveEntity` into
   SwiftData, prunes stale rows, and reports `SyncProgress` back to `ContentViewModel`.
   `Scope` (`.liveOnly` / `.full`) selects how much to sync — Live TV's manual
   "Refresh" uses `.liveOnly`; the initial load and full refreshes use `.full`.
3. Browse views read entirely from SwiftData. They `@Query` `CategoryEntity` filtered
   by `kindRaw` ("movie"/"serie"/"live") and by the active profile.

### SwiftData Layer

- **`Support/PersistenceController.swift`** — `static let shared`, an on-disk
  `ModelContainer` (`cloudKitDatabase: .none` — CloudKit is intentionally off).
- **Schema** — `SchemaV1: VersionedSchema` enumerates `Profile`, `Server`,
  `CategoryEntity`, `MovieEntity`, `SerieEntity`, `SeasonEntity`, `EpisodeEntity`,
  `LiveEntity`, `MovieDetailEntity`, `PlaybackProgress`. **Additive fields must be
  Optional** — a non-optional new attribute crashes lightweight migration on existing
  stores. 1.7.0 added `Profile.favoriteLiveStreamIds: [Int]?`.
- **Credentials:** the Xtream password is stored in the **Keychain** (service
  `io.OpenIPTV.profile.password`, account = `Profile.id`), never in SwiftData. Use
  `Profile.setPassword(_)` / `resolvedPassword()` / `clearPassword()`. See
  `Support/KeychainHelper.swift`. The optional parental PIN is also Keychain-only
  (service `io.OpenIPTV.profile.parentalPIN`). `setPassword` **throws**, and
  `saveProfile` writes the Keychain before touching the profile, so a Keychain
  failure surfaces as a setup error instead of a profile with no password. The
  Keychain fails with `errSecMissingEntitlement` (-34018) in **unsigned** builds
  (`CODE_SIGNING_ALLOWED=NO`, as CI uses), so run the app from a signed build;
  simulator builds sign ad hoc with no team needed. `saveProfile` posts
  `.profileCredentialsDidChange` so `RootView` rebuilds the repository on
  password-only edits.
- **Removing a profile** goes through `ModelContext.removeProfile(_:)`, which deletes
  its progress rows and Keychain secrets and sweeps orphans *immediately* — orphans
  left behind would be adopted by `RootView`'s legacy backfill when one profile
  remains.

### Codables vs Models

- `Codables/` — API response shapes (`Movie`, `Serie`, `Live`, `Category`, `Account`,
  plus detail payloads). Decoded per response, then mapped into `@Model` entities.
- `Models/` — SwiftData persistent models.

### ViewModels

All ViewModels are `@MainActor @Observable final class`: `ContentViewModel`,
`MovieDetailViewModel`, `SerieDetailViewModel`, `LiveViewModel`, `SettingsViewModel`,
`SetupViewModel`. Browse views (`MovieView`, `SerieView`, `SearchView`) intentionally
have **no** ViewModel — they `@Query` SwiftData and compute filters inline.

### Search

`SearchView` is a dedicated tab using native tvOS `.searchable`, rendering matches
across `MovieEntity`, `SerieEntity` and `LiveEntity` (channels play full screen).
Filtering is debounced (min 3 chars, 600 ms) and done in the SwiftData predicate.

### Continue Watching

Resume is keyed on `PlaybackProgress` (per profile, per media id). `MovieView` and
`SerieView` each pin a **Continue Watching** rail at the top, sourced only from
progress rows; tapping resumes playback. `TopShelfPublisher` mirrors the active
profile's rows to the Top Shelf snapshot after playback and on profile changes;
tiles deep-link back via `openiptvapp://` (`TopShelfLink`, handled in
`ContentView`). There is no Watch Later; **favorites exist for live channels only**
(`Profile.favoriteLiveStreamIds`, a "Favorites" entry in the Live TV sidebar).

### Live TV guide & catch-up

`EPGCache` (actor) fetches `get_short_epg` per channel on demand — channel rows
(debounced, only for channels with an `epgChannelId`) and the preview pane's
now/next. It's in-memory only, TTL'd, coalesces requests and caps concurrency.
Catch-up (`CatchupView`, channels with `tv_archive == 1`) lists
`get_simple_data_table` programmes with `has_archive` and plays them via
`/timeshift/{user}/{pass}/{minutes}/{yyyy-MM-dd:HH-mm}/{id}.m3u8`, using the panel's
server-local start string verbatim.

**AI clean-up (optional, off by default).** `EPGFormatter` (`@MainActor
@Observable` singleton) tidies guide text and channel/category names through
OpenRouter (`OpenRouterClient`, default model `google/gemini-3.8-flash`, strict
JSON-schema output with a no-schema retry on HTTP 400). Two kinds of job share one
queue, key, pause state, session cap (`sessionLimit`, items) and progress:
- **Guide:** views call `request(_:)` for listings they show and render
  `display(for:)`. Prompt and validation live in `EPGFormatterPrompt`; batches of 25.
- **Names:** views call `requestNames(_:kind:)` from each row's debounced `.task`
  (never for a whole list: there are tens of thousands of channels) and render
  `displayName(_:kind:)` → `NameDisplay` (`listLabel` keeps raw names upper-cased
  as before). `ChannelNamePrompt` holds the prompt and validation; batches of 40.
  Channels get quality/tags as badges, region (shown only when it differs from the
  list's) and an event line for PPV feeds; a divider entry (`##### FRANCE 4K #####`)
  renders as a section label but stays selectable. Categories and dividers keep
  quality words in the name ("France 4K" vs "France HD"), never as badges.
  Gated by `namesEnabled` (`epgAI.names`, default on).

Both show raw text until the formatted version arrives. Each batch holds one kind.
Results are deduplicated by a SHA-256 of the text plus a prompt version
(`AIFormatterCacheKey`) and cached in Caches (`EPGFormatCache.json`,
`NameFormatCache.json`). Fatal errors (bad key, no credits, unknown model), 3
consecutive failures, or the session cap pause it until `resume()`/a settings
change. Only programme titles/descriptions and channel/category names are sent —
never credentials or stream URLs. The API key is Keychain-only (service
`io.OpenIPTV.openrouter`); `setAPIKey` throws if the Keychain refuses it. Flags and
model live in UserDefaults (`epgAI.*`). Settings → AI Clean-up holds the controls
and status; `EPGFormattingStatus` is the progress pill in Live TV and Catch-up.
`OpenRouterClient` is the only network call outside `IPTVRepository`.
tvOS has no pasteboard, so Simulator builds (only) import the key from the
`OPENROUTER_API_KEY` launch environment; `scripts/sim-openrouter-key.sh` relaunches
the app with it.

### Video Playback

VOD covers present `PlaybackScreen(playback:)` (a `ResolvedPlayback` with Info-panel
`PlaybackMetadata`, an optional `UpNext` and a `PlaybackEngine`). When an episode
ends, `PlaybackScreen` swaps the player for a focusable SwiftUI "Up Next" screen
(not an overlay — the player view controller would keep focus). Requests are
built by `MoviePlayback` and `EpisodePlayback` only; don't hand-build a VOD
`ResolvedPlayback`, or the engine is lost. Live full screen uses
`LiveFullscreenPlayer`, which adds Previous/Next Channel to the transport bar
(`transportBarCustomMenuItems`).

**Two players.** `PlaybackEngine.forContainer(container_extension)` picks one:
`mp4`/`m4v`/`mov`/`m3u8` → `.native`, everything else (MKV, TS, AVI, WebM, an
empty extension…) → `.vlc`, because AVFoundation rejects `video/x-matroska` and
progressive `video/mp2t`, while VLC plays every native format too. Decide from the
catalog's extension, never the URL: `StreamURLResolver` follows the panel's
redirect to an extension-less storage URL. Live and catch-up are HLS → native.
- `.native`: `VideoPlayerView` → `OpenIPTVPlayer` (`UIViewControllerRepresentable`
  over `AVPlayerViewController`). For self-signed servers, `StreamURLResolver` +
  `InsecureAssetResourceLoader` broker the connection via a custom
  `AVAssetResourceLoaderDelegate` (custom `openiptv://` scheme).
- `.vlc`: `VLCPlayerView` (SwiftUI controls: ±10 s, play/pause, scrubber,
  Audio & Subtitles panel; Menu closes panel → controls → player) over
  `VLCPlayerController` (`@Observable`, owns the `VLCMediaPlayer`, created in
  `start` so throwaway `@State` defaults don't spin up libVLC). TVVLCKit 3.7's
  state enum is unreliable: it reports `buffering` the whole time frames play and
  never `playing`/`paused`. The controller infers playing from the clock
  advancing, paused from `isPlaying == false`, buffering from a stalled clock, and
  only trusts `error`/`ended`/`stopped`.
- Both share `PlaybackSession`: resume point (`seekTarget`: >15 s in, >10 s from
  the end), 5 s progress saves, final save, `IdleTimerGuard` (reference-counted
  screensaver suppression) and the Top Shelf refresh.

Stream URLs: `{scheme}://{host}[:port]/movie/{username}/{password}/{streamId}.{ext}`
for movies; `live`, `series` and `timeshift` follow the same shape. All of them,
plus `player_api.php`, are built by `XtreamAPIService` from an `XtreamEndpoint`
(the parsed server URL: scheme, host, port, path prefix), with credentials
escaped. The scheme is the one the API last answered on, starting from the scheme
saved on the profile: setup stores the server URL with the scheme that worked.
Nothing forces HTTPS. Many panels and image hosts are HTTP-only, and ATS allows
cleartext via `NSAllowsArbitraryLoads`. Never add `NSAllowsArbitraryLoadsForMedia`
(or another narrower ATS key) next to it, because tvOS then ignores
`NSAllowsArbitraryLoads`; `AppTransportSecurityTests` guards this.

### Content Filtering

Adult filtering is per-profile via `Profile.hideAdultContent` (default `true`),
applied in the SwiftData predicates on `MovieEntity.isAdult` and `LiveEntity.adult`
(`"1"`). Series are not adult-filtered (no flag on `SerieEntity`). An optional
4-digit parental PIN (Settings → Content) is required to turn the filter off.

### Localization

`Text("literal")` is localizable by default. Strings built outside views (errors,
sync status, expiry text) use `String(localized:)`. `Localizable.xcstrings` is the
catalog; Xcode fills it on build. No translations ship yet.

## Key Patterns

- Xtream network calls go through `IPTVRepository` only; views never instantiate
  `XtreamAPIService` directly. It's injected via `\.iptvRepository`. The one other
  network client is `OpenRouterClient`, used only by `EPGFormatter`.
- All networking and batch persistence is `async/await`. `DispatchQueue` use is
  confined to UIKit/AVFoundation bridging.
- tvOS focus uses `@FocusState`/`.focused()`; `LiveView` uses `.focusSection()` for
  its three-pane layout. The TabView uses `.tabViewStyle(.tabBarOnly)`.
- **`.contextMenu` is unreliable on tvOS** — put secondary actions in explicit
  focusable buttons in the detail/preview surface, never a long-press gesture.
- Shared design tokens live in `GlassStyle.swift` (`Radius`, `Spacing`, `Color`
  theme tokens, `Font` roles, `cardSurface()`, native `glassEffect` wrappers). Brand
  red lives only in `Color.progressFill` (progress bars), never as a global accent.
- Posters render via NukeUI's `LazyImage` inside `MoviePosterTile` / `SeriePosterTile`.
