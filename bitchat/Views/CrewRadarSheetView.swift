//
// CrewRadarSheetView.swift
// bitchat
//
// The crew radar: where everyone is, who needs help, sharing the live location,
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
    @CrewAlertColor private var alertColor

    @State private var compass = CrewHeadingProvider()
    @State private var turnsWithPhone = true
    @State private var duration: CrewShareDuration = .fourHours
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
        let others = scene.members.filter { $0.urgentStatus == nil }
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                radar(scene, orientation: orientation, isLocating: !isStealthMode && blocker == nil)
                if !scene.urgent.isEmpty {
                    CrewMemberSection(
                        title: CrewRadarText.status(.needHelp),
                        icon: "exclamationmark.triangle.fill",
                        iconColor: alertColor,
                        members: scene.urgent,
                        color: color,
                        orientation: orientation,
                        now: now
                    )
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
                if !others.isEmpty {
                    CrewMemberSection(
                        title: CrewRadarText.crew,
                        icon: "person.3.fill",
                        iconColor: palette.accent,
                        count: others.count,
                        members: others,
                        color: color,
                        orientation: orientation,
                        now: now
                    )
                }
                Label(CrewRadarText.footer, systemImage: "lock.fill")
                    .bitchatFont(size: 11)
                    .foregroundColor(palette.secondary)
                    .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            CrewCheckInBar(
                ownStatus: scene.ownPin?.checkIn?.status,
                isSharing: share != nil,
                hasFailed: checkInFailedAt.map { now.timeIntervalSince($0) < Self.failureSeconds } ?? false,
                offersShare: Self.offersShare(
                    ownPin: scene.ownPin,
                    isSharing: share != nil,
                    isStealthMode: isStealthMode
                ),
                crewName: group.name,
                onCheckIn: checkIn,
                onHoldSOS: { send(.sos) },
                onStartShare: { startSharing(for: duration) }
            )
        }
    }

    // MARK: - Radar

    private func radar(
        _ scene: CrewRadarScene,
        orientation: CrewRadarOrientation,
        isLocating: Bool
    ) -> some View {
        VStack(spacing: 4) {
            CrewRadarDial(scene: scene, orientation: orientation, color: color)
                .frame(height: 288)
                .frame(maxWidth: 460)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: scene.accessibilitySummary(heading: compass.heading)))
                .overlay(alignment: .bottomTrailing) {
                    if compass.heading != nil { compassButton.padding(.bottom, 6) }
                }
                .frame(maxWidth: .infinity)
            if let note = Self.note(for: scene, isLocating: isLocating) {
                Text(verbatim: note)
                    .bitchatFont(size: 12)
                    .foregroundColor(palette.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private var compassButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.35)) { turnsWithPhone.toggle() }
        } label: {
            Image(systemName: turnsWithPhone ? "location.north.line.fill" : "location.north.line")
                .font(.bitchatSystem(size: 16, weight: .semibold))
                .foregroundColor(turnsWithPhone ? palette.accent : palette.secondary)
                .frame(width: 44, height: 44)
                .crewFloatingCapsule()
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .accessibilityLabel(CrewRadarText.compass)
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
