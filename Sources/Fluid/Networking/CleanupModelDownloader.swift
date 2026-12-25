import CryptoKit
import Foundation

/// Downloads one cleanup model file, checks it, and only then puts it where the app looks for it.
nonisolated enum CleanupModelDownloader {
    enum Failure: LocalizedError {
        case notEnoughSpace(Int64)
        case server(Int)
        case damaged

        var errorDescription: String? {
            switch self {
            case let .notEnoughSpace(bytes):
                "Free up \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) on this Mac to download this model."
            case let .server(status):
                "The model server answered with an error (\(status)). Try again later."
            case .damaged:
                "The download was damaged. Try again."
            }
        }
    }

    private static let maximumRetries = 5

    /// Runs off the caller's actor: checking a file this big takes seconds.
    @concurrent
    static func download(
        _ url: URL,
        to destination: URL,
        byteCount: Int64,
        sha256: String,
        configuration: URLSessionConfiguration = .default,
        progress: PrivateAIModelDownloadProgressHandler?
    ) async throws {
        let folder = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let free = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        if let free, free < byteCount + 500_000_000 { throw Failure.notEnoughSpace(byteCount + 500_000_000) }

        let staged = folder.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).download")
        defer { try? FileManager.default.removeItem(at: staged) }
        var resumeData: Data?
        var retries = 0
        while true {
            try Task.checkCancellation()
            do {
                try await Transfer(destination: staged, byteCount: byteCount, progress: progress)
                    .run(url, resumeData: resumeData, configuration: configuration)
                break
            } catch let error as URLError where error.code != .cancelled && retries < self.maximumRetries {
                // A dropped connection carries on where it stopped.
                resumeData = error.downloadTaskResumeData
                retries += 1
                try await Task.sleep(for: .seconds(retries))
            }
        }
        await progress?(.init(bytesWritten: 0, totalBytesWritten: byteCount, totalBytesExpected: byteCount))
        guard try self.sha256(of: staged) == sha256.lowercased() else { throw Failure.damaged }
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
        } else {
            try FileManager.default.moveItem(at: staged, to: destination)
        }
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 8 << 20) }), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// One download task. URLSession deletes the finished file when the delegate returns, so it is moved there and then.
    private final class Transfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let destination: URL
        private let byteCount: Int64
        private let updates: AsyncStream<PrivateAIModelDownloadProgress>.Continuation
        private let reporting: Task<Void, Never>
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Result<Void, Error>, Never>?
        private var file: Result<Void, Error>?
        private var outcome: Result<Void, Error>?

        init(destination: URL, byteCount: Int64, progress: PrivateAIModelDownloadProgressHandler?) {
            self.destination = destination
            self.byteCount = byteCount
            // Only the newest number matters to someone watching a progress bar.
            let (stream, updates) = AsyncStream.makeStream(of: PrivateAIModelDownloadProgress.self, bufferingPolicy: .bufferingNewest(1))
            self.updates = updates
            self.reporting = Task { for await update in stream { await progress?(update) } }
        }

        func run(_ url: URL, resumeData: Data?, configuration: URLSessionConfiguration) async throws {
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            let task = resumeData.map(session.downloadTask(withResumeData:)) ?? session.downloadTask(with: url)
            let outcome = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    // A cancelled task can end before anyone waits for it.
                    let ended = self.lock.withLock {
                        if self.outcome == nil { self.continuation = continuation }
                        return self.outcome
                    }
                    if let ended { continuation.resume(returning: ended) } else { task.resume() }
                }
            } onCancel: {
                task.cancel()
            }
            // The last update must not arrive after the caller moves on, whichever way this ended.
            self.updates.finish()
            await self.reporting.value
            try outcome.get()
        }

        func urlSession(
            _: URLSession, downloadTask _: URLSessionDownloadTask,
            didWriteData written: Int64, totalBytesWritten total: Int64, totalBytesExpectedToWrite _: Int64
        ) {
            // The last byte is reported once the file is in hand.
            guard total < self.byteCount else { return }
            self.updates.yield(.init(bytesWritten: written, totalBytesWritten: total, totalBytesExpected: self.byteCount))
        }

        func urlSession(_: URLSession, downloadTask task: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
            let result = Result {
                guard (200..<300).contains(status) else { throw Failure.server(status) }
                try FileManager.default.moveItem(at: location, to: self.destination)
            }
            self.lock.withLock { self.file = result }
        }

        func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError error: Error?) {
            let (continuation, outcome) = self.lock.withLock {
                let outcome = if let error {
                    Result<Void, Error>.failure((error as? URLError)?.code == .cancelled ? CancellationError() : error)
                } else {
                    self.file ?? .failure(Failure.damaged)
                }
                self.outcome = outcome
                defer { self.continuation = nil }
                return (self.continuation, outcome)
            }
            continuation?.resume(returning: outcome)
        }
    }
}
