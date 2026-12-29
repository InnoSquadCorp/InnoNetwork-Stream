import Foundation
import InnoNetwork
import InnoNetworkHLS
import Testing

@testable import InnoNetworkHLSLive

// These tests use the same URLProtocol registry and serialization boundary as
// the other network-backed live tests.
extension HLSLivePlaylistClientTests {
    @Test(
        "a request policy's authentication failure ends a recording as an authorization failure",
        arguments: DVRAuthorizationFailurePoint.allCases
    )
    func reportsRequestPolicyAuthenticationFailure(at point: DVRAuthorizationFailurePoint) async throws {
        let fixture = try DVRAuthorizationFixture()
        defer { fixture.cleanup() }
        fixture.registerSource(for: point)
        let recorder = fixture.recorder(
            requestPolicy: HLSRequestPolicy { request, context in
                guard context.purpose == point.purpose else { return request }
                throw NetworkError.authentication(.credential(.credentialExpired))
            })

        let error = await #expect(throws: HLSLiveDVRError.self) {
            try await recorder.record(from: fixture.sourceURL, to: fixture.destinationURL)
        }

        #expect(error == .authorizationFailed)
        let report = HLSFailureReport.classify(try #require(error), backend: .liveDVR)
        #expect(report.category == .authorization)
        #expect(report.recovery == .provideFreshAuthorization)
        // The refused request never reaches the transport, and nothing after
        // it is attempted.
        #expect(
            HLSLiveURLProtocol.capturedRequests().compactMap(\.url) == fixture.transportRequests(before: point))
        #expect(!FileManager.default.fileExists(atPath: fixture.destinationURL.path))
    }

    @Test("a request policy failure that is not an authentication failure stays a transfer failure")
    func keepsOtherRequestPolicyFailuresAsTransferFailures() async throws {
        let fixture = try DVRAuthorizationFixture()
        defer { fixture.cleanup() }
        fixture.registerSource(for: .mediaResource)
        let recorder = fixture.recorder(
            requestPolicy: HLSRequestPolicy { request, context in
                guard context.purpose == .mediaResource else { return request }
                throw URLError(.notConnectedToInternet)
            })

        let error = await #expect(throws: HLSLiveDVRError.self) {
            try await recorder.record(from: fixture.sourceURL, to: fixture.destinationURL)
        }

        #expect(error == .transferFailed)
        let report = HLSFailureReport.classify(try #require(error), backend: .liveDVR)
        #expect(report.category == .transport)
        #expect(report.recovery == .resumeSubjectToCheckpoint)
    }

    @Test("a recording that ended with an authorization failure resumes once the policy authorizes again")
    func resumesAfterAuthorizationFailure() async throws {
        let fixture = try DVRAuthorizationFixture()
        defer { fixture.cleanup() }
        let secondSegmentURL = fixture.segmentURL(11)
        fixture.registerPlainSource(sequences: [10, 11], isEnded: true)
        fixture.registerMedia(10)
        let refused = fixture.recorder(
            recovery: HLSLiveDVRRecoveryPack(policy: .resumable),
            requestPolicy: HLSRequestPolicy { request, _ in
                guard request.url == secondSegmentURL else { return request }
                throw NetworkError.authentication(.credential(.credentialExpired))
            })

        await #expect(throws: HLSLiveDVRError.authorizationFailed) {
            try await refused.record(from: fixture.sourceURL, to: fixture.destinationURL)
        }
        // The retained segment stays behind as a checkpoint, not as a package.
        #expect(!FileManager.default.fileExists(atPath: fixture.destinationURL.path))
        let recoveryRoot = HLSLiveDVRCheckpointStore(destinationURL: fixture.destinationURL).rootURL
        #expect(FileManager.default.fileExists(atPath: recoveryRoot.path))

        fixture.registerPlainSource(sequences: [10, 11], isEnded: true)
        fixture.registerMedia(11)
        let receipt = try await fixture.recorder(recovery: HLSLiveDVRRecoveryPack(policy: .resumable))
            .resume(from: fixture.sourceURL, to: fixture.destinationURL)

        #expect(receipt.segmentCount == 2)
        #expect(receipt.firstMediaSequence == 10)
        #expect(receipt.lastMediaSequence == 11)
        let requests = HLSLiveURLProtocol.capturedRequests().compactMap(\.url)
        #expect(requests.filter { $0 == fixture.segmentURL(10) }.count == 1)
        #expect(requests.filter { $0 == secondSegmentURL }.count == 1)
        #expect(!FileManager.default.fileExists(atPath: recoveryRoot.path))
    }

    @Test(
        "an authorization failure before the first checkpoint leaves nothing to resume",
        arguments: [DVRAuthorizationFailurePoint.entryPlaylist, .mediaResource]
    )
    func leavesNothingToResumeBeforeTheFirstCheckpoint(at point: DVRAuthorizationFailurePoint) async throws {
        let fixture = try DVRAuthorizationFixture()
        defer { fixture.cleanup() }
        fixture.registerSource(for: point)
        let recovery = HLSLiveDVRRecoveryPack(policy: .resumable)
        let refused = fixture.recorder(
            recovery: recovery,
            requestPolicy: HLSRequestPolicy { request, context in
                guard context.purpose == point.purpose else { return request }
                throw NetworkError.authentication(.credential(.credentialExpired))
            })

        await #expect(throws: HLSLiveDVRError.authorizationFailed) {
            try await refused.record(from: fixture.sourceURL, to: fixture.destinationURL)
        }
        // No segment was complete, so no checkpoint was saved and the
        // recording removed its recovery directory, as after any failure.
        let recoveryRoot = HLSLiveDVRCheckpointStore(destinationURL: fixture.destinationURL).rootURL
        #expect(!FileManager.default.fileExists(atPath: recoveryRoot.path))

        await #expect(throws: HLSLiveDVRError.recoveryUnavailable) {
            try await fixture.recorder(recovery: recovery)
                .resume(from: fixture.sourceURL, to: fixture.destinationURL)
        }
    }

    @Test(
        "an interstitial request's authentication failure ends the recording as an authorization failure",
        arguments: ["X-ASSET-URI", "X-ASSET-LIST"]
    )
    func reportsInterstitialAuthenticationFailure(sourceAttribute: String) async throws {
        let fixture = try DVRAuthorizationFixture()
        defer { fixture.cleanup() }
        fixture.registerSource(dateRange: DVRAuthorizationFixture.interstitial(sourceAttribute))
        fixture.registerMedia(10)
        let recorder = fixture.recorder(
            interstitials: HLSLiveDVRInterstitialPack(
                policy: .package,
                transfer: HLSTransferPack(retryPolicy: nil)
            ),
            requestPolicy: .refusingTimelineHost)

        await #expect(throws: HLSLiveDVRError.authorizationFailed) {
            try await recorder.record(from: fixture.sourceURL, to: fixture.destinationURL)
        }
        #expect(HLSLiveURLProtocol.capturedRequests().compactMap(\.url) == [fixture.sourceURL])
    }

    @Test(
        "the omission policy still omits an interstitial whose request could not be authorized",
        arguments: ["X-ASSET-URI", "X-ASSET-LIST"]
    )
    func omitsUnauthorizedInterstitial(sourceAttribute: String) async throws {
        let fixture = try DVRAuthorizationFixture()
        defer { fixture.cleanup() }
        fixture.registerSource(dateRange: DVRAuthorizationFixture.interstitial(sourceAttribute))
        fixture.registerMedia(10)

        // The event was already omitted while this failure was reported as a
        // transfer failure; its own case must not turn it into a fatal one.
        let receipt = try await fixture.recorder(
            interstitials: HLSLiveDVRInterstitialPack(
                policy: .package,
                failurePolicy: .omitEvent,
                transfer: HLSTransferPack(retryPolicy: nil)
            ),
            requestPolicy: .refusingTimelineHost
        ).record(from: fixture.sourceURL, to: fixture.destinationURL)

        #expect(receipt.segmentCount == 1)
        #expect(receipt.interstitialStatistics.retainedEventCount == 0)
        #expect(receipt.interstitialStatistics.omittedEventCount == 1)
    }

    // The schedule is resolved before any event exists to omit, so the
    // omission policy does not cover it.
    @Test(
        "a Date Range Schedule request's authentication failure ends the recording under either failure policy",
        arguments: [HLSLiveDVRInterstitialFailurePolicy.failRecording, .omitEvent]
    )
    func reportsScheduleAuthenticationFailure(
        failurePolicy: HLSLiveDVRInterstitialFailurePolicy
    ) async throws {
        let fixture = try DVRAuthorizationFixture()
        defer { fixture.cleanup() }
        fixture.registerSource(dateRange: DVRAuthorizationFixture.schedule)
        fixture.registerMedia(10)
        let recorder = fixture.recorder(
            interstitials: HLSLiveDVRInterstitialPack(policy: .package, failurePolicy: failurePolicy),
            requestPolicy: .refusingTimelineHost)

        await #expect(throws: HLSLiveDVRError.authorizationFailed) {
            try await recorder.record(from: fixture.sourceURL, to: fixture.destinationURL)
        }
        #expect(HLSLiveURLProtocol.capturedRequests().compactMap(\.url) == [fixture.sourceURL])
    }

    @Test(
        "a playlist's 401 or 403 response ends a recording as an authorization failure",
        arguments: [401, 403], [DVRAuthorizationFailurePoint.entryPlaylist, .playlistReload]
    )
    func reportsPlaylistAuthorizationStatus(
        statusCode: Int,
        at point: DVRAuthorizationFailurePoint
    ) async throws {
        let fixture = try DVRAuthorizationFixture()
        defer { fixture.cleanup() }
        let refusedURL: URL
        let expectedRequests: [URL]
        if point == .playlistReload {
            fixture.registerPlainSource(sequences: [10], isEnded: false)
            fixture.registerMedia(10)
            refusedURL = try fixture.blockingReloadURL(after: 10)
            expectedRequests = [fixture.sourceURL, fixture.segmentURL(10), refusedURL]
        } else {
            refusedURL = fixture.sourceURL
            expectedRequests = [refusedURL]
        }
        fixture.registerStatus(statusCode, for: refusedURL)

        let error = await #expect(throws: HLSLiveDVRError.self) {
            try await fixture.recorder().record(from: fixture.sourceURL, to: fixture.destinationURL)
        }

        #expect(error == .authorizationFailed)
        let report = HLSFailureReport.classify(try #require(error), backend: .liveDVR)
        #expect(report.category == .authorization)
        #expect(report.recovery == .provideFreshAuthorization)
        // The status was served, and the recording asked for nothing else.
        // A reload runs alongside the segment download, so the order varies.
        let requests = HLSLiveURLProtocol.capturedRequests().compactMap(\.url)
        #expect(requests.count == expectedRequests.count)
        #expect(Set(requests) == Set(expectedRequests))
        #expect(!FileManager.default.fileExists(atPath: fixture.destinationURL.path))
    }

    @Test("a playlist status that new credentials cannot change stays a transfer failure")
    func keepsOtherPlaylistStatusesAsTransferFailures() async throws {
        let fixture = try DVRAuthorizationFixture()
        defer { fixture.cleanup() }
        fixture.registerStatus(404, for: fixture.sourceURL)

        let error = await #expect(throws: HLSLiveDVRError.self) {
            try await fixture.recorder().record(from: fixture.sourceURL, to: fixture.destinationURL)
        }

        #expect(error == .transferFailed)
        #expect(HLSFailureReport.classify(try #require(error), backend: .liveDVR).category == .transport)
        #expect(HLSLiveURLProtocol.capturedRequests().compactMap(\.url) == [fixture.sourceURL])
    }

    @Test("a recording that a playlist 403 ended resumes from its checkpoint")
    func resumesAfterPlaylistAuthorizationStatus() async throws {
        let fixture = try DVRAuthorizationFixture()
        defer { fixture.cleanup() }
        let recovery = HLSLiveDVRRecoveryPack(policy: .resumable)
        fixture.registerPlainSource(sequences: [10], isEnded: false)
        fixture.registerMedia(10)
        let reloadURL = try fixture.blockingReloadURL(after: 10)
        fixture.registerStatus(403, for: reloadURL)

        await #expect(throws: HLSLiveDVRError.authorizationFailed) {
            try await fixture.recorder(recovery: recovery)
                .record(from: fixture.sourceURL, to: fixture.destinationURL)
        }
        #expect(HLSLiveURLProtocol.capturedRequests().compactMap(\.url).contains(reloadURL))
        let recoveryRoot = HLSLiveDVRCheckpointStore(destinationURL: fixture.destinationURL).rootURL
        #expect(FileManager.default.fileExists(atPath: recoveryRoot.path))

        fixture.registerPlainSource(sequences: [10, 11], isEnded: true)
        fixture.registerMedia(11)
        let receipt = try await fixture.recorder(recovery: recovery)
            .resume(from: fixture.sourceURL, to: fixture.destinationURL)

        #expect(receipt.segmentCount == 2)
        #expect(receipt.lastMediaSequence == 11)
        let requests = HLSLiveURLProtocol.capturedRequests().compactMap(\.url)
        #expect(requests.filter { $0 == fixture.segmentURL(10) }.count == 1)
    }

    @Test(
        "an interstitial asset playlist's 401 follows the interstitial failure policy",
        arguments: [HLSLiveDVRInterstitialFailurePolicy.failRecording, .omitEvent]
    )
    func reportsInterstitialPlaylistAuthorizationStatus(
        failurePolicy: HLSLiveDVRInterstitialFailurePolicy
    ) async throws {
        let fixture = try DVRAuthorizationFixture()
        defer { fixture.cleanup() }
        fixture.registerSource(dateRange: DVRAuthorizationFixture.interstitial("X-ASSET-URI"))
        fixture.registerMedia(10)
        fixture.registerStatus(401, for: try #require(URL(string: "https://ads.example/refused")))
        let recorder = fixture.recorder(
            interstitials: HLSLiveDVRInterstitialPack(
                policy: .package,
                failurePolicy: failurePolicy,
                transfer: HLSTransferPack(retryPolicy: nil)
            ))

        switch failurePolicy {
        case .failRecording:
            await #expect(throws: HLSLiveDVRError.authorizationFailed) {
                try await recorder.record(from: fixture.sourceURL, to: fixture.destinationURL)
            }
        case .omitEvent:
            let receipt = try await recorder.record(from: fixture.sourceURL, to: fixture.destinationURL)
            #expect(receipt.segmentCount == 1)
            #expect(receipt.interstitialStatistics.omittedEventCount == 1)
        }
        #expect(HLSLiveURLProtocol.capturedRequests().compactMap(\.url?.host).contains("ads.example"))
    }

    // Only `401` and `403` got the new case. Any other status on an asset
    // playlist was a packaging failure before and still is, so it is not the
    // `transferFailed` that the recording's own playlist reports.
    @Test(
        "an interstitial asset playlist's 404 stays a packaging failure and follows the failure policy",
        arguments: [HLSLiveDVRInterstitialFailurePolicy.failRecording, .omitEvent]
    )
    func keepsOtherInterstitialPlaylistStatusesAsPackagingFailures(
        failurePolicy: HLSLiveDVRInterstitialFailurePolicy
    ) async throws {
        let fixture = try DVRAuthorizationFixture()
        defer { fixture.cleanup() }
        fixture.registerSource(dateRange: DVRAuthorizationFixture.interstitial("X-ASSET-URI"))
        fixture.registerMedia(10)
        fixture.registerStatus(404, for: try #require(URL(string: "https://ads.example/refused")))
        let recorder = fixture.recorder(
            interstitials: HLSLiveDVRInterstitialPack(
                policy: .package,
                failurePolicy: failurePolicy,
                transfer: HLSTransferPack(retryPolicy: nil)
            ))

        switch failurePolicy {
        case .failRecording:
            await #expect(throws: HLSLiveDVRError.interstitialPackagingFailed) {
                try await recorder.record(from: fixture.sourceURL, to: fixture.destinationURL)
            }
        case .omitEvent:
            let receipt = try await recorder.record(from: fixture.sourceURL, to: fixture.destinationURL)
            #expect(receipt.segmentCount == 1)
            #expect(receipt.interstitialStatistics.omittedEventCount == 1)
        }
        #expect(HLSLiveURLProtocol.capturedRequests().compactMap(\.url?.host).contains("ads.example"))
    }

    @Test("the omission policy omits an interstitial whose asset list is answered 401")
    func omitsInterstitialWhoseAssetListStatusIsRefused() async throws {
        let fixture = try DVRAuthorizationFixture()
        defer { fixture.cleanup() }
        fixture.registerSource(dateRange: DVRAuthorizationFixture.interstitial("X-ASSET-LIST"))
        fixture.registerMedia(10)
        fixture.registerStatus(401, for: try #require(URL(string: "https://ads.example/refused")))

        let receipt = try await fixture.recorder(
            interstitials: HLSLiveDVRInterstitialPack(
                policy: .package,
                failurePolicy: .omitEvent,
                transfer: HLSTransferPack(retryPolicy: nil)
            )
        ).record(from: fixture.sourceURL, to: fixture.destinationURL)

        #expect(receipt.segmentCount == 1)
        #expect(receipt.interstitialStatistics.retainedEventCount == 0)
        #expect(receipt.interstitialStatistics.omittedEventCount == 1)
        #expect(HLSLiveURLProtocol.capturedRequests().compactMap(\.url?.host).contains("ads.example"))
    }

    // As with a refused schedule request, no event exists yet to omit.
    @Test("a schedule document answered 401 ends the recording under the omission policy too")
    func endsRecordingOnScheduleDocumentStatusUnderOmission() async throws {
        let fixture = try DVRAuthorizationFixture()
        defer { fixture.cleanup() }
        fixture.registerSource(dateRange: DVRAuthorizationFixture.schedule)
        fixture.registerMedia(10)
        fixture.registerStatus(401, for: try #require(URL(string: "https://ads.example/schedule.json")))
        let recorder = fixture.recorder(
            interstitials: HLSLiveDVRInterstitialPack(
                policy: .package,
                failurePolicy: .omitEvent,
                transfer: HLSTransferPack(retryPolicy: nil)
            ))

        await #expect(throws: HLSLiveDVRError.interstitialPackagingFailed) {
            try await recorder.record(from: fixture.sourceURL, to: fixture.destinationURL)
        }
        #expect(HLSLiveURLProtocol.capturedRequests().compactMap(\.url?.host).contains("ads.example"))
    }

    // These two documents are not playlists, and the shared failure report
    // does not call their status an authorization failure either.
    @Test(
        "a 401 on an asset list or a schedule document stays an interstitial packaging failure",
        arguments: [DVRAuthorizationFixture.interstitial("X-ASSET-LIST"), DVRAuthorizationFixture.schedule]
    )
    func keepsExternalDocumentStatusesAsPackagingFailures(dateRange: String) async throws {
        let fixture = try DVRAuthorizationFixture()
        defer { fixture.cleanup() }
        fixture.registerSource(dateRange: dateRange)
        fixture.registerMedia(10)
        fixture.registerStatus(401, for: try #require(URL(string: "https://ads.example/refused")))
        fixture.registerStatus(401, for: try #require(URL(string: "https://ads.example/schedule.json")))
        let recorder = fixture.recorder(
            interstitials: HLSLiveDVRInterstitialPack(
                policy: .package,
                transfer: HLSTransferPack(retryPolicy: nil)
            ))

        await #expect(throws: HLSLiveDVRError.interstitialPackagingFailed) {
            try await recorder.record(from: fixture.sourceURL, to: fixture.destinationURL)
        }
        #expect(HLSLiveURLProtocol.capturedRequests().compactMap(\.url?.host).contains("ads.example"))
    }
}

enum DVRAuthorizationFailurePoint: CaseIterable, Sendable {
    case entryPlaylist
    case playlistReload
    case encryptionKey
    case mediaResource

    var purpose: HLSRequestPurpose {
        switch self {
        case .entryPlaylist: .entryPlaylist
        case .playlistReload: .livePlaylistReload
        case .encryptionKey: .encryptionKey
        case .mediaResource: .mediaResource
        }
    }
}

private struct DVRAuthorizationFixture {
    /// The host of every interstitial and schedule request these tests refuse.
    static let timelineHost = "ads.example"

    /// An interstitial `EXT-X-DATERANGE` whose `sourceAttribute` (`X-ASSET-URI`
    /// or `X-ASSET-LIST`) points at ``timelineHost``.
    static func interstitial(_ sourceAttribute: String) -> String {
        #"ID="refused",CLASS="com.apple.hls.interstitial",START-DATE="2026-09-01T00:00:01.000Z",DURATION=2,"#
            + #"\#(sourceAttribute)="https://ads.example/refused""#
    }

    /// A Date Range Schedule declaration whose document is at ``timelineHost``.
    static let schedule =
        #"ID="schedule",CLASS="com.apple.hls.daterange-schedule",START-DATE="2026-09-01T00:00:00.000Z",DURATION=4,"#
        + #"X-URI="https://ads.example/schedule.json""#

    let rootURL: URL
    let destinationURL: URL
    let session: URLSession
    let sourceURL: URL
    let keyURL: URL

    init() throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "InnoNetwork-HLSLiveDVRAuthorization-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
        destinationURL = rootURL.appendingPathComponent("recording", isDirectory: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HLSLiveURLProtocol.self]
        session = URLSession(configuration: configuration)
        sourceURL = try #require(URL(string: "https://media.example/authorization.m3u8"))
        keyURL = try #require(URL(string: "https://media.example/authorization.key"))
    }

    func cleanup() {
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: rootURL)
        HLSLiveURLProtocol.reset()
    }

    /// The blocking reload a recording sends once it holds `sequence`.
    func blockingReloadURL(after sequence: Int) throws -> URL {
        try #require(URL(string: "\(sourceURL.absoluteString)?_HLS_msn=\(sequence + 1)"))
    }

    func segmentURL(_ sequence: Int) -> URL {
        sourceURL.deletingLastPathComponent().appendingPathComponent("authorization-\(sequence).ts")
    }

    func recorder(
        recovery: HLSLiveDVRRecoveryPack = HLSLiveDVRRecoveryPack(),
        interstitials: HLSLiveDVRInterstitialPack = HLSLiveDVRInterstitialPack(),
        requestPolicy: HLSRequestPolicy = HLSRequestPolicy()
    ) -> HLSLiveDVRRecorder {
        HLSLiveDVRRecorder(
            client: HLSLivePlaylistClient(session: session, requestPolicy: requestPolicy),
            configuration: .advanced(
                limits: HLSLiveDVRLimitPack(
                    maximumDuration: 60,
                    maximumSegmentCount: 20,
                    maximumMediaResourceBytes: 1_024,
                    maximumTotalMediaBytes: 4_096
                ),
                startPosition: .currentWindow,
                recovery: recovery,
                interstitials: interstitials
            )
        )
    }

    /// Registers everything a recording needs up to `point`, so the refused
    /// request is the only reason the recording ends.
    func registerSource(for point: DVRAuthorizationFailurePoint) {
        switch point {
        case .entryPlaylist:
            registerPlainSource(sequences: [10], isEnded: true)
        case .playlistReload:
            registerPlainSource(sequences: [10], isEnded: false)
            registerMedia(10)
        case .encryptionKey, .mediaResource:
            registerPlaylist(
                """
                #EXTM3U
                #EXT-X-TARGETDURATION:4
                #EXT-X-MEDIA-SEQUENCE:10
                #EXT-X-KEY:METHOD=AES-128,URI="authorization.key",IV=0x00000000000000000000000000000001
                #EXTINF:4,
                authorization-10.ts
                #EXT-X-ENDLIST
                """
            )
            HLSLiveURLProtocol.register(
                .init(
                    statusCode: 200,
                    data: Data(repeating: 7, count: 16),
                    headers: ["Content-Type": "application/octet-stream"]
                ),
                for: keyURL
            )
        }
    }

    func transportRequests(before point: DVRAuthorizationFailurePoint) -> [URL] {
        switch point {
        case .entryPlaylist: []
        case .playlistReload: [sourceURL, segmentURL(10)]
        case .encryptionKey: [sourceURL]
        case .mediaResource: [sourceURL, keyURL]
        }
    }

    func registerPlainSource(sequences: [Int], isEnded: Bool) {
        var lines = [
            "#EXTM3U",
            "#EXT-X-TARGETDURATION:4",
            "#EXT-X-MEDIA-SEQUENCE:\(sequences.first ?? 0)",
        ]
        if !isEnded {
            // A blocking reload follows the first snapshot without a polling
            // delay.
            lines.append("#EXT-X-SERVER-CONTROL:CAN-BLOCK-RELOAD=YES")
        }
        for sequence in sequences {
            lines.append("#EXTINF:4,")
            lines.append("authorization-\(sequence).ts")
        }
        if isEnded {
            lines.append("#EXT-X-ENDLIST")
        }
        registerPlaylist(lines.joined(separator: "\n") + "\n")
    }

    /// Registers a one-segment source that declares `dateRange`, an
    /// `EXT-X-DATERANGE` attribute list pointing at ``timelineHost``.
    func registerSource(dateRange: String) {
        registerPlaylist(
            """
            #EXTM3U
            #EXT-X-TARGETDURATION:4
            #EXT-X-MEDIA-SEQUENCE:10
            #EXT-X-PROGRAM-DATE-TIME:2026-09-01T00:00:00.000Z
            #EXT-X-DATERANGE:\(dateRange)
            #EXTINF:4,
            authorization-10.ts
            #EXT-X-ENDLIST
            """
        )
    }

    func registerMedia(_ sequence: Int) {
        let data = Data("segment-\(sequence)".utf8)
        HLSLiveURLProtocol.register(
            .init(
                statusCode: 200,
                data: data,
                headers: [
                    "Content-Length": "\(data.count)",
                    "Content-Type": "application/octet-stream",
                ]
            ),
            for: segmentURL(sequence)
        )
    }

    /// Queues an empty response with `statusCode` for `url`, after anything
    /// already registered for it.
    func registerStatus(_ statusCode: Int, for url: URL) {
        HLSLiveURLProtocol.register(.init(statusCode: statusCode, data: Data(), headers: [:]), for: url)
    }

    private func registerPlaylist(_ playlist: String) {
        HLSLiveURLProtocol.register(
            .init(
                statusCode: 200,
                data: Data(playlist.utf8),
                headers: ["Content-Type": "application/vnd.apple.mpegurl"]
            ),
            for: sourceURL
        )
    }
}

extension HLSRequestPolicy {
    /// Refuses every request to the timeline host with the core's typed
    /// authentication failure, before it reaches the transport.
    fileprivate static var refusingTimelineHost: HLSRequestPolicy {
        HLSRequestPolicy { request, _ in
            guard request.url?.host == DVRAuthorizationFixture.timelineHost else { return request }
            throw NetworkError.authentication(.credential(.credentialExpired))
        }
    }
}
