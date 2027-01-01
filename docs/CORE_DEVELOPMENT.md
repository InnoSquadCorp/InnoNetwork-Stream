# Core dependency contract

The root package and `Tests/PackageIdentity/Package.swift` require published
InnoNetwork `7.0.0` exactly. The root `Package.resolved` records tag commit
`3b7418fdde13320318568f55f39c7c09133722ff`. Stream's direct SwiftSyntax
requirement is 604.0.x, matching Core's compiler-plugin requirement; runtime
targets never import SwiftSyntax. Core 7.0.0 also requires Swift Crypto 5.x.

`bash Scripts/check_innonetwork_dependency.sh` verifies the exact manifest
requirement and approved version/revision, active graph, actual checkout
revisions, and Git object availability. A local path, branch, floating range,
unapproved version, stale checkout, or mutated lock fails the published check.
The consumer lock is generated in the ignored fixture directory and must match
the root Core revision in both aggregate and individual modes.

For normal development and CI:

```bash
env -u INNONETWORK_LOCAL_PATH bash Scripts/check_innonetwork_dependency.sh
env -u INNONETWORK_LOCAL_PATH bash Scripts/run_local_release_preflight.sh --quick
```

At an integration milestone, run the full preflight with `--full`; it includes
bounded HLS fixtures, supported AVPlayer and audio runtime probes, approved local SDK-output Apple HLS
conformance evidence, and five SDK builds. Run macro-first aggregate and individual
consumers in Debug and Release. The full contract requires Xcode 27 / Swift 6.4;
the separate Xcode 26 / Swift 6.2 lane must also remain green.

Core 7.0.0 is published; Stream 7.0.0 is not. Until it is, only the 6.1.1 pair
resolves from published tags. After publication a clean consumer must resolve
both 7.0.0 tags without a local override; qualification of future changes still
requires exact-revision checks. Dedicated
FairPlay service, locked-device restoration and production CDN acceptance still
require the application owner's environment.

## Historical branch evidence

The earlier Core branch `codex/core-stream-followup` and locked revision
`91b4b417ca134d0f837f8e000846cd0478e7d439` were reviewed in Core PR #141, stacked
on PR #132. Those historical checks are retained in
[Core branch validation](CORE_BRANCH_VALIDATION_2026_10_02.md). They do not certify
the published 6.1.1 graph. The explicit `--development` tooling option remains
available for reviewed branch work, but active CI uses the published-only gate.
