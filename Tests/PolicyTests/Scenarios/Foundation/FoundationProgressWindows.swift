import CoreGraphics
import Ports
import Simulator
import Testing
@testable import Policy

@Suite @MainActor struct FoundationProgressWindows {
    private let instant = "[animation]\nduration = 0\n"
    private let small = WindowSpec(frame: CGRect(x: 90, y: 82, width: 404, height: 180))

    private func scroll(_ children: [ProgressPart]) -> [ProgressPart] {
        [.init(1, "AXScrollArea", children)]
    }

    private func progress(_ role: String = "AXProgressIndicator") -> [ProgressPart] {
        scroll([.init(2, role)])
    }

    private func finderRow(_ first: Int) -> [ProgressPart] {
        [.init(first, "AXImage"), .init(first + 1, "AXStaticText"), .init(first + 2, "AXProgressIndicator"),
         .init(first + 3, "AXButton"), .init(first + 4, "AXStaticText")]
    }

    private func isProgress(_ row: WindowRecord) -> Bool {
        row.state == .floats && row.reason == "progress window" && row.rail == nil && row.slot == nil
    }

    private func roleWasRead(_ part: Int, in s: Scenario) -> Bool {
        s.mac.scheduler.trace.contains { $0.contains("AccessibilityPort.copy AXRole progress(\(part)) ") }
    }

    @Test("#80 E1 and #80 E2 keep the rail still while progress opens, updates and closes", arguments: WriteOrder.allCases)
    func progressArrivalAndUpdates(_ writes: WriteOrder) {
        requireScenario(Scenario.run("progress arrival and updates", writes: writes) { s in
            let mac = s.mac, tile = mac.launch(windows: 1).windows[0], app = mac.launch()
            let tessel = s.startTessel(text: instant)
            s.settle()
            let frame = mac.frame(tile)
            s.expect("rail 1 starts visible and focused",
                     tessel.windows.first { $0.id == tile }?.rail == 1 && mac.isVisible(tile) && mac.focusedWindow == tile)
            let first = tessel.windowPublications.count, traceStart = mac.scheduler.trace.count
            mac.clearMotionHistory()
            var id: UInt32 = 0
            s.step("open a progress window with Finder-style chrome") {
                id = app.open(small, background: true)
                app.setProgressTree(scroll(finderRow(2)) + [
                    .init(7, "AXButton"), .init(8, "AXButton"),
                    .init(9, "AXButton", [.init(10, "AXGroup", [.init(11, "AXRadioButton")])])
                ], in: id)
            }
            s.settle()
            FoundationProof.row(id, in: tessel, state: .floats, reason: "progress window", scenario: s)
            s.expect("the progress window is visible and focused in the single layer",
                     tessel.status.layer?.state == "single" && tessel.status.layer?.focused == true
                     && mac.focusedWindow == id && tessel.windows.contains { $0.id == id && $0.workspace == 1 && $0.visible })
            let trace = mac.scheduler.trace.dropFirst(traceStart)
            if let start = trace.firstIndex(where: { $0.contains("AccessibilityPort.copy AXMinimized window \(id) ") }),
               let end = trace[start...].firstIndex(where: { $0.contains("AccessibilityPort.copy AXWindows \(app.alias) ") }) {
                let inspection = trace[start..<end]
                s.expect("inspection performs no AX writes or actions",
                         !inspection.contains { $0.contains("AccessibilityPort.set ") || $0.contains("AccessibilityPort.perform ") })
                let reads = inspection.filter { $0.contains("AccessibilityPort.copy ") && $0.contains("progress(") }
                s.expect("the progress tree is read by role and children alone", !reads.isEmpty && reads.allSatisfy {
                    $0.contains("AccessibilityPort.copy AXRole ") || $0.contains("AccessibilityPort.copy AXChildren ")
                })
            } else { s.expect("the first inspection is observable in the AX trace", false) }

            s.step("show Archive Utility-style indeterminate progress") {
                app.setProgressTree(scroll([.init(3, "AXStaticText"), .init(4, "AXBusyIndicator"),
                                            .init(5, "AXButton"), .init(6, "AXStaticText")])
                    + [.init(7, "AXButton"), .init(8, "AXButton"), .init(9, "AXButton"), .init(10, "AXStaticText")],
                    in: id, notifying: .layoutChanged)
            }
            s.settle()
            FoundationProof.row(id, in: tessel, state: .floats, reason: "progress window", scenario: s)

            let beforeValueChange = mac.scheduler.trace.count
            let publications = tessel.windowPublications.count
            let determinate = finderRow(2) + [.init(12, "AXScrollBar")]
            app.setProgressTree(scroll(determinate), in: id, notifying: .valueChanged, descendant: 4)
            s.after(milliseconds: 600, "advance virtual time after the indicator value changes") {}
            s.settle()
            s.expect("an indicator value change causes zero AX reads and publications",
                     !mac.scheduler.trace.dropFirst(beforeValueChange).contains { $0.contains("AccessibilityPort.copy ") }
                     && tessel.windowPublications.count == publications)
            app.moveFromApplication(id, to: CGPoint(x: 91, y: 82))
            s.settle()
            FoundationProof.row(id, in: tessel, state: .floats, reason: "progress window", scenario: s)

            s.step("add a second progress row") {
                app.setProgressTree(scroll(determinate + [.init(13, "AXGroup", finderRow(20))]), in: id)
                app.resizeFromApplication(id, to: CGSize(width: 404, height: 230))
            }
            s.settle()
            let appearances = tessel.windowPublications.dropFirst(first).compactMap { $0.windows?.first { $0.id == id } }
            s.expect("the first and every subsequent progress snapshot floats outside the rail",
                     !appearances.isEmpty && appearances.allSatisfy(isProgress) && mac.focusedWindow == id)
            let registrations = mac.scheduler.trace.dropFirst(traceStart).filter {
                $0.contains("AXObservation.add ") && $0.contains("progress(") && !$0.contains("AXObservation.add reply ")
            }
            s.expect("both indicators register destruction alone", registrations.count == 2
                     && [4, 22].allSatisfy { part in registrations.contains { $0.contains("AXObservation.add AXUIElementDestroyed progress(\(part)) ") } })

            s.step("close the progress window") { app.close(id) }
            s.settle()
            s.expect("closing progress returns focus to the rail",
                     !tessel.windows.contains { $0.id == id } && tessel.status.layer?.state == "hidden" && mac.focusedWindow == tile)
            s.expect("the rail never moves or goes into the closet",
                     mac.frame(tile) == frame && mac.isVisible(tile)
                     && !mac.geometryWrites.contains { $0.window == tile }
                     && !mac.visibilityChanges.contains { !$0.showing && $0.windows.contains(tile) })
        })
    }

