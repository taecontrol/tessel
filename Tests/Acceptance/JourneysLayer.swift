import Carbon
import Foundation
import Testing

extension Acceptance.Journeys {
    @Test("floating layer journey")
    func layerKeysReachSignedWindows() throws {
        harness.stopApp()
        let tile = try fixture.open(key: "tile"), neighbor = try fixture.open(key: "neighbor")
        let panel = try fixture.open(kind: "normalPanel", key: "panel", ["background": true])
        try desktop.activate(key: "tile")
        try harness.startApp(fixtureReady: false)
        try step("#19 E29 real layer keys show, hide and move signed windows") {
            try requireFinalState("all layer journey fixtures are catalogued") { Set(try harness.rows().map(\.id)) == Set([tile, neighbor, panel]) }
            try requireFinalState("the panel starts hidden while its tile has native focus") {
                let observed = try desktop.observe()
                return desktop.focused(tile, in: observed) && !observed.visibleIDs.contains(panel)
            }
            try desktop.post(kVK_ANSI_Z)
            try requireFinalState("alt-z shows and focuses the signed floating panel") {
                let observed = try desktop.observe()
                return observed.visibleIDs.contains(panel) && observed.windows.contains { $0.id == panel && $0.visible && $0.focused }
                    && observed.frontmostFixturePID == fixture.pid
            }
            try desktop.post(kVK_ANSI_Z)
            try requireFinalState("alt-z hides the signed panel and returns native focus to its tile") {
                let observed = try desktop.observe()
                return !observed.visibleIDs.contains(panel) && desktop.focused(tile, in: observed)
            }
            try desktop.post(kVK_ANSI_F)
            try requireFinalState("alt-f removes the signed tile from its rail into the visible layer") {
                let observed = try desktop.observe(), row = try harness.row(tile)
                return row?.state == "floats" && row?.rail == nil && observed.visibleIDs.contains(tile)
                    && observed.windows.contains { $0.id == tile && $0.focused }
                    && observed.visibleIDs.contains(panel)
            }
            try desktop.post(kVK_ANSI_F)
            try requireFinalState("alt-f restores the signed tile to rail 1 and hides the panel") {
                let observed = try desktop.observe(), row = try harness.row(tile)
                return row?.state == "tiled" && row?.rail == 1 && row?.slot != nil
                    && desktop.focused(tile, in: observed) && !observed.visibleIDs.contains(panel)
            }
        }
        try step("#80 E9 native progress opens above rail 1 and returns its focus on close") {
            @MainActor func railFrame() throws -> [Double]? {
                try harness.observer.command("contract", ["operation": "cgFrames", "pid": fixture.pid])
                    .contract?.cgFrames?[String(tile)]
            }
            let originalFrame = try #require(try railFrame())
            let progressFixture = try harness.other()
            let progress = try progressFixture.open(kind: "progress", ["background": true])
            var last = "progress window absent from the CLI"
            do {
                try requireFinalState("the CLI and native observer show focused progress above the unchanged rail") {
                    let row = try harness.row(progress), layer = try harness.status().workspaces?.layer
                    let observed = try desktop.observe(focusedOnly: true)
                    let tileVisible = observed.visibleIDs.contains(tile), tileFrame = try railFrame()
                    last = "progress state \(row?.state ?? "absent"), reason \(row?.reason ?? "absent"), "
                        + "rail visible \(tileVisible), CG frame unchanged \(tileFrame == originalFrame)"
                    return row?.state == "floats" && row?.reason == "progress window" && row?.visible == true
                        && layer?.state == "single" && layer?.focused == true && desktop.focused(progress, in: observed)
                        && tileVisible && tileFrame == originalFrame
                }
            } catch { throw HarnessError("\(error). Last observation: \(last)") }
            let answer = try harness.invoke("windows", "--json")
            let objects = try JSONSerialization.jsonObject(with: answer.outputData) as? [[String: Any]]
            let row = try #require(objects?.first { ($0["id"] as? NSNumber)?.uint32Value == progress })
            try #require(row["rail"] is NSNull && row["slot"] is NSNull, "progress has explicit null rail and slot")
            try progressFixture.command("close")
            try requireFinalState("closing progress returns native focus to the same rail frame") {
                let observed = try desktop.observe(focusedOnly: true)
                let ended = try harness.row(progress) == nil
                let unchanged = try railFrame() == originalFrame
                return ended && unchanged && desktop.focused(tile, in: observed)
            }
        }
    }
}
