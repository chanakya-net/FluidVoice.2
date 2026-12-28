@testable import FluidVoice_Debug
import XCTest

final class DeliveryTargetAssessmentTests: XCTestCase {
    func testTextRolesAreEditable() {
        for role in ["AXTextField", "AXTextArea", "AXComboBox", "AXSecureTextField"] {
            XCTAssertEqual(DeliveryTargetAssessment.classify(role: role, valueSettable: false), .editable(role: role))
        }
    }

    func testSettableValueWinsOverRole() {
        XCTAssertEqual(DeliveryTargetAssessment.classify(role: "AXStaticText", valueSettable: true), .editable(role: "AXStaticText"))
    }

    func testControlsAndStaticContentAreRefused() {
        for role in ["AXButton", "AXStaticText", "AXImage", "AXMenuItem", "AXSlider"] {
            XCTAssertTrue(DeliveryTargetAssessment.classify(role: role, valueSettable: false).isCertainlyNotEditable, role)
        }
    }

    func testContainersStayUnknownSoPasteProceeds() {
        // Apps that draw their own UI report the window or application as the
        // focused element and still accept Cmd+V.
        for role in ["AXWindow", "AXSheet", "AXDrawer", "AXApplication", "AXGroup", "AXWebArea", "AXCell", "AXUnknown"] {
            XCTAssertEqual(DeliveryTargetAssessment.classify(role: role, valueSettable: false), .unknown(reason: "role_\(role)"), role)
        }
    }

    func testMuseComposerExceptionIsLimitedToItsComposer() {
        let label = "Message Attach file\nSend"
        XCTAssertTrue(DeliveryTargetAssessment.isMuseComposer(bundleID: "com.meta.endo", role: "AXButton", title: label, description: nil))
        XCTAssertTrue(DeliveryTargetAssessment.isMuseComposer(bundleID: "com.meta.endo", role: "AXButton", title: nil, description: label))
        XCTAssertFalse(DeliveryTargetAssessment.isMuseComposer(bundleID: "com.meta.endo", role: "AXButton", title: "Send", description: nil))
        XCTAssertFalse(DeliveryTargetAssessment.isMuseComposer(bundleID: "another.app", role: "AXButton", title: label, description: nil))
        XCTAssertFalse(DeliveryTargetAssessment.isMuseComposer(bundleID: "com.meta.endo", role: "AXMenuButton", title: label, description: nil))
        XCTAssertFalse(DeliveryTargetAssessment.isMuseComposer(bundleID: "com.meta.endo", role: "AXButton", title: nil, description: nil))
    }
}

/// Returning dictation to the app, field and terminal pane it started in.
final class ReturnToStartingFieldTests: XCTestCase {
    private let tool = URL(fileURLWithPath: "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex")

    // MARK: - Fields

    func testAnotherFieldIsRefusedWhileTheOriginalStillExists() {
        XCTAssertEqual(TypingService.fieldReplacement(originalExists: true, originalRole: "AXTextArea", currentRole: "AXTextArea"), .never)
        XCTAssertEqual(TypingService.fieldReplacement(originalExists: true, originalRole: "AXTextField", currentRole: "AXWebArea"), .never)
        XCTAssertEqual(TypingService.fieldReplacement(originalExists: true, originalRole: "AXButton", currentRole: "AXTextArea"), .never)
        XCTAssertEqual(
            TypingService.fieldReplacement(originalExists: true, originalRole: nil, currentRole: "AXTextArea"),
            .never,
            "An app too busy to answer still has its field"
        )
    }

    func testReplacementFieldsMustBelongToTheOriginalPlace() {
        XCTAssertEqual(
            TypingService.fieldReplacement(originalExists: true, originalRole: "AXWebArea", currentRole: "AXTextField"),
            .insideOriginal,
            "An address bar is outside the page"
        )
        XCTAssertEqual(
            TypingService.fieldReplacement(originalExists: false, originalRole: nil, currentRole: "AXTextArea"),
            .samePage,
            "Another tab reuses the window"
        )
        XCTAssertEqual(TypingService.fieldReplacement(originalExists: false, originalRole: nil, currentRole: "AXButton"), .never)
    }

    func testPagesWithoutATitleNeverMatch() {
        XCTAssertTrue(TypingService.showsSamePage(title: "Inbox", expected: "Inbox"))
        XCTAssertFalse(TypingService.showsSamePage(title: "Drafts", expected: "Inbox"))
        XCTAssertFalse(TypingService.showsSamePage(title: nil, expected: nil))
        XCTAssertFalse(TypingService.showsSamePage(title: "", expected: ""))
    }

