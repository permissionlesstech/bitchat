//
// ConnectivityStatusBanner.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CoreBluetooth
import SwiftUI
import Tor

/// Transient Tor bootstrap or recovery state surfaced as a subtle,
/// self-dismissing banner on internet-dependent screens rather than
/// permanent chat timeline messages.
enum TorTransientStatus: Equatable {
    case starting
    case restarting

    var connectivityIssue: ConnectivityIssue {
        switch self {
        case .starting: return .torStarting
        case .restarting: return .torRestarting
        }
    }
}

/// The connectivity state a banner should surface, in priority order. Bluetooth
/// outranks tor: without the radio the app's core promise (mesh) is dead,
/// while a tor stall or reconnect only pauses internet features.
enum ConnectivityIssue: Equatable {
    case panicWipeBlocked
    case bluetoothOff
    case bluetoothDenied
    case bluetoothUnsupported
    case torBlocked
    case torStarting
    case torRestarting

    /// True for informational, self-dismissing progress states rather than
    /// degraded error conditions.
    var isTransient: Bool {
        self == .torStarting || self == .torRestarting
    }

    /// Pure resolution so the banner's priority logic is testable without a
    /// view. `.unknown`/`.resetting` deliberately resolve to nil — the radio
    /// is still starting and a flash of "bluetooth is off" at launch would
    /// be the same false signal this banner exists to prevent.
    ///
    /// Pass `torTransientStatus` only on internet-dependent views (geochats,
    /// Places, Nostr-routed DMs) so mesh-only screens never churn during
    /// routine Tor reconnects.
    static func resolve(
        bluetoothState: CBManagerState,
        torBlocked: Bool,
        torTransientStatus: TorTransientStatus? = nil
    ) -> ConnectivityIssue? {
        switch bluetoothState {
        case .poweredOff: return .bluetoothOff
        case .unauthorized: return .bluetoothDenied
        case .unsupported: return .bluetoothUnsupported
        case .poweredOn, .unknown, .resetting: break
        @unknown default: break
        }
        return resolveTorOnly(torBlocked: torBlocked, torTransientStatus: torTransientStatus)
    }

    /// Tor-only resolution for views whose connectivity banner ignores BLE.
    static func resolveTorOnly(
        torBlocked: Bool,
        torTransientStatus: TorTransientStatus?
    ) -> ConnectivityIssue? {
        if torBlocked { return .torBlocked }
        return torTransientStatus?.connectivityIssue
    }

    /// Issue for the people sheet's mirrored banner. An open DM or hybrid group
    /// that routes over Nostr shows its own Tor banner, so the sheet leaves Tor
    /// out then and a blocked Tor shows once, not twice.
    static func resolveForPeopleSheet(
        bluetoothState: CBManagerState,
        torBlocked: Bool,
        openChatRoutesOverNostr: Bool
    ) -> ConnectivityIssue? {
        resolve(
            bluetoothState: bluetoothState,
            torBlocked: torBlocked && !openChatRoutesOverNostr
        )
    }
}

/// Tap behavior associated with a `ConnectivityIssue`.
enum ConnectivityBannerAction: Equatable {
    case openSettings(SystemSettings)
    case retryTor
    case none

    static func resolve(for issue: ConnectivityIssue) -> ConnectivityBannerAction {
        switch issue {
        case .bluetoothOff: return .openSettings(.bluetoothPower)
        case .bluetoothDenied: return .openSettings(.bluetooth)
        case .torBlocked: return .retryTor
        case .panicWipeBlocked, .bluetoothUnsupported, .torStarting, .torRestarting: return .none
        }
    }
}

/// Compact banner or floating status pill for degraded connectivity, incomplete
/// panic wipes, or transient Tor startup/reconnect progress.
struct ConnectivityStatusBanner: View {
    let issue: ConnectivityIssue
    /// Set `true` when the parent container already applies card-aligned
    /// horizontal padding (for example inside `PlacesTabView`'s padded scroll stack).
    var isInset: Bool = false
    var onRetryTor: (() -> Void)? = nil
    @Environment(\.appViewServices) private var viewServices
    @Environment(\.appTheme) private var theme
    @ThemedPalette private var palette

    private var iconName: String? {
        switch issue {
        case .panicWipeBlocked:
            return "exclamationmark.triangle.fill"
        case .torBlocked:
            return "network.slash"
        case .bluetoothOff, .bluetoothDenied, .bluetoothUnsupported:
            return "antenna.radiowaves.left.and.right.slash"
        case .torStarting, .torRestarting:
            return nil
        }
    }

