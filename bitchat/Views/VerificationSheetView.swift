//
// VerificationSheetView.swift
// bitchat
//

import BitFoundation
import SwiftUI

// Combined sheet: shows my QR by default with a button to scan instead
struct VerificationSheetView: View {
    @Environment(VerificationModel.self) private var verificationModel
    @Environment(\.appViewServices) private var viewServices
    @Environment(\.contentFlexLayout) private var flexLayout
    @Binding var isPresented: Bool
    @State private var showingScanner = false
    @State private var didConfirmUWBVerification = false
    @ThemedPalette private var palette

    private var uwbService: UWBRangingService { viewServices.triBandRadioCoordinator.uwbService }

    private var accentColor: Color { palette.accent }
    private var boxColor: Color { palette.secondary.opacity(0.1) }

    var body: some View {
        Group {
            if let flex = flexLayout {
                // Flex / Tabletop posture: QR or camera faces outward on the
                // upper half above the crease; verification controls sit flat
                // on the lower half.
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        sheetHeader
                        ScrollView {
                            qrOrScannerContent
                                .padding(16)
                                .frame(maxWidth: .infinity)
                        }
                        .scrollDismissesKeyboard(.interactively)
                    }
                    .frame(height: flex.topHeight)

                    ContentRowGap(height: flex.gapHeight)

                    VStack {
                        Spacer(minLength: 8)
                        verificationControls
                        Spacer(minLength: 8)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: flex.bottomHeight)
                }
            } else {
                VStack(spacing: 0) {
                    sheetHeader

                    ScrollView {
                        VStack(spacing: 16) {
                            qrOrScannerContent
                            verificationControls
                        }
                        .padding(16)
                        .frame(maxWidth: 460)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 500)
        #endif
        .themedSheetBackground()
        .onDisappear {
            showingScanner = false
            if Self.shouldCancelProximityVerificationOnDismiss(didConfirmInSheet: didConfirmUWBVerification) {
                uwbService.cancelProximityVerification()
            }
            didConfirmUWBVerification = false
        }
    }

    private var sheetHeader: some View {
        ThemedSheetHeader(
            title: String(localized: "verification.sheet.title", defaultValue: "Verify Identity", comment: "Title for the verification QR sheet"),
            onClose: {
                showingScanner = false
                isPresented = false
            }
        )
    }

    @ViewBuilder
    private var qrOrScannerContent: some View {
        if showingScanner {
            VStack(alignment: .leading, spacing: 12) {
                Text(String(localized: "verification.scan.prompt_friend"))
                    .bitchatFont(size: 16, weight: .bold)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .foregroundColor(accentColor)
                QRScanView(isActive: showingScanner, onSuccess: {
                    showingScanner = false
                })
                    .environment(verificationModel)
                    .frame(minHeight: 280)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .padding()
            .frame(maxWidth: .infinity)
            .background(boxColor)
            .cornerRadius(8)
        } else {
            MyQRView(qrString: verificationModel.myQRString())
        }
    }

    private var verificationControls: some View {
        VStack(spacing: 10) {
            if showingScanner {
                Button(action: { showingScanner = false }) {
                    Label(
                        String(
                            localized: "verification.action.show_my_qr",
                            defaultValue: "Show my QR",
                            comment: "Button label to display the user's own verification QR code"
                        ),
                        systemImage: "qrcode"
                    )
                        .bitchatFont(size: 13)
                }
                .buttonStyle(.bordered)
            } else {
                Button(action: { showingScanner = true }) {
                    Label(
                        String(
                            localized: "verification.action.scan_qr",
                            defaultValue: "Scan someone else's QR",
                            comment: "Button label to open the QR scanner to verify another person"
                        ),
                        systemImage: "camera.viewfinder"
                    )
                        .bitchatFont(size: 13, weight: .medium)
                }
                .buttonStyle(.bordered)
                .tint(.gray)
            }

            // Band 1: Speed-of-light UWB "Point to Verify" when a peer is
            // selected, unverified, local UWB hardware is active, and the peer
            // advertises `.uwbRanging` — or when an active UWB verification
            // session is already underway (including when opened from #mesh or
            // Chats with `selectedPeerID == nil`).
            if let uwbPeerID = Self.resolvedUWBVerificationPeerID(
                selectedPeerID: verificationModel.selectedPeerID,
                verificationState: uwbService.verificationState,
                isHardwareActive: uwbService.shouldAdvertiseCapability,
                resolveUWBPeerID: { verificationModel.uwbPeerID(for: $0) },
                isPeerVerified: { verificationModel.isVerified(peerID: $0) },
                peerSupportsUWB: { verificationModel.peerSupportsUWB(for: $0) }
            ) {
                uwbProximityVerificationCard(for: uwbPeerID)
            }

            // Optional: Remove verification for selected peer (if verified)
            if let peerID = verificationModel.selectedPeerID,
               verificationModel.isVerified(peerID: peerID) {
                Button(action: { verificationModel.unverifyFingerprint(for: peerID) }) {
                    Label(
                        String(
                            localized: "fingerprint.action.remove_verification",
                            defaultValue: "Remove verification",
                            comment: "Button to remove verification"
                        ),
                        systemImage: "minus.circle"
                    )
                        .bitchatFont(size: 12)
                }
                .buttonStyle(.bordered)
                .tint(.gray)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func uwbProximityVerificationCard(for peerID: PeerID) -> some View {
        let targetPeer = peerID.toShort()
        let activeState: UWBProximityVerificationState = {
            switch uwbService.verificationState {
            case .awaitingToken(let activePeer),
                 .ranging(let activePeer, _, _, _),
                 .readyToConfirm(let activePeer, _, _, _):
                return activePeer == targetPeer ? uwbService.verificationState : .idle
            case .idle, .failed:
                return uwbService.verificationState
            }
        }()

        VStack(spacing: 8) {
            switch activeState {
            case .idle, .failed:
                Button {
                    _ = uwbService.startProximityVerification(with: peerID)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "dot.radiowaves.right")
                        Text(String(
                            localized: "verification.uwb.action.point_to_verify",
                            defaultValue: "Point to Verify (UWB)",
                            comment: "Button to start Ultra Wideband physical proximity verification"
                        ))
                    }
                    .bitchatFont(size: 13, weight: .semibold)
                }
                .buttonStyle(.bordered)
                .tint(.cyan)

                if case .failed(let reason) = activeState {
                    Text(verbatim: reason)
                        .bitchatFont(size: 11)
                        .foregroundColor(.orange)
                        .multilineTextAlignment(.center)
                }

            case .awaitingToken:
                HStack(spacing: 8) {
                    ProgressView()
                    Text(String(
                        localized: "verification.uwb.status.exchanging_token",
                        defaultValue: "Exchanging encrypted UWB token…",
                        comment: "Status shown while exchanging Noise-encrypted UWB discovery tokens"
                    ))
                        .bitchatFont(size: 12)
                        .foregroundColor(palette.secondary)
                }
                Button {
                    uwbService.cancelProximityVerification()
                } label: {
                    Text(String(
                        localized: "verification.uwb.action.cancel",
                        defaultValue: "Cancel UWB",
                        comment: "Button to cancel an in-progress UWB proximity verification"
                    ))
                        .bitchatFont(size: 11)
                }
                .buttonStyle(.plain)
                .foregroundColor(palette.secondary)

            case let .ranging(_, distanceMeters, closeCount, required):
                VStack(spacing: 4) {
                    let distLabel: String = distanceMeters.map { d in
                        d < 1.0 ? "\(max(1, Int((d * 100.0).rounded()))) cm" : String(format: "%.2f m", locale: .current, d)
                    } ?? String(
                        localized: "verification.uwb.status.locating",
                        defaultValue: "Locating…",
                        comment: "Placeholder distance label while UWB ranging is acquiring a fix"
                    )
                    Text(verbatim: String(
                        format: String(
                            localized: "verification.uwb.status.hold_within",
                            defaultValue: "Hold phones within 35 cm · %@",
                            comment: "Instruction during UWB proximity verification with live distance placeholder"
                        ),
                        locale: .current,
                        distLabel
                    ))
                        .bitchatFont(size: 12, weight: .semibold)
                        .foregroundColor(.cyan)
                    Text(verbatim: String(
                        format: String(
                            localized: "verification.uwb.status.tof_lock",
                            defaultValue: "Time-of-flight lock: %1$lld/%2$lld",
                            comment: "Progress indicator for consecutive close UWB readings: 1=current count, 2=required count"
                        ),
                        locale: .current,
                        closeCount,
                        required
                    ))
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                }
                Button {
                    uwbService.cancelProximityVerification()
                } label: {
                    Text(String(
                        localized: "verification.uwb.action.cancel",
                        defaultValue: "Cancel UWB",
                        comment: "Button to cancel an in-progress UWB proximity verification"
                    ))
                        .bitchatFont(size: 11)
                }
                .buttonStyle(.plain)
                .foregroundColor(palette.secondary)

            case let .readyToConfirm(_, fingerprint, distanceMeters, sasCode):
                let cm = max(1, Int((distanceMeters * 100.0).rounded()))
                VStack(spacing: 6) {
                    Text(verbatim: String(
                        format: String(
                            localized: "verification.uwb.status.proximity_proven",
                            defaultValue: "Physical Proximity Proven (%lld cm)",
                            comment: "Header shown after UWB verifies physical proximity at the given distance in centimeters"
                        ),
                        locale: .current,
                        cm
                    ))
                        .bitchatFont(size: 12, weight: .bold)
                        .foregroundColor(.green)
                    Text(String(
                        localized: "verification.uwb.status.confirm_both_screens",
                        defaultValue: "Confirm both screens show:",
                        comment: "Prompt asking users to compare the 6-digit SAS code on both phones"
                    ))
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                    Text(verbatim: sasCode)
                        .font(.bitchatSystem(size: 26, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(Color.green.opacity(0.14))
                        .cornerRadius(8)
                    Text(verbatim: String(
                        format: String(
                            localized: "verification.uwb.status.key_prefix",
                            defaultValue: "Key: %@…",
                            comment: "Label showing the peer's truncated cryptographic fingerprint prefix"
                        ),
                        locale: .current,
                        String(fingerprint.prefix(16))
                    ))
                        .bitchatFont(size: 10)
                        .foregroundColor(palette.secondary)
                    HStack(spacing: 10) {
                        Button {
                            uwbService.cancelProximityVerification()
                        } label: {
                            Text(String(
                                localized: "verification.uwb.action.mismatch",
                                defaultValue: "Mismatch",
                                comment: "Button to reject UWB proximity verification when SAS codes do not match"
                            ))
                                .bitchatFont(size: 12)
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        Button {
                            if viewServices.triBandRadioCoordinator.confirmUWBProximityVerification(confirmedSASCode: sasCode) {
                                didConfirmUWBVerification = true
                                isPresented = false
                            }
                        } label: {
                            Text(String(
                                localized: "verification.uwb.action.codes_match",
                                defaultValue: "Codes Match · Verify",
                                comment: "Button to confirm matching SAS codes and mark the peer verified"
                            ))
                                .bitchatFont(size: 13, weight: .semibold)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(boxColor)
        .cornerRadius(8)
        .onAppear {
            uwbService.setProximityVerifySheetPeer(peerID)
        }
        .onDisappear {
            uwbService.clearProximityVerifySheetPeer(peerID)
        }
    }

    static func shouldCancelProximityVerificationOnDismiss(didConfirmInSheet: Bool) -> Bool {
        !didConfirmInSheet
    }

    static func resolvedUWBVerificationPeerID(
        selectedPeerID: PeerID?,
        verificationState: UWBProximityVerificationState,
        isHardwareActive: Bool,
        resolveUWBPeerID: (PeerID) -> PeerID = { $0.toShort() },
        isPeerVerified: (PeerID) -> Bool,
        peerSupportsUWB: (PeerID) -> Bool = { _ in true }
    ) -> PeerID? {
        guard isHardwareActive else { return nil }
        let activeVerificationPeer: PeerID? = {
            switch verificationState {
            case .awaitingToken(let activePeer),
                 .ranging(let activePeer, _, _, _),
                 .readyToConfirm(let activePeer, _, _, _):
                return activePeer
            case .idle, .failed:
                return nil
            }
        }()
        if let selectedPeerID {
            let targetPeer = resolveUWBPeerID(selectedPeerID)
            if case .readyToConfirm(targetPeer, _, _, _) = verificationState {
                return targetPeer
            }
            guard !isPeerVerified(selectedPeerID) else { return nil }
            if peerSupportsUWB(selectedPeerID) {
                return targetPeer
            }
            return activeVerificationPeer == targetPeer ? targetPeer : nil
        }
        guard let activePeer = activeVerificationPeer else { return nil }
        if case .readyToConfirm = verificationState {
            return activePeer
        }
        return isPeerVerified(activePeer) ? nil : activePeer
    }
}