    // MARK: - Waiting for the app

    @MainActor
    func testWaitsForAnAppThatComesForwardSlowly() async {
        var activations = 0
        let started = ContinuousClock.now
        let returned = await TypingService.waitForDestination(
            timeout: .seconds(2),
            pollInterval: .milliseconds(5),
            reissueInterval: .milliseconds(40),
            settleDelay: .milliseconds(5),
            activate: { activations += 1 },
            isReady: { ContinuousClock.now - started > .milliseconds(150) }
        )
        XCTAssertTrue(returned)
        XCTAssertGreaterThan(activations, 1, "A lost activation must be asked for again")
    }

    @MainActor
    func testGivesUpAtTheTimeoutAndWhenTheTargetIsGone() async {
        let timedOut = await TypingService.waitForDestination(
            timeout: .milliseconds(60), pollInterval: .milliseconds(5), activate: {}, isReady: { false }
        )
        XCTAssertFalse(timedOut)

        var activations = 0
        let gone = await TypingService.waitForDestination(activate: { activations += 1 }, isReady: { true }, isAlive: { false })
        XCTAssertFalse(gone)
        XCTAssertEqual(activations, 0, "A closed target must not raise anything")
    }

    @MainActor
    func testFocusThatBouncesAwayIsNotReady() async {
        var checks = 0
        let returned = await TypingService.waitForDestination(
            timeout: .milliseconds(80),
            pollInterval: .milliseconds(5),
            settleDelay: .milliseconds(5),
            activate: {},
            isReady: { checks += 1; return checks == 1 }
        )
        XCTAssertFalse(returned)
    }

    // MARK: - Terminal panes

