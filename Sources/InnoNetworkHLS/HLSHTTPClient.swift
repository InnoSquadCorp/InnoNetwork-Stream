import Foundation
import InnoNetwork

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

package struct HLSHTTPTransfer: Sendable {
    package let response: URLResponse
    package let finalURL: URL
    package let chunks: AsyncThrowingStream<Data, Error>
    package let cancel: @Sendable () -> Void
}

package struct HLSHTTPClient: Sendable {
    private let session: URLSession
    private let requestContext: NetworkRequestContext
    private let requestPolicy: HLSRequestPolicy

    init(
        session: URLSession,
        requestContext: NetworkRequestContext,
        requestAdapter:
            @escaping @Sendable (URLRequest) async throws -> URLRequest
    ) {
        self.session = session
        self.requestContext = requestContext
        self.requestPolicy = HLSRequestPolicy { request, _ in
            try await requestAdapter(request)
        }
    }

    init(
        session: URLSession,
        requestContext: NetworkRequestContext,
        requestPolicy: HLSRequestPolicy
    ) {
        self.session = session
        self.requestContext = requestContext
        self.requestPolicy = requestPolicy
    }

    var eventObservers: [any NetworkEventObserving] {
        requestContext.eventObservers
    }

    package func transfer(
        _ request: URLRequest,
        purpose: HLSRequestPurpose,
        resourceIndex: Int? = nil,
        maximumBytes: Int,
        requestID: UUID = UUID(),
        retryIndex: Int = 0,
        disablesCaching: Bool = false
    ) async throws -> HLSHTTPTransfer {
        let context = HLSRequestContext(
            requestID: requestID,
            purpose: purpose,
            resourceIndex: resourceIndex,
            retryIndex: retryIndex
        )
        await requestPolicy.emit(.requestStarted(context))

        var adaptedRequest: URLRequest
        do {
            try Task.checkCancellation()
            adaptedRequest = try await requestPolicy.adapt(
                request,
                context: context
            )
            try Task.checkCancellation()
            // Retry eligibility is derived from the original bodyless GET.
            // Authentication and URL adaptation must not change that contract.
            guard adaptedRequest.httpMethod == "GET",
                adaptedRequest.httpBody == nil,
                adaptedRequest.httpBodyStream == nil
            else {
                throw NetworkError.configuration(
                    reason: .invalidRequest(
                        "HLS request policies must preserve bodyless GET semantics."
                    )
                )
            }
        } catch {
            await requestPolicy.emit(
                .requestFailed(
                    context,
                    failure: Self.isCancellation(error)
                        ? .cancellation
                        : .adaptation
                )
            )
            throw error
        }
        if disablesCaching {
            adaptedRequest.cachePolicy = .reloadIgnoringLocalCacheData
            adaptedRequest.setValue(
                "no-store",
                forHTTPHeaderField: "Cache-Control"
            )
        }
        let transfer: BoundedNetworkTransfer
        do {
            try Task.checkCancellation()
            transfer = try await session.boundedTransfer(
                for: adaptedRequest,
                context: requestContext,
                maximumResponseBytes: Int64(maximumBytes),
                requestID: requestID,
                retryIndex: retryIndex
            )
        } catch {
            await requestPolicy.emit(
                .requestFailed(
                    context,
                    failure: Self.isCancellation(error)
                        ? .cancellation
                        : .transport
                )
            )
            throw error
        }
        let finalURL =
            transfer.finalRequest?.url
            ?? transfer.response.url
            ?? adaptedRequest.url
        guard let finalURL else {
            transfer.cancel()
            await requestPolicy.emit(
                .requestFailed(
                    context,
                    failure: .transport
                )
            )
            throw HLSDownloadError.invalidPlaylist
        }
        await requestPolicy.emit(
            .responseReceived(
                context,
                statusCode: (transfer.response as? HTTPURLResponse)?.statusCode
            )
        )
        return HLSHTTPTransfer(
            response: transfer.response,
            finalURL: finalURL,
            chunks: transfer.chunks,
            cancel: transfer.cancel
        )
    }

    package static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError || Task.isCancelled {
            return true
        }
        if case .cancelled = error as? NetworkError {
            return true
        }
        let cocoaError = error as NSError
        return cocoaError.domain == NSURLErrorDomain
            && cocoaError.code == NSURLErrorCancelled
    }

    package static func isBodyLimitExceeded(_ error: Error) -> Bool {
        if let networkError = error as? NetworkError {
            switch networkError {
            case .policyRejected(.responseBodyLimitExceeded):
                // InnoNetwork 7.0 reports its bounded-transfer limit as a
                // typed policy rejection.
                return true
            case .underlying(let underlyingError, _):
                // A wrapped error can still carry the core limit code.
                return underlyingError.domain == NetworkError.errorDomain
                    && underlyingError.code
                        == NetworkErrorCode.responseBodyLimitExceeded.rawValue
            default:
                return false
            }
        }
        let cocoaError = error as NSError
        return cocoaError.domain == NetworkError.errorDomain
            && cocoaError.code
                == NetworkErrorCode.responseBodyLimitExceeded.rawValue
    }

    /// Whether `error` is a failure that only new credentials resolve: the
    /// core's typed authentication failure, thrown as is by a request policy
    /// or already wrapped as an HLS transfer failure, or an HLS request that
    /// was answered `401` or `403`.
    ///
    /// A boundary that reports no transport detail uses this to keep the one
    /// fact its caller must act on. The decision itself is the category
    /// `HLSFailureReport` gives the failure, so the two cannot drift apart.
    package static func isAuthorizationFailure(_ error: Error) -> Bool {
        // The backend selects the advice only, never the category.
        HLSFailureReport.classify(
            HLSDownloadError.wrappingTransferFailure(error),
            backend: .playlistInspection
        ).category == .authorization
    }
}
