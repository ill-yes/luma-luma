import AppKit
import Combine
import IOKit.ps
import ServiceManagement
import SwiftUI
import os

@MainActor
final class AppController: NSObject, NSApplicationDelegate, ObservableObject {
    let preferences: Preferences
    @Published private var lighting = LightingState()
    @Published private(set) var report: DisplayRenderReport?
    @Published private var loginStatus: SMAppService.Status = .notRegistered
    @Published private(set) var loginError: String?
    @Published private(set) var shortcutError: String?
    @Published private(set) var brightnessKeyStatus: BrightnessKeyStatus = .off
    @Published private(set) var paused = false
    @Published var settingsTab: SettingsTab = .general
    @Published private(set) var selectedDisplayID: CGDirectDisplayID?
    @Published private(set) var profileDisplays: [DisplayControlChoice] = []
    @Published private(set) var ambientStatus = "Automatic boost is off"
    @Published private var nativeLevels: [CGDirectDisplayID: Double] = [:]
    @Published private var displayBoost = DisplayBoostSession()
    @Published private var brightnessError: String?
    var mode: LightingMode { lighting.mode }
    var selectedEffect: LightingEffect { lighting.selectedEffect }
    var isEnabled: Bool { lighting.isEnabled }
    var isRestoringCurve: Bool { renderer.isRestoringCurve }
    var loginNeedsApproval: Bool { loginStatus == .requiresApproval }
    var loginEnabled: Bool { loginStatus == .enabled || loginNeedsApproval }
    var hasActiveEffect: Bool {
        !paused && mode != .off && report?.displays.values.contains(where: \.hasActiveEffect) == true
    }
    var isWaitingForBoostDisplay: Bool {
        guard mode == .boost, let target = displayBoost.singleDisplay else { return false }
        return !selectedDisplays.contains { $0.boostKey == target }
    }

    private let log = Logger(subsystem: "dev.illyes.lumaluma", category: "display")
    private let renderer: any DisplayRendering
    private let connectedDisplays: () -> [ConnectedDisplay]
    private var brightnessIndicator: BrightnessIndicator?
    private let hardware: any BrightnessHardware
    private lazy var shortcuts = ShortcutController(
        onAction: { [weak self] action in self?.perform(action) },
        onBrightnessKey: { [weak self] increase, fine in
            self?.handleBrightnessKey(increase: increase, fine: fine) ?? false
        }
    )
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var controlsWindow: NSWindow?
    private var preferencesWindow: NSWindow?
    private var preferenceChanges: AnyCancellable?
    private var configuredShortcuts: [ShortcutAction: KeyBinding]?
    private var brightnessKeysRequired: Bool?
    private var tick: Timer?
    private var ambientTimer: Timer?
    private var powerTimer: Timer?
    private var powerSource: CFRunLoopSource?
    private var renderingQueued = false
    @Published private var automationResult: Bool?
    private var previousRule: PowerRule?
    private var previousThreshold: Int?
    private var previousDefaultBoost: Double?
    private var previousAutomation: LightingAutomation?
    private var powerOwnsBoost = false
    private var ambientPolicy = AmbientBoostPolicy()
    private var ambientDisplayID: CGDirectDisplayID?
    private var ambientFailure: String?
    private var displays: [ConnectedDisplay] = []
    private var knownIdentities: [CGDirectDisplayID: UUID] = [:]
    private var connectionProfiles: [CGDirectDisplayID: DisplayProfile] = [:]
    @Published private var brightnessTransition = BrightnessTransition()
    private var brightnessChangeQueued = false
    private var systemSleeping = false
    private var screensSleeping = false
    private var locked = false
    private var sessionInactive = false
    private var ready = false
    private var pendingURLs: [URL] = []

    override convenience init() {
        self.init(preferences: Preferences(), renderer: DisplayRenderer(), hardware: AppleBrightness(),
                  connectedDisplays: ConnectedDisplay.current)
    }

    init(preferences: Preferences, renderer: any DisplayRendering, hardware: any BrightnessHardware,
         connectedDisplays: @escaping () -> [ConnectedDisplay]) {
        self.preferences = preferences
        self.renderer = renderer
        self.hardware = hardware
        self.connectedDisplays = connectedDisplays
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        renderer.onBoostStateChanged = { [weak self] in self?.queueRefresh() }
        installStatusItem()
        installApplicationMenu()
        installNotifications()
        powerSource = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let controller = Unmanaged<AppController>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { controller.refreshAutomation() }
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue()
        if let powerSource {
            CFRunLoopAddSource(CFRunLoopGetMain(), powerSource, .commonModes)
        }
        updateLoginStatus()
        ready = true
        updateDisplayInventory()
        updatePreferences()
        if !pendingURLs.isEmpty {
            let urls = pendingURLs
            pendingURLs.removeAll()
            application(NSApplication.shared, open: urls)
        } else if !UserDefaults.standard.bool(forKey: "hasOpenedLumaLuma") {
            showControls()
        }
        UserDefaults.standard.set(true, forKey: "hasOpenedLumaLuma")
        preferenceChanges = preferences.objectWillChange.sink { [weak self] in
            Task { @MainActor in self?.updatePreferences() }
        }
        updateRefreshTimer()
    }

