# Contributing to OpenIPTV

Thanks for your interest! OpenIPTV is a bootstrap meant to be built on, so
contributions are very welcome. A few ground rules keep the codebase coherent.

## Before you open a PR

- **One concern per PR.** If you're refactoring and adding a feature, split them.
- **Match existing style.** Apple's Swift API Design Guidelines, `@Observable` for
  view models, `@Query` for reads, `async/await` for all networking.
- **No dead code or commented-out blocks.** If it's worth keeping, wrap it in a
  feature flag. Otherwise delete it.
- **No force unwraps** outside of unambiguously safe `fatalError` cases
  (preview-bundle loading, app schema init).
- **`os.Logger` instead of `print`.** Subsystem `com.openiptv.app`, category
  per-file.
- **Additive SwiftData fields must be Optional.** A non-optional new attribute
  crashes lightweight migration on existing stores.

## Things we do **not** accept

- Bundled playlists, hardcoded credentials, stream URLs, or provider domains
- ATS exceptions for specific hosts (the global `NSAllowsArbitraryLoads` is
  enough — we do not endorse specific providers)
- Telemetry, analytics, or ad SDKs
- Paywalls, subscriptions, or any gating of features
- Cloud-sync of credentials / CloudKit (intentionally off; the password lives in
  the Keychain, on-device only)

## Local setup

```
git clone <your fork>
cd OpenIPTV
./scripts/fetch-vlckit.sh
open OpenIPTV.xcodeproj
```

Build against a tvOS 26 simulator. `scripts/fetch-vlckit.sh` downloads the pinned
TVVLCKit binary into the git-ignored `Vendor/` folder. There are no generators —
files are added to the project via explicit references in `project.pbxproj`.

To try AI clean-up in the Simulator, whose text fields can't paste from the Mac,
run `./scripts/sim-openrouter-key.sh` (paste the key at the prompt, or pipe it in
with `pbpaste |`). It relaunches the app with `OPENROUTER_API_KEY` set, and
Simulator builds store it in the Keychain. Don't put the key in the scheme's
environment: `OpenIPTV.xcscheme` is shared and committed.

## Submitting

1. Fork → feature branch → PR against `main`
2. Describe the user-visible change in the PR body
3. Include before/after screenshots for UI changes
4. CI must be green (runs `xcodebuild build` on tvOS)

## Questions

Open a GitHub discussion. Please do **not** ask where to find playlists — that's
out of scope for this project.
