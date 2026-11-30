import CoreGraphics
import Ports
import Simulator
import Testing
@testable import Policy

@MainActor private final class HideCloset: ClosetPort {
    struct Hide {
        let at: Int
        let windows: [UInt32]
        let onScreen: [UInt32]
    }

    private let mac: SimulatedMac
    private let mechanics: any ClosetPort
    private var started = false
    private(set) var hides: [Hide] = []
    private(set) var allSpaceReads: [(at: Int, window: UInt32)] = []
    private(set) var lastShowRequest: Int?
    var failedHides: Set<UInt32> = []
    var hideDelay = 0
    var showDelay = 0
    var onNextHide: ((Hide) -> Void)?

    init(_ mac: SimulatedMac) {
        self.mac = mac
        mechanics = mac.closetPort
    }

    func start() throws {
        try mechanics.start()
        started = true
    }

    func hide(_ windows: [UInt32]) {
        let request = Hide(at: mac.scheduler.now, windows: windows, onScreen: windows.filter(mac.isVisible))
        hides.append(request)
        mac.action("SkyLight receives hide for \(windows)")
        let moving = windows.filter { !failedHides.contains($0) }
        if !moving.isEmpty { move(after: hideDelay) { $0.hide(moving) } }
        let observe = onNextHide
        onNextHide = nil
        observe?(request)
    }

    func show(_ windows: [UInt32]) {
        lastShowRequest = mac.scheduler.now
        move(after: showDelay) { $0.show(windows) }
    }

    private func move(after delay: Int, _ perform: @escaping @MainActor @Sendable (any ClosetPort) -> Void) {
        if delay == 0 {
            perform(mechanics)
        } else {
            mac.scheduler.main.after(milliseconds: delay) { [weak self] in
                guard let self, started else { return }
                perform(mechanics)
            }
        }
    }

    func stop(returning windows: [UInt32]) {
        started = false
        mechanics.stop(returning: windows)
    }

    func memberships(_ window: UInt32, scope: SpaceScope) -> [SpaceToken] {
        if case .all = scope { allSpaceReads.append((mac.scheduler.now, window)) }
        return mechanics.memberships(window, scope: scope)
    }

    func activeSpace() -> SpaceToken { mechanics.activeSpace() }
    var closetSpace: SpaceToken { mechanics.closetSpace }

    func returnFromApp(_ window: UInt32) {
        mac.action("app returns window \(window) to the active Space")
        mechanics.show([window])
    }
}

@Suite @MainActor struct WorkspacesHideVerification {
    private enum Hiding: String, CaseIterable, Sendable { case working, broken }
    private enum Departure: String, CaseIterable, Sendable { case close, minimize, hideApp, offDisplay }
    private enum LaterHide: String, CaseIterable, Sendable { case splitHandoff, sameWindowRehide }

    private let failure = "SkyLight could not hide a window"

    @Test("opening a dialog hides a tile again if the app returned it to the screen")
    func rehideEscapedTileOnDialogArrival() {
        check("escaped tile before a new dialog") { s, closet in
            let mac = s.mac
            let app = mac.launch()
            let frame = CGRect(x: 10, y: 60, width: WorkspaceScenarios.area(mac).width, height: 400)
            let kept = app.open(WindowSpec(frame: frame))
            let escaped = app.open(WindowSpec(frame: frame))
            app.select(kept)
            let tessel = s.startTessel(makeCloset: { closet })
            s.settle()
            s.expect("the first layout hid the second tile in workspace 1",
                     closet.hides.map(\.windows) == [[escaped]] && mac.isInCloset(escaped)
                        && WorkspaceScenarios.row(tessel, escaped)?.workspace == 1)

            s.step("the app returns the hidden tile before opening a dialog") { closet.returnFromApp(escaped) }
            s.expect("the tile is back on screen", mac.isVisible(escaped))
            let dialog = app.open(WindowSpec(subrole: "AXDialog"))
            s.settle()
            s.expect("the new dialog has focus in the same workspace",
                     mac.focusedWindow == dialog && WorkspaceScenarios.row(tessel, dialog)?.workspace == 1)
            s.expect("Tessel asks to hide the returned tile again", closet.hides.map(\.windows) == [[escaped], [escaped]])
            s.expect("the tile is back in the hidden Space and published as hidden",
                     mac.isInCloset(escaped) && !mac.isVisible(escaped) && WorkspaceScenarios.row(tessel, escaped)?.visible == false)
            expectEnabled(s, tessel)
        }
    }

