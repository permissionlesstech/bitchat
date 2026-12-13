//
// TriBandRadioSettings.swift
// bitchat
//
// Persistent opt-in preferences for the Tri-Band Radio Fabric:
// - Band 1: Ultra Wideband (`NearbyInteraction`) precision ranging & point-to-verify
// - Band 2: P2P Wi-Fi (`WiFiAware` / AWDL) opportunistic bulk media bursts
// - Band 3: BLE-attached LoRa bridge (Meshtastic / RNode KISS) long-range relay
//
// Privacy invariants:
// - UWB, P2P Wi-Fi, and the LoRa bridge are hard-disabled while Stealth Mode is
//   active so no additional RF ranging impulses, Bonjour beacons, or sub-GHz
//   relay links are active or advertised.
// - All preferences reset synchronously during panic wipe.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

enum TriBandRadioSettings {
    static let didChangeNotification = Notification.Name("TriBandRadioSettingsDidChange")

    static let uwbEnabledKey = "triBandRadio.uwbEnabled"
    static let wifiBulkEnabledKey = "triBandRadio.wifiBulkEnabled"
    static let loraBridgeEnabledKey = "triBandRadio.loraBridgeEnabled"
    static let loraRegionPresetKey = "triBandRadio.loraRegionPreset"

    // MARK: - UWB (Band 1)

    /// Stored user preference (defaults to `false` until opted in).
    static func storedUWBEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: uwbEnabledKey) as? Bool ?? false
    }

    /// Effective UWB availability: always `false` in Stealth Mode.
    static func isUWBEnabled(in defaults: UserDefaults = .standard) -> Bool {
        guard PrivacyModeSettings.currentMode(in: defaults) != .stealth else { return false }
        return storedUWBEnabled(in: defaults)
    }

    static func setUWBEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: uwbEnabledKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    // MARK: - P2P Wi-Fi Bulk Burst (Band 2)

    /// Stored user preference (defaults to `true` in Everyday Mode for fast
    /// Noise-authenticated local media transfers; single-use random tokens only).
    static func storedWiFiBulkEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: wifiBulkEnabledKey) as? Bool ?? true
    }

    /// Effective P2P Wi-Fi bulk burst state: always `false` in Stealth Mode.
    static func isWiFiBulkEnabled(in defaults: UserDefaults = .standard) -> Bool {
        guard PrivacyModeSettings.currentMode(in: defaults) != .stealth else { return false }
        return storedWiFiBulkEnabled(in: defaults)
    }

    static func setWiFiBulkEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: wifiBulkEnabledKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    // MARK: - LoRa Long-Range Bridge (Band 3)

    /// Stored user preference (defaults to `false` until opted in).
    static func storedLoRaBridgeEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: loraBridgeEnabledKey) as? Bool ?? false
    }

    /// Effective LoRa bridge state: always `false` in Stealth Mode.
    static func isLoRaBridgeEnabled(in defaults: UserDefaults = .standard) -> Bool {
        guard PrivacyModeSettings.currentMode(in: defaults) != .stealth else { return false }
        return storedLoRaBridgeEnabled(in: defaults)
    }

    static func setLoRaBridgeEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: loraBridgeEnabledKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    static func loraRegionPreset(in defaults: UserDefaults = .standard) -> LoRaRegionPreset {
        guard let raw = defaults.string(forKey: loraRegionPresetKey),
              let preset = LoRaRegionPreset(rawValue: raw) else {
            return .longFast
        }
        return preset
    }

    static func setLoRaRegionPreset(_ preset: LoRaRegionPreset, in defaults: UserDefaults = .standard) {
        defaults.set(preset.rawValue, forKey: loraRegionPresetKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    // MARK: - Panic Wipe

    static func resetForPanic(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: uwbEnabledKey)
        defaults.removeObject(forKey: wifiBulkEnabledKey)
        defaults.removeObject(forKey: loraBridgeEnabledKey)
        defaults.removeObject(forKey: loraRegionPresetKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }
}
