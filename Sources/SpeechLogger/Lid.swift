import IOKit
import os

/// The laptop lid, as the power manager reports it (ADR-0011). With the lid closed the
/// built-in mic delivers only zeros, and Core Audio has no property that says so.
enum Lid {
    private static let powerManagerClass = "IOPMrootDomain"
    private static let clamshellStateKey = "AppleClamshellState"
    private static let log = Logger(subsystem: "app.speech-logger", category: "recorder")

    /// Read fresh on every call. False when the machine has no lid: a desktop publishes no
    /// clamshell state.
    static var isClosed: Bool {
        let powerManager = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(powerManagerClass))
        guard powerManager != IO_OBJECT_NULL else {
            log.error("lid state unreadable: no \(powerManagerClass, privacy: .public); reading it as open")
            return false
        }
        defer { IOObjectRelease(powerManager) }
        let state = IORegistryEntryCreateCFProperty(
            powerManager, clamshellStateKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (state as? Bool) ?? false
    }
}