    @Test("closing a tile leaves a dialog alone if it reappears after focus moves")
    func leaveEscapedDialogAloneAfterClose() {
        check("dialog returns after a focus-only close") { s, closet in
            let mac = s.mac
            let app = mac.launch()
            let remaining = app.open()
            let closing = app.open()
            let dialog = app.open(WindowSpec(subrole: "AXDialog"), background: true)
            app.select(closing)
            let tessel = s.startTessel(makeCloset: { closet })
            s.settle()
            s.expect("both tiles are on screen, the closing tile has focus, and the dialog is hidden",
                     mac.isVisible(remaining) && mac.isVisible(closing) && mac.focusedWindow == closing && mac.isInCloset(dialog))
            mac.clearMotionHistory()
            mac.setStageCaptureCost(milliseconds: 4)
            let hideCount = closet.hides.count
            let traceStart = mac.scheduler.trace.count

            tessel.rows.onUpdate = { _, _ in
                guard let focus = mac.focusEffects.last(where: { $0.raisedWindow == remaining }) else { return }
                tessel.rows.onUpdate = nil
                s.after(milliseconds: 30, "the app returns the dialog after focus moves") {
                    s.expect("the escape follows native focus within 50 ms and during staged motion",
                             (1..<50).contains(mac.scheduler.now - focus.at) && mac.focusedWindow == remaining
                                && mac.isInCloset(dialog) && stageMoved(mac, duration: 250))
                    closet.returnFromApp(dialog)
                }
            }
            s.step("close the focused tile") { app.close(closing) }
            s.settle()
            tessel.rows.onUpdate = nil
            let moves = mac.visibilityChanges
            s.expect("the only Space move was the app returning the dialog",
                     closet.hides.count == hideCount && moves.count == 1 && moves.first?.windows == [dialog] && moves.first?.showing == true)
            s.expect("the focus-only layout schedules no 50 ms refresh", mainTimersAt50ms(mac, after: traceStart).isEmpty)
            s.expect("the dialog stays on screen with focus on the remaining tile", mac.isVisible(dialog) && mac.focusedWindow == remaining)
            expectEnabled(s, tessel)
        }
    }

    @Test("a size-capped tile can trigger another layout without losing hide verification", arguments: [250, 0])
    func hideVerificationSurvivesBoundsCorrection(_ duration: Int) {
        check("hide followed by a bounds correction (\(duration) ms)") { s, closet in
            let mac = s.mac
            mac.setStageCaptureCost(milliseconds: 4)
            let app = mac.launch()
            let height = 410.0
            let tile = app.open(WindowSpec(maximumSize: CGSize(width: 100_000, height: height)))
            let dialog = app.open(WindowSpec(frame: CGRect(x: 740, y: 60, width: 140, height: 200),
                                             subrole: "AXDialog"), background: true)
            app.select(tile)
            let tessel = s.startTessel(text: duration == 0 ? "[animation]\nduration = 0\n" : nil, makeCloset: { closet })
            s.settle()
            s.expect("the tile accepted less than the requested height", mac.geometryWrites.contains {
                guard $0.window == tile, case let .size(requested) = $0.requested else { return false }
                return requested.height > height && $0.accepted.height == height
            })
            s.expect("the first layout hid only the on-screen dialog",
                     closet.hides.map(\.onScreen) == [[dialog]] && mac.isInCloset(dialog))
            if duration == 0 {
                s.expect("the instant correction uses no stage", mac.stageEvents.isEmpty)
                let timers = mainTimersAt50ms(mac)
                s.expect("the instant correction schedules only the verification timer (\(timers.count) 50 ms timers)", timers.count == 1)
            } else {
                s.expect("the staged correction moves before the first hide is checked", closet.hides.first.map {
                    stageMoved(mac, duration: duration, during: $0.at ..< $0.at + 50)
                } == true)
            }
            expectDialogEscape(s, closet, tessel, dialog: dialog, tile: tile)
        }
    }