    @Test("#80 E3 and #80 E4 require progress-only roles and an indicator")
    func progressRolePredicate() {
        let cases: [(name: String, tree: [ProgressPart], floats: Bool, skipScroll: Bool)] = [
            ("split group", progress() + [.init(3, "AXSplitGroup")], false, true),
            ("toolbar", progress("AXBusyIndicator") + [.init(3, "AXToolbar")], false, true),
            ("web area under a group", progress() + [.init(3, "AXGroup", [.init(4, "AXWebArea")])], false, true),
            ("text area in scroll content", scroll([.init(2, "AXProgressIndicator"), .init(3, "AXTextArea")]), false, false),
            ("outline under a scroll group", scroll([.init(2, "AXBusyIndicator"),
                                                     .init(3, "AXGroup", [.init(4, "AXOutline")])]), false, false),
            ("web area in scroll content", scroll([.init(2, "AXBusyIndicator"), .init(3, "AXWebArea")]), false, false),
            ("text and button", [.init(1, "AXStaticText"), .init(2, "AXButton")], false, false),
            ("empty scroll area", scroll([]), false, false),
            ("no chrome or fullscreen control", [], false, false),
            ("scroll bar with a value child", progress() + [.init(3, "AXScrollBar", [.init(4, "AXValueIndicator")])], true, false),
            ("static text with a link child", progress() + [.init(3, "AXGroup", [.init(4, "AXStaticText", [.init(5, "AXLink")])])], true, false),
            ("image with a link child", progress() + [.init(3, "AXGroup", [.init(4, "AXImage", [.init(5, "AXLink")])])], true, false)
        ]
        for (name, tree, floats, skipScroll) in cases {
            requireScenario(Scenario.run(name) { s in
                let app = s.mac.launch(), tessel = s.startTessel(text: instant)
                s.settle()
                let id = app.open(small, background: true)
                app.setProgressTree(tree, in: id)
                s.settle()
                let state: WindowState = floats ? .floats : .tiled
                let reason = floats ? "progress window" : "standard window"
                FoundationProof.row(id, in: tessel, state: state, reason: reason, scenario: s)
                let appearances = tessel.windowPublications.compactMap { $0.windows?.first { $0.id == id } }
                s.expect("every publication has the expected classification",
                         !appearances.isEmpty && appearances.allSatisfy { $0.state == state && $0.reason == reason })
                if !floats {
                    s.expect("the tiled window subscribes to no progress indicators",
                             !s.mac.scheduler.trace.contains { $0.contains("AXObservation.add ") && $0.contains("progress(") })
                }
                if skipScroll {
                    s.expect("work chrome rules out progress before any scroll content read",
                             !s.mac.scheduler.trace.contains { $0.contains("AccessibilityPort.copy AXChildren progress(1) ") })
                }
            })
        }
    }

