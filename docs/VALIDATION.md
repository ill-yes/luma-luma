# ✅ Validation

Automated coverage and observed device behavior for Luma Luma.

[Project overview](../README.md) · [User guide](USAGE.md) · [Development](DEVELOPMENT.md)

## 🧪 Automated checks

Run the complete test script from the repository root.

```sh
./scripts/test-hdr.sh
```

The script builds eight standalone test executables with `-warnings-as-errors`.

| Suite | Coverage |
| --- | --- |
| `LightingStateTests` | Disabled effect selection, enabled effect changes, idempotent requests, temporary keyboard strength and rapid off/on transitions. |
| `AppControllerTests` | Delayed restoration, blocked writes, conflict recovery, HDR and SDR groups, reconnects, idle polling, shortcut profile preservation, repeated activation and backlight read counts. |
| `GammaBoostSessionTests` | HDR stability, helper protocol, busy retries, latest requested strength, recovery, delayed replies, explicit restoration outcomes and terminal errors. |
| `BrightnessEventTests` | Native press/release routing, held-key handoff, replacement events and event-state reset. |
| `BrightnessKeyRoutingTests` | SDR-to-HDR decisions, standard and fine steps, unavailable hardware values and partial brightness synchronization. |
| `DisplayControlStateTests` | Slider boundaries, latest request during restoration, stale completions, monitor profile persistence and adding a second Boost target. |
| `AmbientBoostTests` | Light thresholds, dwell times, invalid readings, power and brightness eligibility, pause and manual override. |
| `GammaLeaseTests` | Curve ownership, verified writes, conflicts, full-resolution restoration and disconnect cleanup. |

These tests use controlled helper and display fixtures. The full script, local release build, bundled-license comparison and strict app-signature verification passed for the validated local revision.

## 🖥️ Native UI and display checks

### 1.0.6 development build

On December 15, 2026, an isolated controller on macOS 27.2.1 read one built-in HDR display and one external SDR display. The menu and settings views were laid out offscreen. The controller completed 20 cycles of effect changes and preserved the manual request through simulated sleep, session lock and wake events. Simulated terminal renderer errors stopped the background display timer. Active requests, HDR preparation, restoration and front-window tracking kept the timer running.

The isolated controller only read display state. Both architecture-specific development disk images passed signature, deployment target, bundle and checksum verification.

A separate check on the built-in HDR display compared the installed build's gamma tables with a baseline recorded before the upgrade. Turning Boost off and quitting the app normally with Boost active each restored all 1,024 samples per RGB channel exactly. Restarting the app reproduced the previous Boost curve. Native brightness stayed at 95.66% throughout. Physical sleep and wake, forced termination and backlight writes remain untested on this build.

### Earlier device checks

The local validation environment used macOS 27.2.1, Swift 6.4.2 and an Apple silicon MacBook with its built-in display.

The observations in this section were recorded before the app's bundle identity changed to `dev.illyes.lumaluma`.

| Check | Observed result |
| --- | --- |
| Select effects while disabled | Selection and controls changed while the effect stayed off. |
| Change effects while enabled | The selected effect was applied. |
| Repeat the current selection | The activation state was preserved. |
| Open settings and change tabs | Activation and the requested Boost level were preserved. |
| Rapid off/on and full/half-display changes | The controls returned to the requested effect. |
| Start with saved Boost at 100% | The built-in RGB curve reached a gain of 1.45 automatically. |
| Disable Boost | All 1,024 samples per RGB channel exactly matched the initial curve. Native brightness was preserved. |
| Controlled busy and missing helpers | Separate test bundles displayed preparation, timeout and helper-error states. |

### Combined brightness and per-display controls

On an Apple silicon MacBook Pro with macOS 27.2.1, a local preview with isolated preferences was used to inspect the shared controls and settings in light and dark appearances. The per-display editor showed the built-in display's saved Boost override and its inherited values. The Diagnostics tab showed native brightness, requested Boost, confirmed gain and current and potential HDR headroom.

Moving the slider from 50% macOS brightness into the HDR range started Boost from Off. Native brightness reached 100%. At 77% requested Boost, all three RGB channel maxima were approximately `1.34728265`, matching the factor shown in Diagnostics. Returning to the SDR range restored the original 50% native brightness and all 1,024 samples in each RGB channel.

The updated slider was checked in light and dark appearances. At 50% native brightness, the HDR area was hidden and clicking its reserved space left brightness at 50%. A single drag crossed the fixed 100% mark and requested 69% Boost. Native brightness read back as 100%, and all three RGB channel maxima reached approximately `1.30854774`. Dragging back to about 50% restored all 1,024 samples per channel and hid the HDR area. The focused Right Arrow action advanced from native maximum to 1% Boost. The accessibility decrement action returned the slider to native maximum.

