import IOKit.pwr_mgt

/// Wakes the screen for a phone and keeps it on while the phone is connected.
/// Without a lit screen there is no display to capture. This does not stop a
/// shut lid from sleeping the Mac; SleepGuard does that. Used from one queue.
final class ScreenWake {
    private var activity = IOPMAssertionID(0)
    private var hold = IOPMAssertionID(0)
    private var system = IOPMAssertionID(0)

    func start() {
        // SleepGuard identifies the session by this name in pmset -g assertions.
        let name = "Mac Puppet phone connected" as CFString
        let awake = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                               IOPMAssertionLevel(kIOPMAssertionLevelOn), name, &system)
        if awake != kIOReturnSuccess { log("Could not prevent idle sleep: \(awake)") }
        let woke = IOPMAssertionDeclareUserActivity(name, kIOPMUserActiveLocal, &activity)
        if woke != kIOReturnSuccess { log("Could not wake the screen: \(woke)") }
        let held = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                               IOPMAssertionLevel(kIOPMAssertionLevelOn), name, &hold)
        if held != kIOReturnSuccess { log("Could not keep the screen on: \(held)") }
    }

    func stop() {
        for id in [activity, hold, system] where id != 0 { IOPMAssertionRelease(id) }
        activity = 0
        hold = 0
        system = 0
    }
}