    @Test("#80 E5 stops at the node and depth bounds and tiles when progress chrome is incomplete")
    func progressTraversalBounds() {
        let indicator = ProgressPart(2, "AXProgressIndicator")
        let labels = (10..<71).map { ProgressPart($0, "AXStaticText") }
        let button = ProgressPart(3, "AXButton", labels + [.init(71, "AXGroup")])
        typealias Sample = (tree: [ProgressPart], floats: Bool, unread: Int?)
        let cases: [(String, [Sample])] = [
            ("64 nodes", [(scroll([indicator] + labels), true, nil)]),
            ("65 nodes", [(scroll([indicator] + labels + [.init(71, "AXStaticText")]), false, 71)]),
            ("shared scroll-area budget", [([.init(1, "AXScrollArea", [indicator] + labels.prefix(40)),
                                             .init(3, "AXScrollArea", Array(labels.dropFirst(40)))], false, 70)]),
            ("scroll depths 4 and 5", [
                (scroll([.init(3, "AXGroup", [.init(4, "AXGroup", [indicator])])]), true, nil),
                (scroll([indicator, .init(3, "AXGroup", [.init(4, "AXGroup", [.init(5, "AXGroup", [.init(6, "AXStaticText")])])])]),
                 false, 6)
            ]),
            ("button internals within the chrome budget",
             [([.init(3, "AXButton", [.init(4, "AXGroup", [.init(5, "AXRadioButton")])]), indicator], true, nil)]),
            ("button internals exhaust the chrome budget", [([indicator, button, .init(4, "AXStaticText")], false, 4)]),
            ("chrome depth truncates a child", [([indicator, .init(3, "AXGroup", [
                .init(4, "AXGroup", [.init(5, "AXGroup", [.init(6, "AXGroup", [.init(7, "AXStaticText")])])])
            ])], false, 7)])
        ]
        for (name, samples) in cases {
            requireScenario(Scenario.run(name) { s in
                let app = s.mac.launch(), tessel = s.startTessel(text: instant)
                s.settle()
                let id = app.open(small, background: true)
                for (tree, floats, unread) in samples {
                    app.setProgressTree(tree, in: id, notifying: .layoutChanged)
                    s.settle()
                    FoundationProof.row(id, in: tessel, state: floats ? .floats : .tiled,
                                        reason: floats ? "progress window" : "standard window", scenario: s)
                    if let unread { s.expect("AXRole of node \(unread) is never queried past the bound", !roleWasRead(unread, in: s)) }
                }
            })
        }
    }

    @Test("#80 E6 keeps live windows and indicator subscriptions through an incomplete progress read",
          arguments: [AXStatus.invalidUIElement, .cannotComplete])
    func incompleteProgressRead(_ status: AXStatus) {
        requireScenario(Scenario.run("incomplete progress read (\(status))") { s in
            let app = s.mac.launch(), tessel = s.startTessel(text: instant)
            s.settle()
            let id = app.open(small, background: true)
            app.setProgressTree(progress("AXBusyIndicator"), in: id)
            s.settle()
            FoundationProof.row(id, in: tessel, state: .floats, reason: "progress window", scenario: s)
            let publications = tessel.windowPublications.count, traceStart = s.mac.scheduler.trace.count
            app.setProgressTree(scroll([.init(2, "AXBusyIndicator"), .init(3, "AXTextArea")]),
                                in: id, notifying: .layoutChanged, failing: (3, status))
            let retry = s.mac.pause(after: .laneCall("SchedulingPort.after +100ms", lane: "tessel.ax.\(app.pid)"))
            if case .paused = retry {} else { s.expect("the incomplete read schedules a +100 ms retry", false) }
            s.expect("the incomplete read publishes no snapshot", tessel.windowPublications.count == publications)
            FoundationProof.row(id, in: tessel, state: .floats, reason: "progress window", scenario: s)
            s.expect("the incomplete read removes no subscriptions", !s.mac.scheduler.trace.dropFirst(traceStart).contains {
                $0.contains("AXObservation.remove ")
            })
            s.settle()
            FoundationProof.row(id, in: tessel, state: .tiled, reason: "standard window", scenario: s)
            s.expect("every later snapshot still contains the live window", tessel.windowPublications.dropFirst(publications)
                .filter { $0.pid == app.pid }.allSatisfy { $0.windows?.contains { $0.id == id } == true })
        })
    }

