import AppKit

// Drive the controller without launching the app, installing event taps or touching a backlight.
@main
@MainActor
struct AppControllerTests {
    private static var failures = 0

    static func main() async {
        await manualActionsCancelPendingRestoration()
        await nativeWritesRespectCurveOwnership()
        await boostFollowsHDRTargets()
        await shortcutsPreserveProfilesAndKeyboardLevel()
        await sliderUsesCachedLevelsAndChecksWrites()
        if failures > 0 { exit(1) }
        print("Controller brightness, restoration and shortcut checks passed")
    }

    private static func manualActionsCancelPendingRestoration() async {
        for switchEffect in [false, true] {
            await withController { app, renderer, hardware in
                app.setBrightnessControl(1.4)
                await waitFor { app.mode == .boost }
                renderer.delayRestoration = true
                app.setBrightnessControl(0.8)
                await waitFor { renderer.isRestoringCurve }
                app.setBrightnessControl(1.2)
                if switchEffect { app.selectEffect(.ring) } else { app.select(.off) }
                renderer.complete(.restored)
                check(app.mode == .off && app.selectedEffect == (switchEffect ? .ring : .boost),
                      "A late restoration replaced the newer manual action")
                check(app.preferences.manualLighting.lighting.mode == .off && hardware.writes.isEmpty,
                      "A cancelled request changed saved state or the backlight")
            }
        }
    }

    private static func nativeWritesRespectCurveOwnership() async {
        await withController { app, renderer, hardware in
            // The slider still shows the last observed maximum. Hardware has since changed.
            hardware.levels[1] = 0.85
            renderer.warning = .restorationFailed
            app.setBrightnessControl(1.4)
            await waitFor { app.brightnessControlStatus != nil || app.isEnabled }
            check(hardware.writes.isEmpty && !app.isEnabled && app.brightnessControlStatus != nil,
                  "HDR entry bypassed an unconfirmed restore")
            app.setBrightnessControl(0.7)
            await waitFor { app.brightnessControlStatus != nil || !hardware.writes.isEmpty }
            check(hardware.writes.isEmpty, "A fresh native request bypassed an unconfirmed restore")

            app.preferences.syncHardwareBrightness = true
            for id in [UInt32(1), 2] {
                renderer.warningDisplay = id
                check(!app.handleBrightnessKey(increase: false, fine: false) && hardware.writes.isEmpty,
                      "Backlight sync wrote to a blocked reference or follower")
            }
        }

        await withController { app, renderer, hardware in
            renderer.delayRestoration = true
            app.setBrightnessControl(0.8)
            await waitFor { renderer.isRestoringCurve }
            renderer.warning = .conflict
            renderer.complete(.conflict)
            check(hardware.writes.isEmpty, "The request in conflict was applied")
            app.setBrightnessControl(0.6)
            await waitFor { !hardware.writes.isEmpty }
            check(hardware.levels[1] == 0.6 && hardware.writes == [1], "A fresh request after conflict failed")
        }
    }

    private static func boostFollowsHDRTargets() async {
        await withController { app, _, hardware in
            app.setEnabled(true)
            app.setBrightnessControl(0.65)
            await waitFor { !hardware.writes.isEmpty }
            check(app.mode == .off && app.preferences.manualLighting.lighting.mode == .off &&
                  app.displayRefreshInterval == nil,
                  "An SDR monitor kept the last HDR request alive")
            app.preferences.scope = .external
            app.setEnabled(true)
            check(app.displayRefreshInterval == nil, "An SDR-only group started background polling")
        }

        await withController(secondaryHDR: true) { app, _, hardware in
            app.setEnabled(true)
            app.setBrightnessControl(0.65)
            await waitFor { !hardware.writes.isEmpty }
            app.selectDisplay(2)
            check(app.mode == .boost && app.brightnessControl?.value == 1.65 && app.displayRefreshInterval == 0.25,
                  "Returning one display to native brightness stopped another HDR target")
        }

        await withController { app, _, hardware in
            app.setBrightnessControl(1.25)
            await waitFor { app.mode == .boost }
            hardware.disconnected = [1]
            app.updateDisplayInventory()
            app.setBrightnessControl(0.5)
            await waitFor { hardware.writes == [2] }
            check(app.isWaitingForBoostDisplay && app.displayRefreshInterval == nil,
                  "A disconnected persistent target was dropped or polled")
            hardware.disconnected = []
            app.updateDisplayInventory()
            app.selectDisplay(1)
            check(app.brightnessControl?.value == 1.25 && app.displayRefreshInterval == 0.25,
                  "Reconnect did not restore the targeted Boost")
        }
    }

    private static func shortcutsPreserveProfilesAndKeyboardLevel() async {
        for hdr in [false, true] {
            await withController(secondaryHDR: hdr) { app, _, _ in
                app.setDisplayProfile(DisplayProfile(boost: 0.75), for: 2)
                app.setBrightnessControl(1.4)
                await waitFor { app.mode == .boost }
                app.selectDisplay(2)
                let saved = app.preferences.manualLighting
                app.perform(.decrease)
                check(app.displayProfile(for: 2).boost == 0.75 && app.preferences.manualLighting == saved,
                      "Decrease changed a monitor with no requested Boost")
                app.perform(.increase)
                check(app.displayProfile(for: 2).boost == (hdr ? 1.0 / 16 : 0.75),
                      "Only a supported target can join an existing Boost")
            }
        }

        await withController { app, _, _ in
            app.preferences.nativeBrightnessKeys = true
            precondition(app.handleBrightnessKey(increase: true, fine: false))
            let saved = app.preferences.manualLighting
            precondition(saved.lighting.keyboardBoost == 1.0 / 16)
            app.select(.boost)
            check(app.preferences.manualLighting == saved && app.brightnessControl?.value == 1 + 1.0 / 16,
                  "An On command reset the keyboard level")
            app.setEnabled(false)
            app.select(.boost)
            check(app.brightnessControl?.value == 1 + app.preferences.boost,
                  "A fresh activation should use the saved strength")
        }
    }

