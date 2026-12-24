import Darwin
import Foundation
import os

/// Evaluates sustained rolling-window transfer throughput for a single mirror download.
public struct UpdateThroughputTracker: Sendable {
    private struct Sample: Sendable {
        let instant: ContinuousClock.Instant
        let totalBytes: Int64
    }

    public let policy: UpdateDownloadThroughputPolicy
    public private(set) var baselineInstant: ContinuousClock.Instant?
    public private(set) var baselineBytes: Int64 = 0
    private var samples: [Sample] = []

    public init(policy: UpdateDownloadThroughputPolicy) {
        self.policy = policy
    }

    public mutating func recordProgress(
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64,
        at instant: ContinuousClock.Instant
    ) -> Bool {
        guard totalBytesWritten > 0 else { return false }
        if baselineInstant == nil {
            baselineInstant = instant
            baselineBytes = totalBytesWritten
            samples = [Sample(instant: instant, totalBytes: totalBytesWritten)]
            return false
        }

        let sampleInterval = policy.gracePeriod > .zero ? (policy.gracePeriod / 10) : .zero
        func appendSampleIfNeeded() {
            guard let last = samples.last else {
                samples.append(Sample(instant: instant, totalBytes: totalBytesWritten))
                return
            }
            if last.instant.duration(to: instant) >= sampleInterval {
                samples.append(Sample(instant: instant, totalBytes: totalBytesWritten))
            }
        }

        let totalElapsed = baselineInstant!.duration(to: instant)
        guard totalElapsed >= policy.gracePeriod else {
            appendSampleIfNeeded()
            return false
        }

        while samples.count >= 2,
              samples[1].instant.duration(to: instant) >= policy.gracePeriod {
            samples.removeFirst()
        }

        let anchor = samples[0]
        appendSampleIfNeeded()

        if totalBytesExpectedToWrite > 0,
           (totalBytesExpectedToWrite - totalBytesWritten) < policy.minimumRemainingBytes {
            return false
        }

        let elapsed = anchor.instant.duration(to: instant)
        let seconds = Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000_000.0
        guard seconds > 0 else { return false }
        let deltaBytes = max(0, totalBytesWritten - anchor.totalBytes)
        return (Double(deltaBytes) / seconds) < policy.minimumBytesPerSecond
    }
}

/// Clean-room HTTPS artifact downloader with host pinning, redirect validation,
/// progress throttling, atomic placement, cancellation cleanup, and sequential mirror fallback.
public final class UpdateDownloader: UpdateDownloading, Sendable {
    public typealias SessionFactory = @Sendable (_ delegate: (any URLSessionDelegate)?) -> URLSession

    private let sessionFactory: SessionFactory
    private let logger = Logger(subsystem: "AppUpdateKit", category: "downloader")

    public init(sessionFactory: SessionFactory? = nil) {
        self.sessionFactory = sessionFactory ?? { delegate in
            URLSession(
                configuration: Self.makeSessionConfiguration(),
                delegate: delegate,
                delegateQueue: nil
            )
        }
    }

