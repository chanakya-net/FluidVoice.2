import Foundation

/// One pane of a terminal app that shows several in a window, remembered so dictation can return to it.
nonisolated enum TerminalPane: Equatable, Sendable {
    case rex(tool: URL, pid: pid_t, sessionID: String, blockID: String)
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
    private static let rexLookups = StalledCommandGuard(limit: .seconds(Self.commandTimeout))

    static func supports(bundleID: String?) -> Bool {
        bundleID == self.rexBundleID || bundleID == self.ghosttyBundleID
    }

    /// The pane that has focus in the app now, or nil when it cannot be told for certain.
    static func focusedPane(bundleID: String?, pid: pid_t, bundleURL: URL?, run: Runner = Self.runProcess) async -> TerminalPane? {
        switch bundleID {
        case self.rexBundleID:
            guard let bundleURL else { return nil }
            let tool = bundleURL.appendingPathComponent("Contents/Helpers/Rex Server.rex/Contents/MacOS/rex")
            // Several sessions need AppleScript, whose first use can wait on a macOS prompt.
            guard let ticket = self.rexLookups.begin() else { return nil }
            defer { self.rexLookups.end(ticket) }
            guard let sessionID = await self.rexShownSession(tool: tool, pid: pid, scriptTimeout: self.permissionTimeout, run: run),
                  let blockID = await self.rexFocusedBlock(tool: tool, sessionID: sessionID, run: run)
            else { return nil }
            return .rex(tool: tool, pid: pid, sessionID: sessionID, blockID: blockID)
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
        case let .rex(tool, pid, sessionID, blockID):
            // Every session has a focused pane, so the session itself has to be the one on screen.
            guard await self.rexShownSession(tool: tool, pid: pid, scriptTimeout: self.commandTimeout, run: run) == sessionID else { return false }
            return await self.rexFocusedBlock(tool: tool, sessionID: sessionID, run: run) == blockID
        case let .ghostty(terminalID):
            return await self.ghosttyFocusedTerminal(timeout: self.commandTimeout, run: run) == terminalID
        }
    }

    /// False when the pane is gone or the terminal refused.
    static func focus(_ pane: TerminalPane, run: Runner = Self.runProcess) async -> Bool {
        switch pane {
        case let .rex(tool, pid, sessionID, blockID):
            guard let body = try? JSONEncoder().encode(["session_id": sessionID, "block_id": blockID]),
                  let json = String(bytes: body, encoding: .utf8),
                  let shown = await self.rexShownSession(tool: tool, pid: pid, scriptTimeout: self.commandTimeout, run: run)
            else { return false }
            if shown != sessionID {
                guard await self.showRexSession(sessionID, run: run) else { return false }
            }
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

    /// Every session open in the Rex app with this PID.
    static func rexSessionIDs(clients data: Data, pid: pid_t) -> Set<String> {
        guard let decoded = try? JSONDecoder().decode(RexClients.self, from: data) else { return [] }
        return Set(decoded.clients
            .filter { $0.info?.kind == "app" && $0.principal?.pid == pid }
            .flatMap { $0.session_ids ?? [] })
    }

    /// Rex's AppleScript names a session "host/session:id". Remote sessions are not among the
    /// open ones on this Mac, so they give nil.
    static func rexCurrentSessionID(script data: Data, open sessions: Set<String>) -> String? {
        guard let output = String(bytes: data, encoding: .utf8),
              let id = output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/").last.map(String.init),
              sessions.contains(id)
        else { return nil }
        return id
    }

    /// The session on screen. A single one needs no question; among several, only Rex's AppleScript knows.
    private static func rexShownSession(tool: URL, pid: pid_t, scriptTimeout: TimeInterval, run: Runner) async -> String? {
        guard let clients = await run(tool.path, self.rexArguments(["client.list"]), self.commandTimeout) else { return nil }
        let sessions = self.rexSessionIDs(clients: clients, pid: pid)
        guard sessions.count > 1 else { return sessions.first }
        let script = "tell application id \"\(self.rexBundleID)\" to get id of current session"
        return await run("/usr/bin/osascript", ["-e", script], scriptTimeout)
            .flatMap { self.rexCurrentSessionID(script: $0, open: sessions) }
    }

    private static func showRexSession(_ sessionID: String, run: Runner) async -> Bool {
        // The ID is passed as an argument, never spliced into the script.
        let script = """
        on run argv
            tell application id "\(self.rexBundleID)" to show (first session whose id ends with ("/" & item 1 of argv))
        end run
        """
        return await run("/usr/bin/osascript", ["-e", script, sessionID], self.commandTimeout) != nil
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