    @Test("a click without a drag preserves the first hide check", arguments: Hiding.allCases)
    private func hideVerificationSurvivesClick(_ hiding: Hiding) {
        check("click 8 ms after a \(hiding.rawValue) hide") { s, closet in
            let mac = s.mac
            let app = mac.launch()
            let tile = app.open()
            let dialog = app.open(WindowSpec(subrole: "AXDialog"), background: true)
            app.select(tile)
            if hiding == .broken { closet.failedHides = [dialog] }
            closet.onNextHide = { _ in
                s.after(milliseconds: 8, "press the pointer without dragging") { mac.pointerDown() }
                s.after(milliseconds: 9, "release the pointer") { mac.pointerUp() }
            }
            let tessel = s.startTessel(makeCloset: { closet })
            s.settle()
            s.expect("the click caused no replacement hide", closet.hides.map(\.onScreen) == [[dialog]])
            if hiding == .working {
                s.expect("the first hide moved the dialog", mac.isInCloset(dialog))
                expectDialogEscape(s, closet, tessel, dialog: dialog, tile: tile)
            } else {
                expectHideFailure(s, tessel, after: closet.hides.first)
            }
        }
    }

    @Test("another window leaving the screen cannot verify a broken hide", arguments: Departure.allCases)
    private func independentDepartureCannotVerifyHide(_ departure: Departure) {
        check("broken first hide followed by \(departure.rawValue)") { s, closet in
            let mac = s.mac
            let tile = mac.launch().open()
            let app = mac.launch()
            let dialog = app.open(WindowSpec(subrole: "AXDialog", positionAcceptance: .requested, offDisplayMembership: .omitted))
            let tessel = s.startTessel(makeCloset: { closet })
            s.settle()
            s.expect("both windows start on screen before the session's first hide",
                     closet.hides.isEmpty && mac.isVisible(tile) && mac.isVisible(dialog))
            closet.failedHides = [tile, dialog]
            closet.onNextHide = { _ in
                s.after(milliseconds: 5, "the dialog leaves the screen on its own") {
                    s.expect("the no-op left both windows visible", mac.isVisible(tile) && mac.isVisible(dialog))
                    // Let WindowServer report minimize and app hide before AX catches up.
                    switch departure {
                    case .close: app.close(dialog)
                    case .minimize:
                        app.delayAXReplies(milliseconds: 10)
                        app.minimize(dialog)
                    case .hideApp:
                        app.delayAXReplies(milliseconds: 10)
                        app.hide()
                    case .offDisplay: moveOffDisplay(dialog, in: app, on: mac)
                    }
                }
                s.after(milliseconds: 49, "observe the windows before the hide deadline") {
                    s.expect("at 49 ms Tessel is enabled, the dialog is absent, and the tile is still visible outside the hidden Space",
                             tessel.status.enabled && !mac.isVisible(dialog) && mac.isVisible(tile)
                                && !mac.isInCloset(dialog) && !mac.isInCloset(tile))
                }
            }
            s.step("switch to an empty workspace") { tessel.press("workspace 2") }
            s.settle()
            s.expect("the only hide targeted both on-screen windows", closet.hides.map(\.onScreen) == [[tile, dialog]])
            expectHideFailure(s, tessel, after: closet.hides.first)
        }
    }

