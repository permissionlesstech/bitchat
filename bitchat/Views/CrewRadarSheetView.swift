//
// CrewRadarSheetView.swift
// bitchat
//
// Offline Crew Mode radar & check-in sheet:
// - Zero-tile offline compass/radar Canvas showing encrypted crew member pins
//   by bearing & log-scaled distance over Bluetooth mesh or Nostr.
// - Opt-in encrypted location sharing toggle (disabled in Stealth Mode).
// - One-tap structured Check-In / "I'm Safe" / SOS buttons.
// - One-tap Walkie-Talkie launch and Crew QR Invite sharing.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CoreLocation
import SwiftUI

struct CrewRadarSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @ThemedPalette private var palette
    @ObservedObject private var radarStore: CrewRadarStore
    @ObservedObject private var locationManager: LocationStateManager
    private let triBandRadio: TriBandRadioCoordinator

    let group: BitchatGroup
    let crewInviteURL: URL?
    let onSendLocationBeacon: (CrewLocationBeacon, @escaping GroupMessageDelivery.StatusHandler) -> Void
    let onSendCheckIn: (CrewCheckInStatus, CrewLocationBeacon?, @escaping GroupMessageDelivery.StatusHandler) -> Void
    let onOpenWalkieTalkie: () -> Void

    @State private var showInviteCopied = false
    @State private var statusBanner: String?
    @State private var sendCount = 0
    @State private var pendingPinBroadcast = false
    @State private var pinRequestCount = 0
    @State private var showSOSConfirmation = false
    @State private var pendingSOSLabel = ""

    @MainActor
    init(
        group: BitchatGroup,
        crewInviteURL: URL?,
        radarStore: CrewRadarStore,
        locationManager: LocationStateManager,
        triBandRadio: TriBandRadioCoordinator,
        onSendLocationBeacon: @escaping (CrewLocationBeacon, @escaping GroupMessageDelivery.StatusHandler) -> Void,
        onSendCheckIn: @escaping (CrewCheckInStatus, CrewLocationBeacon?, @escaping GroupMessageDelivery.StatusHandler) -> Void,
        onOpenWalkieTalkie: @escaping () -> Void
    ) {
        self.group = group
        self.crewInviteURL = crewInviteURL
        _radarStore = ObservedObject(wrappedValue: radarStore)
        _locationManager = ObservedObject(wrappedValue: locationManager)
        self.triBandRadio = triBandRadio
        self.onSendLocationBeacon = onSendLocationBeacon
        self.onSendCheckIn = onSendCheckIn
        self.onOpenWalkieTalkie = onOpenWalkieTalkie
    }

    enum PinBroadcastOutcome: Equatable {
        case disabledInStealth
        case permissionDenied
        case sendImmediately
        case waitForFix
    }

    static func requiresConfirmation(for status: CrewCheckInStatus) -> Bool {
        status == .sos || status == .needHelp
    }

    /// Both banners name every status except `.sent`, so a send that did not
    /// go out never looks like one that did.
    static func pinBanner(for status: DeliveryStatus) -> String {
        guard status != .sent else {
            return String(localized: "crew.radar.pin_sent", defaultValue: "Encrypted pin sent to crew", comment: "Confirmation after broadcasting an encrypted location pin")
        }
        return status.bitchatDescription
    }

    static func checkInBanner(_ name: String, for status: DeliveryStatus) -> String {
        status == .sent ? name : "\(name) · \(status.bitchatDescription)"
    }

    /// A relay can answer late. Its answer changes the banner only while the
    /// banner still shows `shown`, the last status of that same send.
    static func acceptsStatus(ofSend send: Int, latestSend: Int, shown: String?, banner: String?) -> Bool {
        send == latestSend && (shown == nil || shown == banner)
    }

    /// Updates per-group location sharing while keeping coordinate capture enabled
    /// whenever at least one other group remains sharing.
    static func applyLocationSharingToggle(
        _ enabled: Bool,
        for groupID: Data,
        radarStore: CrewRadarStore,
        locationManager: LocationStateManager
    ) {
        radarStore.setLocationSharing(enabled, for: groupID)
        locationManager.setCrewCoordinateCaptureEnabled(!radarStore.sharingGroupIDs.isEmpty)
    }

    static func showsLocationPermissionDeniedNotice(
        isStealthMode: Bool,
        permissionState: LocationStateManager.PermissionState
    ) -> Bool {
        guard !isStealthMode else { return false }
        switch permissionState {
        case .denied, .restricted:
            return true
        case .notDetermined, .authorized:
            return false
        }
    }

    static func resolvePinBroadcast(
        isStealthMode: Bool,
        permissionState: LocationStateManager.PermissionState,
        hasFreshBeacon: Bool
    ) -> PinBroadcastOutcome {
        guard !isStealthMode else { return .disabledInStealth }
        switch permissionState {
        case .denied, .restricted:
            return .permissionDenied
        case .notDetermined:
            return .waitForFix
        case .authorized:
            return hasFreshBeacon ? .sendImmediately : .waitForFix
        }
    }

    private static var acquiringGPSStatus: String {
        String(localized: "crew.radar.acquiring_gps", defaultValue: "Acquiring fresh GPS fix…", comment: "Status message while waiting for a fresh CoreLocation fix")
    }

    private static var permissionDeniedStatus: String {
        String(localized: "location_channels.permission_denied")
    }

    static func radarAccessibilitySummary(
        pins: [CrewMemberPin],
        ownCoordinate: CLLocationCoordinate2D?
    ) -> String {
        let title = String(localized: "crew.radar.title", defaultValue: "Crew Radar", comment: "Title of the Offline Crew Mode radar sheet")
        guard !pins.isEmpty else {
            let empty = String(localized: "crew.radar.empty", defaultValue: "No crew pins yet. Members who tap Update Pin or Check-In appear here.", comment: "Empty state text when no crew members have shared pins")
            return "\(title), North up, \(empty)"
        }

        let pinSummaries: [String] = pins.map { pin in
            var parts: [String] = [pin.nickname]
            if let loc = pin.location {
                if let me = ownCoordinate {
                    let vec = CrewRadarStore.relativeVector(
                        fromLat: me.latitude,
                        fromLon: me.longitude,
                        toLat: loc.latitude,
                        toLon: loc.longitude
                    )
                    parts.append("\(vec.formattedDistance) \(vec.cardinalDirection)")
                } else {
                    parts.append(String(localized: "crew.radar.gps_pin", defaultValue: "GPS pin", comment: "Short label indicating a crew member shared a GPS location pin when distance cannot be computed"))
                }
            }
            if let checkIn = pin.checkIn {
                parts.append(Self.localizedCheckInLabel(for: checkIn.status))
            }
            return parts.joined(separator: " ")
        }

        let countText = pins.count == 1 ? "1 active pin" : "\(pins.count) active pins"
        return "\(title), North up, \(countText): \(pinSummaries.joined(separator: "; "))"
    }

    /// How long Update Pin waits for a fresh fix. CoreLocation can stay
    /// silent with location allowed: indoors, or on a Mac without Wi-Fi.
    private static let pinFixWaitSeconds: TimeInterval = 30

    private var isStealthMode: Bool {
        PrivacyModeSettings.mode == .stealth
    }

    private var activePins: [CrewMemberPin] {
        radarStore.activePins(for: group.groupID)
    }

    private var ownCoordinate: CLLocationCoordinate2D? {
        locationManager.latestCrewCoordinate
    }

    var body: some View {
        let pins = activePins
        VStack(spacing: 0) {
            ThemedSheetHeader(
                title: String(localized: "crew.radar.title", defaultValue: "Crew Radar", comment: "Title of the Offline Crew Mode radar sheet"),
                subtitle: "#\(group.name) · \(group.members.count)/\(BitchatGroup.maxMembers)",
                onClose: { dismiss() }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    radarCanvasCard(pins: pins)
                    quickActionsCard
                    checkInCard
                    crewMembersCard(pins: pins)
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
            radarStore.pruneExpired()
            if !isStealthMode {
                _ = triBandRadio.startCrewUWBRanging(for: group)
                if radarStore.isSharingLocation(for: group.groupID) {
                    if Self.showsLocationPermissionDeniedNotice(
                        isStealthMode: isStealthMode,
                        permissionState: locationManager.permissionState
                    ) {
                        radarStore.setLocationSharing(false, for: group.groupID)
                        locationManager.setCrewCoordinateCaptureEnabled(false)
                    } else {
                        locationManager.setCrewCoordinateCaptureEnabled(true)
                        locationManager.beginLiveRefresh(owner: "crewRadar")
                    }
                }
            }
        }
        .onDisappear {
            pendingPinBroadcast = false
            locationManager.endLiveRefresh(owner: "crewRadar")
        }
        .onChange(of: locationManager.permissionState) { _, newState in
            switch newState {
            case .authorized:
                if !isStealthMode, radarStore.isSharingLocation(for: group.groupID) {
                    locationManager.setCrewCoordinateCaptureEnabled(true)
                    locationManager.beginLiveRefresh(owner: "crewRadar")
                }
                if statusBanner == Self.permissionDeniedStatus {
                    statusBanner = nil
                }
            case .denied, .restricted:
                let hadPendingBroadcast = pendingPinBroadcast
                pendingPinBroadcast = false
                radarStore.setLocationSharing(false, for: group.groupID)
                locationManager.setCrewCoordinateCaptureEnabled(false)
                locationManager.endLiveRefresh(owner: "crewRadar")
                if hadPendingBroadcast || statusBanner == Self.acquiringGPSStatus {
                    statusBanner = isStealthMode ? nil : Self.permissionDeniedStatus
                }
            case .notDetermined:
                break
            }
        }
        .onChange(of: locationManager.latestCrewFixTimestamp) { _, _ in
            guard pendingPinBroadcast,
                  let beacon = currentBeaconIfSharing(maxAge: 30) else {
                return
            }
            pendingPinBroadcast = false
            onSendLocationBeacon(beacon, showStatus { Self.pinBanner(for: $0) })
        }
        .task(id: pinRequestCount) {
            // Stop waiting for a fix after a bounded time. Otherwise the
            // "Acquiring" banner stays forever, and a fix that comes much
            // later still sends a pin the user asked for long ago. Each
            // pin request starts a new wait, so a retry gets its full time.
            guard pendingPinBroadcast else { return }
            let waitingBanner = statusBanner
            try? await Task.sleep(nanoseconds: UInt64(Self.pinFixWaitSeconds * 1_000_000_000))
            guard !Task.isCancelled, pendingPinBroadcast else { return }
            pendingPinBroadcast = false
            if statusBanner == waitingBanner {
                statusBanner = nil
            }
        }
        .task(id: radarStore.nextExpiryDate(
            for: group.groupID,
            memberFingerprints: Set(group.members.map(\.fingerprint))
        )) {
            let memberFPs = Set(group.members.map(\.fingerprint))
            while !Task.isCancelled,
                  let nextExpiry = radarStore.nextExpiryDate(for: group.groupID, memberFingerprints: memberFPs) {
                let remaining = nextExpiry.timeIntervalSinceNow + 0.05
                if remaining <= 0 {
                    radarStore.pruneExpired()
                    return
                }
                let delay = min(remaining, 3600.0)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                radarStore.pruneExpired()
            }
        }
        .alert(
            sosAlertTitle,
            isPresented: $showSOSConfirmation
        ) {
            Button(
                String(localized: "crew.checkin.sos", defaultValue: "Need Help / SOS", comment: "Crew check-in button for SOS emergency status"),
                role: .destructive
            ) {
                let label = pendingSOSLabel.isEmpty
                    ? String(localized: "crew.checkin.sos", defaultValue: "Need Help / SOS", comment: "Crew check-in button for SOS emergency status")
                    : pendingSOSLabel
                sendCheckIn(.sos, label: label)
            }
            Button(String(localized: "common.cancel"), role: .cancel) {}
        } message: {
            Text(verbatim: "This immediately broadcasts an emergency SOS alert to everyone in #\(group.name), including your GPS pin if location sharing is enabled.")
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 560)
        #endif
    }

    private var sosAlertTitle: String {
        "Send Emergency SOS Alert?"
    }

    private func radarCanvasCard(pins: [CrewMemberPin]) -> some View {
        ThemedCard {
            VStack(spacing: 10) {
                ZStack {
                    Canvas { ctx, size in
                        let center = CGPoint(x: size.width / 2, y: size.height / 2)
                        let maxRadius = min(size.width, size.height) / 2 - 16

                        // Concentric range rings
                        for ring in 1...3 {
                            let r = maxRadius * CGFloat(ring) / 3.0
                            let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                            ctx.stroke(Path(ellipseIn: rect), with: .color(.secondary.opacity(0.25)), lineWidth: 1)
                        }

                        // Crosshairs
                        var hLine = Path()
                        hLine.move(to: CGPoint(x: center.x - maxRadius, y: center.y))
                        hLine.addLine(to: CGPoint(x: center.x + maxRadius, y: center.y))
                        ctx.stroke(hLine, with: .color(.secondary.opacity(0.2)), lineWidth: 1)

                        var vLine = Path()
                        vLine.move(to: CGPoint(x: center.x, y: center.y - maxRadius))
                        vLine.addLine(to: CGPoint(x: center.x, y: center.y + maxRadius))
                        ctx.stroke(vLine, with: .color(.secondary.opacity(0.2)), lineWidth: 1)

                        // Self center dot
                        let selfRect = CGRect(x: center.x - 5, y: center.y - 5, width: 10, height: 10)
                        ctx.fill(Path(ellipseIn: selfRect), with: .color(.blue))

                        // Band 1: Plot indoor zero-GPS Ultra Wideband centimeter fixes first
                        // using a tight 0..30 m precision scale (cyan ring + pointing line).
                        for member in group.members {
                            guard let sample = radarStore.activeUWBSample(forFingerprint: member.fingerprint) else {
                                continue
                            }
                            let dist = Double(max(0.1, sample.distanceMeters))
                            let norm = min(0.92, max(0.14, dist / 30.0))
                            let angleRad: Double
                            if let dir = sample.direction {
                                angleRad = Double(dir.azimuthRadians) - (.pi / 2.0)
                            } else {
                                angleRad = -(.pi / 2.0)
                            }
                            let px = center.x + CGFloat(cos(angleRad)) * maxRadius * CGFloat(norm)
                            let py = center.y + CGFloat(sin(angleRad)) * maxRadius * CGFloat(norm)

                            var ray = Path()
                            ray.move(to: center)
                            ray.addLine(to: CGPoint(x: px, y: py))
                            ctx.stroke(ray, with: .color(.cyan.opacity(0.55)), lineWidth: 1.5)

                            let haloRect = CGRect(x: px - 9, y: py - 9, width: 18, height: 18)
                            ctx.stroke(Path(ellipseIn: haloRect), with: .color(.cyan), lineWidth: 1.5)
                            let uwbDot = CGRect(x: px - 5, y: py - 5, width: 10, height: 10)
                            ctx.fill(Path(ellipseIn: uwbDot), with: .color(.cyan))
                        }

                        // Plot crew GPS pins using log-scaled distance (10m..10km)
                        guard let me = ownCoordinate else { return }
                        for pin in pins {
                            guard let loc = pin.location else { continue }
                            let vec = CrewRadarStore.relativeVector(
                                fromLat: me.latitude,
                                fromLon: me.longitude,
                                toLat: loc.latitude,
                                toLon: loc.longitude
                            )
                            let norm = min(1.0, max(0.12, log10(max(10.0, vec.distanceMeters)) / 4.0))
                            let rad = (vec.bearingDegrees - 90.0) * .pi / 180.0
                            let px = center.x + CGFloat(cos(rad)) * maxRadius * CGFloat(norm)
                            let py = center.y + CGFloat(sin(rad)) * maxRadius * CGFloat(norm)
                            let dotColor: Color = (pin.checkIn?.status == .sos || pin.checkIn?.status == .needHelp) ? .red : .green
                            let pinRect = CGRect(x: px - 6, y: py - 6, width: 12, height: 12)
                            ctx.fill(Path(ellipseIn: pinRect), with: .color(dotColor))
                        }
                    }
                    .frame(height: 210)

                    VStack {
                        Text(verbatim: "N")
                            .bitchatFont(size: 10, weight: .bold)
                            .foregroundColor(palette.secondary)
                        Spacer()
                        Text(verbatim: "S")
                            .bitchatFont(size: 10, weight: .bold)
                            .foregroundColor(palette.secondary)
                    }
                    .frame(height: 210)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: Self.radarAccessibilitySummary(pins: pins, ownCoordinate: ownCoordinate)))

                if let statusBanner {
                    Text(verbatim: statusBanner)
                        .bitchatFont(size: 11, weight: .medium)
                        .foregroundColor(palette.accent)
                }
            }
        }
    }

    private var quickActionsCard: some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 12) {
                Toggle(isOn: Binding(
                    get: { radarStore.isSharingLocation(for: group.groupID) },
                    set: { enabled in
                        if enabled {
                            broadcastCurrentPinIfAvailable()
                        } else {
                            Self.applyLocationSharingToggle(
                                false,
                                for: group.groupID,
                                radarStore: radarStore,
                                locationManager: locationManager
                            )
                            pendingPinBroadcast = false
                            locationManager.endLiveRefresh(owner: "crewRadar")
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "crew.radar.share_pin_title", defaultValue: "Share encrypted pin with crew", comment: "Toggle to broadcast encrypted GPS pin to group members"))
                            .bitchatFont(size: 13, weight: .semibold)
                        Text(
                            isStealthMode
                                ? String(localized: "crew.radar.stealth_disabled", defaultValue: "Disabled in Stealth Mode", comment: "Notice that crew location sharing is disabled in Stealth Mode")
                                : String(localized: "crew.radar.share_pin_subtitle", defaultValue: "End-to-end encrypted to this group only. Works offline over Bluetooth.", comment: "Subtitle explaining encrypted crew pin sharing")
                        )
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                    }
                }
                .disabled(isStealthMode)

                if Self.showsLocationPermissionDeniedNotice(
                    isStealthMode: isStealthMode,
                    permissionState: locationManager.permissionState
                ) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(Self.permissionDeniedStatus)
                            .bitchatFont(size: 11)
                            .foregroundColor(palette.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(String(localized: "location_channels.action.open_settings"), action: SystemSettings.location.open)
                            .buttonStyle(.plain)
                            .bitchatFont(size: 12, weight: .semibold)
                            .foregroundColor(palette.accent)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        broadcastCurrentPinIfAvailable()
                    } label: {
                        Label(
                            String(localized: "crew.radar.ping_now", defaultValue: "Update Pin", comment: "Button to immediately broadcast an encrypted location pin to the crew"),
                            systemImage: "location.fill"
                        )
                        .bitchatFont(size: 12, weight: .semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(palette.accent.opacity(0.15))
                        .foregroundColor(palette.accent)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .disabled(isStealthMode)

                    Button {
                        onOpenWalkieTalkie()
                        dismiss()
                    } label: {
                        Label(
                            String(localized: "crew.radar.walkie_talkie", defaultValue: "Walkie-Talkie", comment: "Button to jump from Crew Radar straight into group push-to-talk"),
                            systemImage: "radio"
                        )
                        .bitchatFont(size: 12, weight: .semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(palette.accentBlue.opacity(0.15))
                        .foregroundColor(palette.accentBlue)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }

                if let crewInviteURL {
                    Button {
                        ClipboardHelper.copy(crewInviteURL.absoluteString)
                        showInviteCopied = true
                        statusBanner = String(localized: "crew.invite.copied", defaultValue: "Crew invite link copied", comment: "Confirmation after copying a Crew invite link")
                    } label: {
                        Label(
                            showInviteCopied
                                ? String(localized: "crew.invite.copied", defaultValue: "Crew invite link copied", comment: "Confirmation after copying a Crew invite link")
                                : String(localized: "crew.invite.copy_link", defaultValue: "Copy Crew Invite Link", comment: "Button to copy the universal Crew invite link"),
                            systemImage: "qrcode"
                        )
                        .bitchatFont(size: 12, weight: .semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(palette.secondary.opacity(0.14))
                        .foregroundColor(palette.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var checkInCard: some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "crew.checkin.title", defaultValue: "Quick Check-In", comment: "Section header for structured Crew check-in buttons"))
                    .bitchatFont(size: 13, weight: .semibold)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    checkInButton(.safe, label: String(localized: "crew.checkin.safe", defaultValue: "I'm Safe", comment: "Crew check-in button for safe status"), tint: .green)
                    checkInButton(.moving, label: String(localized: "crew.checkin.moving", defaultValue: "Moving", comment: "Crew check-in button for moving status"), tint: palette.accentBlue)
                    checkInButton(.atMeetup, label: String(localized: "crew.checkin.meetup", defaultValue: "At Meetup", comment: "Crew check-in button for meetup status"), tint: palette.accent)
                    checkInButton(.sos, label: String(localized: "crew.checkin.sos", defaultValue: "Need Help / SOS", comment: "Crew check-in button for SOS emergency status"), tint: .red)
                }
            }
        }
    }

    private func checkInButton(_ status: CrewCheckInStatus, label: String, tint: Color) -> some View {
        Button {
            if Self.requiresConfirmation(for: status) {
                pendingSOSLabel = label
                showSOSConfirmation = true
            } else {
                sendCheckIn(status, label: label)
            }
        } label: {
            Text(verbatim: "\(status.emoji) \(label)")
                .bitchatFont(size: 12, weight: .semibold)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(tint.opacity(0.16))
                .foregroundColor(tint)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    private func sendCheckIn(_ status: CrewCheckInStatus, label: String) {
        let beacon = currentBeaconIfSharing()
        onSendCheckIn(status, beacon, showStatus { Self.checkInBanner("\(status.emoji) \(label)", for: $0) })
    }

    /// Shows each status of the send that starts now, until something newer
    /// takes over the banner.
    private func showStatus(
        _ text: @escaping @MainActor @Sendable (DeliveryStatus) -> String
    ) -> GroupMessageDelivery.StatusHandler {
        sendCount += 1
        let send = sendCount
        var shown: String?
        return { status in
            guard Self.acceptsStatus(ofSend: send, latestSend: sendCount, shown: shown, banner: statusBanner) else {
                return
            }
            shown = text(status)
            statusBanner = shown
        }
    }

    private func crewMembersCard(pins: [CrewMemberPin]) -> some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "crew.radar.pins_title", defaultValue: "Active Crew Pins", comment: "Section header listing crew members sharing pins or check-ins"))
                    .bitchatFont(size: 13, weight: .semibold)

                if pins.isEmpty {
                    Text(String(localized: "crew.radar.empty", defaultValue: "No crew pins yet. Members who tap Update Pin or Check-In appear here.", comment: "Empty state text when no crew members have shared pins"))
                        .bitchatFont(size: 12)
                        .foregroundColor(palette.secondary)
                } else {
                    ForEach(pins) { pin in
                        HStack(spacing: 10) {
                            Text(verbatim: pin.checkIn?.status.emoji ?? "📍")
                                .font(.bitchatSystem(size: 16))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: pin.nickname)
                                    .bitchatFont(size: 13, weight: .semibold)
                                Text(verbatim: detailLine(for: pin))
                                    .bitchatFont(size: 11)
                                    .foregroundColor(palette.secondary)
                            }
                            Spacer()
                            if let battery = pin.location?.batteryPercent ?? pin.checkIn?.batteryPercent {
                                Text(verbatim: "\(battery)%")
                                    .bitchatFont(size: 11, weight: .medium)
                                    .foregroundColor(battery <= 20 ? .red : palette.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    private func detailLine(for pin: CrewMemberPin) -> String {
        var parts: [String] = []
        if let uwbSample = radarStore.activeUWBSample(forFingerprint: pin.memberFingerprint) {
            if let dir = uwbSample.direction {
                let deg = Int(dir.azimuthDegrees.rounded())
                parts.append("UWB \(uwbSample.formattedDistance) (\(deg)°)")
            } else {
                parts.append("UWB \(uwbSample.formattedDistance)")
            }
        }
        if let loc = pin.location, let me = ownCoordinate {
            let vec = CrewRadarStore.relativeVector(
                fromLat: me.latitude,
                fromLon: me.longitude,
                toLat: loc.latitude,
                toLon: loc.longitude
            )
            parts.append("\(vec.formattedDistance) \(vec.cardinalDirection)")
        } else if pin.location != nil {
            parts.append(String(localized: "crew.radar.gps_pin", defaultValue: "GPS pin", comment: "Short label indicating a crew member shared a GPS location pin when distance cannot be computed"))
        }
        if let checkIn = pin.checkIn {
            parts.append("\(checkIn.status.emoji) \(Self.localizedCheckInLabel(for: checkIn.status))")
        }
        return parts.joined(separator: " · ")
    }

    private static func localizedCheckInLabel(for status: CrewCheckInStatus) -> String {
        switch status {
        case .safe:
            return String(localized: "crew.checkin.safe", defaultValue: "I'm Safe", comment: "Crew check-in button for safe status")
        case .moving:
            return String(localized: "crew.checkin.moving", defaultValue: "Moving", comment: "Crew check-in button for moving status")
        case .atMeetup:
            return String(localized: "crew.checkin.meetup", defaultValue: "At Meetup", comment: "Crew check-in button for meetup status")
        case .needHelp, .sos:
            return String(localized: "crew.checkin.sos", defaultValue: "Need Help / SOS", comment: "Crew check-in button for SOS emergency status")
        }
    }

    private func currentBeaconIfSharing(
        maxAge: TimeInterval = LocationStateManager.maxCrewFixAgeSeconds
    ) -> CrewLocationBeacon? {
        guard !isStealthMode,
              radarStore.isSharingLocation(for: group.groupID),
              let fix = locationManager.freshCrewCoordinate(maxAge: maxAge) else {
            return nil
        }
        let acc = UInt16(min(65_535, max(1, Int(fix.accuracyMeters))))
        return CrewLocationBeacon(
            latitude: fix.coordinate.latitude,
            longitude: fix.coordinate.longitude,
            accuracyMeters: acc,
            headingDegrees: nil,
            batteryPercent: Self.currentBatteryPercent(),
            ttlSeconds: 1800
        )
    }

    private func broadcastCurrentPinIfAvailable() {
        let initialOutcome = Self.resolvePinBroadcast(
            isStealthMode: isStealthMode,
            permissionState: locationManager.permissionState,
            hasFreshBeacon: false
        )
        switch initialOutcome {
        case .disabledInStealth:
            return
        case .permissionDenied:
            pendingPinBroadcast = false
            Self.applyLocationSharingToggle(
                false,
                for: group.groupID,
                radarStore: radarStore,
                locationManager: locationManager
            )
            locationManager.endLiveRefresh(owner: "crewRadar")
            statusBanner = Self.permissionDeniedStatus
            return
        case .sendImmediately, .waitForFix:
            break
        }

        if !radarStore.isSharingLocation(for: group.groupID) {
            radarStore.setLocationSharing(true, for: group.groupID)
        }
        pinRequestCount += 1
        locationManager.setCrewCoordinateCaptureEnabled(true)
        locationManager.enableLocationChannels()
        locationManager.beginLiveRefresh(owner: "crewRadar")
        locationManager.refreshChannels()
        // Only broadcast immediately if we already have a fix from the last 10 seconds;
        // otherwise wait for CoreLocation to deliver a fresh fix and auto-send on arrival.
        let freshBeacon = currentBeaconIfSharing(maxAge: 10)
        switch Self.resolvePinBroadcast(
            isStealthMode: isStealthMode,
            permissionState: locationManager.permissionState,
            hasFreshBeacon: freshBeacon != nil
        ) {
        case .disabledInStealth:
            pendingPinBroadcast = false
        case .permissionDenied:
            pendingPinBroadcast = false
            Self.applyLocationSharingToggle(
                false,
                for: group.groupID,
                radarStore: radarStore,
                locationManager: locationManager
            )
            locationManager.endLiveRefresh(owner: "crewRadar")
            statusBanner = Self.permissionDeniedStatus
        case .sendImmediately:
            guard let beacon = freshBeacon else { return }
            pendingPinBroadcast = false
            onSendLocationBeacon(beacon, showStatus { Self.pinBanner(for: $0) })
        case .waitForFix:
            pendingPinBroadcast = true
            statusBanner = Self.acquiringGPSStatus
        }
    }

    private static func currentBatteryPercent() -> UInt8? {
        #if os(iOS)
        let prev = UIDevice.current.isBatteryMonitoringEnabled
        UIDevice.current.isBatteryMonitoringEnabled = true
        let level = UIDevice.current.batteryLevel
        if !prev { UIDevice.current.isBatteryMonitoringEnabled = false }
        guard level >= 0 else { return nil }
        return UInt8(min(100, max(0, Int((level * 100).rounded()))))
        #else
        return nil
        #endif
    }
}
