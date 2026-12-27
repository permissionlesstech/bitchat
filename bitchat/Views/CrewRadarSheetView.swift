//
// CrewRadarSheetView.swift
// bitchat
//
// The crew radar: who needs help, sharing the live location, where everyone is,
// and checking in. Pins are end-to-end encrypted to the group, come over
// Bluetooth mesh or Nostr, and are kept in memory only.
//
// Our own position is read while this is open, to center the radar on us. It
// stays on this device unless the user shares it.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CoreLocation
import SwiftUI

struct CrewRadarSheetView: View {
    let group: BitchatGroup
    let ownFingerprint: String
    let radarStore: CrewRadarStore
    let sharer: CrewLocationSharer
    let locationManager: LocationStateManager
    let triBandRadio: TriBandRadioCoordinator
    /// The color a peer has in the whole app.
    let peerColor: (PeerID, _ isDark: Bool) -> Color
    /// Sends a check-in, and returns whether it is on its way.
    let onSendCheckIn: (CrewCheckInStatus, CrewLocationBeacon?) -> Bool
    let onOpenWalkieTalkie: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @ThemedPalette private var palette

    @State private var compass = CrewHeadingProvider()
    @State private var turnsWithPhone = true
    @State private var duration: CrewShareDuration = .oneHour
    @State private var statusToConfirm: CrewCheckInStatus?
    @State private var checkInFailedAt: Date?
    @State private var isRanging = false

    /// How long "Check-in not sent" stays.
    private static let failureSeconds: TimeInterval = 60

    private var isStealthMode: Bool { PrivacyModeSettings.mode == .stealth }
    private var isDark: Bool { colorScheme == .dark }
    private var share: CrewShare? { radarStore.share(with: group.groupID) }