    @Test("the first hide of an off-display window is checked by Space membership", arguments: Hiding.allCases)
    private func verifyOffDisplayHide(_ hiding: Hiding) {
        check("\(hiding.rawValue) first hide of an off-display dialog") { s, closet in
            let mac = s.mac
            let app = mac.launch()
            let tile = app.open()
            let tessel = s.startTessel(makeCloset: { closet })
            s.settle()
            let dialog = app.open(WindowSpec(subrole: "AXDialog", positionAcceptance: .requested, offDisplayMembership: .omitted))
            s.settle()
            s.expect("the visible dialog has focus before the first hide",
                     mac.isVisible(dialog) && mac.focusedWindow == dialog && closet.hides.isEmpty)
            s.step("the dialog moves outside the display") { moveOffDisplay(dialog, in: app, on: mac) }
            s.settle()
            s.expect("the catalog still manages the off-display dialog",
                     !mac.isVisible(dialog) && WorkspaceScenarios.row(tessel, dialog)?.workspace == 1)

            if hiding == .broken { closet.failedHides = [dialog] }
            s.step("hide the floating layer") { tessel.press("toggle layer") }
            s.settle()
            s.expect("the first hide targeted only the already off-screen dialog",
                     closet.hides.map(\.windows) == [[dialog]] && closet.hides.map(\.onScreen) == [[]])
            if hiding == .broken {
                s.expect("the dialog never entered the hidden Space", !mac.isInCloset(dialog))
                expectHideFailure(s, tessel, after: closet.hides.first)
            } else {
                s.expect("the off-display dialog entered the hidden Space", mac.isInCloset(dialog))
                s.step("close the hidden dialog before the next hide") { app.close(dialog) }
                s.settle()
                s.expect("the previously hidden dialog is gone", WorkspaceScenarios.row(tessel, dialog) == nil)
                closet.failedHides = [tile]
                s.step("switch to an empty workspace with a failed tile hide") { tessel.press("workspace 2") }
                s.settle()
                s.expect("the second hide targeted the visible tile and left it on screen",
                         closet.hides.map(\.windows) == [[dialog], [tile]] && closet.hides.last?.onScreen == [tile] && mac.isVisible(tile))
                expectEnabled(s, tessel)
            }
        }
    }

    @Test("one window entering the hidden Space verifies a multi-window hide")
    func verifyPartiallySuccessfulHide() {
        check("first hide moves only one of two dialogs") { s, closet in
            let mac = s.mac
            let app = mac.launch()
            let tile = app.open()
            let remaining = app.open(WindowSpec(subrole: "AXDialog"), background: true)
            let hidden = app.open(WindowSpec(subrole: "AXDialog"), background: true)
            app.select(tile)
            closet.failedHides = [remaining]
            let tessel = s.startTessel(makeCloset: { closet })
            s.settle()
            s.expect("the first hide targeted both on-screen dialogs", closet.hides.map(\.onScreen) == [[remaining, hidden]])
            s.expect("one dialog entered the hidden Space while the other stayed on screen",
                     mac.isInCloset(hidden) && !mac.isVisible(hidden) && mac.isVisible(remaining))
            expectEnabled(s, tessel)
        }
    }

    @Test("a later hide gets its own 50 ms verification delay", arguments: LaterHide.allCases, Hiding.allCases)
    private func laterHideGetsFullDelay(_ route: LaterHide, _ hiding: Hiding) {
        check("\(route.rawValue) with \(hiding.rawValue) asynchronous hiding") { s, closet in
            closet.hideDelay = 5
            let (tessel, candidate) = switch route {
            case .splitHandoff: splitHandoff(s, closet, hiding)
            case .sameWindowRehide: sameWindowRehide(s, closet, hiding)
            }
            guard let first = closet.hides.first, let last = closet.hides.last, closet.hides.count == 2 else {
                s.expect("two hide requests establish the original and new deadlines", false)
                return
            }
            let separation = last.at - first.at
            s.expect("the old deadline falls within the second move's 5 ms delay (hide separation \(separation) ms)",
                     route == .splitHandoff ? (46...49).contains(separation) : separation == 49)
            let reads = closet.allSpaceReads.filter { $0.at >= first.at && $0.window == candidate }
            s.expect("verification reads the candidate 50 ms after its last hide (reads \(reads.map { $0.at - first.at }) ms after first hide)",
                     reads.map(\.at) == [last.at + 50])
            if hiding == .working {
                s.expect("the late move lands after the old deadline", s.mac.visibilityChanges.contains {
                    !$0.showing && $0.windows == [candidate] && $0.at == last.at + 5 && $0.at > first.at + 50
                })
                s.expect("the late window is in the hidden Space", s.mac.isInCloset(candidate) && !s.mac.isVisible(candidate))
                expectEnabled(s, tessel)
            } else {
                expectHideFailure(s, tessel, after: last)
            }
        }
    }

