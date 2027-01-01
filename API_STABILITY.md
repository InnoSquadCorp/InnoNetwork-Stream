# API Stability (7.x candidate)

`7.0.0` is a release candidate. Nothing in this document asserts that its tag
has been published. The latest published release is
[6.1.1](https://github.com/InnoSquadCorp/InnoNetwork-Stream/releases/tag/6.1.1),
whose reviewed contract has applied since 2026-10-09 UTC. The contract below
takes effect only after the maintainer approves and publishes the candidate.

## Why 7.0.0 is a major release

The exact Core requirement moves from InnoNetwork `6.1.1` to `7.0.0`. SwiftPM
cannot resolve Stream 7.0.0 together with Core 6.x, and Core 7.0 removes and
changes API that applications may call directly, so both packages are upgraded
together. One public declaration is added, the error case
`HLSLiveDVRError.authorizationFailed`; none is removed or changed. An
exhaustive `switch` over `HLSLiveDVRError` needs the new case. Three behaviors
follow Core 7.0: which HTTP statuses the default retry policy replays, the
retry hint for those statuses, and how typed authentication failures are
classified. One more is Stream's own: a Live DVR recording reports a playlist
answered `401` or `403` as that new case instead of `transferFailed`, or
instead of `interstitialPackagingFailed` for an interstitial asset playlist,
whose interstitial the `omitEvent` failure policy still omits. See
[Migrating to 7.0.0](docs/MIGRATION_7_0.md).

## Proposed 7.0.0 supported surface

The reviewed `Scripts/symbols/*.allowlist` and `public-signatures.tsv` define the
public declaration baseline: 2,150 name rows and 2,155 semantic signatures.
The supported workflows are pure playlist parsing/planning, VOD downloads,
offline packages, live observation/DVR, AVFoundation playback/background asset
integration, application-owned FairPlay integration, decoded audio, and the
bounded metadata catalog. The six macro-first definitions and their manual
validated equivalents are included. `advanced()` normalization remains supported.
No public declaration is silently made unsupported merely because it originated
in the pre-release Draft redesign.

The four module/product names, aggregate `InnoNetwork-Stream` product, and Apple
deployment floors (iOS 16, macOS 14, tvOS 16, watchOS 9, visionOS 1) are the package
boundary. Core is a separate dependency pinned exactly to `7.0.0` at
`3b7418fdde13320318568f55f39c7c09133722ff`; updating it requires explicit review.
The declaration baseline is the one reviewed for 6.1.1 (2,149 name rows and
2,154 signatures) plus `HLSLiveDVRError.authorizationFailed`, which raises the
`InnoNetworkHLSLive` budget from 334 to 335.

Since 6.1.1 publication, removals, incompatible concurrency/signature changes, raised
platform floors, and changed operation-ownership semantics require a Stream
major release. Additive APIs require reviewed signature/allowlist updates and
release notes. Consumers should handle unknown enum cases where supported.

## 6.1.1 pre-release breaking migrations

- Replace public flat `HLSPlaylist(...)` construction with `HLSPlaylistParser`
  and its discriminated media/multivariant documents.
- Move media products from the Core package declaration to Stream; the four
  module imports remain unchanged.
- Request adapters must preserve a bodyless GET and Core admission/trust rules.
- Background completion registration is MainActor-isolated and accepts UIKit's
  ordinary escaping closure. Use the restoration initializer to register the
  handler before the native session can deliver restored events.
- Retain foreground operation owners explicitly. Cancelling observations does
  not cancel owned work; use the operation's cancellation API.

See [migration examples](docs/MACRO_FIRST_MIGRATION.md). Existing compiled
consumers of unreleased revisions may need these changes; Core source is not
modified by this package migration.

## Scope and evidence limits

The contract covers documented behavior and supported inputs, not arbitrary HLS
backends, DRM entitlements, CDN availability, device timing, or application UI.
Catalog persistence adapters, FairPlay credentials/KSM, and native device
background/locked-storage acceptance remain application-owned responsibilities.
Internal symbols, test hooks, script layout, and symbol counts alone are not
compatibility promises. Checkpoint/offline schema changes require explicit
recovery and migration review.

A green PR run is development evidence. Future publication additionally requires
coherent release-state documents, a canonical-main candidate, approved local
Apple-tool evidence for actual SDK outputs, and post-tag remote consumer checks.
Published Core and Stream 6.1.1 do not transfer acceptance to later changes,
including this candidate: its Apple-tool evidence must be collected again.
The older Core 6.1.0 run remains evidence for its own revision only.