    @Test("#80 E6 tiles a finished progress window at full width and reconciles its floating layer", arguments: [false, true])
    func finishedProgressRejoinsRail(inactive: Bool) {
        requireScenario(Scenario.run("progress finishes in \(inactive ? "inactive" : "active") workspace") { s in
            let mac = s.mac, tile = mac.launch(windows: 1).windows[0]
            let companionApp = mac.launch(), app = mac.launch(), awayApp = mac.launch()
            let tessel = s.startTessel(text: instant)
            s.settle()
            tessel.press("workspace 2")
            s.settle()
            let away = awayApp.open()
            s.settle()
            tessel.press("workspace 1")
            s.settle()
            let companion = companionApp.open(WindowSpec(subrole: "AXDialog"), background: true)
            s.settle()
            tessel.pressKey("alt-z")
            s.settle()
            let id = app.open(small, background: true)
            app.setProgressTree(progress("AXBusyIndicator"), in: id)
            s.settle()
            FoundationProof.row(id, in: tessel, state: .floats, reason: "progress window", scenario: s)
            s.expect("workspace 1 shows the small progress float alone beside rail 1",
                     tessel.status.active == 1 && tessel.status.layer?.state == "single" && mac.focusedWindow == id
                     && mac.isInCloset(companion) && mac.frame(id)?.width == small.frame.width
                     && tessel.windows.first { $0.id == tile }?.rail == 1)
            if inactive {
                tessel.press("workspace 2")
                s.settle()
                s.expect("workspace 2 takes focus while the progress float is closeted",
                         mac.isInCloset(id) && mac.focusedWindow == away)
            }
            let traceStart = mac.scheduler.trace.count
            app.setProgressTree(scroll([.init(3, "AXTextArea")]), in: id, notifying: .destroyed, descendant: 2)
            s.settle()
            s.expect("destruction is delivered on the removed indicator", mac.scheduler.trace.dropFirst(traceStart).contains {
                $0.contains("AX notification AXUIElementDestroyed progress(2) ")
            })
            FoundationProof.row(id, in: tessel, state: .tiled, reason: "standard window", scenario: s)
            let row = tessel.windows.first { $0.id == id }
            s.expect("the replacement joins workspace 1, rail 1, slot 2", row?.workspace == 1 && row?.rail == 1 && row?.slot == 2)
            if inactive {
                s.expect("reclassification keeps focus in workspace 2", tessel.status.active == 2 && mac.focusedWindow == away)
                tessel.press("workspace 1")
                s.settle()
            }
            let fullWidth = mac.screens.primaryScreen.map { $0.visibleFrame.width - 2 * CGFloat(tessel.status.gaps.outer) }
            s.expect("the window gets full arrival width (actual \(mac.frame(id)?.width ?? 0))",
                     fullWidth != nil && mac.frame(id)?.width == fullWidth)
            s.expect("the new tile has focus and the remaining float is in the hidden layer",
                     mac.focusedWindow == id && tessel.status.layer?.state == "hidden" && tessel.status.layer?.focused == false
                     && mac.isInCloset(companion))
            tessel.pressKey("alt-z")
            s.settle()
            s.expect("Option+Z still shows and focuses the remaining float",
                     tessel.status.layer?.state == "shown" && mac.isVisible(companion) && mac.focusedWindow == companion)
        })
    }