    @Test("re-enabling workspace management requires a fresh hide verification")
    func hideVerificationResetsAfterDisable() {
        check("hide verification across a config reload after disabling") { s, closet in
            let mac = s.mac
            let tile = mac.launch().open()
            let tessel = s.startTessel(makeCloset: { closet })
            s.settle()
            WorkspaceScenarios.press(s, tessel, "workspace 2")
            s.expect("the first session hid the tile and stayed enabled",
                     closet.hides.map(\.onScreen) == [[tile]] && mac.isInCloset(tile) && tessel.status.enabled)

            s.step("disable workspace management") { tessel.workspaces.disable(reason: "test disables workspace management") }
            s.settle()
            s.expect("disabling returned the tile", !tessel.status.enabled && mac.isVisible(tile))
            s.step("reload the configuration to re-enable workspace management") {
                tessel.changeConfig("[gaps]\nouter = 11\n")
            }
            s.settle()
            s.expect("the new session enables in workspace 1 without hiding the tile",
                     tessel.status.enabled && tessel.status.active == 1 && mac.isVisible(tile) && closet.hides.count == 1)

            mac.clearDiagnosticHistory()
            closet.failedHides = [tile]
            WorkspaceScenarios.press(s, tessel, "workspace 2")
            s.expect("the new session requested a hide for the visible tile", closet.hides.map(\.onScreen) == [[tile], [tile]])
            expectHideFailure(s, tessel, after: closet.hides.last)
        }
    }

    @Test("returning every hidden window before the deadline leaves hiding unverified")
    func emptyHiddenSetLeavesHidingUnverified() {
        check("return to the only window before verification") { s, closet in
            let mac = s.mac
            let tile = mac.launch().open()
            let tessel = s.startTessel(makeCloset: { closet })
            s.settle()
            closet.onNextHide = { _ in
                s.after(milliseconds: 5, "return to the first workspace before verification") {
                    s.expect("the first hide moved the tile", mac.isInCloset(tile))
                    tessel.press("workspace 1")
                }
            }
            WorkspaceScenarios.press(s, tessel, "workspace 2")
            s.expect("the first hide was undone within its 50 ms delay", closet.hides.first.map { hide in
                mac.visibilityChanges.contains { $0.showing && $0.windows == [tile] && (1..<50).contains($0.at - hide.at) }
            } == true)
            expectEnabled(s, tessel)

            closet.failedHides = [tile]
            WorkspaceScenarios.press(s, tessel, "workspace 2")
            s.expect("the next hide targeted the same tile", closet.hides.map(\.onScreen) == [[tile], [tile]])
            expectHideFailure(s, tessel, after: closet.hides.last)
        }
    }

    @Test("a show-only switch publishes visibility after an asynchronous Space move")
    func refreshVisibilityAfterDelayedShow() {
        check("show-only switch with a 10 ms Space move") { s, closet in
            let mac = s.mac
            let app = mac.launch()
            let tile = app.open()
            let tessel = s.startTessel(makeCloset: { closet })
            s.settle()
            WorkspaceScenarios.press(s, tessel, "workspace 2")
            s.expect("the tile starts in the hidden Space and is published as hidden",
                     mac.isInCloset(tile) && WorkspaceScenarios.row(tessel, tile)?.visible == false)
            mac.clearMotionHistory()
            mac.clearDiagnosticHistory()
            closet.showDelay = 10
            let hideCount = closet.hides.count
            let previousShow = closet.lastShowRequest
            let firstPublication = tessel.windowPublications.count
            tessel.rows.onUpdate = { _, _ in
                guard closet.lastShowRequest != previousShow else { return }
                tessel.rows.onUpdate = nil
                // Native focus already selected the tile. Keep subsequent
                // AX snapshots out of the 50 ms refresh window.
                app.busy(forMilliseconds: 80)
            }
            s.step("select the hidden window from its app") { app.select(tile) }
            s.settle()
            tessel.rows.onUpdate = nil

            let show = mac.visibilityChanges.first
            let requestedAt = closet.lastShowRequest
            s.expect("the only Space move was showing the selected tile",
                     closet.hides.count == hideCount && mac.visibilityChanges.count == 1
                        && show?.windows == [tile] && show?.showing == true && mac.isVisible(tile))
            s.expect("the tile returned 10 ms after the show request", show?.at == requestedAt.map { $0 + 10 })
            let firstVisible = tessel.windowPublications.dropFirst(firstPublication).first {
                $0.windows?.contains { $0.id == tile && $0.visible } == true
            }?.at
            let changes = visibilityReturns(mac, window: tile)
            let refreshAt = requestedAt.map { $0 + 50 }
            s.expect("the post-move refresh publishes the returned tile at 50 ms (first visible row at \(firstVisible.map(String.init) ?? "none") ms)",
                     firstVisible == refreshAt && WorkspaceScenarios.row(tessel, tile)?.visible == true)
            s.expect("the journal records the visibility change at the refresh (changes at \(changes.map(\.at)) ms)",
                     changes.map(\.at) == refreshAt.map { [$0] })
        }
    }

