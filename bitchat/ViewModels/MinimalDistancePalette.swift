//
// MinimalDistancePalette.swift
// bitchat
//
// Lightweight palette generator that keeps peer colors evenly spaced.
//

import Foundation
import SwiftUI

final class MinimalDistancePalette {
    struct Config {
        let slotCount: Int
        let avoidCenterHue: Double
        let avoidHueDelta: Double
        let saturationLight: Double
        let saturationDark: Double
        let baseBrightnessLight: Double
        let baseBrightnessDark: Double
        let ringBrightnessDeltaLight: Double
        let ringBrightnessDeltaDark: Double
        let preferredBiasWeight: Double = 0.05
        let goldenStep: Int = 7
    }

    private struct Entry {
        let slot: Int
        let ring: Int
        let hue: Double
    }

    private let config: Config
    private var currentSeeds: [String: String] = [:]
    private var entries: [String: Entry] = [:]
    private var previousEntries: [String: Entry] = [:]

    init(config: Config) {
        self.config = config
    }

    @MainActor
    func reset() {
        currentSeeds.removeAll(keepingCapacity: false)
        entries.removeAll(keepingCapacity: false)
        previousEntries.removeAll(keepingCapacity: false)
    }

    @MainActor
    func ensurePalette(for seeds: [String: String]) {
        guard seeds != currentSeeds || entries.count != seeds.count else { return }
        previousEntries = entries
        currentSeeds = seeds
        rebuildEntries()
    }

    @MainActor
    func color(for identifier: String, isDark: Bool) -> Color? {
        guard let entry = entries[identifier] else { return nil }
        var saturation = isDark ? config.saturationDark : config.saturationLight
        let baseBrightness = isDark ? config.baseBrightnessDark : config.baseBrightnessLight
        let ringDelta = isDark ? config.ringBrightnessDeltaDark : config.ringBrightnessDeltaLight
        var brightness = min(1.0, max(0.0, baseBrightness + ringDelta * Double(entry.ring)))
        if isDark {
            let adjusted = PeerColorContrast.adjustForDarkMode(
                hue: entry.hue,
                saturation: saturation,
                brightness: brightness,
                ring: entry.ring
            )
            saturation = adjusted.saturation
            brightness = adjusted.brightness
        }
        return Color(hue: entry.hue, saturation: saturation, brightness: brightness)
    }

    @MainActor
    private func rebuildEntries() {
        guard !currentSeeds.isEmpty else {
            entries.removeAll()
            return
        }

        let slotCount = max(8, config.slotCount)
        var slots: [Double] = []
        for idx in 0..<slotCount {
            let hue = Double(idx) / Double(slotCount)
            if abs(hue - config.avoidCenterHue) < config.avoidHueDelta {
                continue
            }
            slots.append(hue)
        }
        if slots.isEmpty {
            for idx in 0..<slotCount {
                slots.append(Double(idx) / Double(slotCount))
            }
        }

        func circularDistance(_ a: Double, _ b: Double) -> Double {
            let diff = abs(a - b)
            return diff > 0.5 ? 1.0 - diff : diff
        }

        let peerIDs = currentSeeds.keys.sorted()
        let slotsCount = slots.count
        var preferredIndex: [String: Int] = [:]
        preferredIndex.reserveCapacity(peerIDs.count)
        for id in peerIDs {
            let seed = currentSeeds[id] ?? id
            let hash = seed.djb2()
            preferredIndex[id] = Int(hash % UInt64(slotsCount))
        }

        var mapping: [String: Entry] = [:]
        mapping.reserveCapacity(peerIDs.count)

        let useBitmask = slotsCount <= 64
        var usedMask: UInt64 = 0
        var usedSlotsFallback = Set<Int>()
        var usedSlotCount = 0
        var usedHues: [Double] = []
        usedHues.reserveCapacity(slotsCount)

        @inline(__always)
        func isSlotUsed(_ slot: Int) -> Bool {
            if useBitmask {
                return (usedMask & (UInt64(1) << UInt64(slot))) != 0
            }
            return usedSlotsFallback.contains(slot)
        }

        @inline(__always)
        func markSlotUsed(_ slot: Int, hue: Double) {
            if useBitmask {
                let bit = UInt64(1) << UInt64(slot)
                if (usedMask & bit) == 0 {
                    usedMask |= bit
                    usedSlotCount += 1
                    usedHues.append(hue)
                }
            } else if usedSlotsFallback.insert(slot).inserted {
                usedSlotCount += 1
                usedHues.append(hue)
            }
        }

        let prior = entries.isEmpty ? previousEntries : entries
        for (id, entry) in prior {
            guard currentSeeds[id] != nil, entry.slot < slotsCount else { continue }
            let hue = slots[entry.slot]
            mapping[id] = Entry(slot: entry.slot, ring: entry.ring, hue: hue)
            markSlotUsed(entry.slot, hue: hue)
        }

        let invSlotCount = 1.0 / Double(slotsCount)
        var ring1Peers: [String] = []

        for id in peerIDs where mapping[id] == nil {
            if usedSlotCount >= slotsCount {
                ring1Peers.append(id)
                continue
            }

            let preferred = preferredIndex[id] ?? 0
            if preferred < slotsCount, !isSlotUsed(preferred) {
                let hue = slots[preferred]
                mapping[id] = Entry(slot: preferred, ring: 0, hue: hue)
                markSlotUsed(preferred, hue: hue)
                continue
            }

            var bestSlot: Int?
            var bestScore = -Double.infinity
            for slot in 0..<slotsCount where !isSlotUsed(slot) {
                let hue = slots[slot]
                var minDistance = 1.0
                if !usedHues.isEmpty {
                    for usedHue in usedHues {
                        let d = circularDistance(hue, usedHue)
                        if d < minDistance {
                            minDistance = d
                        }
                    }
                }
                let bias = 1.0 - (Double(abs(slot - preferred) % slotsCount) * invSlotCount)
                let score = minDistance + config.preferredBiasWeight * bias
                if score > bestScore {
                    bestScore = score
                    bestSlot = slot
                }
            }

            if let slot = bestSlot {
                let hue = slots[slot]
                mapping[id] = Entry(slot: slot, ring: 0, hue: hue)
                markSlotUsed(slot, hue: hue)
            } else {
                ring1Peers.append(id)
            }
        }

        if !ring1Peers.isEmpty {
            for (index, id) in ring1Peers.enumerated() {
                let preferred = preferredIndex[id] ?? 0
                let slot = (preferred + index * config.goldenStep) % slotsCount
                let hue = slots[slot]
                mapping[id] = Entry(slot: slot, ring: 1, hue: hue)
            }
        }

        entries = mapping
    }
}

extension MinimalDistancePalette.Config {
    static let mesh = MinimalDistancePalette.Config(
        slotCount: TransportConfig.uiPeerPaletteSlots,
        avoidCenterHue: 30.0 / 360.0,
        avoidHueDelta: TransportConfig.uiColorHueAvoidanceDelta,
        saturationLight: 0.70,
        saturationDark: 0.80,
        baseBrightnessLight: 0.45,
        baseBrightnessDark: 0.75,
        ringBrightnessDeltaLight: TransportConfig.uiPeerPaletteRingBrightnessDeltaLight,
        ringBrightnessDeltaDark: TransportConfig.uiPeerPaletteRingBrightnessDeltaDark
    )

    static let nostr = mesh
}