    @Test("#80 E7, #79 E2 respects classification precedence, attached sheets and manual tiling")
    func progressClassificationPrecedence() {
        let cases: [(WindowSpec, WindowState, String)] = [
            (WindowSpec(cgLayer: 8), .ignored, "window level 8"),
            (WindowSpec(cgLayer: 3), .ignored, "kept above other windows"),
            (WindowSpec(resizable: false, cgLayer: 3), .ignored, "kept above other windows"),
            (WindowSpec(subrole: "AXDialog"), .floats, "AXDialog"),
            (WindowSpec(subrole: "AXFloatingWindow"), .floats, "AXFloatingWindow"),
            (WindowSpec(resizable: false), .floats, "fixed size")
        ]
        for (spec, state, reason) in cases {
            requireScenario(Scenario.run("\(reason), layer \(spec.cgLayer), resizable \(spec.resizable)") { s in
                let app = s.mac.launch(), tessel = s.startTessel(text: instant)
                s.settle()
                let id = app.open(spec, background: true)
                app.setProgressTree(progress(), in: id)
                s.settle()
                FoundationProof.row(id, in: tessel, state: state, reason: reason, scenario: s)
                if reason != "progress window" {
                    s.expect("ineligible windows skip scroll content reads",
                             !s.mac.scheduler.trace.contains { $0.contains("AccessibilityPort.copy AXChildren progress(1) ") })
                }
            })
        }
        requireScenario(Scenario.run("fullscreen, minimized and app hidden") { s in
            let app = s.mac.launch(), tessel = s.startTessel(text: instant)
            s.settle()
            let id = app.open(small, background: true)
            app.setProgressTree(progress(), in: id)
            s.settle()
            FoundationProof.row(id, in: tessel, state: .floats, reason: "progress window", scenario: s)
            for (state, reason, enter, leave): (WindowState, String, () -> Void, () -> Void) in [
                (.fullscreen, "native fullscreen", { app.enterFullscreen(id) }, { app.leaveFullscreen(id) }),
                (.minimized, "minimized", { app.minimize(id) }, { app.restore(id) }),
                (.hidden, "application hidden", { app.hide() }, { app.unhide() })
            ] {
                enter()
                s.settle()
                FoundationProof.row(id, in: tessel, state: state, reason: reason, scenario: s)
                leave()
                s.settle()
                FoundationProof.row(id, in: tessel, state: .floats, reason: "progress window", scenario: s)
            }
        })
        requireScenario(Scenario.run("native tabs") { s in
            let app = s.mac.launch(), tessel = s.startTessel(text: instant)
            s.settle()
            let id = app.open(small), other = app.open(small)
            app.setProgressTree(progress(), in: id)
            app.groupTabs([id, other], selected: id)
            s.settle()
            FoundationProof.row(id, in: tessel, state: .tiled, reason: "standard window; 2 native tabs", tabs: 2, scenario: s)
        })
        requireScenario(Scenario.run("attached sheet") { s in
            let app = s.mac.launch(), tessel = s.startTessel(text: instant)
            s.settle()
            let parent = app.open(small, background: true)
            app.setProgressTree(progress(), in: parent)
            s.settle()
            let first = tessel.windowPublications.count
            let sheet = app.open(WindowSpec(subrole: "AXDialog", parent: parent))
            app.setProgressTree(progress(), in: sheet)
            s.settle()
            let snapshots = tessel.windowPublications.dropFirst(first).filter { $0.pid == app.pid }
            s.expect("every snapshot with the attached sheet keeps its parent floating", !snapshots.isEmpty
                     && snapshots.allSatisfy { $0.windows?.first { $0.id == parent }.map(isProgress) == true })
            FoundationProof.row(sheet, in: tessel, state: .floats, reason: "AXDialog", scenario: s)
            s.expect("the sheet is visible and its scroll area is never scanned for progress",
                     tessel.windows.contains { $0.id == sheet && $0.visible && $0.rail == nil }
                     && !s.mac.scheduler.trace.contains { $0.contains("AccessibilityPort.copy AXChildren progress(1) window \(sheet) ") })
        })
        requireScenario(Scenario.run("Option+F manual override") { s in
            let app = s.mac.launch(), tessel = s.startTessel(text: instant)
            s.settle()
            let id = app.open(small, background: true)
            app.setProgressTree(progress("AXBusyIndicator"), in: id)
            s.settle()
            s.expect("Option+F starts with the progress float focused",
                     s.mac.focusedWindow == id && tessel.windows.contains { $0.id == id && isProgress($0) })
            tessel.pressKey("alt-f")
            s.settle()
            FoundationProof.row(id, in: tessel, state: .tiled, reason: "moved to a rail", scenario: s)
            let first = tessel.windowPublications.count
            app.setProgressTree(progress(), in: id, notifying: .layoutChanged)
            s.settle()
            FoundationProof.row(id, in: tessel, state: .tiled, reason: "moved to a rail", scenario: s)
            app.minimize(id)
            s.settle()
            FoundationProof.row(id, in: tessel, state: .minimized, reason: "minimized", scenario: s)
            app.restore(id)
            s.settle()
            let later = tessel.windowPublications.dropFirst(first).compactMap { $0.windows?.first { $0.id == id } }
            s.expect("fresh snapshots and restore preserve manual tiling", !later.isEmpty && later.allSatisfy {
                $0.state == .minimized || ($0.state == .tiled && $0.reason == "moved to a rail")
            })
            FoundationProof.row(id, in: tessel, state: .tiled, reason: "moved to a rail", scenario: s)
        })
    }
}
