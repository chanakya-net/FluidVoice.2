import Foundation

/// One pane of a terminal app that shows several in a window, remembered so dictation can return to it.
nonisolated enum TerminalPane: Equatable, Sendable {
    case rex(tool: URL, sessionID: String, blockID: String)
    case ghostty(terminalID: String)
}

/// What is known about the pane a dictation belongs to.
nonisolated enum TerminalPaneStatus: Equatable, Sendable {
    case pane(TerminalPane)
    /// The window has no panes, like a drop-down terminal or settings, so it is treated as any other window.
    case notApplicable
    /// There is a pane, but it could not be told which.
    case unknown
}

/// Finds and focuses terminal panes. Accessibility only identifies the app and window, so each
/// supported terminal is asked through its own interface. Commands run off the main thread.
nonisolated enum TerminalPaneLocator {
    typealias Runner = @Sendable (_ executable: String, _ arguments: [String], _ timeout: TimeInterval) async -> Data?

    static let rexBundleID = "com.superlogical.rex"
    static let ghosttyBundleID = "com.mitchellh.ghostty"

    private static let commandTimeout: TimeInterval = 1
    /// Long enough to answer the one-time macOS Automation prompt. Delivery never waits this long.
    private static let permissionTimeout: TimeInterval = 30

    private static let ghosttyLookups = StalledCommandGuard(limit: .seconds(Self.commandTimeout))

    static func supports(bundleID: String?) -> Bool {
        bundleID == self.rexBundleID || bundleID == self.ghosttyBundleID
    }

    /// The pane that has focus in the app now, or nil when it cannot be told for certain.
    static func focusedPane(bundleID: String?, pid: pid_t, bundleURL: URL?, run: Runner = Self.runProcess) async -> TerminalPane? {
        switch bundleID {
        case self.rexBundleID:
            guard let bundleURL else { return nil }
            let tool = bundleURL.appendingPathComponent("Contents/Helpers/Rex Server.rex/Contents/MacOS/rex")
            guard let clients = await run(tool.path, self.rexArguments(["client.list"]), self.commandTimeout),
                  let sessionID = self.rexSessionID(clients: clients, pid: pid),
                  let blockID = await self.rexFocusedBlock(tool: tool, sessionID: sessionID, run: run)
            else { return nil }
            return .rex(tool: tool, sessionID: sessionID, blockID: blockID)
        case self.ghosttyBundleID:
            // The first use can wait on a macOS prompt. Recordings made meanwhile must not pile up behind it.
            guard let ticket = self.ghosttyLookups.begin() else { return nil }
            defer { self.ghosttyLookups.end(ticket) }
            return await self.ghosttyFocusedTerminal(timeout: self.permissionTimeout, run: run).map { .ghostty(terminalID: $0) }
        default:
            return nil
        }
    }

    static func isFocused(_ pane: TerminalPane, run: Runner = Self.runProcess) async -> Bool {
        switch pane {
        case let .rex(tool, sessionID, blockID):
            return await self.rexFocusedBlock(tool: tool, sessionID: sessionID, run: run) == blockID
        case let .ghostty(terminalID):
            return await self.ghosttyFocusedTerminal(timeout: self.commandTimeout, run: run) == terminalID
        }
    }

    /// False when the pane is gone or the terminal refused.
    static func focus(_ pane: TerminalPane, run: Runner = Self.runProcess) async -> Bool {
        switch pane {
        case let .rex(tool, sessionID, blockID):
            guard let body = try? JSONEncoder().encode(["session_id": sessionID, "block_id": blockID]),
                  let json = String(bytes: body, encoding: .utf8)
            else { return false }
            return await run(tool.path, self.rexArguments(["-s", sessionID, "session.focus_block", json]), self.commandTimeout) != nil
        case let .ghostty(terminalID):
            // The ID is passed as an argument, never spliced into the script.
            let script = """
            on run argv
                tell application id "\(self.ghosttyBundleID)" to focus terminal id (item 1 of argv)
            end run
            """
            return await run("/usr/bin/osascript", ["-e", script, terminalID], self.commandTimeout) != nil
        }
    }

    // MARK: - Rex

    private struct RexClients: Decodable {
        struct Client: Decodable {
            struct Info: Decodable { let kind: String? }
            struct Principal: Decodable { let pid: pid_t? }
            let info: Info?
            let principal: Principal?
            // Absent until the client opens a session.
            // swiftlint:disable:next discouraged_optional_collection
            let session_ids: [String]?
        }

        let clients: [Client]
    }

    private struct RexSession: Decodable {
        struct Window: Decodable {
            let window_id: String?
            let focused_block_id: String?
        }

        let active_window_id: String?
        // swiftlint:disable:next discouraged_optional_collection
        let windows: [Window]?
    }

    /// The session shown by the Rex app with this PID. Several open sessions are ambiguous, so they give nil.
    static func rexSessionID(clients data: Data, pid: pid_t) -> String? {
        guard let decoded = try? JSONDecoder().decode(RexClients.self, from: data) else { return nil }
        let sessions = Set(decoded.clients
            .filter { $0.info?.kind == "app" && $0.principal?.pid == pid }
            .flatMap { $0.session_ids ?? [] })
        return sessions.count == 1 ? sessions.first : nil
    }

    /// The focused pane of the tab in front.
    static func rexFocusedBlockID(session data: Data) -> String? {
        guard let decoded = try? JSONDecoder().decode(RexSession.self, from: data),
              let activeWindow = decoded.active_window_id
        else { return nil }
        return decoded.windows?.first { $0.window_id == activeWindow }?.focused_block_id
    }

    private static func rexFocusedBlock(tool: URL, sessionID: String, run: Runner) async -> String? {
        await run(tool.path, self.rexArguments(["-s", sessionID, "session.view"]), self.commandTimeout)
            .flatMap { self.rexFocusedBlockID(session: $0) }
    }

    private static func rexArguments(_ call: [String]) -> [String] {
        ["--autostart=false", "--timeout", "1s", "api", "call"] + call
    }

    // MARK: - Ghostty

    private static func ghosttyFocusedTerminal(timeout: TimeInterval, run: Runner) async -> String? {
        let script = "tell application id \"\(self.ghosttyBundleID)\" to get id of focused terminal of selected tab of front window"
        guard let data = await run("/usr/bin/osascript", ["-e", script], timeout),
              let id = String(bytes: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty
        else { return nil }
        return id
    }

    /// Refuses new commands while an earlier one is stuck. Quick ones may overlap.
    final class StalledCommandGuard: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Duration
        private var running: [UUID: ContinuousClock.Instant] = [:]

        init(limit: Duration) {
            self.limit = limit
        }

        func begin() -> UUID? {
            self.lock.lock()
            defer { self.lock.unlock() }
            let now = ContinuousClock.now
            guard self.running.values.allSatisfy({ now - $0 <= self.limit }) else { return nil }
            let ticket = UUID()
            self.running[ticket] = now
            return ticket
        }

        func end(_ ticket: UUID) {
            self.lock.lock()
            defer { self.lock.unlock() }
            self.running[ticket] = nil
        }
    }

    // MARK: - Process

    /// Standard output of a successful command; nil on failure or timeout.
    static func runProcess(_ executable: String, _ arguments: [String], _ timeout: TimeInterval) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = MediaHelperProcess.run(executable: executable, arguments: arguments, timeout: timeout)
                if let failure = result.failure {
                    DebugLogger.shared.warning("Terminal pane command failed: \(failure)", source: "TerminalPaneLocator")
                }
                continuation.resume(returning: result.failure == nil ? result.output : nil)
            }
        }
    }
}