    private var message: String {
        switch issue {
        case .panicWipeBlocked:
            return String(
                localized: "content.banner.panic_blocked",
                defaultValue: "wipe incomplete — some data may remain. quit and reopen bitchat to retry.",
                comment: "Banner shown when a panic wipe did not fully commit; relaunching the app retries the wipe"
            )
        case .bluetoothOff:
            return String(
                localized: "content.banner.bluetooth_off",
                defaultValue: "bluetooth is off — nobody nearby can reach you. tap to fix.",
                comment: "Persistent banner while Bluetooth is switched off; tapping opens system settings"
            )
        case .bluetoothDenied:
            return String(
                localized: "content.banner.bluetooth_denied",
                defaultValue: "bluetooth access denied — mesh is offline. tap to open settings.",
                comment: "Persistent banner while Bluetooth permission is denied; tapping opens system settings"
            )
        case .bluetoothUnsupported:
            return String(
                localized: "content.banner.bluetooth_unsupported",
                defaultValue: "no bluetooth on this device — mesh is unavailable. location channels still work over the internet.",
                comment: "Persistent banner on devices without Bluetooth support"
            )
        case .torBlocked:
            return String(
                localized: "content.banner.tor_blocked",
                defaultValue: "tor can't connect — internet features are paused. mesh still works.",
                comment: "Persistent banner while Tor bootstrap has stalled, likely because the network blocks it"
            )
        case .torStarting:
            return String(
                localized: "system.tor.starting",
                defaultValue: "Starting Tor…",
                comment: "Transient pill while Tor is starting"
            )
        case .torRestarting:
            return String(
                localized: "system.tor.restarting",
                defaultValue: "Restarting Tor…",
                comment: "Transient pill while Tor is restarting"
            )
        }
    }

    /// Bluetooth problems deep-link to where the fix actually lives —
    /// powered-off goes to the radio controls, denied to the privacy
    /// permission pane. A Tor stall lets the user retry bootstrap in place.
    private var bannerAction: ConnectivityBannerAction {
        ConnectivityBannerAction.resolve(for: issue)
    }

    var body: some View {
        Group {
            switch bannerAction {
            case .openSettings(let destination):
                Button(action: { destination.open() }) {
                    label
                }
                .buttonStyle(.plain)
            case .retryTor:
                Button(action: {
                    if let onRetryTor {
                        onRetryTor()
                    } else {
                        viewServices.torManager.retryBootstrap()
                    }
                }) {
                    label
                }
                .buttonStyle(.plain)
            case .none:
                label
            }
        }
    }

    @ViewBuilder
    private var label: some View {
        Group {
            if issue.isTransient {
                transientPill
            } else {
                alertBanner
            }
        }
        .padding(.horizontal, isInset ? 0 : 14)
        .padding(.vertical, isInset ? 0 : 6)
        .accessibilityElement(children: .combine)
    }

    private var transientPill: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.mini)
                #if os(iOS)
                .tint(palette.secondary)
                #endif
            Text(message)
                .bitchatFont(size: 12, weight: .medium)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundColor(palette.primary.opacity(0.85))
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .themedStatusPill()
        .frame(maxWidth: .infinity)
    }

    private var alertBanner: some View {
        let shape = RoundedRectangle(cornerRadius: palette.cardRadius, style: .continuous)
        return HStack(alignment: .center, spacing: 8) {
            if let iconName {
                Image(systemName: iconName)
                    .bitchatFont(size: 13, weight: .semibold)
            }
            Text(message)
                .bitchatFont(size: 12, weight: .medium)
                .fixedSize(horizontal: false, vertical: true)
            if bannerAction == .retryTor {
                Spacer(minLength: 6)
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                        .bitchatFont(size: 10, weight: .semibold)
                    Text(
                        String(
                            localized: "location_notes.action.retry",
                            defaultValue: "Retry",
                            comment: "Button label to retry connecting"
                        )
                    )
                    .bitchatFont(size: 12, weight: .semibold)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(palette.alertRed.opacity(0.16))
                .clipShape(Capsule())
                .fixedSize()
            }
        }
        .foregroundColor(palette.alertRed)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background {
            if theme.usesGlassChrome {
                shape
                    .fill(.ultraThinMaterial)
                    .overlay(shape.fill(palette.alertRed.opacity(0.12)))
            } else {
                shape.fill(palette.alertRed.opacity(0.12))
            }
        }
        .overlay(
            shape.stroke(palette.alertRed.opacity(0.28), lineWidth: 1)
        )
        .clipShape(shape)
    }
}