    func applicationWillTerminate(_ notification: Notification) {
        ready = false
        tick?.invalidate()
        ambientTimer?.invalidate()
        powerTimer?.invalidate()
        brightnessTransition.cancel()
        if let powerSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSource, .commonModes)
        }
        preferenceChanges?.cancel()
        shortcuts.stop()
        brightnessIndicator?.hide()
        renderer.onBoostStateChanged = nil
        renderer.clear(waitForGammaRestoration: true)
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard ready else { return }
        updateLoginStatus()
        updateBrightnessKeyStatus()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showControls()
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard ready else {
            pendingURLs.append(contentsOf: urls)
            return
        }
        for url in urls {
            guard url.scheme == "lumaluma", url.path.isEmpty, url.query == nil,
                  url.user == nil, url.password == nil, url.port == nil, url.fragment == nil else { continue }
            switch url.host {
            case "on": select(.boost)
            case "off": select(.off)
            case "toggle": toggle()
            default: continue
            }
        }
    }

    func select(_ next: LightingMode) {
        guard let effect = next.effect else {
            setEnabled(false)
            return
        }
        takeManualControl()
        changeLighting { $0.activate(effect) }
        saveManualLighting()
    }

    func selectEffect(_ effect: LightingEffect) {
        guard selectedEffect != effect else { return }
        brightnessTransition.cancel()
        takeManualControl()
        changeLighting { $0.selectEffect(effect) }
        saveManualLighting()
    }

    func setEnabled(_ enabled: Bool) {
        // A slider can already have switched the effect off while the helper is
        // still restoring. An explicit Off must supersede any queued reactivation.
        if !enabled { brightnessTransition.cancel() }
        takeManualControl(suppressAuto: !enabled)
        changeLighting { $0.setEnabled(enabled) }
        saveManualLighting()
    }

    private func changeLighting(_ change: (inout LightingState) -> Bool) {
        var next = lighting
        guard change(&next) else { return }
        setLighting(next)
    }

    private func setLighting(_ next: LightingState, cancelBrightnessTransition: Bool = true) {
        guard next != lighting else { return }
        if next.mode != mode {
            if cancelBrightnessTransition { brightnessTransition.cancel() }
            brightnessError = nil
            displayBoost = DisplayBoostSession()
            resetRendering()
        }
        lighting = next
        log.info("Selected effect \(self.selectedEffect.rawValue, privacy: .public); enabled \(self.isEnabled)")
        queueRefresh()
        updateRefreshTimer()
        updateStatusItem()
    }

    private func saveManualLighting() {
        guard ambientDisplayID == nil, !powerOwnsBoost else { return }
        preferences.manualLighting = StoredManualLighting(lighting: lighting, displayBoost: displayBoost)
    }

    private func takeManualControl(suppressAuto: Bool = false) {
        let wasAutomatic = ambientDisplayID != nil
        if wasAutomatic || powerOwnsBoost { objectWillChange.send() }
        ambientDisplayID = nil
        powerOwnsBoost = false
        if suppressAuto, preferences.ambientBoostEnabled {
            ambientPolicy.suppressUntilDark()
        } else if wasAutomatic {
            ambientPolicy.pause()
        }
        if wasAutomatic, !suppressAuto { setAmbientStatus("Manual effect is active") }
    }

    private var selectedDisplays: [ConnectedDisplay] {
        displays.filter { preferences.scope.includes(builtIn: $0.builtIn) &&
            displayProfile(for: $0.id).participates != false }
    }

    private var controlledDisplay: ConnectedDisplay? {
        selectedDisplays.first { $0.id == selectedDisplayID }
    }

    var selectedDisplayKey: DisplayBoostKey? { controlledDisplay?.boostKey }
    var controlDisplays: [DisplayControlChoice] { selectedDisplays.map(\.choice) }

    func selectDisplay(_ id: CGDirectDisplayID?) {
        guard id != selectedDisplayID, controlDisplays.contains(where: { $0.id == id }) else { return }
        brightnessTransition.cancel()
        brightnessError = nil
        selectedDisplayID = id
        queueRefresh()
    }

    private func reconcileControlTarget() {
        let selected = selectedDisplays
        if let target = ambientDisplayID, !selected.contains(where: { $0.id == target }) {
            stopAmbientBoost()
            ambientPolicy.pause()
        }
        if !selected.contains(where: { $0.id == selectedDisplayID }) {
            brightnessTransition.cancel()
            brightnessError = nil
            let next = selected.first(where: \.builtIn)?.id ?? selected.first?.id
            if next != selectedDisplayID { selectedDisplayID = next }
        }
        if let pending = brightnessTransition.request, !selected.contains(where: { $0.id == pending.displayID }) {
            brightnessTransition.cancel()
        }
    }

    func updateDisplayInventory() {
        let connected = connectedDisplays()
        for display in connected {
            if let identity = display.identity {
                if let previous = knownIdentities[display.id], previous != identity {
                    if ambientDisplayID == display.id {
                        stopAmbientBoost()
                        ambientPolicy.pause()
                    }
                    renderer.forgetDisplay(display.id)
                    connectionProfiles[display.id] = nil
                }
                if let oldID = knownIdentities.first(where: { $0.value == identity && $0.key != display.id })?.key {
                    renderer.reassociateDisplay(from: oldID, to: display.id)
                    knownIdentities[oldID] = nil
                }
                knownIdentities[display.id] = identity
            }
        }
        if displayBoost.removeDisconnectedConnections(keeping: Set(connected.map(\.boostKey))),
           ambientDisplayID == nil {
            changeLighting { $0.setEnabled(false) }
        }
        connectionProfiles = connectionProfiles.filter { id, _ in
            connected.contains { $0.id == id && $0.identity == nil }
        }
        displays = connected
        profileDisplays = connected.map(\.choice)
        reconcileControlTarget()
        if controlsAreVisible && !paused { refreshNativeLevels() }
    }

    func displayProfile(for id: CGDirectDisplayID) -> DisplayProfile {
        if let identity = displays.first(where: { $0.id == id })?.identity {
            return preferences.displayProfiles[identity] ?? DisplayProfile()
        }
        return connectionProfiles[id] ?? DisplayProfile()
    }

    func isDisplayProfilePersistent(_ id: CGDirectDisplayID) -> Bool {
        displays.first(where: { $0.id == id })?.identity != nil
    }

    func setDisplayProfile(_ profile: DisplayProfile, for id: CGDirectDisplayID) {
        guard let display = displays.first(where: { $0.id == id }) else { return }
        let profile = profile.validated
        let previous = displayProfile(for: id)
        guard previous != profile else { return }
        if previous.boost != profile.boost {
            displayBoost.levels[display.boostKey] = nil
            let saved = preferences.manualLighting
            var savedBoost = saved.displayBoost
            if savedBoost.levels.removeValue(forKey: display.boostKey) != nil {
                preferences.manualLighting = StoredManualLighting(lighting: saved.lighting, displayBoost: savedBoost)
            }
        }
        if let identity = display.identity {
            preferences.setDisplayProfile(profile, for: identity)
        } else {
            connectionProfiles[id] = profile
            objectWillChange.send()
        }
        reconcileControlTarget()
        queueRefresh()
        updateRefreshTimer()
    }

    private func setProfileValue<Value>(
        _ key: WritableKeyPath<DisplayProfile, Value?>, to value: Value, for id: CGDirectDisplayID
    ) {
        var profile = displayProfile(for: id)
        profile[keyPath: key] = value
        setDisplayProfile(profile, for: id)
    }

    var controlBoostRegion: BoostRegion {
        selectedDisplayID.flatMap { displayProfile(for: $0).region } ?? preferences.region
    }

    func setControlBoostRegion(_ value: BoostRegion) {
        if let id = selectedDisplayID { setProfileValue(\.region, to: value, for: id) }
    }

    var controlDimming: Double {
        selectedDisplayID.flatMap { displayProfile(for: $0).dim } ?? preferences.dim
    }

    func setControlDimming(_ value: Double) {
        if let id = selectedDisplayID { setProfileValue(\.dim, to: value, for: id) }
    }

    var controlRingStrength: Double {
        selectedDisplayID.flatMap { displayProfile(for: $0).ringStrength } ?? preferences.ringStrength
    }

    func setControlRingStrength(_ value: Double) {
        if let id = selectedDisplayID { setProfileValue(\.ringStrength, to: value, for: id) }
    }

    private func savedBoost(for id: CGDirectDisplayID) -> Double {
        displayProfile(for: id).boost ?? preferences.boost
    }

    private func requestedBoost(for display: ConnectedDisplay) -> Double {
        guard mode == .boost else { return 0 }
        return displayBoost.strength(
            for: display.boostKey,
            saved: displayProfile(for: display.id).boost ?? lighting.keyboardBoost ?? preferences.boost
        )
    }

    private var requestedHDRDisplays: [ConnectedDisplay] {
        guard mode == .boost else { return [] }
        return selectedDisplays.filter { $0.supportsHDR && requestedBoost(for: $0) > 0 }
    }

    var brightnessControl: BrightnessControl? {
        guard let display = controlledDisplay else { return nil }
        let requested = requestedBoost(for: display)
        let terminalFailure = report?.displays[display.id]?.boostStatus.isTerminalFailure == true
        let pending = brightnessTransition.request.flatMap {
            $0.matches(displayID: display.id, identity: display.identity) ? $0.destination : nil
        }
        if let level = nativeLevels[display.id], hardware.canWriteBrightness {
            let controlMode: BrightnessControl.Mode = display.supportsHDR ? .combined : .native
            let atMaximum = BrightnessControl.isNativeMaximum(level)
            let nativeValue = atMaximum ? 1 : level
            let hasBoost = requested > 0 && !terminalFailure
            let value: Double
            switch pending {
            case .native: value = nativeValue
            case .boost(let strength): value = 1 + strength
            case nil: value = controlMode == .combined && hasBoost ? 1 + requested : nativeValue
            }
            let showsHDRRange = controlMode == .combined &&
                (atMaximum || hasBoost || value > 1 || renderer.isRestoringCurve(on: display.id))
            return BrightnessControl(mode: controlMode, value: value, canAdjust: !paused,
                                     nativeLevel: level, showsHDRRange: showsHDRRange)
        }
        if display.supportsHDR {
            let value = mode == .boost ? requested : savedBoost(for: display.id)
            return BrightnessControl(mode: .boost, value: value, canAdjust: !paused,
                                     nativeLevel: nil, showsHDRRange: false)
        }
        return nil
    }

    var brightnessControlStatus: String? {
        if let brightnessError { return brightnessError }
        if brightnessTransition.restoration != nil { return "Restoring display before changing brightness…" }
        guard let id = selectedDisplayID, let status = report?.displays[id]?.boostStatus,
              status.isTerminalFailure || status == .waitingForWindow else { return nil }
        return status.title
    }

    func setBrightnessControl(_ value: Double) {
        guard !paused, let display = controlledDisplay, let control = brightnessControl,
              let destination = BrightnessDestination(value: value, mode: control.mode) else { return }
        if control.mode == .combined, case .boost = destination, !control.showsHDRRange { return }
        brightnessError = nil
        if control.mode == .boost {
            guard case .boost(let strength) = destination else { return }
            setControlBoost(strength, on: display)
            return
        }
        brightnessTransition.submit(destination, for: display.id, identity: display.identity)
        if control.mode == .combined, !control.showsHDRRange, destination == .native(1) {
            // The current drag can use a synchronous readback before its next event.
            processBrightnessChange()
        } else {
            queueBrightnessChange()
        }
    }

    private func queueBrightnessChange() {
        guard !brightnessChangeQueued, brightnessTransition.restoration == nil else { return }
        brightnessChangeQueued = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            brightnessChangeQueued = false
            processBrightnessChange()
        }
    }

    private func processBrightnessChange(restored: Bool = false) {
        guard let request = brightnessTransition.request, brightnessTransition.restoration == nil else { return }
        guard !paused, let selected = controlledDisplay,
              request.matches(displayID: selected.id, identity: selected.identity),
              let display = connectedDisplays().first(where: {
                  request.matches(displayID: $0.id, identity: $0.identity)
              }) else {
            brightnessTransition.cancel()
            return
        }
        let id = display.id
        switch request.destination {
        case .boost(let strength):
            guard renderer.keyBoostState(displayID: id, screen: display.screen,
                                        region: controlBoostRegion, requested: false) != .unavailable else {
                finishBrightnessChange(error: "HDR is unavailable for this display and area")
                return
            }
            if !restored, renderer.isRestoringCurve(on: id) {
                awaitDisplayRestoration(on: id)
                return
            }
            guard let current = hardware.brightness(of: id) else {
                finishBrightnessChange(error: "Could not confirm 100% macOS brightness")
                return
            }
            if !BrightnessControl.isNativeMaximum(current), let error = writeNativeBrightness(1, on: id) {
                finishBrightnessChange(error: error)
                return
            }
            if mode != .boost {
                changeLighting { $0.activate(.boost) }
                displayBoost.singleDisplay = display.boostKey
            } else if report?.displays[id]?.boostStatus.isTerminalFailure == true {
                renderer.restoreBrightness(on: id) { _ in }
            }
            setControlBoost(strength, on: display)
            finishBrightnessChange()
        case .native(let level):
            // Read once, after any asynchronous restoration and immediately before the write.
            let current = restored ? hardware.brightness(of: id) : nil
            let lowering = level < (current ?? 0)
            if requestedBoost(for: display) > 0 || (display.builtIn && lowering) {
                takeManualControl(suppressAuto: true)
            }
            if mode == .boost {
                displayBoost.levels[display.boostKey] = 0
                // The native write still needs to wait for the curve to be restored.
                disableBoostWhenIdle(cancelBrightnessTransition: false)
                saveManualLighting()
            }
            if !restored {
                awaitDisplayRestoration(on: id)
                return
            }
            let error = current == nil ? "Could not read macOS brightness" : writeNativeBrightness(level, on: id)
            disableBoostWhenIdle()
            finishBrightnessChange(error: error)
        }
    }

    private func awaitDisplayRestoration(on id: CGDirectDisplayID) {
        let token = brightnessTransition.awaitRestoration()
        queueRefresh()
        renderer.restoreBrightness(on: id) { [weak self] outcome in
            guard let self, brightnessTransition.finishRestoration(token) != nil else { return }
            switch outcome {
            case .notNeeded, .restored:
                processBrightnessChange(restored: true)
            case .conflict:
                disableBoostWhenIdle()
                finishBrightnessChange(error: "Display curve changed by another app")
            case .failed:
                disableBoostWhenIdle()
                finishBrightnessChange(error: "Could not confirm display curve restoration")
            }
        }
    }

    private func disableBoostWhenIdle(cancelBrightnessTransition: Bool = true) {
        guard mode == .boost, !isWaitingForBoostDisplay, requestedHDRDisplays.isEmpty else { return }
        var next = lighting
        _ = next.setEnabled(false)
        setLighting(next, cancelBrightnessTransition: cancelBrightnessTransition)
        saveManualLighting()
    }

    private func setControlBoost(_ strength: Double, on display: ConnectedDisplay) {
        if mode == .boost {
            takeManualControl(suppressAuto: strength == 0)
            if strength > 0 {
                displayBoost.include(display.boostKey, among: selectedDisplays.map(\.boostKey))
            }
        }
        setProfileValue(\.boost, to: strength, for: display.id)
        displayBoost.levels[display.boostKey] = nil
        if mode == .boost { saveManualLighting() }
        queueRefresh()
        updateRefreshTimer()
    }

    private func writeNativeBrightness(_ level: Double, on id: CGDirectDisplayID) -> String? {
        guard renderer.allowsNativeWrite(on: id) else { return DisplayBoostStatus.restorationFailed.title }
        let error = level == 1 ? "Could not confirm 100% macOS brightness" : "Could not set macOS brightness"
        guard hardware.canWriteBrightness,
              hardware.setBrightness(level, reference: id, followers: []).referenceSucceeded,
              let actual = hardware.brightness(of: id) else { return error }
        nativeLevels[id] = actual
        return level < 1 || BrightnessControl.isNativeMaximum(actual) ? nil : error
    }

    private func finishBrightnessChange(error: String? = nil) {
        brightnessTransition.cancel()
        brightnessError = error
        queueRefresh()
        updateRefreshTimer()
    }

    var diagnosticEffectSource: String {
        guard isEnabled else { return "No active request" }
        if ambientDisplayID != nil { return "Auto-Boost (ambient light)" }
        return powerOwnsBoost ? "Power rule" : "Manual"
    }

    var diagnosticEffectStatus: String? {
        if paused { return "Paused while the display is inactive" }
        if isRestoringCurve { return "Restoring display…" }
        if isWaitingForBoostDisplay { return "Waiting for the Boost display" }
        if mode == .off {
            if preferences.ambientBoostEnabled { return ambientStatus }
            if preferences.powerRule != .manual, automationResult == false { return "Waiting for the power rule" }
        }
        return nil
    }

    var diagnosticRows: [DisplayDiagnosticRow] {
        let participating = Set(selectedDisplays.map(\.id))
        return displays.map { display in
            let result = paused ? nil : report?.displays[display.id]
            let requested = participating.contains(display.id) ? requestedBoost(for: display) : 0
            let curveWarning = renderer.curveWarning(on: display.id)?.title
            let status: String
            if paused {
                status = "Display inactive"
            } else if renderer.isRestoringCurve(on: display.id) {
                status = "Restoring display…"
            } else if let result, result.boostStatus != .off {
                status = result.boostStatus.title
            } else if !participating.contains(display.id) {
                status = "Excluded from effects"
            } else if result?.hasActiveEffect == true {
                status = mode.title
            } else if result == nil, requested > 0 {
                status = "Preparing HDR…"
            } else {
                status = "Standard display brightness"
            }
            return DisplayDiagnosticRow(
                id: display.id, name: display.screen.localizedName, nativeBrightness: nativeLevels[display.id],
                requestedBoost: requested,
                appliedGain: result?.appliedGain,
                currentHeadroom: result?.currentHeadroom ?? Double(display.screen.maximumExtendedDynamicRangeColorComponentValue),
                potentialHeadroom: result?.potentialHeadroom ?? Double(display.screen.maximumPotentialExtendedDynamicRangeColorComponentValue),
                path: result?.boostPath == .gamma ? "RGB transfer curve" :
                    (result?.boostPath == .overlay ? "Metal overlay" : nil),
                status: status, curveWarning: curveWarning == status ? nil : curveWarning
            )
        }
    }

    func copyDiagnostics() {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        var lines = [
            "Luma Luma \(AppVersion.label)",
            "macOS \(system.majorVersion).\(system.minorVersion).\(system.patchVersion)",
            "Effect source: \(diagnosticEffectSource)"
        ]
        if let status = diagnosticEffectStatus { lines.append("Status: \(status)") }
        if preferences.ambientBoostEnabled, diagnosticEffectStatus != ambientStatus { lines.append(ambientStatus) }
        for (index, row) in diagnosticRows.enumerated() {
            let builtIn = displays.first(where: { $0.id == row.id })?.builtIn == true
            lines.append("")
            lines.append("Display \(index + 1) (\(builtIn ? "built-in" : "external"))")
            lines.append(row.status)
            if let warning = row.curveWarning { lines.append("Curve warning: \(warning)") }
            let appliedGain = row.appliedGain.map { String(format: "%.3f", $0) } ?? "Unavailable"
            lines.append("Applied factor: \(paused ? "Inactive" : appliedGain)")
            let fields: [(String, Double?)] = [
                ("macOS brightness", row.nativeBrightness), ("Requested boost", row.requestedBoost),
                ("Current HDR headroom", row.currentHeadroom),
                ("Potential HDR headroom", row.potentialHeadroom)
            ]
            for (label, value) in fields {
                lines.append("\(label): \(value.map { String(format: "%.3f", $0) } ?? "Unavailable")")
            }
            if let path = row.path { lines.append("Render path: \(path)") }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }

    func toggle() {
        setEnabled(!isEnabled)
    }

    private func resetRendering() {
        renderer.clear(waitForGammaRestoration: false)
        report = nil
    }

    func setLoginEnabled(_ enabled: Bool) {
        var registrationError: String?
        do {
            if enabled {
                if SMAppService.mainApp.status != .requiresApproval {
                    try SMAppService.mainApp.register()
                }
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            registrationError = error.localizedDescription
        }
        updateLoginStatus()
        loginError = registrationError
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func setShortcutBinding(_ binding: KeyBinding?, for action: ShortcutAction) {
        let error = shortcuts.setBinding(binding, for: action, bindings: preferences.shortcuts)
        shortcutError = error
        if error == nil, preferences.shortcuts[action] != binding {
            preferences.shortcuts[action] = binding
        }
    }

    func requestBrightnessKeyPermission() {
        shortcuts.requestBrightnessKeyPermission()
        updateBrightnessKeyStatus()
    }

    @objc func showPreferences() {
        popover?.performClose(nil)
        if preferencesWindow == nil {
            preferencesWindow = makeWindow(title: "Luma Luma Settings", style: [.titled, .closable, .miniaturizable]) {
                PreferencesHost(controller: self)
            }
        }
        updateLoginStatus()
        updateBrightnessKeyStatus()
        NSApplication.shared.activate(ignoringOtherApps: true)
        preferencesWindow?.makeKeyAndOrderFront(nil)
        controlsDidOpen()
    }

    func showDiagnostics() {
        settingsTab = .diagnostics
        showPreferences()
    }

    @objc func showControls() {
        popover?.performClose(nil)
        if controlsWindow == nil {
            controlsWindow = makeWindow(title: "Luma Luma", style: [.titled, .closable]) {
                StatusView(controller: self, preferences: preferences)
            }
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        controlsWindow?.makeKeyAndOrderFront(nil)
        controlsDidOpen()
    }

    private func makeWindow<Content: View>(
        title: String,
        style: NSWindow.StyleMask,
        content: () -> Content
    ) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: content()))
        window.title = title
        window.styleMask = style
        window.level = .statusBar
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let controls = NSMenuItem(title: "Show Controls", action: #selector(showControls), keyEquivalent: "")
        controls.target = self
        menu.addItem(controls)
        let item = NSMenuItem(title: "Settings…", action: #selector(showPreferences), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    @objc func quit() {
        NSApplication.shared.terminate(nil)
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        item.button?.target = self
        item.button?.action = #selector(statusPressed)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        updateStatusItem()
    }

    private func updateStatusItem() {
        let button = statusItem?.button
        button?.image = MenuBarIcon.image(active: hasActiveEffect)
        button?.toolTip = "Luma Luma · \(mode.title)"
        button?.setAccessibilityLabel("Luma Luma")
        button?.setAccessibilityValue(paused ? "Paused" : mode.title)
    }

    @objc private func statusPressed() {
        if NSApplication.shared.currentEvent?.type == .rightMouseUp {
            popover?.performClose(nil)
            toggle()
        } else {
            showMenu()
        }
    }

    private func showMenu() {
        guard let button = statusItem?.button else { return }
        if popover?.isShown == true {
            popover?.performClose(nil)
            return
        }
        if popover == nil {
            let popup = NSPopover()
            popup.behavior = .transient
            popup.contentViewController = NSHostingController(rootView: StatusView(
                controller: self, preferences: preferences
            ))
            popover = popup
        }
        popover?.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover?.contentViewController?.view.window?.level = .statusBar
        controlsDidOpen()
    }

    private func controlsDidOpen() {
        if !paused { refreshNativeLevels() }
        queueRefresh()
        updateRefreshTimer()
    }

    private func installApplicationMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let menu = NSMenu(title: "Luma Luma")
        let controls = NSMenuItem(title: "Show Controls", action: #selector(showControls), keyEquivalent: "0")
        let settings = NSMenuItem(title: "Settings…", action: #selector(showPreferences), keyEquivalent: ",")
        let quit = NSMenuItem(title: "Quit Luma Luma", action: #selector(quit), keyEquivalent: "q")
        controls.target = self
        settings.target = self
        quit.target = self
        menu.addItem(controls)
        menu.addItem(settings)
        menu.addItem(.separator())
        menu.addItem(quit)
        appItem.submenu = menu
        main.addItem(appItem)
        NSApplication.shared.mainMenu = main
    }

    private func updateLoginStatus() {
        let status = SMAppService.mainApp.status
        if status != loginStatus {
            loginStatus = status
            loginError = nil
        }
    }

    private func updatePreferences() {
        guard ready else { return }
        reconcileControlTarget()
        if let previousDefaultBoost, previousDefaultBoost != preferences.boost {
            changeLighting { $0.useManualBoost() }
            let saved = preferences.manualLighting
            var savedLighting = saved.lighting
            if savedLighting.useManualBoost() {
                preferences.manualLighting = StoredManualLighting(
                    lighting: savedLighting, displayBoost: saved.displayBoost
                )
            }
        }
        previousDefaultBoost = preferences.boost
        let policy: NSApplication.ActivationPolicy = preferences.showDockIcon ? .regular : .accessory
        if NSApplication.shared.activationPolicy() != policy {
            NSApplication.shared.setActivationPolicy(policy)
        }
        updateShortcuts()
        if !preferences.showBrightnessIndicator { brightnessIndicator?.hide() }
        let automation: LightingAutomation
        if preferences.ambientBoostEnabled {
            automation = .ambient
        } else {
            automation = preferences.powerRule == .manual ? .manual : .power
        }
        let ambientChanged = (previousAutomation == .ambient) != (automation == .ambient)
        let restoreManual = automation.shouldRestoreManualState(after: previousAutomation)
        let ruleChanged = previousRule != preferences.powerRule || previousThreshold != preferences.batteryThreshold
        previousRule = preferences.powerRule
        previousThreshold = preferences.batteryThreshold
        previousAutomation = automation
        if ambientChanged {
            ambientPolicy = AmbientBoostPolicy()
            ambientFailure = nil
            if preferences.ambientBoostEnabled, powerOwnsBoost {
                powerOwnsBoost = false
                changeLighting { $0.setEnabled(false) }
            } else if !preferences.ambientBoostEnabled {
                stopAmbientBoost()
                setAmbientStatus("Automatic boost is off")
            }
        }
        if restoreManual {
            restoreManualLighting()
        } else if ambientChanged || ruleChanged {
            automationResult = nil
            refreshAutomation()
        }
        queueRefresh()
        updateRefreshTimer()
    }

    private func restoreManualLighting() {
        brightnessTransition.cancel()
        brightnessError = nil
        automationResult = nil
        powerOwnsBoost = false
        ambientDisplayID = nil
        let saved = preferences.manualLighting
        setLighting(saved.lighting)
        displayBoost = saved.displayBoost
    }

    private func updateShortcuts(force: Bool = false) {
        if force || configuredShortcuts != preferences.shortcuts {
            configuredShortcuts = preferences.shortcuts
            let error = shortcuts.update(bindings: preferences.shortcuts)
            if error != shortcutError { shortcutError = error }
        }
        if force || brightnessKeysRequired != (preferences.nativeBrightnessKeys || preferences.syncHardwareBrightness) {
            updateBrightnessKeyStatus()
        }
    }

    private func updateBrightnessKeyStatus() {
        let needsNativeKeys = preferences.nativeBrightnessKeys || preferences.syncHardwareBrightness
        brightnessKeysRequired = needsNativeKeys
        let status = shortcuts.setBrightnessKeysEnabled(needsNativeKeys)
        if status != brightnessKeyStatus { brightnessKeyStatus = status }
    }

    var displayRefreshInterval: TimeInterval? {
        guard !paused else { return nil }
        if requestedHDRDisplays.contains(where: { report?.displays[$0.id]?.boostStatus.isTerminalFailure != true }) {
            return 0.25
        }
        return controlsAreVisible ? 0.5 : nil
    }

    private func updateRefreshTimer() {
        updateAutomationTimers()
        guard let interval = displayRefreshInterval else {
            tick?.invalidate()
            tick = nil
            return
        }
        guard tick?.timeInterval != interval else { return }
        tick?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.controlsAreVisible { self.refreshNativeLevels() }
                self.refreshDisplays()
                self.updateRefreshTimer()
            }
        }
        timer.tolerance = interval * 0.1
        RunLoop.main.add(timer, forMode: .common)
        tick = timer
    }

    private var controlsAreVisible: Bool {
        popover?.isShown == true || controlsWindow?.isVisible == true || preferencesWindow?.isVisible == true
    }

    private func updateAutomationTimers() {
        updateAmbientTimer()
        guard !paused, powerSource == nil, preferences.powerRule != .manual,
              !preferences.ambientBoostEnabled else {
            powerTimer?.invalidate()
            powerTimer = nil
            return
        }
        guard powerTimer == nil else { return }
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAutomation() }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        powerTimer = timer
    }

    private func updateAmbientTimer() {
        guard preferences.ambientBoostEnabled, !paused, displays.contains(where: \.builtIn) else {
            ambientTimer?.invalidate()
            ambientTimer = nil
            return
        }
        guard ambientTimer == nil else { return }
        let timer = Timer(timeInterval: AmbientBoostPolicy.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAmbientBoost() }
        }
        timer.tolerance = 0.15
        RunLoop.main.add(timer, forMode: .common)
        ambientTimer = timer
    }

    private func powerAllowsBoost() -> Bool? {
        guard preferences.powerRule != .manual else { return true }
        guard let power = PowerSnapshot.read() else { return nil }
        return power.isOnAC || (preferences.powerRule == .batteryThreshold &&
            (power.batteryPercentage ?? -1) >= preferences.batteryThreshold)
    }

    private func refreshAutomation() {
        guard ready, !paused else { return }
        if preferences.ambientBoostEnabled {
            refreshAmbientBoost()
            return
        }
        guard preferences.powerRule != .manual, let shouldEnable = powerAllowsBoost() else { return }
        guard automationResult != shouldEnable else { return }
        automationResult = shouldEnable
        if mode == .off, shouldEnable {
            changeLighting { $0.activate(.boost) }
            powerOwnsBoost = true
        } else if mode == .boost, !shouldEnable {
            powerOwnsBoost = false
            changeLighting { $0.setEnabled(false) }
        }
    }

    private func refreshAmbientBoost() {
        guard preferences.ambientBoostEnabled, !paused else { return }
        let target = selectedDisplays.first { $0.builtIn && $0.supportsHDR && CGDisplayIsActive($0.id) != 0 }
        let lux = target == nil ? nil : AmbientLightSensor.readLux()
        let nativeBrightness = target.flatMap { hardware.brightness(of: $0.id) }
        let atMaximum = nativeBrightness.map { $0 >= 0.999 } == true
        let powerAllowed = powerAllowsBoost() == true
        let hasConfiguredBoost = target.map { savedBoost(for: $0.id) > 0 } == true
        if let owned = ambientDisplayID, owned != target?.id {
            stopAmbientBoost()
            ambientPolicy.pause()
        }
        let canTakeControl = ambientDisplayID != nil || (mode == .off && brightnessTransition.request == nil)
        let eligible = target != nil && powerAllowed && hasConfiguredBoost && canTakeControl
        let wantsBoost = ambientPolicy.update(
            lux: lux, eligible: eligible, nativeBrightness: nativeBrightness,
            sensitivity: preferences.ambientSensitivity
        )

        if ambientDisplayID != nil, !wantsBoost {
            stopAmbientBoost()
        }
        if !ambientPolicy.isSuppressed { ambientFailure = nil }
        if wantsBoost, mode == .off, let target {
            changeLighting { $0.activate(.boost) }
            ambientDisplayID = target.id
            displayBoost.singleDisplay = target.boostKey
            queueRefresh()
            updateRefreshTimer()
        }

        let status: String
        if let ambientFailure {
            status = ambientFailure
        } else if target == nil {
            status = "Select an active built-in HDR display"
        } else if lux == nil {
            status = "Ambient light reading unavailable"
        } else if ambientPolicy.isSuppressed {
            status = "Paused until the surroundings darken"
        } else if ambientDisplayID != nil {
            status = "Automatic boost requested"
        } else if !canTakeControl {
            status = "Manual effect is active"
        } else if !powerAllowed {
            status = "Waiting for the power rule"
        } else if !atMaximum {
            status = "Waiting for 100% macOS brightness"
        } else if !hasConfiguredBoost {
            status = "Set a boost strength above zero"
        } else {
            status = "Monitoring ambient light"
        }
        setAmbientStatus(status)
    }

    private func stopAmbientBoost() {
        guard ambientDisplayID != nil else { return }
        ambientDisplayID = nil
        changeLighting { $0.setEnabled(false) }
    }

    private func setAmbientStatus(_ status: String) {
        if ambientStatus != status { ambientStatus = status }
    }

    func refreshNativeLevels() {
        let levels = Dictionary(uniqueKeysWithValues: displays.compactMap { display in
            hardware.brightness(of: display.id).map { (display.id, $0) }
        })
        if levels != nativeLevels { nativeLevels = levels }
    }

    private func refreshDisplays() {
        guard ready, !paused else { return }
        let targets = selectedDisplays.map { display in
            let profile = displayProfile(for: display.id)
            return DisplayRenderTarget(
                id: display.id, screen: display.screen, boost: requestedBoost(for: display),
                dim: mode == .eclipse ? profile.dim ?? preferences.dim : 0,
                region: profile.region ?? preferences.region,
                ring: mode == .ring ? profile.ringStrength ?? preferences.ringStrength : 0,
                ringWidth: profile.ringWidth ?? preferences.ringWidth,
                ringWarmth: profile.ringWarmth ?? preferences.ringWarmth
            )
        }
        let rendered = renderer.apply(targets)
        if let id = ambientDisplayID, let result = rendered.displays[id], result.boostStatus.isTerminalFailure {
            ambientFailure = result.boostStatus.title
            ambientPolicy.suppressUntilDark()
            stopAmbientBoost()
            setAmbientStatus(ambientFailure ?? "Automatic boost unavailable")
            return
        }
        if rendered != report {
            report = rendered
            updateStatusItem()
            updateRefreshTimer()
            log.info("Mode \(self.mode.rawValue, privacy: .public); selected displays \(rendered.displayCount); rendered boost \(rendered.activeBoostDisplayCount) / \(rendered.targetBoostDisplayCount); headroom \(rendered.currentHeadroom, format: .fixed(precision: 2)) / \(rendered.potentialHeadroom, format: .fixed(precision: 2))")
        }
    }

    private func queueRefresh() {
        guard ready, !renderingQueued else { return }
        renderingQueued = true
        Task { @MainActor in
            renderingQueued = false
            refreshDisplays()
        }
    }

    func perform(_ action: ShortcutAction) {
        switch action {
        case .toggle: toggle()
        case .increase, .decrease:
            guard !paused, let display = controlledDisplay else { return }
            changeLevel(by: action == .increase ? 0.0625 : -0.0625, on: display)
        }
    }

    private func changeLevel(by amount: Double, on display: ConnectedDisplay) {
        let value: Double
        switch mode {
        case .off:
            guard amount > 0, display.supportsHDR else { return }
            select(.boost)
            value = savedBoost(for: display.id)
        case .boost:
            guard display.supportsHDR else { return }
            let current = requestedBoost(for: display)
            value = min(1, max(0, current + amount))
            guard value != current else { return }
            setControlBoost(value, on: display)
        case .eclipse:
            let dim = min(0.95, max(0, (displayProfile(for: display.id).dim ?? preferences.dim) - amount))
            setProfileValue(\.dim, to: dim, for: display.id)
            value = 1 - dim
        case .ring:
            value = min(1, max(0, (displayProfile(for: display.id).ringStrength ?? preferences.ringStrength) + amount))
            setProfileValue(\.ringStrength, to: value, for: display.id)
        }
        queueRefresh()
        updateRefreshTimer()
        showBrightness(value, on: display.screen)
    }

    private func showBrightness(_ value: Double, percentage: Int? = nil, on screen: NSScreen) {
        if preferences.showBrightnessIndicator {
            let indicator = brightnessIndicator ?? BrightnessIndicator()
            brightnessIndicator = indicator
            let indicatingBoost = percentage != nil
            indicator.show(
                label: indicatingBoost ? LightingMode.boost.title : mode.title,
                symbol: indicatingBoost ? LightingMode.boost.symbol : mode.symbol,
                value: value, percentage: percentage, on: screen
            )
        }
    }

    func handleBrightnessKey(increase: Bool, fine: Bool) -> Bool {
        guard !paused else { return false }
        let step = BrightnessKeyRouting.step(fine: fine)
        let change = increase ? step : -step
        let selected = selectedDisplays
        guard let reference = selected.first(where: \.builtIn) ?? selected.first else {
            return false
        }
        let level = hardware.brightness(of: reference.id)
        let screen = reference.screen
        if preferences.nativeBrightnessKeys {
            switch mode {
            case .off, .boost:
                let strength = requestedBoost(for: reference)
                let state = renderer.keyBoostState(
                    displayID: reference.id, screen: screen, region: displayProfile(for: reference.id).region ?? preferences.region,
                    requested: strength > 0
                )
                let decision = BrightnessKeyRouting.decide(
                    increase: increase, fine: fine, hardwareLevel: level, strength: strength,
                    boostState: state, restoring: renderer.isRestoringCurve(on: reference.id)
                )
                switch decision {
                case .waitForRestoration:
                    return true
                case .setBoost(let value):
                    applyKeyboardBoost(value, on: reference)
                    return true
                case .system:
                    break
                }
            case .eclipse where (displayProfile(for: reference.id).dim ?? preferences.dim) > 0 ||
                (!increase && (level ?? 1) <= 0.001):
                changeLevel(by: change, on: reference)
                return true
            case .ring:
                changeLevel(by: change, on: reference)
                return true
            default: break
            }
        }
        if brightnessTransition.request?.displayID == reference.id {
            brightnessTransition.cancel()
        }
        guard preferences.syncHardwareBrightness, let level else { return false }
        guard renderer.allowsNativeWrite(on: reference.id) else { return false }
        let followers = selected.map(\.id).filter {
            $0 != reference.id && renderer.allowsNativeWrite(on: $0) && hardware.brightness(of: $0) != nil
        }
        guard !followers.isEmpty else { return false }
        let result = hardware.setBrightness(level + change, reference: reference.id, followers: followers)
        if !result.failedFollowers.isEmpty {
            log.info("Brightness sync updated the reference; \(result.failedFollowers.count) other displays did not update")
        }
        return result.referenceSucceeded
    }

    private func applyKeyboardBoost(_ value: Double, on display: ConnectedDisplay) {
        takeManualControl(suppressAuto: value == 0)
        brightnessTransition.cancel()
        let groupControl = displayBoost.singleDisplay == nil && displayBoost.levels.isEmpty &&
            selectedDisplays.allSatisfy { displayProfile(for: $0.id).boost == nil }
        if groupControl {
            if value == 0 {
                changeLighting { $0.setEnabled(false) }
            } else {
                changeLighting { $0.activate(.boost, keyboardBoost: value) }
            }
        } else if value == 0 {
            displayBoost.levels[display.boostKey] = 0
            disableBoostWhenIdle()
            if mode == .boost {
                renderer.restoreBrightness(on: display.id) { _ in }
            }
        } else {
            if mode != .boost {
                changeLighting { $0.activate(.boost) }
                displayBoost.singleDisplay = display.boostKey
            }
            displayBoost.include(display.boostKey, among: selectedDisplays.map(\.boostKey))
            displayBoost.levels[display.boostKey] = value
        }
        saveManualLighting()
        queueRefresh()
        updateRefreshTimer()
        let builtInFull = display.builtIn && (displayProfile(for: display.id).region ?? preferences.region) == .full
        let percentage = builtInFull ? Int(((1 + 0.45 * value) * 100).rounded()) : nil
        showBrightness(value, percentage: percentage, on: display.screen)
    }

    private func installNotifications() {
        let local = NotificationCenter.default
        local.addObserver(self, selector: #selector(displaysChanged),
                          name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep),
                              name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake),
                              name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screensDidSleep),
                              name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screensDidWake),
                              name: NSWorkspace.screensDidWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(sessionResigned),
                              name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(sessionActivated),
                              name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(screenLocked),
                                name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(screenUnlocked),
                                name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
    }

    @objc private func displaysChanged() {
        brightnessError = nil
        updateDisplayInventory()
        let selected = controlledDisplay
        brightnessTransition.reconcileDisplayChange(selectedDisplayID: selected?.id, identity: selected?.identity)
        refreshAutomation()
        queueRefresh()
        updateRefreshTimer()
    }
    @objc private func willSleep() { systemSleeping = true; updatePause() }
    @objc private func didWake() { systemSleeping = false; updatePause() }
    @objc private func screensDidSleep() { screensSleeping = true; updatePause() }
    @objc private func screensDidWake() { screensSleeping = false; updatePause() }
    @objc private func screenLocked() { locked = true; updatePause() }
    @objc private func screenUnlocked() { locked = false; updatePause() }
    @objc private func sessionResigned() { sessionInactive = true; updatePause() }
    @objc private func sessionActivated() { sessionInactive = false; updatePause() }

    private func updatePause() {
        let shouldPause = systemSleeping || screensSleeping || locked || sessionInactive
        guard paused != shouldPause else { return }
        paused = shouldPause
        if paused {
            brightnessTransition.cancel()
            brightnessError = nil
            ambientPolicy.pause()
            stopAmbientBoost()
            if preferences.ambientBoostEnabled { setAmbientStatus("Paused while the display is inactive") }
            renderer.clear(waitForGammaRestoration: true)
            report = nil
            brightnessIndicator?.hide()
            updateStatusItem()
        } else {
            updateDisplayInventory()
            updateShortcuts(force: true)
            refreshAutomation()
            queueRefresh()
        }
        updateRefreshTimer()
    }
}

private extension DisplayBoostStatus {
    var isTerminalFailure: Bool {
        switch self {
        case .unsupported, .unavailable, .conflict, .failed, .restorationFailed: true
        default: false
        }
    }

    var title: String {
        switch self {
        case .off: "Standard display brightness"
        case .preparing: "Preparing HDR…"
        case .active: "HDR boost active"
        case .restoring: "Restoring display…"
        case .unsupported: "HDR is unavailable on this display"
        case .waitingForWindow: "Waiting for a frontmost window"
        case .unavailable: "HDR did not become available"
        case .conflict: "Display curve changed by another app"
        case .failed: "Could not apply HDR boost"
        case .restorationFailed: "Could not confirm display curve restoration"
        }
    }
}
