import Foundation
import Testing

@testable import SpeechLoggerCore

/// The panel filter survives a relaunch, and a missing or unknown value opens on `all`.
struct PanelFilterPreferenceTests {
    /// A throwaway defaults domain per test, so runs never touch the app's own.
    private func scratchDefaults() -> UserDefaults {
        let name = "PanelFilterPreferenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test("with nothing stored the panel opens on todos")
    func defaultsToAll() {
        #expect(PanelFilterPreference(defaults: scratchDefaults()).value == .all)
    }

    @Test("a stored filter is read back by a fresh preference, as after a relaunch")
    func roundTrips() {
        let defaults = scratchDefaults()
        PanelFilterPreference(defaults: defaults).value = .dictations
        #expect(PanelFilterPreference(defaults: defaults).value == .dictations)
    }

    @Test("an unknown stored value falls back to todos")
    func unknownFallsBack() {
        let defaults = scratchDefaults()
        defaults.set("everything", forKey: PanelFilterPreference.key)
        #expect(PanelFilterPreference(defaults: defaults).value == .all)
    }
}