    public static func makeSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.networkServiceType = .background
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 1800
        configuration.waitsForConnectivity = false
        return configuration
    }

    public func download(
        _ request: UpdateDownloadRequest,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> UpdateDownloadResult {
        guard !request.urls.isEmpty else {
            throw UpdateError.allDownloadMirrorsFailed([])
        }

        let normalizedAllowedHosts = Set(request.allowedHosts.map { $0.lowercased() })
        var errors: [UpdateError] = []
        errors.reserveCapacity(request.urls.count)

        for (index, candidateURL) in request.urls.enumerated() {
            try Task.checkCancellation()

            if index > 0 {
                onProgress(0.0)
                Self.removeFileIfPresent(at: request.destinationURL)
            }

            guard UpdateFeedSelection.isAllowedDownloadURL(
                candidateURL,
                normalizedAllowedHosts: normalizedAllowedHosts
            ) else {
                let error = UpdateError.disallowedDownloadURL(candidateURL)
                if request.urls.count == 1 {
                    throw error
                }
                errors.append(error)
                if index + 1 < request.urls.count {
                    logger.warning("Skipping disallowed download mirror \(candidateURL.absoluteString, privacy: .public); trying next mirror.")
                }
                continue
            }

            let hasRemainingMirror = (index + 1 < request.urls.count) || request.hasFallbackMirror
            let effectiveThroughputPolicy = hasRemainingMirror ? request.throughputPolicy : nil

            do {
                try await downloadSingle(
                    url: candidateURL,
                    destinationURL: request.destinationURL,
                    normalizedAllowedHosts: normalizedAllowedHosts,
                    userAgent: request.userAgent,
                    throughputPolicy: effectiveThroughputPolicy,
                    onProgress: onProgress
                )
                return UpdateDownloadResult(sourceURL: candidateURL, fileURL: request.destinationURL)
            } catch is CancellationError {
                Self.removeFileIfPresent(at: request.destinationURL)
                throw CancellationError()
            } catch UpdateError.cancelled {
                Self.removeFileIfPresent(at: request.destinationURL)
                throw CancellationError()
            } catch let updateError as UpdateError {
                Self.removeFileIfPresent(at: request.destinationURL)
                errors.append(updateError)
                if index + 1 < request.urls.count {
                    logger.warning("Download mirror failed (\(String(describing: updateError), privacy: .public)); advancing to next mirror.")
                }
            } catch {
                Self.removeFileIfPresent(at: request.destinationURL)
                let mapped = UpdateError.downloadFailed(statusCode: nil)
                errors.append(mapped)
                if index + 1 < request.urls.count {
                    logger.warning("Download mirror failed (\(error.localizedDescription, privacy: .public)); advancing to next mirror.")
                }
            }
        }

        Self.removeFileIfPresent(at: request.destinationURL)
        if errors.count == 1, let onlyError = errors.first {
            throw onlyError
        }
        throw UpdateError.allDownloadMirrorsFailed(errors)
    }

    private func downloadSingle(
        url: URL,
        destinationURL: URL,
        normalizedAllowedHosts: Set<String>,
        userAgent: String,
        throughputPolicy: UpdateDownloadThroughputPolicy?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try Task.checkCancellation()

        let delegate = SingleDownloadDelegate(
            destinationURL: destinationURL,
            normalizedAllowedHosts: normalizedAllowedHosts,
            userAgent: userAgent,
            throughputPolicy: throughputPolicy,
            onProgress: onProgress
        )

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let makeSession = sessionFactory

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                guard delegate.attachContinuation(continuation) else {
                    Self.removeFileIfPresent(at: destinationURL)
                    continuation.resume(throwing: CancellationError())
                    return
                }

                let session = makeSession(delegate)
                let task = session.downloadTask(with: urlRequest)

                if delegate.attach(session: session, task: task) {
                    task.resume()
                } else {
                    task.cancel()
                    session.invalidateAndCancel()
                    Self.removeFileIfPresent(at: destinationURL)
                }
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    fileprivate static func removeFileIfPresent(at url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

private struct UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
}

private final class SingleDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<Void, any Error>?
        var session: UncheckedBox<URLSession>?
        var task: UncheckedBox<URLSessionDownloadTask>?
        var finished = false
        var cancelled = false
        var lastReportedFraction: Double = 0.0
        var lastReportedInstant: ContinuousClock.Instant = .now
        var throughputTracker: UpdateThroughputTracker?
    }

    private let destinationURL: URL
    private let normalizedAllowedHosts: Set<String>
    private let userAgent: String
    private let onProgress: @Sendable (Double) -> Void
    private let state: OSAllocatedUnfairLock<State>

    init(
        destinationURL: URL,
        normalizedAllowedHosts: Set<String>,
        userAgent: String,
        throughputPolicy: UpdateDownloadThroughputPolicy?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) {
        self.destinationURL = destinationURL
        self.normalizedAllowedHosts = normalizedAllowedHosts
        self.userAgent = userAgent
        self.onProgress = onProgress
        var initialState = State()
        initialState.throughputTracker = throughputPolicy.map(UpdateThroughputTracker.init(policy:))
        self.state = OSAllocatedUnfairLock(initialState: initialState)
        super.init()
    }

    /// Registers the continuation unless the download was already cancelled before starting.
    func attachContinuation(_ continuation: CheckedContinuation<Void, any Error>) -> Bool {
        state.withLock { current in
            if current.cancelled || current.finished || Task.isCancelled {
                current.cancelled = true
                current.finished = true
                return false
            }
            current.continuation = continuation
            return true
        }
    }

    /// Stores the session and download task if still active; returns `false` if already cancelled/finished.
    func attach(session: URLSession, task: URLSessionDownloadTask) -> Bool {
        state.withLock { current in
            if current.cancelled || current.finished {
                return false
            }
            current.session = UncheckedBox(value: session)
            current.task = UncheckedBox(value: task)
            return true
        }
    }

    func cancel() {
        let extracted: (
            continuation: CheckedContinuation<Void, any Error>?,
            session: UncheckedBox<URLSession>?,
            task: UncheckedBox<URLSessionDownloadTask>?
        ) = state.withLock { current in
            current.cancelled = true
            guard !current.finished else {
                return (nil, nil, nil)
            }
            current.finished = true
            let cont = current.continuation
            let sess = current.session
            let tsk = current.task
            current.continuation = nil
            current.session = nil
            current.task = nil
            return (cont, sess, tsk)
        }

        extracted.task?.value.cancel()
        extracted.session?.value.invalidateAndCancel()
        UpdateDownloader.removeFileIfPresent(at: destinationURL)
        extracted.continuation?.resume(throwing: CancellationError())
    }

    private func finishFailure(_ error: any Error) {
        let extracted: (
            continuation: CheckedContinuation<Void, any Error>?,
            session: UncheckedBox<URLSession>?,
            task: UncheckedBox<URLSessionDownloadTask>?
        ) = state.withLock { current in
            guard !current.finished else {
                return (nil, nil, nil)
            }
            current.finished = true
            let cont = current.continuation
            let sess = current.session
            let tsk = current.task
            current.continuation = nil
            current.session = nil
            current.task = nil
            return (cont, sess, tsk)
        }

        extracted.task?.value.cancel()
        extracted.session?.value.invalidateAndCancel()
        UpdateDownloader.removeFileIfPresent(at: destinationURL)
        extracted.continuation?.resume(throwing: error)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let isActive = state.withLock { !$0.finished && !$0.cancelled }
        guard isActive else {
            completionHandler(nil)
            return
        }

        guard let targetURL = request.url,
              UpdateFeedSelection.isAllowedDownloadURL(
                  targetURL,
                  normalizedAllowedHosts: normalizedAllowedHosts
              ) else {
            let rejectedURL = request.url ?? response.url ?? URL(string: "about:blank")!
            completionHandler(nil)
            finishFailure(UpdateError.disallowedRedirect(rejectedURL))
            return
        }

        var nextRequest = request
        if nextRequest.value(forHTTPHeaderField: "User-Agent") == nil {
            nextRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        completionHandler(nextRequest)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if let httpResponse = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            return
        }

        let now = ContinuousClock.now
        let shouldAbortForLowThroughput = state.withLock { current -> Bool in
            guard !current.finished && !current.cancelled else { return false }
            return current.throughputTracker?.recordProgress(
                totalBytesWritten: totalBytesWritten,
                totalBytesExpectedToWrite: totalBytesExpectedToWrite,
                at: now
            ) ?? false
        }

        if shouldAbortForLowThroughput {
            finishFailure(UpdateError.downloadFailed(statusCode: nil))
            return
        }

        guard totalBytesExpectedToWrite > 0 else { return }
        let rawFraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        let fraction = min(max(rawFraction, 0.0), 1.0)

        let shouldEmit = state.withLock { current -> Bool in
            guard !current.finished && !current.cancelled else { return false }
            let delta = abs(fraction - current.lastReportedFraction)
            let elapsed = now - current.lastReportedInstant
            guard fraction >= 1.0 || delta >= 0.01 || elapsed >= .milliseconds(50) else {
                return false
            }
            current.lastReportedFraction = fraction
            current.lastReportedInstant = now
            return true
        }

        if shouldEmit {
            onProgress(fraction)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let stillActive = state.withLock { !$0.finished && !$0.cancelled }
        guard stillActive else { return }

        if let httpResponse = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            finishFailure(UpdateError.downloadFailed(statusCode: httpResponse.statusCode))
            return
        }

        let fm = FileManager.default
        let parentDir = destinationURL.deletingLastPathComponent()
        let tempSibling = parentDir.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).\(UUID().uuidString).part"
        )
        defer {
            if fm.fileExists(atPath: tempSibling.path) {
                try? fm.removeItem(at: tempSibling)
            }
        }

        do {
            try fm.moveItem(at: location, to: tempSibling)
        } catch {
            finishFailure(UpdateError.ioFailure(error.localizedDescription))
            return
        }

        let activeBeforeSwap = state.withLock { !$0.finished && !$0.cancelled }
        guard activeBeforeSwap else {
            return
        }

        let renameStatus: Int32 = tempSibling.withUnsafeFileSystemRepresentation { src in
            destinationURL.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return -1 }
                return Darwin.rename(src, dst)
            }
        }

        guard renameStatus == 0 else {
            let reason = String(cString: strerror(errno))
            finishFailure(UpdateError.ioFailure("Failed to place downloaded artifact: \(reason)"))
            return
        }

        let completion: (
            continuation: CheckedContinuation<Void, any Error>?,
            session: UncheckedBox<URLSession>?,
            emitFinalProgress: Bool,
            aborted: Bool
        ) = state.withLock { current in
            if current.finished || current.cancelled {
                return (nil, nil, false, true)
            }
            let needsFinalProgress = current.lastReportedFraction < 1.0
            current.lastReportedFraction = 1.0
            current.lastReportedInstant = .now
            current.finished = true
            let cont = current.continuation
            let sess = current.session
            current.continuation = nil
            current.session = nil
            current.task = nil
            return (cont, sess, needsFinalProgress, false)
        }

        if completion.aborted {
            UpdateDownloader.removeFileIfPresent(at: destinationURL)
            return
        }

        if completion.emitFinalProgress {
            onProgress(1.0)
        }
        completion.session?.value.invalidateAndCancel()
        completion.continuation?.resume(returning: ())
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        if let error {
            if error is CancellationError {
                finishFailure(CancellationError())
            } else if let urlError = error as? URLError, urlError.code == .cancelled {
                finishFailure(CancellationError())
            } else {
                let statusCode = (task.response as? HTTPURLResponse)?.statusCode
                finishFailure(UpdateError.downloadFailed(statusCode: statusCode))
            }
            return
        }

        // Fallback if didFinishDownloadingTo was never delivered despite nil error.
        let statusCode = (task.response as? HTTPURLResponse)?.statusCode
        let alreadyFinished = state.withLock { $0.finished }
        if !alreadyFinished {
            finishFailure(UpdateError.downloadFailed(statusCode: statusCode))
        }
    }
}