    private func splitHandoff(_ s: Scenario, _ closet: HideCloset, _ hiding: Hiding) -> (Tessel, UInt32) {
        let mac = s.mac
        let destination = mac.launch()
        let returning = destination.open()
        let tessel = s.startTessel(makeCloset: { closet })
        s.settle()
        WorkspaceScenarios.press(s, tessel, "send 2")
        destination.minimize(returning)
        s.settle()
        WorkspaceScenarios.press(s, tessel, "workspace 1")

        let outgoing = mac.launch()
        let tile = outgoing.open()
        s.settle()
        let dialog = outgoing.open(WindowSpec(frame: CGRect(x: 740, y: 100, width: 180, height: 200), subrole: "AXDialog"))
        s.settle()
        destination.moveFromApplication(returning, to: CGPoint(x: 350, y: 80))
        s.settle()
        // The returning tile covers the outgoing tile. Choose a commit delay
        // that lets the uncovered dialog hide nearly 50 ms before the tile.
        destination.delayCommits(milliseconds: 66)
        s.expect("both outgoing windows are visible before the session's first hide",
                 tessel.status.active == 1 && mac.isVisible(tile) && mac.isVisible(dialog) && closet.hides.isEmpty)
        let firstCommit = mac.windowServerCommits.count
        if hiding == .broken { closet.failedHides = [dialog, tile] }
        closet.onNextHide = { _ in
            s.after(milliseconds: 10, "the outgoing app closes its uncovered dialog") {
                s.expect("only working SkyLight moved the dialog before close", mac.isInCloset(dialog) == (hiding == .working))
                outgoing.close(dialog)
            }
        }
        s.step("restore the workspace 2 tile and wait for its WindowServer commit") { destination.restore(returning) }
        s.settle()
        s.expect("the dialog hides first and the covered tile hides separately", closet.hides.map(\.windows) == [[dialog], [tile]])
        if let commit = mac.windowServerCommits.dropFirst(firstCommit).first(where: { $0.windows.contains(returning) }),
           let hide = closet.hides.last {
            s.expect("the covered tile hides on the first listing recheck after the native commit", (0...4).contains(hide.at - commit.at))
        } else {
            s.expect("the native commit and the later hide both occur", false)
        }
        return (tessel, tile)
    }

    private func sameWindowRehide(_ s: Scenario, _ closet: HideCloset, _ hiding: Hiding) -> (Tessel, UInt32) {
        let mac = s.mac
        let tile = mac.launch().open()
        let tessel = s.startTessel(makeCloset: { closet })
        s.settle()
        s.expect("the tile starts visible without a hide", mac.isVisible(tile) && closet.hides.isEmpty)
        if hiding == .broken { closet.failedHides = [tile] }
        closet.onNextHide = { _ in
            s.after(milliseconds: 6, "show the tile after the first move would have landed") {
                s.expect("only working SkyLight moved the tile before the return", mac.isInCloset(tile) == (hiding == .working))
                tessel.press("workspace 1")
            }
            s.after(milliseconds: 49, "hide the same tile again just before the original deadline") {
                s.expect("the tile is back on the active Space", mac.isVisible(tile) && !mac.isInCloset(tile))
                tessel.press("workspace 2")
            }
        }
        WorkspaceScenarios.press(s, tessel, "workspace 2")
        s.expect("both hides targeted the same tile", closet.hides.map(\.windows) == [[tile], [tile]])
        return (tessel, tile)
    }