    func testRexSessionComesFromTheAppWithTheMatchingPID() {
        let clients = Data(#"{"clients":[{"info":{"kind":"app"},"principal":{"pid":10},"session_ids":["session:a"]},{"principal":{"pid":10}},{"info":{"kind":"cli"},"principal":{"pid":11},"session_ids":["session:b"]}]}"#.utf8)
        XCTAssertEqual(TerminalPaneLocator.rexSessionIDs(clients: clients, pid: 10), ["session:a"])
        XCTAssertEqual(TerminalPaneLocator.rexSessionIDs(clients: clients, pid: 11), [], "Command-line clients show no panes")
        XCTAssertEqual(TerminalPaneLocator.rexSessionIDs(clients: Data("nope".utf8), pid: 10), [])

        let several = Data(#"{"clients":[{"info":{"kind":"app"},"principal":{"pid":10},"session_ids":["session:a","session:b"]}]}"#.utf8)
        XCTAssertEqual(TerminalPaneLocator.rexSessionIDs(clients: several, pid: 10), ["session:a", "session:b"])
    }

    func testRexCurrentSessionMustBeOpenOnThisMac() {
        let open: Set<String> = ["session:a", "session:b"]
        XCTAssertEqual(TerminalPaneLocator.rexCurrentSessionID(script: Data("HOST/session:b\n".utf8), open: open), "session:b")
        XCTAssertNil(TerminalPaneLocator.rexCurrentSessionID(script: Data("OTHER/session:remote\n".utf8), open: open))
        XCTAssertNil(TerminalPaneLocator.rexCurrentSessionID(script: Data("missing value\n".utf8), open: open))
        XCTAssertNil(TerminalPaneLocator.rexCurrentSessionID(script: Data(), open: open))
    }

    /// Rex with two sessions, each with its own focused pane, of which one is on screen.
    private final class FakeRex: @unchecked Sendable {
        private let lock = NSLock()
        private var shown = "session:a"
        private var focused = ["session:a": "block:a1", "session:b": "block:b1"]
        private var scriptAllowed = true

        func show(_ session: String) { self.lock.withLock { self.shown = session } }
        func denyScripts() { self.lock.withLock { self.scriptAllowed = false } }

        func run(_ executable: String, _ arguments: [String]) -> Data? {
            self.lock.withLock {
                if executable == "/usr/bin/osascript" {
                    guard self.scriptAllowed, let last = arguments.last else { return nil }
                    if last.contains("current session") { return Data("HOST/\(self.shown)\n".utf8) }
                    guard self.focused[last] != nil else { return nil }
                    self.shown = last
                    return Data()
                }
                if arguments.contains("client.list") {
                    return Data(#"{"clients":[{"info":{"kind":"app"},"principal":{"pid":10},"session_ids":["session:a","session:b"]}]}"#.utf8)
                }
                guard let index = arguments.firstIndex(of: "-s"), let block = self.focused[arguments[index + 1]] else { return nil }
                if arguments.contains("session.view") {
                    return Data(#"{"active_window_id":"w","windows":[{"window_id":"w","focused_block_id":"\#(block)"}]}"#.utf8)
                }
                return Data("{}".utf8)
            }
        }
    }

    func testRexPaneIsFoundAmongSeveralSessions() async {
        let rex = FakeRex()
        let run: TerminalPaneLocator.Runner = { executable, arguments, _ in rex.run(executable, arguments) }
        rex.show("session:b")
        let found = await TerminalPaneLocator.focusedPane(
            bundleID: TerminalPaneLocator.rexBundleID, pid: 10, bundleURL: URL(fileURLWithPath: "/Applications/Rex.app"), run: run
        )
        let pane = TerminalPane.rex(tool: self.tool, pid: 10, sessionID: "session:b", blockID: "block:b1")
        XCTAssertEqual(found, pane)
        let shown = await TerminalPaneLocator.isFocused(pane, run: run)
        XCTAssertTrue(shown)

        rex.show("session:a")
        let hidden = await TerminalPaneLocator.isFocused(pane, run: run)
        XCTAssertFalse(hidden, "The pane has focus in its session, but another session is on screen")
        let returned = await TerminalPaneLocator.focus(pane, run: run)
        let confirmed = await TerminalPaneLocator.isFocused(pane, run: run)
        XCTAssertTrue(returned && confirmed)

        rex.denyScripts()
        let denied = await TerminalPaneLocator.focusedPane(
            bundleID: TerminalPaneLocator.rexBundleID, pid: 10, bundleURL: URL(fileURLWithPath: "/Applications/Rex.app"), run: run
        )
        XCTAssertNil(denied, "Without Automation permission the session stays unknown")
        let unconfirmed = await TerminalPaneLocator.isFocused(pane, run: run)
        XCTAssertFalse(unconfirmed)
    }

    func testRexPaneComesFromTheActiveTab() {
        XCTAssertEqual(TerminalPaneLocator.rexFocusedBlockID(session: Self.rexSession(focused: "block:2")), "block:2")
        XCTAssertNil(TerminalPaneLocator.rexFocusedBlockID(session: Data("{}".utf8)))
    }

    func testRexPaneIsFoundFocusedAndConfirmed() async {
        let tool = self.tool
        let run: TerminalPaneLocator.Runner = { executable, arguments, _ in
            guard executable == tool.path else { return nil }
            if arguments.contains("client.list") {
                return Data(#"{"clients":[{"info":{"kind":"app"},"principal":{"pid":10},"session_ids":["session:a"]}]}"#.utf8)
            }
            if arguments.contains("session.view") { return Self.rexSession(focused: "block:2") }
            // Rex reports a closed pane as a failed command.
            return arguments.contains { $0.contains("block:2") } ? Data("{}".utf8) : nil
        }
        let pane = await TerminalPaneLocator.focusedPane(
            bundleID: TerminalPaneLocator.rexBundleID, pid: 10, bundleURL: URL(fileURLWithPath: "/Applications/Rex.app"), run: run
        )
        XCTAssertEqual(pane, .rex(tool: tool, pid: 10, sessionID: "session:a", blockID: "block:2"))

        let closed = TerminalPane.rex(tool: tool, pid: 10, sessionID: "session:a", blockID: "block:9")
        let results = await [
            TerminalPaneLocator.isFocused(.rex(tool: tool, pid: 10, sessionID: "session:a", blockID: "block:2"), run: run),
            TerminalPaneLocator.focus(.rex(tool: tool, pid: 10, sessionID: "session:a", blockID: "block:2"), run: run),
            TerminalPaneLocator.isFocused(closed, run: run),
            TerminalPaneLocator.focus(closed, run: run),
        ]
        XCTAssertEqual(results, [true, true, false, false])
    }

    func testGhosttyPaneIsReadAndPassedAsAnArgument() async {
        let run: TerminalPaneLocator.Runner = { _, arguments, _ in
            arguments.last == "TERM-1" ? Data() : Data("TERM-1\n".utf8)
        }
        let pane = await TerminalPaneLocator.focusedPane(bundleID: TerminalPaneLocator.ghosttyBundleID, pid: 1, bundleURL: nil, run: run)
        XCTAssertEqual(pane, .ghostty(terminalID: "TERM-1"))
        let focused = await TerminalPaneLocator.focus(.ghostty(terminalID: "TERM-1"), run: run)
        XCTAssertTrue(focused)

        let denied = await TerminalPaneLocator.focusedPane(
            bundleID: TerminalPaneLocator.ghosttyBundleID, pid: 1, bundleURL: nil, run: { _, _, _ in nil }
        )
        XCTAssertNil(denied, "Without Automation permission the pane stays unknown")
    }

    func testOtherAppsHaveNoPanes() async {
        XCTAssertFalse(TerminalPaneLocator.supports(bundleID: "com.apple.Terminal"))
        XCTAssertFalse(TerminalPaneLocator.supports(bundleID: nil))
        let pane = await TerminalPaneLocator.focusedPane(bundleID: "com.apple.Terminal", pid: 1, bundleURL: nil, run: { _, _, _ in Data() })
        XCTAssertNil(pane)
    }

    // MARK: - Returning to a pane

    /// A terminal with panes A and B, as seen through the questions `returnToPane` asks.
    @MainActor
    private final class FakeTerminal {
        var appFocused = true
        var windowFocused = true
        var pane = "A"
        var paneIsOpen = true
        var isAlive = true
        var raisesWindow = true
        private(set) var raises = 0
        private(set) var focusRequests = 0

        func returnToPaneA() async -> TypingService.FocusPreparationResult {
            await TypingService.returnToPane(
                timeout: .milliseconds(120),
                isTerminalFocused: { self.appFocused && self.windowFocused },
                isPaneFocused: { self.pane == "A" },
                focusPane: {
                    self.focusRequests += 1
                    if self.paneIsOpen { self.pane = "A" }
                    return self.paneIsOpen
                },
                bringForward: {
                    self.raises += 1
                    self.appFocused = true
                    if self.raisesWindow { self.windowFocused = true }
                },
                isAppFocused: { self.appFocused },
                isAlive: { self.isAlive }
            )
        }
    }

    @MainActor
    func testPaneThatNeverLostFocusIsLeftAlone() async {
        let terminal = FakeTerminal()
        let result = await terminal.returnToPaneA()
        XCTAssertEqual(result, .alreadyFocused)
        XCTAssertEqual(terminal.raises + terminal.focusRequests, 0)
    }

    @MainActor
    func testReturnsFromAnotherPaneAppOrWindow() async {
        let otherPane = FakeTerminal()
        otherPane.pane = "B"
        let otherApp = FakeTerminal()
        otherApp.appFocused = false
        otherApp.pane = "B"
        let otherWindow = FakeTerminal()
        otherWindow.windowFocused = false
        for terminal in [otherPane, otherApp, otherWindow] {
            let result = await terminal.returnToPaneA()
            XCTAssertEqual(result, .restoredPane)
            XCTAssertEqual(terminal.pane, "A")
            XCTAssertTrue(terminal.appFocused && terminal.windowFocused)
        }
    }

    @MainActor
    func testPaneReturnFailsWhenThePlaceCannotBeConfirmed() async {
        let closedPane = FakeTerminal()
        closedPane.pane = "B"
        closedPane.paneIsOpen = false
        // A drop-down terminal or settings window keeps focus although the pane behind it matches.
        let panelInFront = FakeTerminal()
        panelInFront.windowFocused = false
        panelInFront.raisesWindow = false
        let cancelled = FakeTerminal()
        cancelled.pane = "B"
        cancelled.isAlive = false
        for terminal in [closedPane, panelInFront, cancelled] {
            let result = await terminal.returnToPaneA()
            XCTAssertEqual(result, .failed)
        }
        XCTAssertEqual(cancelled.focusRequests, 0)
    }

    @MainActor
    func testSendingNeedsAConfirmedPane() async {
        func target(_ lookup: TerminalPaneLookup?) -> TypingService.CapturedFocusTarget {
            .init(pid: 1, window: nil, element: AXUIElementCreateApplication(1), paneLookup: lookup)
        }
        let run: TerminalPaneLocator.Runner = { _, _, _ in Data("A\n".utf8) }
        let ordinaryApp = await target(nil).isPaneFocused(run: run)
        let samePane = await target(TerminalPaneLookup { .pane(.ghostty(terminalID: "A")) }).isPaneFocused(run: run)
        let otherPane = await target(TerminalPaneLookup { .pane(.ghostty(terminalID: "B")) }).isPaneFocused(run: run)
        let unknownPane = await target(TerminalPaneLookup { .unknown }).isPaneFocused(run: run)
        let dropDownWindow = await target(TerminalPaneLookup { .notApplicable }).isPaneFocused(run: run)
        XCTAssertEqual([ordinaryApp, samePane, otherPane, unknownPane, dropDownWindow], [true, true, false, false, true])
    }

    @MainActor
    func testStopSnapshotKeepsThePane() {
        let lookup = TerminalPaneLookup { .unknown }
        let element = AXUIElementCreateApplication(1)
        let target = TypingService.RecordingTargetContext(
            id: UUID(), pid: 1, bundleIdentifier: TerminalPaneLocator.rexBundleID, window: nil, element: element, paneLookup: lookup
        )
        var snapshot = DictationStopSnapshot.capture(
            target: target, appInfo: (name: "Rex", bundleId: TerminalPaneLocator.rexBundleID, windowTitle: ""), slot: .primary, precedingText: ""
        )
        snapshot.completeWindowAndContext(window: element, windowTitle: nil, precedingText: nil, targetTitle: "zsh")
        XCTAssertEqual(snapshot.target?.windowTitle, "zsh")
        XCTAssertNotNil(snapshot.target?.window)
        XCTAssertTrue(snapshot.target?.paneLookup === lookup)
        XCTAssertTrue(snapshot.focusTarget?.paneLookup === lookup)
    }

    func testOnlyAStuckCommandBlocksTheNextOne() throws {
        let quick = TerminalPaneLocator.StalledCommandGuard(limit: .seconds(60))
        XCTAssertNotNil(quick.begin())
        XCTAssertNotNil(quick.begin(), "Back-to-back dictations each need their own pane")

        let stuck = TerminalPaneLocator.StalledCommandGuard(limit: .zero)
        let ticket = try XCTUnwrap(stuck.begin())
        Thread.sleep(forTimeInterval: 0.01)
        XCTAssertNil(stuck.begin())
        stuck.end(ticket)
        XCTAssertNotNil(stuck.begin())
    }

    func testAnswerHeldUpByAPromptIsDropped() async {
        let late = TerminalPaneLookup(limit: .milliseconds(20)) {
            try? await Task.sleep(for: .milliseconds(80))
            return .pane(.ghostty(terminalID: "moved"))
        }
        let status = await late.status(timeout: .seconds(2))
        XCTAssertEqual(status, .unknown, "You may have changed panes while the prompt was open")
    }

    func testSlowPaneLookupDoesNotHoldUpDelivery() async {
        let slow = TerminalPaneLookup {
            try? await Task.sleep(for: .seconds(5))
            return .pane(.ghostty(terminalID: "late"))
        }
        let started = ContinuousClock.now
        let status = await slow.status(timeout: .milliseconds(50))
        XCTAssertEqual(status, .unknown)
        let again = await slow.status(timeout: .seconds(5))
        XCTAssertEqual(again, .unknown)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2), "A lookup that ran out of time is not waited for twice")

        let quick = await TerminalPaneLookup { .notApplicable }.status(timeout: .seconds(2))
        XCTAssertEqual(quick, .notApplicable, "A window without panes is not an unknown pane")
    }

    // MARK: - Setting

    @MainActor
    func testReturnToStartingFieldIsOnUnlessTurnedOff() {
        let defaults = UserDefaults.standard
        let key = "ReturnDictationToStartingField"
        let original = defaults.object(forKey: key)
        defer { defaults.set(original, forKey: key) }

        defaults.removeObject(forKey: key)
        XCTAssertTrue(SettingsStore.shared.returnDictationToStartingField)
        SettingsStore.shared.returnDictationToStartingField = false
        XCTAssertFalse(SettingsStore.shared.returnDictationToStartingField)
        XCTAssertEqual(SettingsSearchTarget.returnToStartingField.section, .dictation)
    }

    private static func rexSession(focused: String) -> Data {
        Data("""
        {"active_window_id":"window:2","windows":[
            {"window_id":"window:1","focused_block_id":"block:1"},
            {"window_id":"window:2","focused_block_id":"\(focused)"}
        ]}
        """.utf8)
    }
}
