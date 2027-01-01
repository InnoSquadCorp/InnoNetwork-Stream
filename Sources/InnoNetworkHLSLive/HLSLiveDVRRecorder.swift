import Foundation
import InnoNetworkHLS

private enum HLSLiveDVRRecordingMode: Sendable {
    case fresh
    case resume
}

/// Records complete live segments into one bounded local HLS package.
public struct HLSLiveDVRRecorder: Sendable {
    private let liveClient: HLSLivePlaylistClient
    private let resourceWriter: HLSLiveDVRResourceWriter
    private let configuration: HLSLiveDVRConfiguration
    private let checkpointPersistence: HLSLiveDVRCheckpointStore.Persistence

    /// Creates a recorder backed by the default live client.
    public init(
        configuration: HLSLiveDVRConfiguration = .safeDefaults()
    ) {
        self.init(
            client: HLSLivePlaylistClient(),
            configuration: configuration
        )
    }

    /// Creates a recorder that reuses a configured live client's session,
    /// request policy, variant selection, and Content Steering behavior.
    public init(
        client: HLSLivePlaylistClient,
        configuration: HLSLiveDVRConfiguration = .safeDefaults()
    ) {
        self.init(
            client: client,
            configuration: configuration,
            checkpointPersistence: HLSLiveDVRCheckpointStore.Persistence()
        )
    }

    // Tests inject I/O failures at the real recorder's commit boundary. Public
    // construction always uses the store's unchanged production operations.
    init(
        client: HLSLivePlaylistClient,
        configuration: HLSLiveDVRConfiguration,
        checkpointPersistence: HLSLiveDVRCheckpointStore.Persistence
    ) {
        self.checkpointPersistence = checkpointPersistence
        self.liveClient = client
        self.resourceWriter = HLSLiveDVRResourceWriter(
            client: client.resourceClient,
            configuration: configuration
        )
        self.configuration = configuration
    }

    /// Records until the source ends or the configured retention policy
    /// finishes the recording at a duration, segment-count, or byte limit.
    ///
    /// Only the atomically committed package becomes visible at
    /// `destinationDirectoryURL`. The default removes staging after
    /// interruption; opt-in recovery preserves only its last durable complete-
    /// segment checkpoint.
    public func record(
        from sourceURL: URL,
        to destinationDirectoryURL: URL
    ) async throws -> HLSLiveDVRReceipt {
        try await execute(
            sourceURL: sourceURL,
            destinationDirectoryURL: destinationDirectoryURL,
            onProgress: { _ in }
        )
    }

    /// Starts a bounded recording with explicit stop, commit, and discard
    /// control.
    ///
    /// Retain the returned handle for the recording lifetime. Progress and
    /// the terminal receipt are available from ``HLSLiveDVRRecording/events``.
    public func startRecording(
        from sourceURL: URL,
        to destinationDirectoryURL: URL
    ) -> HLSLiveDVRRecording {
        makeRecording(
            from: sourceURL,
            to: destinationDirectoryURL,
            mode: .fresh
        )
    }

    /// Resumes an opt-in recording from its last complete-segment checkpoint.
    ///
    /// The caller supplies a fresh source URL. Query and fragment values are
    /// excluded from source identity so an expired signed URL can be replaced.
    public func resumeRecording(
        from sourceURL: URL,
        to destinationDirectoryURL: URL
    ) -> HLSLiveDVRRecording {
        makeRecording(
            from: sourceURL,
            to: destinationDirectoryURL,
            mode: .resume
        )
    }

    /// Resumes an opt-in recording and waits for its atomic commit.
    ///
    /// The caller supplies a fresh source URL. Query and fragment values are
    /// excluded from source identity so an expired signed URL can be replaced.
    public func resume(
        from sourceURL: URL,
        to destinationDirectoryURL: URL
    ) async throws -> HLSLiveDVRReceipt {
        try await execute(
            sourceURL: sourceURL,
            destinationDirectoryURL: destinationDirectoryURL,
            mode: .resume,
            onProgress: { _ in }
        )
    }