    var body: some View {
        VStack(spacing: 0) {
            ThemedSheetHeader(
                title: CrewRadarText.title,
                subtitle: "#\(group.name) · \(group.members.count)/\(BitchatGroup.maxMembers)",
                trailing: {
                    TopBarIconButton(
                        systemImage: "radio",
                        accessibilityLabel: CrewRadarText.walkieTalkie,
                        color: palette.accent,
                        action: {
                            onOpenWalkieTalkie()
                            dismiss()
                        }
                    )
                },
                onClose: { dismiss() }
            )
            // Times and expired fixes change without any other news.
            TimelineView(.periodic(from: .now, by: 10)) { timeline in
                content(at: timeline.date)
            }
        }
        .themedSheetBackground()
        .foregroundColor(palette.primary)
        .privacySensitiveSurface()
        .onAppear {
            radarStore.pruneExpired()
            startReading()
        }
        .onDisappear(perform: stopReading)
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: startReading()
            case .background: stopReading()
            default: break
            }
        }
        .onChange(of: locationManager.permissionState) { startReading() }
        .onChange(of: locationManager.isPreciseLocationDenied) { startReading() }
        .alert(
            statusToConfirm.map(CrewRadarText.confirmTitle) ?? "",
            isPresented: Binding(
                get: { statusToConfirm != nil },
                set: { if !$0 { statusToConfirm = nil } }
            ),
            presenting: statusToConfirm
        ) { status in
            Button(CrewRadarText.confirmAction(status), role: .destructive) { send(status) }
            Button(String(localized: "common.cancel"), role: .cancel) {}
        } message: { _ in
            Text(verbatim: CrewRadarText.confirmMessage(crew: group.name, withLocation: currentBeacon() != nil))
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 620)
        #endif
    }

    private func content(at now: Date) -> some View {
        let ownFix = locationManager.freshCrewCoordinate(now: now)
        let scene = CrewRadarScene(
            group: group,
            ownFingerprint: ownFingerprint,
            pins: radarStore.activePins(for: group),
            ownPosition: ownFix?.coordinate,
            preciseFixes: preciseFixes
        )
        let orientation = CrewRadarOrientation(heading: compass.heading, turnsWithPhone: turnsWithPhone)
        let blocker = CrewLocationBlocker(locationManager)
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(scene.urgent) { member in
                    if let status = member.urgentStatus {
                        CrewAlertCard(
                            member: member,
                            status: status,
                            isMeasuredFromUs: scene.center?.isOwn == true,
                            orientation: orientation,
                            missingPosition: isStealthMode ? nil : blocker?.message ?? CrewRadarText.locating,
                            now: now
                        )
                    }
                }
                CrewShareCard(
                    share: share,
                    health: sharer.health,
                    blocker: blocker,
                    isStealthMode: isStealthMode,
                    now: now,
                    duration: $duration,
                    onStart: startSharing,
                    onStop: { radarStore.stopSharing(with: group.groupID) },
                    onResolveBlocker: { resolve(blocker) }
                )
                radarCard(scene, orientation: orientation, isLocating: !isStealthMode && blocker == nil)
                CrewMembersCard(
                    scene: scene,
                    orientation: orientation,
                    crewName: group.name,
                    ownNickname: group.members.first { $0.fingerprint == ownFingerprint }?.nickname ?? CrewRadarText.you,
                    ownColor: ownColor,
                    color: color,
                    ownAccuracyMeters: ownFix.map { UInt16(min(65_535, max(1, $0.accuracyMeters.rounded(.up)))) },
                    isSharing: share != nil,
                    offersShare: Self.offersShare(
                        ownPin: scene.ownPin,
                        isSharing: share != nil,
                        isStealthMode: isStealthMode
                    ),
                    hasCheckInFailed: checkInFailedAt.map { now.timeIntervalSince($0) < Self.failureSeconds } ?? false,
                    now: now,
                    onCheckIn: checkIn,
                    onHoldSOS: { send(.sos) },
                    onStartShare: { startSharing(for: duration) }
                )
                Label(CrewRadarText.footer, systemImage: "lock.fill")
                    .bitchatFont(size: 11)
                    .foregroundColor(palette.secondary)
                    .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
    }

    // MARK: - Radar

    private func radarCard(
        _ scene: CrewRadarScene,
        orientation: CrewRadarOrientation,
        isLocating: Bool
    ) -> some View {
        ThemedCard(padding: 10, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                CrewRadarDial(scene: scene, orientation: orientation, ownColor: ownColor, color: color)
                    .aspectRatio(1, contentMode: .fit)
                    .frame(maxWidth: 420)
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: scene.accessibilitySummary(heading: compass.heading)))
                if compass.heading != nil { compassChip }
            }
            if let note = Self.note(for: scene, isLocating: isLocating) {
                Text(verbatim: note)
                    .bitchatFont(size: 12)
                    .foregroundColor(palette.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private var compassChip: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.35)) { turnsWithPhone.toggle() }
        } label: {
            Label(CrewRadarText.compass, systemImage: "location.north.line")
                .bitchatFont(size: 12, weight: .semibold)
                .foregroundColor(turnsWithPhone ? palette.accent : palette.secondary)
                .padding(.horizontal, 10)
                .frame(minHeight: 30)
                .background(Capsule().fill((turnsWithPhone ? palette.accent : palette.secondary).opacity(0.14)))
                .contentShape(Rectangle().inset(by: -8))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(turnsWithPhone ? [.isToggle, .isSelected] : .isToggle)
    }

    /// Below the radar: what it is centered on, and that no one else is on it.
    static func note(for scene: CrewRadarScene, isLocating: Bool) -> String? {
        let hasMembers = scene.members.contains { $0.pin?.location != nil || $0.position != nil }
        let lines = [
            scene.center.map(CrewRadarText.centerNote) ?? (isLocating ? CrewRadarText.locating : nil),
            hasMembers ? nil : CrewRadarText.noPins
        ].compactMap { $0 }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// Whoever asked for help should be found. The crew gets no location yet.
    static func offersShare(ownPin: CrewMemberPin?, isSharing: Bool, isStealthMode: Bool) -> Bool {
        ownPin?.urgentStatus != nil && !isSharing && !isStealthMode
    }

    private var ownColor: Color { PeerColorContrast.selfColor(isDark: isDark) }

    private func color(of member: CrewRadarScene.Member) -> Color {
        // The same ID the group chat gives this member's messages.
        peerColor(PeerID(str: String(member.fingerprint.prefix(16))), isDark)
    }

    private var color: (CrewRadarScene.Member) -> Color { { color(of: $0) } }

    private var preciseFixes: [String: UWBRangingSample] {
        guard !isStealthMode else { return [:] }
        return Dictionary(
            group.members.compactMap { member in
                radarStore.activeUWBSample(forFingerprint: member.fingerprint).map { (member.fingerprint, $0) }
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    // MARK: - Location

    private func startReading() {
        guard !isStealthMode else { return }
        if !isRanging {
            isRanging = true
            _ = triBandRadio.startCrewUWBRanging(for: group)
        }
        compass.start()
        locationManager.beginCrewTracking(.radar)
    }

    private func stopReading() {
        if isRanging {
            isRanging = false
            triBandRadio.stopCrewUWBRanging(for: group)
        }
        compass.stop()
        locationManager.endCrewTracking(.radar)
    }

    private func startSharing(for duration: CrewShareDuration) {
        radarStore.startSharing(for: duration, with: group.groupID)
        // Asks for the permission, the first time.
        if locationManager.permissionState == .notDetermined {
            locationManager.requestCrewAccess()
        }
    }

    private func resolve(_ blocker: CrewLocationBlocker?) {
        switch blocker {
        case .notAsked: locationManager.requestCrewAccess()
        case .denied, .imprecise:
            locationManager.requestCrewAccess()
            SystemSettings.location.open()
        case nil: break
        }
    }

    // MARK: - Check-in

    /// A tap must not alarm the whole crew by mistake.
    static func requiresConfirmation(for status: CrewCheckInStatus) -> Bool { status.isUrgent }

    private func checkIn(_ status: CrewCheckInStatus) {
        if Self.requiresConfirmation(for: status) {
            statusToConfirm = status
        } else {
            send(status)
        }
    }

    private func send(_ status: CrewCheckInStatus) {
        checkInFailedAt = onSendCheckIn(status, currentBeacon()) ? nil : Date()
    }

    /// Our location, only while we share it with this crew.
    private func currentBeacon() -> CrewLocationBeacon? {
        guard !isStealthMode, let share, let fix = locationManager.freshCrewCoordinate() else { return nil }
        return CrewLocationBeacon(
            coordinate: fix.coordinate,
            accuracyMeters: fix.accuracyMeters,
            batteryPercent: DeviceBattery.percent(),
            ttlSeconds: CrewLocationSharer.pinTTL(for: share, at: Date())
        )
    }
}
