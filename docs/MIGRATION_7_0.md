# Migrating to 7.0.0

`7.0.0` is an unpublished release candidate; the latest published release is
`6.1.1`. This guide covers the move from Stream 6.1.1 to 7.0.0 and takes effect
when the 7.0.0 tag is published.

## What changes

Stream 7.0.0 requires InnoNetwork `7.0.0` exactly; 6.1.1 required InnoNetwork
`6.1.1` exactly. One public declaration is added, the error case
`HLSLiveDVRError.authorizationFailed`; none is removed or changed, and the four
module imports stay as they are. The release is a major one because the two
packages can only be upgraded together and Core 7.0 removes API that an
application may call directly.

## 1. Upgrade both packages together

```swift
.package(
    url: "https://github.com/InnoSquadCorp/InnoNetwork-Stream.git",
    .upToNextMajor(from: "7.0.0")
),
```

An application that also declares InnoNetwork must allow `7.0.0`. A
requirement that stops below 7.0.0 no longer resolves with Stream:

```swift
.package(
    url: "https://github.com/InnoSquadCorp/InnoNetwork.git",
    exact: "7.0.0"
),
```

## 2. Follow the Core migration for code that calls Core

Request policies, retry policies, event observers and any other application
code that uses InnoNetwork types directly follows
[Core's 7.0 migration guide](https://github.com/InnoSquadCorp/InnoNetwork/blob/7.0.0/docs/Migration-7.0.0.md).
Code that only calls Stream APIs needs one source change at most: an
exhaustive `switch` over `HLSLiveDVRError` handles the new
`authorizationFailed` case (see section 3).

## 3. Behavior that follows Core 7.0

- **Server statuses that are final.** With the default
  `ExponentialBackoffRetryPolicy`, a media-resource or AES-128 key response of
  `501`, `505`, `506`, `508`, `510` or `511` is no longer replayed, because the
  same request reproduces it. Unless Content Steering moves the resource to
  another pathway, the transfer ends with the matching status error, for
  example `HLSDownloadError.invalidMediaResponseStatus(501)`. Playlist requests
  were never replayed by the retry policy.
  `408`, `429` and the other `5xx` statuses are replayed as before. A custom
  `RetryPolicy` keeps deciding for itself.
- **Content Steering failover is separate.** Transfer failover
  (`allowsTransferFailover`) is not a replay of the same request and is
  unchanged. When it is allowed and another pathway is available, a media
  resource that received any `5xx` status, these six included, is still
  requested from that pathway.
- **Retry hint.** `HLSDownloadError.isRetriableHint` is `false` for those six
  statuses and `recoverySuggestion` no longer suggests trying again. A retry
  button driven by the hint stops appearing for them.
- **Authentication failures.** When a request policy throws Core 7.0's
  `NetworkError.authentication(_:)` (a rejected named credential or a failed
  session refresh), the resulting `HLSDownloadError.transferFailed` carries no
  retry hint, and `HLSFailureReport` classifies it as `authorization` with
  `provideFreshAuthorization`. Under 6.1.1 the same failure was reported as an
  unclassified transport error with retry advice.
  This holds where the failure is delivered as
  `HLSDownloadError.transferFailed`, which keeps the Core cause; the test
  exercises a media-resource request of a VOD download. One path does not
  deliver that error and behaves as in 6.1.1: `PlaylistResolver.resolve(from:)`
  rethrows the request policy's error unchanged. Do not expect the
  fresh-authorization advice there.
- **Authentication failures in a Live DVR recording.** A recording exposes no
  transport cause, so it reports this failure with a case of its own,
  `HLSLiveDVRError.authorizationFailed`, classified as `authorization` with
  `provideFreshAuthorization`. It applies to playlist, AES-128 key, media,
  interstitial asset and Date Range Schedule requests. Under 6.1.1 the
  recording ended with `transferFailed` and checkpoint-resume advice, or with
  `interstitialPackagingFailed` when an interstitial asset list or a schedule
  was refused. Code that matched those cases to detect this failure matches
  the new case instead. What happens around the error is unchanged:
  - A resumable recording keeps a checkpoint it has already saved, so
    `resume(from:to:)` continues it once the request policy authorizes again,
    under the usual resume conditions (`liveWindowAdvanced` if the live window
    has moved past the last recorded segment). A recording refused before its
    first checkpoint, such as on its first playlist request or its first
    segment, has nothing to resume: `resume(from:to:)` throws
    `recoveryUnavailable`, so start a new recording once the policy authorizes
    again.
  - The `omitEvent` interstitial policy still omits an interstitial whose own
    asset or asset-list request is refused, instead of ending the recording.
    It does not cover a Date Range Schedule request: that failure ends the
    recording under either policy, as it did with
    `interstitialPackagingFailed`.
  - A media or key response of `401` or `403` is still reported with its
    status (`invalidMediaResponseStatus`,
    `invalidEncryptionKeyResponseStatus`), which was already classified as
    `authorization`.
- **A playlist answered `401` or `403` in a Live DVR recording.** This change
  does not come from Core 7.0. The recording reports it with
  `HLSLiveDVRError.authorizationFailed` as well, so an expired signed URL reads
  as an authorization failure and not as a transfer to resume. It applies to
  the recording's own playlist requests, its entry playlist and its reloads,
  and to an interstitial asset playlist. Under 6.1.1 the recording ended with
  `transferFailed` and checkpoint-resume advice, or with
  `interstitialPackagingFailed` for an interstitial asset playlist. The
  conditions of the previous item apply: a checkpoint already saved is kept
  and resumes once the playlist is authorized again, and under `omitEvent` an
  asset playlist answered `401` or `403` still omits its interstitial instead
  of ending the recording. Not covered:
  - Another status on the recording's own playlist, its entry playlist or a
    reload, still ends the recording with `transferFailed`.
  - Another status on an interstitial asset playlist is still
    `interstitialPackagingFailed`, as under 6.1.1: it ends the recording under
    `failRecording`, and `omitEvent` omits the interstitial.
  - An interstitial asset list answered `401` or `403` is still
    `interstitialPackagingFailed`, with the same two outcomes. A Date Range
    Schedule document answered `401` or `403` ends the recording with
    `interstitialPackagingFailed` under either policy. Neither document is a
    playlist, and `HLSFailureReport` does not classify their status either.
- **Core error codes inside `transferFailed`.** Core 7.0 bridges policy
  rejections and authentication failures with their own `NetworkErrorCode`
  instead of the generic `underlying` code. Code that compares
  `underlying.code` of a `transferFailed` error against `NetworkErrorCode`
  values should match the specific codes.

## What does not change

Byte-limit refusals keep their Stream errors: `playlistTooLarge`,
`mediaResourceTooLarge`, `invalidByteRangeResponse`, `invalidAES128Key` and the
live DVR stop-at-limit behavior. Core 7.0 reports its bounded-transfer limit as
a typed policy rejection; Stream 7.0.0 recognizes that form. Checkpoint and
offline package formats, the workflow macros and the platform floors are also
unchanged.