    /// Removes an owned recovery checkpoint without touching a committed
    /// destination.
    public func discardRecovery(
        for destinationDirectoryURL: URL
    ) async throws {
        guard destinationDirectoryURL.isFileURL else {
            throw HLSLiveDVRError.invalidDestination
        }
        let lease: HLSDestinationLease
        do {
            lease = try await HLSDestinationLease.acquire(
                for: destinationDirectoryURL
            )
        } catch HLSDownloadError.destinationInUse {
            throw HLSLiveDVRError.destinationInUse
        } catch {
            throw HLSLiveDVRError.storageFailed
        }
        do {
            try HLSLiveDVRCheckpointStore(
                destinationURL: destinationDirectoryURL
            ).cleanup()
            await lease.release()
        } catch {
            await lease.release()
            throw error
        }
    }

    private func makeRecording(
        from sourceURL: URL,
        to destinationDirectoryURL: URL,
        mode: HLSLiveDVRRecordingMode
    ) -> HLSLiveDVRRecording {
        let (stream, continuation) =
            AsyncThrowingStream<
                HLSLiveDVREvent,
                Error
            >.makeStream(
                bufferingPolicy: .bufferingNewest(64)
            )
        let control = HLSLiveDVRRecordingControl()
        let channel = HLSOperationChannel<HLSLiveDVREvent, HLSLiveDVRReceipt>()
        let recorder = self
        let task = Task<HLSLiveDVRReceipt, Error> {
            do {
                let receipt = try await recorder.execute(
                    sourceURL: sourceURL,
                    destinationDirectoryURL:
                        destinationDirectoryURL,
                    control: control,
                    mode: mode
                ) {
                    continuation.yield(.progress($0))
                    channel.emit(.progress($0))
                }
                await control.finishPlaybackSnapshotRequests()
                continuation.yield(.completed(receipt))
                continuation.finish()
                channel.emit(.completed(receipt))
                channel.finish(.success(receipt))
                return receipt
            } catch is CancellationError {
                await control.finishPlaybackSnapshotRequests()
                continuation.finish()
                channel.finish(.failure(CancellationError()))
                throw CancellationError()
            } catch {
                await control.finishPlaybackSnapshotRequests()
                continuation.finish(throwing: error)
                channel.finish(.failure(error))
                throw error
            }
        }
        return HLSLiveDVRRecording(
            events: stream,
            channel: channel,
            control: control,
            task: task
        )
    }

