import InnoNetworkHLS

extension HLSLiveConfigurationError: HLSFailureCategorizing {
    public var hlsFailureCategory: HLSFailureCategory { .configuration }
}
extension HLSLiveDVRError: HLSFailureCategorizing {
    public var hlsFailureCategory: HLSFailureCategory {
        switch self {
        case .invalidDestination: .configuration
        case .transferFailed: .transport
        // No recovery action of its own: the category's advice applies.
        case .authorizationFailed: .authorization
        case .invalidByteRangeResponse, .noSegmentsRecorded, .liveWindowAdvanced: .invalidInput
        case .unsupportedFeature, .recoveryDisabled: .unsupported
        case .mediaResourceTooLarge, .insufficientDiskCapacity, .renditionLimitExceeded,
            .playbackSnapshotRequestLimitExceeded, .interstitialEventLimitExceeded, .interstitialPlaylistLimitExceeded,
            .interstitialStorageLimitReached:
            .resourceLimit
        case .invalidEncryptionKey, .decryptionFailed: .security
        case .invalidMediaResponseStatus(let status), .invalidEncryptionKeyResponseStatus(let status):
            status == 401 || status == 403 ? .authorization : .transport
        default: .storage
        }
    }
    public var hlsRecoveryAction: HLSRecoveryAction? {
        switch self {
        case .invalidMediaResponseStatus(let status), .invalidEncryptionKeyResponseStatus(let status):
            if status == 401 || status == 403 { return .provideFreshAuthorization }
            return [408, 429, 500, 502, 503, 504].contains(status) ? .resumeSubjectToCheckpoint : .inspectInput
        default: return nil
        }
    }
}

extension HLSLiveDVRError {
    /// The failure a recording reports for a request that ended with `error`.
    ///
    /// A recording exposes no transport detail. It keeps one distinction,
    /// because the caller acts on it differently: InnoNetwork's typed
    /// authentication failure, or a playlist answered `401` or `403`, comes
    /// back on every attempt until the credentials change, so it must not
    /// read as a transfer to resume.
    static func transferFailure(for error: any Error) -> HLSLiveDVRError {
        HLSHTTPClient.isAuthorizationFailure(error)
            ? .authorizationFailed : .transferFailed
    }
}
