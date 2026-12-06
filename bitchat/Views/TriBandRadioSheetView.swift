//
// TriBandRadioSheetView.swift
// bitchat
//
// Tri-Band Radio Fabric cockpit: live control & telemetry across all four
// off-grid radio layers:
// - Core BLE Mesh (~30–100 m control plane & cross-platform interop)
// - Band 1: Ultra Wideband (`NearbyInteraction`) centimeter precision
// - Band 2: P2P Wi-Fi (`WiFiAware` / AWDL) high-speed AEAD local media burst
// - Band 3: BLE-attached LoRa bridge (Meshtastic / RNode KISS, 10–40 km)
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import SwiftUI

struct TriBandRadioSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @ThemedPalette private var palette
    @ObservedObject private var coordinator = TriBandRadioCoordinator.shared
    @ObservedObject private var uwb = UWBRangingService.shared
    @ObservedObject private var wifiBulk = WiFiBulkTransferService.shared
    @ObservedObject private var lora = LoRaBridgeService.shared

    private var isStealthMode: Bool {
        PrivacyModeSettings.mode == .stealth
    }

    static func activeBandsSummary(for coordinator: TriBandRadioCoordinator) -> String {
        var active = ["BLE"]
        if coordinator.wifiBulkService.shouldAdvertiseCapability {
            active.append(coordinator.wifiBulkService.isWiFiAwareSupported ? "Wi-Fi Aware" : "P2P Wi-Fi")
        }
        if coordinator.uwbService.shouldAdvertiseCapability {
            active.append("UWB")
        }
        if coordinator.loraBridgeService.shouldAdvertiseCapability {
            active.append("LoRa")
        }
        return active.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 0) {
            ThemedSheetHeader(
                title: "Tri-Band Radio",
                subtitle: Self.activeBandsSummary(for: coordinator),
                onClose: { dismiss() }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    overviewCard
                    uwbBandCard
                    wifiBulkBandCard
                    loraBridgeBandCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
        }
        .themedSheetBackground()
        .foregroundColor(palette.primary)
        .onAppear {
            lora.refreshAirtimeWindow()
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 580)
        #endif
    }

    // MARK: - Overview

    private var overviewCard: some View {
        let peerSummary = coordinator.reachableCapabilityPeers()
        return ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(palette.accent)
                    Text(verbatim: "Tiered Off-Grid Radio Fabric")
                        .bitchatFont(size: 13, weight: .bold)
                    Spacer()
                    statusPill(text: "BLE Core", tint: .green)
                }

                Text(verbatim: "Bluetooth LE stays the universal discovery and Noise control plane. UWB adds indoor centimeter ranging, P2P Wi-Fi accelerates local media bursts, and a paired LoRa radio bridges isolated meshes across 10–40 km.")
                    .bitchatFont(size: 11)
                    .foregroundColor(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    peerCountChip(label: "UWB peers", count: peerSummary.uwbPeers.count, tint: .cyan)
                    peerCountChip(label: "Wi-Fi peers", count: peerSummary.wifiBulkPeers.count, tint: palette.accentBlue)
                    peerCountChip(label: "LoRa bridges", count: peerSummary.loraBridgePeers.count, tint: .orange)
                }
            }
        }
    }

    // MARK: - Band 1: Ultra Wideband

    private var uwbBandCard: some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "dot.radiowaves.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.cyan)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "Band 1 · Ultra Wideband (cm)")
                            .bitchatFont(size: 13, weight: .bold)
                        Text(verbatim: "Indoor GPS-free Crew Radar & speed-of-light Point-to-Verify.")
                            .bitchatFont(size: 11)
                            .foregroundColor(palette.secondary)
                    }
                    Spacer()
                    Toggle(isOn: Binding(
                        get: { uwb.isEnabled },
                        set: { uwb.setEnabled($0) }
                    )) {
                        EmptyView()
                    }
                    .labelsHidden()
                    .disabled(isStealthMode || !uwb.isHardwareSupported)
                }

                HStack(spacing: 8) {
                    statusPill(
                        text: uwb.isHardwareSupported
                            ? (uwb.supportsDirectionMeasurement ? "U1/U2 Direction + Distance" : "Distance Ranging Ready")
                            : "No UWB Chip on This Device",
                        tint: uwb.isHardwareSupported ? .cyan : .secondary
                    )
                    if !uwb.activeSessionPeers.isEmpty {
                        statusPill(
                            text: "\(uwb.activeSessionPeers.count) active",
                            tint: .green
                        )
                    }
                }

                if isStealthMode {
                    Text(verbatim: "Disabled automatically in Stealth Mode so no UWB ranging impulses leave the device.")
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if !uwb.activeSamples.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(uwb.activeSamples.values).sorted(by: { $0.distanceMeters < $1.distanceMeters })) { sample in
                            HStack {
                                Text(verbatim: String(sample.peerID.id.prefix(8)))
                                    .bitchatFont(size: 11, weight: .semibold)
                                Spacer()
                                Text(verbatim: sample.formattedDistance)
                                    .bitchatFont(size: 11, weight: .bold)
                                    .foregroundColor(.cyan)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Band 2: P2P Wi-Fi Burst

    private var wifiBulkBandCard: some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "wifi")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(palette.accentBlue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "Band 2 · P2P Wi-Fi Burst (Mbps)")
                            .bitchatFont(size: 13, weight: .bold)
                        Text(verbatim: "Upgrades private media ≥ 16 KiB to direct AEAD P2P Wi-Fi with automatic BLE fallback.")
                            .bitchatFont(size: 11)
                            .foregroundColor(palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Toggle(isOn: Binding(
                        get: { wifiBulk.isEnabled },
                        set: { wifiBulk.setEnabled($0) }
                    )) {
                        EmptyView()
                    }
                    .labelsHidden()
                    .disabled(isStealthMode)
                }

                HStack(spacing: 8) {
                    statusPill(
                        text: wifiBulk.isWiFiAwareSupported ? "Wi-Fi Aware (NAN)" : "AWDL Peer-to-Peer",
                        tint: palette.accentBlue
                    )
                    statusPill(
                        text: "Bursts: \(wifiBulk.completedBurstCount)",
                        tint: .secondary
                    )
                    if wifiBulk.activeTransferCount > 0 {
                        statusPill(text: "\(wifiBulk.activeTransferCount) in flight", tint: .green)
                    }
                }

                if isStealthMode {
                    Text(verbatim: "Disabled automatically in Stealth Mode to suppress ephemeral P2P Wi-Fi advertisements.")
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let stats = wifiBulk.lastTransferStats {
                    let kb = max(1, stats.byteCount / 1024)
                    let mbps = String(format: "%.1f Mbps", stats.megabitsPerSecond)
                    let linkLabel = stats.transportKind == .wifiAware ? "Wi-Fi Aware" : "AWDL"
                    Text(verbatim: "Last burst (\(stats.direction.rawValue), \(linkLabel)): \(kb) KiB @ \(mbps)")
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.accent)
                }
            }
        }
    }

    // MARK: - Band 3: LoRa Long-Range Bridge

    private var loraBridgeBandCard: some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "wave.3.forward.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "Band 3 · LoRa Bridge (10–40 km)")
                            .bitchatFont(size: 13, weight: .bold)
                        Text(verbatim: "Pair a BLE Meshtastic or RNode KISS radio to relay SOS, Crew pins, couriers, and compact messages off-grid.")
                            .bitchatFont(size: 11)
                            .foregroundColor(palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Toggle(isOn: Binding(
                        get: { lora.isEnabled },
                        set: { lora.setEnabled($0) }
                    )) {
                        EmptyView()
                    }
                    .labelsHidden()
                }

                if lora.isEnabled {
                    // Preset selector
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            ForEach(LoRaRegionPreset.allCases, id: \.self) { preset in
                                let selected = lora.regionPreset == preset
                                Button {
                                    lora.setRegionPreset(preset)
                                } label: {
                                    Text(verbatim: preset.rawValue)
                                        .bitchatFont(size: 11, weight: selected ? .bold : .medium)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(selected ? Color.orange.opacity(0.22) : palette.secondary.opacity(0.1))
                                        .foregroundColor(selected ? .orange : palette.secondary)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        Text(verbatim: lora.regionPreset.displayName)
                            .bitchatFont(size: 10)
                            .foregroundColor(palette.secondary)
                    }

                    // Connection status & scan/disconnect controls
                    HStack(spacing: 8) {
                        loraConnectionBadge
                        Spacer()
                        if lora.connectionState.isConnected {
                            Button {
                                lora.disconnectRadio()
                            } label: {
                                Text(verbatim: "Disconnect")
                                    .bitchatFont(size: 11, weight: .semibold)
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.plain)
                        } else if case .scanning = lora.connectionState {
                            Button {
                                lora.stopScanningForRadios()
                            } label: {
                                Text(verbatim: "Stop Scan")
                                    .bitchatFont(size: 11, weight: .semibold)
                                    .foregroundColor(palette.secondary)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Button {
                                lora.startScanningForRadios()
                            } label: {
                                Text(verbatim: "Scan BLE Radios")
                                    .bitchatFont(size: 11, weight: .semibold)
                                    .foregroundColor(.orange)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    // Airtime duty-cycle meter + bridged counts
                    VStack(alignment: .leading, spacing: 4) {
                        let used = lora.recentFramesInLastMinute
                        let limit = lora.regionPreset.maxFramesPerMinute
                        HStack {
                            Text(verbatim: "Airtime budget (60s): \(used)/\(limit) frames")
                                .bitchatFont(size: 11)
                                .foregroundColor(palette.secondary)
                            Spacer()
                            let queueNote = lora.pendingOutboundCount > 0 ? " · \(lora.pendingOutboundCount) queued" : ""
                            Text(verbatim: "TX \(lora.packetsBridgedOutbound) · RX \(lora.packetsBridgedInbound)\(queueNote)")
                                .bitchatFont(size: 11, weight: .medium)
                                .foregroundColor(palette.secondary)
                        }
                        ProgressView(value: lora.airtimeUtilizationFraction)
                            .tint(.orange)
                    }

                    if !lora.discoveredDevices.isEmpty && !lora.connectionState.isConnected {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: "Nearby LoRa Radios")
                                .bitchatFont(size: 11, weight: .semibold)
                                .foregroundColor(palette.secondary)
                            ForEach(lora.discoveredDevices) { device in
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(verbatim: device.name)
                                            .bitchatFont(size: 12, weight: .semibold)
                                        Text(verbatim: "\(device.radioProtocol.displayName) · \(device.rssi) dBm")
                                            .bitchatFont(size: 10)
                                            .foregroundColor(palette.secondary)
                                    }
                                    Spacer()
                                    Button {
                                        lora.connectToRadio(deviceID: device.id)
                                    } label: {
                                        Text(verbatim: "Pair")
                                            .bitchatFont(size: 11, weight: .semibold)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Color.orange.opacity(0.2))
                                            .foregroundColor(.orange)
                                            .clipShape(RoundedRectangle(cornerRadius: 8))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var loraConnectionBadge: some View {
        switch lora.connectionState {
        case .disconnected:
            statusPill(text: "Disconnected", tint: .secondary)
        case .scanning:
            statusPill(text: "Scanning…", tint: .orange)
        case .connecting(let name):
            statusPill(text: "Connecting \(name)…", tint: .orange)
        case .connected(let device):
            statusPill(text: "Connected · \(device.name)", tint: .green)
        case .unavailable(let reason):
            statusPill(text: reason, tint: .red)
        }
    }

    // MARK: - Helpers

    private func statusPill(text: String, tint: Color) -> some View {
        Text(verbatim: text)
            .bitchatFont(size: 10, weight: .semibold)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tint.opacity(0.16))
            .foregroundColor(tint)
            .clipShape(Capsule())
    }

    private func peerCountChip(label: String, count: Int, tint: Color) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: "\(count)")
                .bitchatFont(size: 11, weight: .bold)
                .foregroundColor(count > 0 ? tint : palette.secondary)
            Text(verbatim: label)
                .bitchatFont(size: 10)
                .foregroundColor(palette.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(palette.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
