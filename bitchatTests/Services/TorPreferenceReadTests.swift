import Foundation
import Testing
@testable import bitchat

/// Verifies off-main Tor preference reads used by background tasks like geo-relay
/// directory refresh. Tor defaults ON everywhere; only an explicit `false` in
/// Everyday Mode disables it, and Stealth Mode always enforces Tor fail-closed.
struct TorPreferenceReadTests {
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: TestEnvironment.scratchSuiteName("bitchat.tests.tor"))!
    }

    @Test func defaultsToOnInEverydayModeWhenNothingHasBeenStored() {
        #expect(NetworkActivationService.persistedTorPreference(in: makeDefaults()))
    }

    @Test func defaultsToOnInStealthModeEvenWhenExplicitFalseStored() {
        let defaults = makeDefaults()
        defaults.set(false, forKey: NetworkActivationService.torPreferenceKey)
        defaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        #expect(NetworkActivationService.persistedTorPreference(in: defaults))
    }

    @Test func reflectsTheStoredPreferenceInEverydayMode() {
        let defaults = makeDefaults()

        defaults.set(false, forKey: NetworkActivationService.torPreferenceKey)
        #expect(!NetworkActivationService.persistedTorPreference(in: defaults))

        defaults.set(true, forKey: NetworkActivationService.torPreferenceKey)
        #expect(NetworkActivationService.persistedTorPreference(in: defaults))
    }

    @Test func nonBooleanStoredValueFallsBackFailClosedToTrue() {
        let defaults = makeDefaults()
        defaults.set("nonsense", forKey: NetworkActivationService.torPreferenceKey)
        #expect(NetworkActivationService.persistedTorPreference(in: defaults))

        defaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        #expect(NetworkActivationService.persistedTorPreference(in: defaults))
    }
}
