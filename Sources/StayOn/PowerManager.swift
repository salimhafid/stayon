import Foundation
import IOKit.pwr_mgt

/// Holds IOKit power assertions to keep the system (and optionally the display) awake.
final class PowerManager {
    private var systemAssertionID: IOPMAssertionID = 0
    private var displayAssertionID: IOPMAssertionID = 0
    private(set) var keepingSystemAwake = false
    private(set) var keepingDisplayAwake = false

    func setKeepAwake(_ on: Bool) {
        guard on != keepingSystemAwake else { return }
        if on {
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "StayOn: keep Mac awake" as CFString,
                &systemAssertionID)
            keepingSystemAwake = (result == kIOReturnSuccess)
        } else {
            IOPMAssertionRelease(systemAssertionID)
            systemAssertionID = 0
            keepingSystemAwake = false
        }
    }

    func setKeepDisplayAwake(_ on: Bool) {
        guard on != keepingDisplayAwake else { return }
        if on {
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "StayOn: keep display awake" as CFString,
                &displayAssertionID)
            keepingDisplayAwake = (result == kIOReturnSuccess)
        } else {
            IOPMAssertionRelease(displayAssertionID)
            displayAssertionID = 0
            keepingDisplayAwake = false
        }
    }

    func releaseAll() {
        setKeepAwake(false)
        setKeepDisplayAwake(false)
    }
}