The final Universal bundle passed strict signature verification. Both executables contain `arm64` and `x86_64` slices with a macOS 14 minimum. The bundled license and icon matched the repository copies.

Auto-Boost read the integrated light sensor and showed its monitoring state at 100% native brightness. At 74 lx, it left the original RGB curve in place. In a follow-up test with the sensor illuminated, standard sensitivity started the saved 65% Boost and the red channel maximum reached `1.29250002`. After roughly 10 seconds of sampled light at or below 2,000 lx, the effect ended and the complete baseline RGB curve was restored. Native brightness stayed at 100% throughout the automatic transition. The preview was closed after returning the display to its original 50%.

## ⌨️ Physical MacBook keys

The physical brightness keys were tested on November 13, 2026, before the bundle identity changed, with macOS Accessibility permission enabled for that build.

| Check | Observed result |
| --- | --- |
| **Brighter** at maximum native brightness | Started Boost from Off with an RGB gain of 1.028125. |
| **Shift–Option + Brighter** | Increased the gain to 1.03515625. |
| **Shift–Option + Darker** | Returned the gain to 1.028125. |
| Held **Brighter** | Applied successive HDR steps. |
| Held **Darker** | Restored the baseline, then continued lowering native brightness. |
| Individual boundary presses | Crossed back from Boost into native brightness. |
| End of test | Native brightness returned to 1. All 1,024 samples in each RGB channel exactly matched the starting curve. |

The tested app bundle was re-added to the macOS privacy pane after an older permission entry failed to authorize it. On German-language macOS 27, this pane is **Datenschutz & Sicherheit → Gerätesteuerung und Datenzugriff**.

## 🌅 Luma Luma identity checks

After the identity change on November 13, 2026, all five automated suites passed. The release app and helper passed strict signature verification, the bundled license matched the repository copy, and the helper completed its shutdown protocol. Scans of all bundle files found no previous app names or local build paths. A secret scan of the rewritten Git history found no findings.

The rebuilt app opened as **Luma Luma**. Its controls and settings showed the new name, the saved Boost level remained at 100%, and the brightness-key preference was preserved. Opening settings and returning to the controls kept the effect off.

### Installed version 0.1.2

The installed `/Applications/Luma Luma.app` received macOS Accessibility permission for the `dev.illyes.lumaluma` identity. Manual Boost at 100% reached an RGB gain of `1.4500000476837158`. Turning Boost off restored all 1,024 samples per RGB channel exactly to the baseline.

The user confirmed brightness-key operation with this installed app. The exact fine-step sequence was not fully captured. The detailed physical-key measurements above remain evidence from the earlier bundle identity.

### Manual restoration on XDR hardware

An isolated preview used the current controller and the helper from the local Apple silicon DMG on an M5 Pro MacBook Pro with macOS 27.2. Returning to Manual from active power automation restored the saved Off state and all 1,024 samples in each RGB channel. On battery, switching from the AC-only rule back to Manual restored the saved 12.5% Boost and reached a confirmed gain of `1.05625`.

Simulated screen-sleep and wake notifications tested the controller against the actual display. Sleep restored the full baseline. Diagnostics kept the requested 12.5% strength while the gain was inactive, and wake restored the measured gain. Physical session lock and system sleep remain in the hardware checks below.

## 📦 Hosted CI and releases

The first **Build and test** GitHub Actions run passed at commit `b26d61d`. It ran the existing tests, built the release app and verified its signature and bundled license. [CI result](https://github.com/ill-yes/luma-luma/actions/runs/43431125097)

The manual **Release LumaLuma** workflow published **0.1.2** from commit `164d6ba`. The run passed all 39 release-publication tests and the existing display suites. The downloaded ZIP passed its SHA-256 check, and the extracted app and helper both contained `arm64` and `x86_64` code with a macOS 14 minimum. Their signatures, version fields, license, icon and private-path scans passed. [Release](https://github.com/ill-yes/luma-luma/releases/tag/v0.1.2) · [Workflow run](https://github.com/ill-yes/luma-luma/actions/runs/43434486527)

Re-running all jobs of that workflow succeeded and recognized the published release. The release ID and both asset IDs, sizes, hashes and timestamps were preserved. The release tests also cover draft recovery, conflicts, incomplete uploads and publication failures.

## 🔎 Remaining coverage

- Record the complete physical brightness-key sequence, including fine-step measurements, with the current bundle identity.
- Synchronized external displays and partial hardware synchronization still need device testing.
- Monitor-profile reassociation, multiple independent HDR targets and external HDR overlays need a connected-display test.
- Auto-Boost needs a sleep/wake test on real hardware.
- Restoration after sleep, session lock and quitting still needs explicit device testing.
- Menu bar appearance should be checked in both light and dark appearances.

For hardware changes, repeat the relevant device checks and record the macOS version, display selection, display preset and observed status. Keep fixture-test results and device observations explicit when reporting an issue or pull request.