    /// Starts a bounded, independently cancellable recording event stream.
    ///
    /// A slow consumer may miss older progress snapshots, but the newest
    /// progress and terminal receipt remain buffered.
    public func events(
        from sourceURL: URL,
        to destinationDirectoryURL: URL
    ) -> AsyncThrowingStream<HLSLiveDVREvent, Error> {
        let (stream, continuation) =
            AsyncThrowingStream<
                HLSLiveDVREvent,
                Error
            >.makeStream(
                bufferingPolicy: .bufferingNewest(64)
            )
        let recorder = self
        let task = Task {
            do {
                let receipt = try await recorder.execute(
                    sourceURL: sourceURL,
                    destinationDirectoryURL:
                        destinationDirectoryURL
                ) {
                    continuation.yield(.progress($0))
                }
                continuation.yield(.completed(receipt))
                continuation.finish()
            } catch is CancellationError {
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in
            task.cancel()
        }
        return stream
    }

    private func execute(
        sourceURL: URL,
        destinationDirectoryURL: URL,
        control: HLSLiveDVRRecordingControl? = nil,
        mode: HLSLiveDVRRecordingMode = .fresh,
        onProgress:
            @escaping @Sendable (HLSLiveDVRProgress) -> Void
    ) async throws -> HLSLiveDVRReceipt {
        guard destinationDirectoryURL.isFileURL else {
            throw HLSLiveDVRError.invalidDestination
        }

        let lease: HLSDestinationLease
        do {
            lease = try await HLSDestinationLease.acquire(
                for: destinationDirectoryURL
            )
        } catch let error as HLSDownloadError {
            switch error {
            case .destinationInUse:
                throw HLSLiveDVRError.destinationInUse
            default:
                throw HLSLiveDVRError.storageFailed
            }
        } catch {
            throw HLSLiveDVRError.storageFailed
        }

        do {
            let receipt = try await performRecording(
                from: sourceURL,
                to: destinationDirectoryURL,
                control: control,
                mode: mode,
                onProgress: onProgress
            )
            await lease.release()
            return receipt
        } catch {
            await lease.release()
            throw error
        }
    }

    private func performRecording(
        from sourceURL: URL,
        to destinationDirectoryURL: URL,
        control: HLSLiveDVRRecordingControl?,
        mode: HLSLiveDVRRecordingMode,
        onProgress:
            @escaping @Sendable (HLSLiveDVRProgress) -> Void
    ) async throws -> HLSLiveDVRReceipt {
        let fileManager = FileManager.default
        guard
            !HLSLiveDVRFileSystem.itemExists(
                at: destinationDirectoryURL
            )
        else {
            throw HLSLiveDVRError.destinationAlreadyExists
        }

        let checkpointStore: HLSLiveDVRCheckpointStore?
        var pendingCheckpoint: HLSLiveDVRCheckpoint?
        let workspace: HLSLiveDVRWorkspace
        switch (configuration.recovery.policy, mode) {
        case (.disabled, .fresh):
            checkpointStore = nil
            pendingCheckpoint = nil
            workspace = try HLSLiveDVRWorkspace.make(
                for: destinationDirectoryURL
            )
        case (.disabled, .resume):
            throw HLSLiveDVRError.recoveryDisabled
        case (.resumable, .fresh):
            let store = HLSLiveDVRCheckpointStore(
                destinationURL: destinationDirectoryURL,
                persistence: checkpointPersistence
            )
            checkpointStore = store
            pendingCheckpoint = nil
            workspace = try store.prepareFresh()
        case (.resumable, .resume):
            let store = HLSLiveDVRCheckpointStore(
                destinationURL: destinationDirectoryURL,
                persistence: checkpointPersistence
            )
            let recovery = try store.resume(sourceURL: sourceURL)
            checkpointStore = store
            pendingCheckpoint = recovery.1
            workspace = recovery.0
        }
        var committed = false
        var preservesRecovery = pendingCheckpoint != nil
        var checkpointedFilePaths = Set(
            pendingCheckpoint?.files.map(\.relativePath) ?? []
        )
        defer {
            if !committed {
                if let checkpointStore {
                    if !preservesRecovery {
                        try? checkpointStore.cleanup()
                    }
                } else {
                    try? fileManager.removeItem(
                        at: workspace.directoryURL
                    )
                }
            }
        }

        var state = HLSLiveDVRRecordingState(
            configuration: configuration,
            workspace: workspace
        )
        let usesRollingRetention =
            configuration.limits.retentionPolicy == .rollingWindow
        var skippedInitialPrimaryPrefix = false
        let resourceContext = resourceWriter.makeContext(
            workspace: workspace
        )
        let preloadCoordinator = resourceWriter.makePreloadCoordinator(
            workspace: workspace,
            context: resourceContext
        )
        let interstitialPackager = HLSLiveDVRInterstitialPackager(
            client: liveClient.resourceClient,
            configuration: configuration
        )
        let snapshots:
            AsyncThrowingStream<
                HLSLivePlaylistSnapshot,
                Error
            >
        let producer = liveClient.makeSnapshotStream(from: sourceURL)
        var snapshotRelayTask: Task<Void, Never>?
        if let control {
            let (stream, continuation) =
                AsyncThrowingStream<
                    HLSLivePlaylistSnapshot,
                    Error
                >.makeStream(
                    bufferingPolicy: .bufferingNewest(1)
                )
            let task = Task {
                do {
                    for try await snapshot in producer.stream {
                        continuation.yield(snapshot)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            await control.installSnapshotRelayTask(task)
            snapshots = stream
            snapshotRelayTask = task
        } else {
            snapshots = producer.stream
        }
        let relay = snapshotRelayTask
        func finishSnapshots() async {
            relay?.cancel()
            producer.task.cancel()
            await relay?.value
            await producer.task.value
        }
        do {
            recordingLoop: for try await snapshot in snapshots {
                if let control,
                    await control.shouldStopAndCommit
                {
                    break recordingLoop
                }
                if let checkpoint = pendingCheckpoint {
                    try state.restore(checkpoint, in: snapshot)
                    pendingCheckpoint = nil
                }
                try state.validatePresentation(snapshot)
                try await interstitialPackager.update(
                    from: snapshot,
                    state: &state
                )
                await preloadCoordinator?.update(from: snapshot)
                if let statistics = await preloadCoordinator?
                    .statisticsSnapshot()
                {
                    state.preloadStatistics = statistics
                }
                let candidates = try state.candidates(
                    in: snapshot
                )
                let partUpdate = state.updateStagedParts(
                    from: snapshot
                )
                try await stageParts(
                    partUpdate,
                    state: &state,
                    context: resourceContext,
                    preloadCoordinator: preloadCoordinator,
                    onProgress: onProgress
                )
                let renditionRequests = try state.renditionRequests(
                    in: snapshot
                )
                var renditionSnapshots: [(HLSLiveDVRRenditionRequest, HLSLivePlaylistSnapshot)] = []
                for request in renditionRequests {
                    let renditionSnapshot =
                        try await liveClient
                        .renditionSnapshot(
                            from: request.url,
                            multivariantVariables:
                                request.multivariantVariables,
                            generation: request.generation
                        )
                    try state.validateRendition(
                        renditionSnapshot,
                        at: request.index
                    )
                    renditionSnapshots.append(
                        (request, renditionSnapshot)
                    )
                }
                var pendingRenditions: [(index: Int, candidates: [HLSLiveSegment], offset: Int)] = []
                for (request, renditionSnapshot) in renditionSnapshots {
                    pendingRenditions.append(
                        (
                            request.index,
                            try state.renditionCandidates(
                                in: renditionSnapshot,
                                at: request.index
                            ),
                            0
                        ))
                }
                for segment in candidates {
                    let previousBoundary = state
                    guard state.canRetain(segment) else {
                        if usesRollingRetention {
                            throw HLSLiveDVRError.storageFailed
                        }
                        break recordingLoop
                    }
                    if usesRollingRetention, state.segments.isEmpty,
                        let primaryStart = segment.programDateTime
                    {
                        // A fresh rolling recording may start at the common
                        // dated window of its tracks. Once a coherent boundary
                        // exists, missing mandatory coverage still fails.
                        for index in pendingRenditions.indices {
                            while pendingRenditions[index].offset
                                < pendingRenditions[index].candidates.count
                            {
                                let candidate = pendingRenditions[index].candidates[
                                    pendingRenditions[index].offset
                                ]
                                guard let start = candidate.programDateTime,
                                    start.addingTimeInterval(candidate.duration) <= primaryStart
                                else { break }
                                pendingRenditions[index].offset += 1
                            }
                        }
                        if pendingRenditions.contains(where: { pending in
                            guard pending.offset < pending.candidates.count,
                                let firstStart = pending.candidates[pending.offset].programDateTime
                            else { return false }
                            return firstStart > primaryStart.addingTimeInterval(0.5)
                        }) {
                            state.lastObservedSequence = segment.sequenceNumber
                            skippedInitialPrimaryPrefix = true
                            continue
                        }
                    }
                    // Extend each external track only to this primary boundary.
                    // A whole playlist of future audio must not consume the
                    // stop-at-limit budget or the rolling disk window first.
                    for pendingIndex in pendingRenditions.indices {
                        let pending = pendingRenditions[pendingIndex]
                        let segmentsToRetain = renditionCandidates(
                            pending.candidates.dropFirst(pending.offset),
                            through: segment,
                            retained: state.renditionStates[pending.index],
                            primaryDuration: state.recordedDuration
                        )
                        for renditionSegment in segmentsToRetain {
                            guard
                                state.canRetainRendition(
                                    renditionSegment,
                                    at: pending.index
                                )
                            else {
                                if usesRollingRetention {
                                    throw HLSLiveDVRError.unsupportedFeature(
                                        .incompleteExternalRendition
                                    )
                                }
                                try rollbackRetainedBoundary(previousBoundary, state: &state)
                                break recordingLoop
                            }
                            try state.validateRenditionSegment(
                                renditionSegment,
                                at: pending.index
                            )
                            guard
                                try await resourceWriter.retainRenditionInitializationIfNeeded(
                                    for: renditionSegment,
                                    at: pending.index,
                                    state: &state,
                                    context: resourceContext
                                ),
                                try await resourceWriter.retainRendition(
                                    renditionSegment,
                                    at: pending.index,
                                    state: &state,
                                    context: resourceContext
                                )
                            else {
                                if usesRollingRetention {
                                    throw HLSLiveDVRError.unsupportedFeature(
                                        .incompleteExternalRendition
                                    )
                                }
                                try rollbackRetainedBoundary(previousBoundary, state: &state)
                                break recordingLoop
                            }
                            pendingRenditions[pendingIndex].offset += 1
                        }
                    }
                    try state.validate(segment)
                    guard
                        try await resourceWriter
                            .retainInitializationIfNeeded(
                                for: segment,
                                state: &state,
                                context: resourceContext,
                                preloadCoordinator:
                                    preloadCoordinator
                            )
                    else {
                        if usesRollingRetention {
                            throw HLSLiveDVRError.storageFailed
                        }
                        try rollbackRetainedBoundary(previousBoundary, state: &state)
                        break recordingLoop
                    }
                    let didRetain = try await resourceWriter.retain(
                        segment,
                        state: &state,
                        context: resourceContext
                    )
                    guard didRetain else {
                        if usesRollingRetention {
                            throw HLSLiveDVRError.storageFailed
                        }
                        try rollbackRetainedBoundary(previousBoundary, state: &state)
                        break recordingLoop
                    }
                    if let statistics = await preloadCoordinator?
                        .statisticsSnapshot()
                    {
                        state.preloadStatistics = statistics
                    }
                    if usesRollingRetention {
                        try state.finalizeRollingPresentation()
                    }
                    try state.validateRenditionCoverage()
                    // Publish the complete A/V boundary before deleting files
                    // referenced by the previous durable checkpoint. Do this
                    // for every segment, including a large initial snapshot.
                    try persistRetainedBoundary(
                        sourceURL: sourceURL,
                        checkpointStore: checkpointStore,
                        checkpointedFilePaths: &checkpointedFilePaths,
                        preservesRecovery: &preservesRecovery,
                        state: &state
                    )
                    await fulfillPlaybackSnapshotRequests(
                        control: control,
                        state: state
                    )
                    onProgress(state.progress)
                    if let control,
                        await control.shouldStopAndCommit
                    {
                        break recordingLoop
                    }
                    if state.reachedLimit {
                        break recordingLoop
                    }
                }
                if snapshot.isEnded {
                    break
                }
            }
        } catch is CancellationError {
            await finishSnapshots()
            _ = await preloadCoordinator?.cancelAll()
            await interstitialPackager.cancelPreloads()
            if let control,
                await control.shouldCancelAndDiscard
            {
                preservesRecovery = false
            }
            throw CancellationError()
        } catch let error as HLSLiveDVRError {
            await finishSnapshots()
            _ = await preloadCoordinator?.cancelAll()
            await interstitialPackager.cancelPreloads()
            throw error
        } catch let error as HLSDownloadError {
            await finishSnapshots()
            _ = await preloadCoordinator?.cancelAll()
            await interstitialPackager.cancelPreloads()
            switch error {
            case .separateAudioRenditionUnsupported:
                throw HLSLiveDVRError.unsupportedFeature(
                    .externalRendition
                )
            default:
                // A playlist's status arrives here; `401` and `403` are the
                // ones new credentials resolve.
                throw HLSLiveDVRError.transferFailure(for: error)
            }
        } catch {
            await finishSnapshots()
            _ = await preloadCoordinator?.cancelAll()
            await interstitialPackager.cancelPreloads()
            // A playlist request rethrows its request policy's error as is.
            throw HLSLiveDVRError.transferFailure(for: error)
        }

        await finishSnapshots()
        if let statistics = await preloadCoordinator?.cancelAll() {
            state.preloadStatistics = statistics
        }
        await interstitialPackager.cancelPreloads()
        if let control,
            await control.shouldCancelAndDiscard
        {
            preservesRecovery = false
            throw CancellationError()
        }
        try Task.checkCancellation()
        if skippedInitialPrimaryPrefix, state.segments.isEmpty {
            throw HLSLiveDVRError.unsupportedFeature(.incompleteExternalRendition)
        }
        try resourceWriter.discardAllStagedParts(state: &state)
        if !state.segments.isEmpty {
            try state.validateRenditionCoverage()
            // A metadata-only final snapshot can expire an interstitial
            // without appending media. Persist that new boundary before
            // deleting anything the previous checkpoint still references.
            try persistRetainedBoundary(
                sourceURL: sourceURL,
                checkpointStore: checkpointStore,
                checkpointedFilePaths: &checkpointedFilePaths,
                preservesRecovery: &preservesRecovery,
                state: &state
            )
        }
        let receipt = try state.commit(
            to: destinationDirectoryURL
        )
        committed = true
        try? checkpointStore?.cleanup()
        return receipt
    }

    private func fulfillPlaybackSnapshotRequests(
        control: HLSLiveDVRRecordingControl?,
        state: HLSLiveDVRRecordingState
    ) async {
        guard let control else {
            return
        }
        let requests = await control.takePlaybackSnapshotRequests()
        var processableRequests: [HLSLiveDVRPlaybackSnapshotRequest] = []
        for request in requests {
            if await request.shouldProcess {
                processableRequests.append(request)
            } else {
                await control.completePlaybackSnapshotRequest(request)
            }
        }
        guard !processableRequests.isEmpty else {
            return
        }
        let sharedSnapshot: HLSLiveDVRSharedPlaybackSnapshot
        do {
            sharedSnapshot = HLSLiveDVRSharedPlaybackSnapshot(
                snapshot: try state.freezePlaybackSnapshot(),
                userCount: processableRequests.count
            )
        } catch let error as HLSLiveDVRError {
            for request in processableRequests {
                await request.fail(error)
                await control.completePlaybackSnapshotRequest(request)
            }
            return
        } catch {
            for request in processableRequests {
                await request.fail(.storageFailed)
                await control.completePlaybackSnapshotRequest(request)
            }
            return
        }
        for request in processableRequests {
            let task = Task<HLSLiveDVRReceipt, Error> {
                do {
                    let receipt = try await capturePlaybackSnapshot(
                        to: request.destinationDirectoryURL,
                        snapshot: sharedSnapshot.snapshot
                    )
                    await sharedSnapshot.release()
                    return receipt
                } catch {
                    await sharedSnapshot.release()
                    throw error
                }
            }
            guard await request.installOperationTask(task) else {
                Task {
                    _ = try? await task.value
                    await control.completePlaybackSnapshotRequest(request)
                }
                continue
            }
            Task {
                do {
                    await request.succeed(try await task.value)
                } catch is CancellationError {
                    await request.cancel()
                } catch let error as HLSLiveDVRError {
                    await request.fail(error)
                } catch {
                    await request.fail(.storageFailed)
                }
                await control.completePlaybackSnapshotRequest(request)
            }
        }
    }

    private func capturePlaybackSnapshot(
        to destinationDirectoryURL: URL,
        snapshot: HLSLiveDVRFrozenPlaybackSnapshot
    ) async throws -> HLSLiveDVRReceipt {
        let lease: HLSDestinationLease
        do {
            lease = try await HLSDestinationLease.acquire(
                for: destinationDirectoryURL
            )
        } catch HLSDownloadError.destinationInUse {
            throw HLSLiveDVRError.destinationInUse
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw HLSLiveDVRError.storageFailed
        }
        do {
            let receipt = try await snapshot.publish(
                to: destinationDirectoryURL
            )
            await lease.release()
            return receipt
        } catch {
            await lease.release()
            throw error
        }
    }

    private func rollbackRetainedBoundary(
        _ previous: HLSLiveDVRRecordingState,
        state: inout HLSLiveDVRRecordingState
    ) throws {
        let newPaths = Set(state.retainedMediaRelativePaths)
            .subtracting(previous.retainedMediaRelativePaths)
        try resourceWriter.discard(newPaths.sorted(), workspace: state.workspace)
        // Part fallback may already have discarded files, and preloads may
        // have been consumed. Restore track accounting without resurrecting
        // that transient state or reusing emitted resource request indices.
        let currentParts = state.partState
        let currentPreloads = state.preloadStatistics
        let nextResourceIndex = state.nextResourceIndex
        state = previous
        state.partState = currentParts
        state.preloadStatistics = currentPreloads
        state.nextResourceIndex = nextResourceIndex
    }

    private func persistRetainedBoundary(
        sourceURL: URL,
        checkpointStore: HLSLiveDVRCheckpointStore?,
        checkpointedFilePaths: inout Set<String>,
        preservesRecovery: inout Bool,
        state: inout HLSLiveDVRRecordingState
    ) throws {
        if let checkpointStore {
            try resourceWriter.discardAllStagedParts(state: &state)
            let checkpoint = try state.checkpoint(sourceURL: sourceURL)
            let newFiles = checkpoint.files.filter {
                !checkpointedFilePaths.contains($0.relativePath)
            }
            try checkpointStore.save(
                checkpoint,
                synchronizing: newFiles
            )
            checkpointedFilePaths = Set(
                checkpoint.files.map(\.relativePath)
            )
            preservesRecovery = true
        }
        try resourceWriter.discard(
            state.takePendingEvictionFilePaths(),
            workspace: state.workspace
        )
    }

    private func renditionCandidates(
        _ candidates: ArraySlice<HLSLiveSegment>,
        through primary: HLSLiveSegment,
        retained: HLSLiveDVRRenditionRecordingState,
        primaryDuration: TimeInterval
    ) -> [HLSLiveSegment] {
        let primaryEnd = primary.programDateTime.map {
            $0.addingTimeInterval(primary.duration)
        }
        var retainedEnd = retained.segments.last.flatMap { segment in
            segment.programDateTime.map {
                $0.addingTimeInterval(segment.duration)
            }
        }
        var remainingDuration =
            primaryDuration + primary.duration - retained.recordedDuration
        var result: [HLSLiveSegment] = []
        for candidate in candidates {
            if let primaryEnd, let candidateStart = candidate.programDateTime {
                if let retainedEnd,
                    retainedEnd >= primaryEnd.addingTimeInterval(-0.5)
                {
                    break
                }
                guard candidateStart < primaryEnd else {
                    break
                }
                retainedEnd = candidateStart.addingTimeInterval(candidate.duration)
            } else if remainingDuration <= 0.5,
                !retained.segments.isEmpty || !result.isEmpty
            {
                break
            }
            result.append(candidate)
            remainingDuration -= candidate.duration
        }
        return result
    }

    private func stageParts(
        _ update: HLSLiveDVRPartUpdate,
        state: inout HLSLiveDVRRecordingState,
        context: HLSLiveDVRResourceContext,
        preloadCoordinator: HLSLiveDVRPreloadCoordinator?,
        onProgress:
            @escaping @Sendable (HLSLiveDVRProgress) -> Void
    ) async throws {
        try resourceWriter.discard(
            update.discardedFilePaths,
            workspace: state.workspace
        )
        for candidate in update.candidates {
            do {
                let didStage = try await resourceWriter.stage(
                    candidate,
                    state: &state,
                    context: context,
                    preloadCoordinator: preloadCoordinator
                )
                if let statistics = await preloadCoordinator?
                    .statisticsSnapshot()
                {
                    state.preloadStatistics = statistics
                }
                guard didStage else {
                    try resourceWriter.abandonStagedParts(
                        mediaSequenceNumber:
                            candidate.part.mediaSequenceNumber,
                        state: &state
                    )
                    return
                }
                onProgress(state.progress)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if let statistics = await preloadCoordinator?
                    .statisticsSnapshot()
                {
                    state.preloadStatistics = statistics
                }
                try resourceWriter.abandonStagedParts(
                    mediaSequenceNumber:
                        candidate.part.mediaSequenceNumber,
                    state: &state
                )
                return
            }
        }
    }
}