    private static func sliderUsesCachedLevelsAndChecksWrites() async {
        await withController { app, _, hardware in
            let reads = hardware.reads
            for _ in 0..<10 { _ = app.brightnessControl }
            check(hardware.reads == reads, "Reading the slider model queried hardware again")
            app.setBrightnessControl(0.75)
            await waitFor { !hardware.writes.isEmpty }
            check(hardware.reads == reads + 2 && app.brightnessControl?.value == 0.75,
                  "Expected one preflight read and one verified readback")
            hardware.levels[1] = nil
            app.setBrightnessControl(0.5)
            await waitFor { app.brightnessControlStatus != nil || hardware.writes.count > 1 }
            check(hardware.writes == [1], "A stale cached value allowed an unreadable backlight write")
        }
    }

    private static func check(_ condition: Bool, _ message: String) {
        if !condition {
            print("FAIL: \(message)")
            failures += 1
        }
    }

    private static func waitFor(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition() && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        precondition(condition(), "Controller did not finish processing a slider request")
    }

    private static func withController(
        secondaryHDR: Bool = false,
        _ test: (AppController, TestRenderer, TestBrightness) async -> Void
    ) async {
        let name = "dev.illyes.lumaluma.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        preferences.showBrightnessIndicator = false
        let hardware = TestBrightness()
        let renderer = TestRenderer()
        let displays = [
            ConnectedDisplay(id: 1, screen: TestScreen(hdr: true), identity: UUID(), builtIn: true),
            ConnectedDisplay(id: 2, screen: TestScreen(hdr: secondaryHDR), identity: UUID(), builtIn: false)
        ]
        let app = AppController(preferences: preferences, renderer: renderer, hardware: hardware,
                                connectedDisplays: { displays.filter { !hardware.disconnected.contains($0.id) } })
        app.updateDisplayInventory()
        app.refreshNativeLevels()
        await test(app, renderer, hardware)
        app.setEnabled(false)
    }
}

private final class TestScreen: NSScreen {
    private let hdr: Bool
    init(hdr: Bool) {
        self.hdr = hdr
        super.init()
    }
    override var localizedName: String { "Test display" }
    override var maximumPotentialExtendedDynamicRangeColorComponentValue: CGFloat { hdr ? 2 : 1 }
    override var maximumExtendedDynamicRangeColorComponentValue: CGFloat { hdr ? 1.5 : 1 }
}

@MainActor
private final class TestBrightness: BrightnessHardware {
    var levels: [UInt32: Double] = [1: 1, 2: 1]
    var disconnected: Set<UInt32> = []
    var writes: [UInt32] = []
    var reads = 0
    var canWriteBrightness = true
    func brightness(of display: UInt32) -> Double? {
        reads += 1
        return levels[display]
    }
    func setBrightness(_ brightness: Double, reference: UInt32, followers: [UInt32]) -> BacklightSyncResult {
        BacklightSyncResult.apply(reference: reference, followers: followers) { display in
            writes.append(display)
            levels[display] = brightness
            return true
        }
    }
}

@MainActor
private final class TestRenderer: DisplayRendering {
    var onBoostStateChanged: (() -> Void)?
    var warning: DisplayBoostStatus?
    var warningDisplay: UInt32 = 1
    var delayRestoration = false
    private var completion: ((GammaEndResult) -> Void)?
    var isRestoringCurve: Bool { completion != nil }
    func isRestoringCurve(on displayID: UInt32) -> Bool { displayID == 1 && isRestoringCurve }
    func curveWarning(on displayID: UInt32) -> DisplayBoostStatus? { displayID == warningDisplay ? warning : nil }
    func restoreBrightness(on displayID: UInt32, completion: @escaping (GammaEndResult) -> Void) {
        if displayID == 1 && delayRestoration {
            self.completion = completion
        } else {
            completion(curveWarning(on: displayID) == .restorationFailed ? .failed : .notNeeded)
        }
    }
    func complete(_ outcome: GammaEndResult) {
        let pending = completion
        completion = nil
        delayRestoration = false
        pending?(outcome)
    }
    func forgetDisplay(_ id: UInt32) {}
    func reassociateDisplay(from oldID: UInt32, to newID: UInt32) {}
    func clear(waitForGammaRestoration: Bool) {}
    func keyBoostState(
        displayID: UInt32, screen: NSScreen, region: BoostRegion, requested: Bool
    ) -> BrightnessKeyRouting.BoostState {
        screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1 ? .ready : .unavailable
    }
    func apply(_ targets: [DisplayRenderTarget]) -> DisplayRenderReport {
        preconditionFailure("An unlaunched controller must not render")
    }
}