    private func expectDialogEscape(_ s: Scenario, _ closet: HideCloset, _ tessel: Tessel, dialog: UInt32, tile: UInt32) {
        let mac = s.mac
        WorkspaceScenarios.press(s, tessel, "toggle layer")
        s.expect("the dialog is visible and focused", mac.isVisible(dialog) && mac.focusedWindow == dialog)
        let hideCount = closet.hides.count
        mac.clearDiagnosticHistory()
        closet.onNextHide = { _ in
            s.after(milliseconds: 10, "the app returns the single just-hidden dialog") {
                s.expect("the dialog entered the hidden Space", mac.isInCloset(dialog))
                closet.returnFromApp(dialog)
            }
        }
        WorkspaceScenarios.press(s, tessel, "toggle layer")
        s.expect("the later hide targeted only the on-screen dialog", closet.hides.dropFirst(hideCount).map(\.onScreen) == [[dialog]])
        s.expect("the returned dialog stays visible while the tile keeps focus", mac.isVisible(dialog) && mac.focusedWindow == tile)
        s.expect("the returned dialog is published and recorded as visible",
                 WorkspaceScenarios.row(tessel, dialog)?.visible == true && !visibilityReturns(mac, window: dialog).isEmpty)
        expectEnabled(s, tessel)
    }

    private func check(_ name: String, sourceLocation: SourceLocation = #_sourceLocation, _ body: (Scenario, HideCloset) -> Void) {
        requireScenario(Scenario.run(name) { s in body(s, HideCloset(s.mac)) }, sourceLocation: sourceLocation)
    }

    private func expectEnabled(_ s: Scenario, _ tessel: Tessel) {
        s.expect("Tessel stays enabled (status: \(tessel.status.reason))", tessel.status.enabled)
        s.expect("the journal has no lifecycle error", lifecycleErrors(s.mac).isEmpty)
    }

    private func expectHideFailure(_ s: Scenario, _ tessel: Tessel, after hide: HideCloset.Hide?) {
        let errors = lifecycleErrors(s.mac)
        s.expect("Tessel disables with '\(failure)' (status: \(tessel.status.reason))",
                 !tessel.status.enabled && tessel.status.reason == failure)
        s.expect("the journal records only the SkyLight lifecycle error", errors.map(\.diagnostic) == [.disabled(reason: failure)])
        let errorDelays = hide.map { request in errors.map { $0.at - request.at } }
        s.expect("the error is recorded 50 ms after the hide (observed \(errorDelays ?? []) ms)", errorDelays == [50])
    }

    private func lifecycleErrors(_ mac: SimulatedMac) -> [SimulatedMac.DiagnosticEvent] {
        mac.diagnosticEvents.filter { $0.diagnostic.category == .lifecycle && $0.diagnostic.level == .error }
    }

    private func visibilityReturns(_ mac: SimulatedMac, window: UInt32) -> [SimulatedMac.DiagnosticEvent] {
        mac.diagnosticEvents.filter {
            guard case let .window(.changed(before, after), _) = $0.diagnostic else { return false }
            return after.id == window && !before.visible && after.visible
        }
    }

    private func mainTimersAt50ms(_ mac: SimulatedMac, after index: Int = 0) -> [String] {
        mac.scheduler.trace.dropFirst(index).filter { $0.contains("ms] main SchedulingPort.after +50ms") }
    }

    private func stageMoved(_ mac: SimulatedMac, duration: Int, during interval: Range<Int>? = nil) -> Bool {
        mac.stageEvents.contains { event in
            guard case let .move(_, actual) = event.kind else { return false }
            return actual == duration && (interval?.contains(event.at) ?? true)
        }
    }

    private func moveOffDisplay(_ window: UInt32, in app: SimulatedApp, on mac: SimulatedMac) {
        app.moveFromApplication(window, to: CGPoint(x: mac.screenGeometry.frame.maxX + 1000, y: 60))
    }
}