/// A pane lookup that runs in the background, so it never delays the microphone.
final nonisolated class TerminalPaneLookup: @unchecked Sendable {
    private let lock = NSLock()
    private var settled = false
    private var result = TerminalPaneStatus.unknown
    private var waiting: [CheckedContinuation<TerminalPaneStatus, Never>] = []

    /// An answer that took longer than `limit`, such as one held up by a permission prompt,
    /// may describe a pane you moved to since, so it is dropped.
    init(limit: Duration = .seconds(1), _ operation: @escaping @Sendable () async -> TerminalPaneStatus) {
        Task.detached(priority: .userInitiated) {
            let startedAt = ContinuousClock.now
            let status = await operation()
            self.settle(ContinuousClock.now - startedAt <= limit ? status : .unknown)
        }
    }

    /// Running out of time settles the pane as unknown, so later calls do not wait again.
    func status(timeout: Duration = .milliseconds(300)) async -> TerminalPaneStatus {
        let timer = Task.detached {
            do { try await Task.sleep(for: timeout) } catch { return }
            self.settle(.unknown)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            self.lock.lock()
            guard self.settled else {
                self.waiting.append(continuation)
                self.lock.unlock()
                return
            }
            let result = self.result
            self.lock.unlock()
            continuation.resume(returning: result)
        }
    }

    private func settle(_ status: TerminalPaneStatus) {
        self.lock.lock()
        guard !self.settled else {
            self.lock.unlock()
            return
        }
        self.settled = true
        self.result = status
        let waiting = self.waiting
        self.waiting = []
        self.lock.unlock()
        waiting.forEach { $0.resume(returning: status) }
    }
}
