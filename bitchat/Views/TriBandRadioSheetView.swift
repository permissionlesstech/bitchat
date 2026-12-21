//
// TriBandRadioSheetView.swift
// bitchat
//
// Tri-Band Radio Fabric cockpit: live control & telemetry across all four
// off-grid radio layers:
// - Core BLE Mesh (~30–100 m control plane & cross-platform interop)
// - Band 1: Ultra Wideband (`NearbyInteraction`) centimeter precision
// - Band 2: P2P Wi-Fi (AWDL / Bonjour) high-speed AEAD local media burst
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
    @ObservedObject private var coordinator: TriBandRadioCoordinator
    @ObservedObject private var uwb: UWBRangingService
    @ObservedObject private var wifiBulk: WiFiBulkTransferService
    @ObservedObject private var lora: LoRaBridgeService

    @MainActor
    init(coordinator: TriBandRadioCoordinator) {
        _coordinator = ObservedObject(wrappedValue: coordinator)
        _uwb = ObservedObject(wrappedValue: coordinator.uwbService)
        _wifiBulk = ObservedObject(wrappedValue: coordinator.wifiBulkService)
        _lora = ObservedObject(wrappedValue: coordinator.loraBridgeService)
    }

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
                title: String(
                    localized: "tri_band.title",
                    defaultValue: "Tri-Band Radio",
                    comment: "Settings row and sheet title for Tri-Band Radio Fabric controls"
                ),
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
        .privacySensitiveSurface()
        .onAppear {
            lora.refreshAirtimeWindow()
        }
        .onDisappear {
            if case .scanning = lora.connectionState {
                lora.stopScanningForRadios()
            }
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
                        .font(.bitchatSystem(size: 16, weight: .semibold))
                        .foregroundColor(palette.accent)
                    Text(String(
                        localized: "tri_band.overview.title",
                        defaultValue: "Tiered Off-Grid Radio Fabric",
                        comment: "Overview card title in the Tri-Band Radio sheet"
                    ))
                        .bitchatFont(size: 13, weight: .bold)
                    Spacer()
                    statusPill(
                        text: String(
                            localized: "tri_band.status.ble_core",
                            defaultValue: "BLE Core",
                            comment: "Status pill indicating Bluetooth LE core mesh is always active"
                        ),
                        tint: .green
                    )
                }

                Text(String(
                    localized: "tri_band.overview.description",
                    defaultValue: "Bluetooth LE stays the universal discovery and Noise control plane. UWB adds indoor centimeter ranging, P2P Wi-Fi accelerates local media bursts, and a paired LoRa radio bridges isolated meshes across 10–40 km.",
                    comment: "Overview description explaining the four radio layers in bitchat"
                ))
                    .bitchatFont(size: 11)
                    .foregroundColor(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    peerCountChip(
                        label: String(
                            localized: "tri_band.peers.uwb",
                            defaultValue: "UWB peers",
                            comment: "Chip label for reachable peers advertising UWB ranging"
                        ),
                        count: peerSummary.uwbPeers.count,
                        tint: .cyan
                    )
                    peerCountChip(
                        label: String(
                            localized: "tri_band.peers.wifi",
                            defaultValue: "Wi-Fi peers",
                            comment: "Chip label for reachable peers advertising P2P Wi-Fi media bursts"
                        ),
                        count: peerSummary.wifiBulkPeers.count,
                        tint: palette.accentBlue
                    )
                    peerCountChip(
                        label: String(
                            localized: "tri_band.peers.lora",
                            defaultValue: "LoRa bridges",
                            comment: "Chip label for reachable peers advertising a LoRa bridge"
                        ),
                        count: peerSummary.loraBridgePeers.count,
                        tint: .orange
                    )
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
                        .font(.bitchatSystem(size: 15, weight: .semibold))
                        .foregroundColor(.cyan)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(
                            localized: "tri_band.uwb.title",
                            defaultValue: "Band 1 · Ultra Wideband (cm)",
                            comment: "Card title for Ultra Wideband centimeter ranging band"
                        ))
                            .bitchatFont(size: 13, weight: .bold)
                        Text(String(
                            localized: "tri_band.uwb.subtitle",
                            defaultValue: "Indoor GPS-free Crew Radar & speed-of-light Point-to-Verify.",
                            comment: "Subtitle describing Ultra Wideband features in bitchat"
                        ))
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
                            ? (uwb.supportsDirectionMeasurement
                                ? String(
                                    localized: "tri_band.uwb.cap.direction_distance",
                                    defaultValue: "U1/U2 Direction + Distance",
                                    comment: "Status pill when device UWB chip supports both direction and distance"
                                )
                                : String(
                                    localized: "tri_band.uwb.cap.distance_ready",
                                    defaultValue: "Distance Ranging Ready",
                                    comment: "Status pill when device UWB chip supports distance ranging only"
                                ))
                            : String(
                                localized: "tri_band.uwb.cap.no_chip",
                                defaultValue: "No UWB Chip on This Device",
                                comment: "Status pill when device lacks Ultra Wideband hardware"
                            ),
                        tint: uwb.isHardwareSupported ? .cyan : .secondary
                    )
                    if !uwb.activeSessionPeers.isEmpty {
                        statusPill(
                            text: String(
                                format: String(
                                    localized: "tri_band.uwb.active_count",
                                    defaultValue: "%lld active",
                                    comment: "Status pill showing the number of active UWB ranging sessions"
                                ),
                                locale: .current,
                                uwb.activeSessionPeers.count
                            ),
                            tint: .green
                        )
                    }
                }

                if isStealthMode {
                    Text(String(
                        localized: "tri_band.uwb.stealth_disabled",
                        defaultValue: "Disabled automatically in Stealth Mode so no UWB ranging impulses leave the device.",
                        comment: "Notice explaining that UWB is automatically disabled in Stealth Mode"
                    ))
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
                        .font(.bitchatSystem(size: 15, weight: .semibold))
                        .foregroundColor(palette.accentBlue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(
                            localized: "tri_band.wifi.title",
                            defaultValue: "Band 2 · P2P Wi-Fi Burst (Mbps)",
                            comment: "Card title for direct peer-to-peer Wi-Fi bulk media burst band"
                        ))
                            .bitchatFont(size: 13, weight: .bold)
                        Text(String(
                            localized: "tri_band.wifi.subtitle",
                            defaultValue: "Upgrades private media ≥ 16 KiB to direct AEAD P2P Wi-Fi with automatic BLE fallback.",
                            comment: "Subtitle describing P2P Wi-Fi bulk media bursts"
                        ))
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
                        text: wifiBulk.isWiFiAwareSupported
                            ? String(
                                localized: "tri_band.wifi.cap.wifi_aware",
                                defaultValue: "Wi-Fi Aware (NAN)",
                                comment: "Status pill indicating hardware Wi-Fi Aware Neighbor Awareness Networking transport"
                            )
                            : String(
                                localized: "tri_band.wifi.cap.awdl",
                                defaultValue: "AWDL Peer-to-Peer",
                                comment: "Status pill indicating Apple Wireless Direct Link peer-to-peer Wi-Fi transport"
                            ),
                        tint: palette.accentBlue
                    )
                    statusPill(
                        text: String(
                            format: String(
                                localized: "tri_band.wifi.bursts_count",
                                defaultValue: "Bursts: %lld",
                                comment: "Status pill showing completed P2P Wi-Fi burst transfers count"
                            ),
                            locale: .current,
                            wifiBulk.completedBurstCount
                        ),
                        tint: .secondary
                    )
                    if wifiBulk.activeTransferCount > 0 {
                        statusPill(
                            text: String(
                                format: String(
                                    localized: "tri_band.wifi.in_flight",
                                    defaultValue: "%lld in flight",
                                    comment: "Status pill showing active in-flight P2P Wi-Fi transfers"
                                ),
                                locale: .current,
                                wifiBulk.activeTransferCount
                            ),
                            tint: .green
                        )
                    }
                }

                if isStealthMode {
                    Text(String(
                        localized: "tri_band.wifi.stealth_disabled",
                        defaultValue: "Disabled automatically in Stealth Mode to suppress ephemeral P2P Wi-Fi advertisements.",
                        comment: "Notice explaining that P2P Wi-Fi bursts are automatically disabled in Stealth Mode"
                    ))
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let stats = wifiBulk.lastTransferStats {
                    let kb = max(1, stats.byteCount / 1024)
                    let mbps = String(format: "%.1f", locale: .current, stats.megabitsPerSecond)
                    let linkLabel = stats.transportKind == .wifiAware ? "Wi-Fi Aware" : "AWDL"
                    let directionLabel = stats.direction == .sent
                        ? String(
                            localized: "tri_band.wifi.direction.sent",
                            defaultValue: "sent",
                            comment: "Transfer direction label for an outbound P2P Wi-Fi burst"
                        )
                        : String(
                            localized: "tri_band.wifi.direction.received",
                            defaultValue: "received",
                            comment: "Transfer direction label for an inbound P2P Wi-Fi burst"
                        )
                    Text(verbatim: String(
                        format: String(
                            localized: "tri_band.wifi.last_burst",
                            defaultValue: "Last burst (%1$@, %2$@): %3$lld KiB @ %4$@ Mbps",
                            comment: "Telemetry summary for the last P2P Wi-Fi burst: 1=direction, 2=transport, 3=kilobytes, 4=speed"
                        ),
                        locale: .current,
                        directionLabel,
                        linkLabel,
                        kb,
                        mbps
                    ))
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
                        .font(.bitchatSystem(size: 16, weight: .semibold))
                        .foregroundColor(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(
                            localized: "tri_band.lora.title",
                            defaultValue: "Band 3 · LoRa Bridge (10–40 km)",
                            comment: "Card title for BLE-attached LoRa long-range bridge band"
                        ))
                            .bitchatFont(size: 13, weight: .bold)
                        Text(String(
                            localized: "tri_band.lora.subtitle",
                            defaultValue: "Pair a BLE Meshtastic or RNode KISS radio to relay SOS, Crew pins, couriers, and compact messages off-grid.",
                            comment: "Subtitle describing the BLE-attached LoRa bridge"
                        ))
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
                    .disabled(isStealthMode)
                }

                if isStealthMode {
                    Text(String(
                        localized: "tri_band.lora.stealth_disabled",
                        defaultValue: "Disabled automatically in Stealth Mode to suppress sub-GHz relay traffic and external BLE radio links.",
                        comment: "Notice explaining that the LoRa bridge is automatically disabled in Stealth Mode"
                    ))
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if lora.isEnabled {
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
                                Text(String(
                                    localized: "tri_band.lora.action.disconnect",
                                    defaultValue: "Disconnect",
                                    comment: "Button to disconnect the paired LoRa BLE radio"
                                ))
                                    .bitchatFont(size: 11, weight: .semibold)
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.plain)
                        } else if case .scanning = lora.connectionState {
                            Button {
                                lora.stopScanningForRadios()
                            } label: {
                                Text(String(
                                    localized: "tri_band.lora.action.stop_scan",
                                    defaultValue: "Stop Scan",
                                    comment: "Button to stop scanning for nearby LoRa BLE radios"
                                ))
                                    .bitchatFont(size: 11, weight: .semibold)
                                    .foregroundColor(palette.secondary)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Button {
                                lora.startScanningForRadios()
                            } label: {
                                Text(String(
                                    localized: "tri_band.lora.action.scan",
                                    defaultValue: "Scan BLE Radios",
                                    comment: "Button to scan for nearby Meshtastic or RNode BLE radios"
                                ))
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
                            Text(verbatim: String(
                                format: String(
                                    localized: "tri_band.lora.airtime_budget",
                                    defaultValue: "Airtime budget (60s): %1$lld/%2$lld frames",
                                    comment: "LoRa rolling 60-second duty-cycle airtime usage: 1=used frames, 2=max frames"
                                ),
                                locale: .current,
                                used,
                                limit
                            ))
                                .bitchatFont(size: 11)
                                .foregroundColor(palette.secondary)
                            Spacer()
                            let queueNote = lora.pendingOutboundCount > 0
                                ? String(
                                    format: String(
                                        localized: "tri_band.lora.queued_suffix",
                                        defaultValue: " · %lld queued",
                                        comment: "Suffix showing how many outbound LoRa frames are queued"
                                    ),
                                    locale: .current,
                                    lora.pendingOutboundCount
                                )
                                : ""
                            Text(verbatim: "TX \(lora.packetsBridgedOutbound) · RX \(lora.packetsBridgedInbound)\(queueNote)")
                                .bitchatFont(size: 11, weight: .medium)
                                .foregroundColor(palette.secondary)
                        }
                        ProgressView(value: lora.airtimeUtilizationFraction)
                            .tint(.orange)
                    }

                    if !lora.discoveredDevices.isEmpty && !lora.connectionState.isConnected {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(String(
                                localized: "tri_band.lora.nearby_radios",
                                defaultValue: "Nearby LoRa Radios",
                                comment: "Section heading above discovered LoRa BLE radios"
                            ))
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
                                        Text(String(
                                            localized: "tri_band.lora.action.pair",
                                            defaultValue: "Pair",
                                            comment: "Button to connect to a discovered LoRa BLE radio"
                                        ))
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
            statusPill(
                text: String(
                    localized: "tri_band.lora.status.disconnected",
                    defaultValue: "Disconnected",
                    comment: "Status badge when no LoRa radio is connected"
                ),
                tint: .secondary
            )
        case .scanning:
            statusPill(
                text: String(
                    localized: "tri_band.lora.status.scanning",
                    defaultValue: "Scanning…",
                    comment: "Status badge while scanning for nearby LoRa BLE radios"
                ),
                tint: .orange
            )
        case .connecting(let name):
            statusPill(
                text: String(
                    format: String(
                        localized: "tri_band.lora.status.connecting",
                        defaultValue: "Connecting %@…",
                        comment: "Status badge while connecting to a named LoRa BLE radio"
                    ),
                    locale: .current,
                    name
                ),
                tint: .orange
            )
        case .connected(let device):
            statusPill(
                text: String(
                    format: String(
                        localized: "tri_band.lora.status.connected",
                        defaultValue: "Connected · %@",
                        comment: "Status badge when connected to a named LoRa BLE radio"
                    ),
                    locale: .current,
                    device.name
                ),
                tint: .green
            )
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
