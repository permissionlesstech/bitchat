//
// PaymentChipView.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct PaymentChipView: View {
    enum PaymentType {
        case cashu(String)
        case lightning(String)

        private static let cashuAllowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))

        private static func cashuURL(from link: String) -> URL? {
            if let url = URL(string: link), url.scheme != nil {
                return url
            }
            let enc = link.addingPercentEncoding(withAllowedCharacters: cashuAllowedCharacters) ?? link
            return URL(string: "cashu:\(enc)")
        }

        var url: URL? {
            switch self {
            case .cashu(let link):
                return Self.cashuURL(from: link)
            case .lightning(let link):
                return URL(string: link)
            }
        }

        /// The bare `cashuA…`/`cashuB…` bearer string, when this is a Cashu chip.
        var cashuToken: String? {
            if case .cashu(let link) = self {
                return CashuTokenDecoder.bareToken(from: link)
            }
            return nil
        }

        /// Web fallback for redemption when no wallet handles `cashu:` URLs.
        /// The token only reaches the site the user's browser loads; the app
        /// itself never contacts a mint.
        var cashuWebRedeemURL: URL? {
            guard let token = cashuToken,
                  let enc = token.addingPercentEncoding(withAllowedCharacters: Self.cashuAllowedCharacters) else {
                return nil
            }
            return URL(string: "https://redeem.cashu.me/?token=\(enc)")
        }

        var emoji: String {
            switch self {
            case .cashu:        "🥜"
            case .lightning:    "⚡"
            }
        }

        var label: String {
            switch self {
            case .cashu:
                String(localized: "content.payment.cashu", comment: "Label for Cashu payment chip")
            case .lightning:
                String(localized: "content.payment.lightning", comment: "Label for Lightning payment chip")
            }
        }
    }

    let paymentType: PaymentType
    /// True on the sender's own message: its proofs are still pending in the
    /// sender's wallet, so a claim there would take the payment back.
    let isOwnMessage: Bool
    /// Decoded once at construction; tokens are capped in size so this is
    /// cheap, and rows re-render often enough that lazy decode in `body`
    /// would just repeat the work.
    private let cashuInfo: CashuTokenDecoder.TokenInfo?
    /// Pre-stripped bare `cashuA…`/`cashuB…` token computed once in `init`
    /// instead of re-parsing the URI wrapper 4–5× per SwiftUI render pass.
    private let bareCashuToken: String?

    init(paymentType: PaymentType, isOwnMessage: Bool = false) {
        self.paymentType = paymentType
        self.isOwnMessage = isOwnMessage
        if case .cashu(let link) = paymentType {
            self.cashuInfo = CashuTokenDecoder.decode(link)
            self.bareCashuToken = CashuTokenDecoder.bareToken(from: link)
        } else {
            self.cashuInfo = nil
            self.bareCashuToken = nil
        }
    }

    var body: some View {
        switch paymentType {
        case .cashu:
            CashuPaymentChipBody(
                paymentType: paymentType,
                isOwnMessage: isOwnMessage,
                cashuInfo: cashuInfo,
                bareCashuToken: bareCashuToken
            )
        case .lightning:
            LightningPaymentChipBody(paymentType: paymentType)
        }
    }

    static func buildAccessibilityText(
        typeLabel: String,
        primaryLabel: String,
        memo: String?,
        isClaiming: Bool,
        claimStatus: String?,
        claimError: String?,
        isAlreadyClaimed: Bool,
        isPendingOfflineSwap: Bool = false,
        isClaimableCashu: Bool
    ) -> String {
        var parts: [String] = ["\(typeLabel): \(primaryLabel)"]
        if let memo, !memo.isEmpty {
            parts.append(memo)
        }
        if isClaiming {
            parts.append("Claiming")
        } else if let claimError, !claimError.isEmpty {
            parts.append("Error: \(claimError)")
        } else if let claimStatus, !claimStatus.isEmpty {
            parts.append(claimStatus)
        } else if isPendingOfflineSwap {
            parts.append("Saved offline, pending swap")
        } else if isAlreadyClaimed {
            parts.append(
                String(
                    localized: "cashu.chip.claimed",
                    defaultValue: "Claimed in pocket wallet",
                    comment: "Status shown on a Cashu payment chip after claiming into the built-in wallet"
                )
            )
        } else if isClaimableCashu {
            parts.append(
                String(
                    localized: "cashu.chip.claim_action",
                    defaultValue: "Claim",
                    comment: "Short button label on a Cashu chip to claim into the built-in pocket wallet"
                )
            )
        }
        return parts.joined(separator: ", ")
    }

    /// Whether a tap claims the token into the built-in wallet. Never on the
    /// sender's own chip, where a claim would silently cancel the payment, and
    /// never for a token the wallet already holds, claimed or still pending.
    static func offersClaim(hasCashuToken: Bool, isOwnMessage: Bool, isAlreadyClaimed: Bool) -> Bool {
        hasCashuToken && !isOwnMessage && !isAlreadyClaimed
    }

    /// The line a Cashu chip shows for a token the wallet holds. "Claimed" is only for
    /// value the mint has confirmed. A token that is saved but not yet swapped reads as
    /// pending, in the same words as its row in the wallet history.
    static func walletStatusText(_ status: CashuWalletStore.TokenClaimStatus) -> String? {
        switch status {
        case .unclaimed:
            return nil
        case .pending:
            return CashuWalletSheetView.historyStatusLabel(.pending)
        case .claimed:
            return String(localized: "cashu.chip.claimed", defaultValue: "Claimed in pocket wallet", comment: "Status shown on a Cashu payment chip after claiming into the built-in wallet")
        }
    }
}

/// Lightweight Lightning chip that does not subscribe to `CashuWalletStore.shared`,
/// so Cashu wallet syncs/swaps never invalidate Lightning chips in message history.
private struct LightningPaymentChipBody: View {
    @Environment(\.colorScheme) private var colorScheme
    #if os(iOS)
    @Environment(\.openURL) private var openURL
    #endif
    @ThemedPalette private var palette

    let paymentType: PaymentChipView.PaymentType

    private var fgColor: Color { palette.primary }
    private var bgColor: Color {
        palette.secondary.opacity(colorScheme == .dark ? 0.18 : 0.12)
    }
    private var border: Color { fgColor.opacity(0.25) }

    var body: some View {
        let label = paymentType.label
        Button {
            #if os(iOS)
            if let url = paymentType.url { openURL(url) }
            #else
            if let url = paymentType.url { NSWorkspace.shared.open(url) }
            #endif
        } label: {
            HStack(spacing: 6) {
                Text(paymentType.emoji)
                Text(label)
                    .bitchatFont(size: 12, weight: .semibold)
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 12)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(bgColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(border, lineWidth: 1)
            )
            .foregroundColor(fgColor)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: PaymentChipView.buildAccessibilityText(
            typeLabel: label,
            primaryLabel: label,
            memo: nil,
            isClaiming: false,
            claimStatus: nil,
            claimError: nil,
            isAlreadyClaimed: false,
            isPendingOfflineSwap: false,
            isClaimableCashu: false
        )))
    }
}

private struct CashuPaymentChipBody: View {
    @Environment(\.appViewServices) private var viewServices
    @Environment(\.colorScheme) private var colorScheme
    @ThemedPalette private var palette

    let paymentType: PaymentChipView.PaymentType
    let isOwnMessage: Bool
    let cashuInfo: CashuTokenDecoder.TokenInfo?
    let bareCashuToken: String?

    private enum ActiveAlert: Equatable {
        case webRedeem
        case untrustedMint([String])
    }

    private var wallet: CashuWalletStore { viewServices.cashuWalletStore }
    @State private var activeAlert: ActiveAlert?
    @State private var isClaiming = false
    @State private var claimStatusText: String?
    @State private var claimErrorText: String?

    private var activeAlertTitle: String {
        switch activeAlert {
        case .webRedeem, .none:
            return String(localized: "content.payment.redeem_web", comment: "Context menu action opening a Cashu token in the web redemption page")
        case .untrustedMint:
            return String(localized: "cashu.wallet.receive_title", defaultValue: "Claim Cashu Token", comment: "Section title for claiming a Cashu bearer token")
        }
    }

    private var walletStatus: CashuWalletStore.TokenClaimStatus {
        guard let token = bareCashuToken else { return .unclaimed }
        return wallet.tokenClaimStatus(token)
    }

    private var fgColor: Color { palette.primary }
    private var bgColor: Color {
        palette.secondary.opacity(colorScheme == .dark ? 0.18 : 0.12)
    }
    private var border: Color { fgColor.opacity(0.25) }

    /// "500 sat · mint.example.com", degrading to the generic label when the
    /// token didn't decode (V4 payloads we can't walk, malformed input…).
    private var primaryLabel: String {
        guard let info = cashuInfo else { return paymentType.label }
        var parts: [String] = []
        if let amount = info.displayAmount { parts.append(amount) }
        if let host = info.mintHost { parts.append(host) }
        return parts.isEmpty ? paymentType.label : parts.joined(separator: " · ")
    }

    private var memoLabel: String? { cashuInfo?.memo }

    var body: some View {
        let status = walletStatus
        let alreadyClaimed = status == .claimed
        let pendingOffline = status == .pending
        let inWallet = status != .unclaimed
        let label = primaryLabel
        Button {
            claimIntoNativeWallet(alreadyInWallet: inWallet)
        } label: {
            HStack(spacing: 6) {
                Text(paymentType.emoji)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                        .bitchatFont(size: 12, weight: .semibold)
                    if let statusLine = claimStatusText ?? claimErrorText ?? PaymentChipView.walletStatusText(status) {
                        Text(verbatim: statusLine)
                            .bitchatFont(size: 10, weight: .medium)
                            .foregroundColor(claimErrorText != nil ? .orange : palette.accent)
                            .lineLimit(1)
                    } else if let memoLabel {
                        Text(memoLabel)
                            .bitchatFont(size: 10)
                            .opacity(0.7)
                            .lineLimit(1)
                    }
                }
                if isClaiming {
                    ProgressView()
                        .controlSize(.mini)
                } else if PaymentChipView.offersClaim(hasCashuToken: bareCashuToken != nil, isOwnMessage: isOwnMessage, isAlreadyClaimed: inWallet) {
                    Text(String(localized: "cashu.chip.claim_action", defaultValue: "Claim", comment: "Short button label on a Cashu chip to claim into the built-in pocket wallet"))
                        .bitchatFont(size: 11, weight: .semibold)
                        .foregroundColor(palette.accent)
                } else if alreadyClaimed {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.bitchatSystem(size: 12))
                        .foregroundColor(palette.accent)
                } else if pendingOffline {
                    Image(systemName: "clock")
                        .font(.bitchatSystem(size: 12))
                        .foregroundColor(palette.accent)
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 12)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(bgColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(border, lineWidth: 1)
            )
            .foregroundColor(fgColor)
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let token = bareCashuToken {
                Button {
                    copyToPasteboard(token)
                } label: {
                    Label(String(localized: "content.payment.copy_token", comment: "Context menu action copying a Cashu token to the pasteboard"), systemImage: "doc.on.doc")
                }
                Button {
                    redeemCashu()
                } label: {
                    Label(String(localized: "content.payment.redeem_wallet", comment: "Context menu action opening a Cashu token in an ecash wallet app"), systemImage: "wallet.pass")
                }
                Button {
                    activeAlert = .webRedeem
                } label: {
                    Label(String(localized: "content.payment.redeem_web", comment: "Context menu action opening a Cashu token in the web redemption page"), systemImage: "safari")
                }
            }
        }
        .alert(
            activeAlertTitle,
            isPresented: Binding(
                get: { activeAlert != nil },
                set: { presented in
                    if !presented {
                        activeAlert = nil
                    }
                }
            )
        ) {
            switch activeAlert {
            case .webRedeem:
                if let token = bareCashuToken {
                    Button(String(localized: "content.payment.copy_token", comment: "Context menu action copying a Cashu token to the pasteboard")) {
                        copyToPasteboard(token)
                    }
                    Button(String(localized: "content.payment.redeem_web", comment: "Context menu action opening a Cashu token in the web redemption page")) {
                        if let webURL = paymentType.cashuWebRedeemURL {
                            openExternalURL(webURL)
                        }
                    }
                }
                Button(String(localized: "common.cancel", comment: "Cancel button"), role: .cancel) {}
            case .untrustedMint:
                Button(String(localized: "cashu.chip.claim_action", defaultValue: "Claim", comment: "Short button label on a Cashu chip to claim into the built-in pocket wallet")) {
                    activeAlert = nil
                    claimIntoNativeWallet(alreadyInWallet: walletStatus != .unclaimed, allowUntrustedMint: true)
                }
                Button(String(localized: "common.cancel", comment: "Cancel button"), role: .cancel) {
                    activeAlert = nil
                }
            case .none:
                Button(String(localized: "common.cancel", comment: "Cancel button"), role: .cancel) {}
            }
        } message: {
            switch activeAlert {
            case .webRedeem:
                Text(verbatim: "https://redeem.cashu.me")
            case .untrustedMint(let mintURLs):
                Text(verbatim: CashuWalletStore.untrustedMintAlertMessage(for: mintURLs))
            case .none:
                EmptyView()
            }
        }
        .accessibilityLabel(Text(verbatim: PaymentChipView.buildAccessibilityText(
            typeLabel: paymentType.label,
            primaryLabel: label,
            memo: memoLabel,
            isClaiming: isClaiming,
            claimStatus: claimStatusText,
            claimError: claimErrorText,
            isAlreadyClaimed: alreadyClaimed,
            isPendingOfflineSwap: pendingOffline,
            isClaimableCashu: bareCashuToken != nil && !isOwnMessage
        )))
    }

    // MARK: - Actions

    private func claimIntoNativeWallet(alreadyInWallet: Bool, allowUntrustedMint: Bool = false) {
        guard let token = bareCashuToken else {
            redeemCashu()
            return
        }
        guard PaymentChipView.offersClaim(hasCashuToken: true, isOwnMessage: isOwnMessage, isAlreadyClaimed: alreadyInWallet),
              !isClaiming else { return }
        isClaiming = true
        claimErrorText = nil
        Task {
            defer { isClaiming = false }
            do {
                let outcome = try await wallet.claimToken(
                    token,
                    attemptOnlineSwap: true,
                    allowUntrustedMint: allowUntrustedMint
                )
                switch outcome {
                case .claimedOnline(let amount, let unit, _):
                    claimStatusText = String(
                        format: String(localized: "cashu.chip.claimed_amount", defaultValue: "Claimed %lld %@", comment: "Confirmation after claiming Cashu ecash online"),
                        locale: .current,
                        amount,
                        unit
                    )
                case .savedOfflinePendingSwap(let amount, let unit, _, let verified):
                    claimStatusText = verified
                        ? String(
                            format: String(localized: "cashu.chip.saved_offline_verified", defaultValue: "Saved %lld %@ offline (DLEQ ✓)", comment: "Confirmation when Cashu ecash is saved offline with DLEQ verification"),
                            locale: .current,
                            amount,
                            unit
                        )
                        : String(
                            format: String(localized: "cashu.chip.saved_offline", defaultValue: "Saved %lld %@ offline (pending swap)", comment: "Confirmation when Cashu ecash is saved offline awaiting online swap"),
                            locale: .current,
                            amount,
                            unit
                        )
                case .alreadyClaimed:
                    // Every proof is already in the wallet. That is a claim only if the
                    // mint has swapped them; proofs still saved offline stay pending.
                    claimStatusText = PaymentChipView.walletStatusText(wallet.isTokenClaimed(token) ? .claimed : .pending)
                }
            } catch CashuWalletError.untrustedMint(let mintURL) {
                let untrusted = wallet.untrustedMintURLs(in: token)
                activeAlert = .untrustedMint(untrusted.isEmpty ? [mintURL] : untrusted)
            } catch {
                claimErrorText = error.localizedDescription
            }
        }
    }

    /// Redemption is delegated to a local `cashu:` wallet app first. Never
    /// fall back silently to a clearnet web URL (which would send the bearer
    /// ecash token and device IP outside Tor); prompt the user explicitly.
    private func redeemCashu() {
        let walletURL = paymentType.url
        #if os(iOS)
        if let walletURL {
            UIApplication.shared.open(walletURL, options: [:]) { accepted in
                if !accepted, bareCashuToken != nil {
                    DispatchQueue.main.async {
                        activeAlert = .webRedeem
                    }
                }
            }
        } else if bareCashuToken != nil {
            activeAlert = .webRedeem
        }
        #else
        if let walletURL, NSWorkspace.shared.urlForApplication(toOpen: walletURL) != nil {
            NSWorkspace.shared.open(walletURL)
        } else if bareCashuToken != nil {
            activeAlert = .webRedeem
        }
        #endif
    }

    private func openExternalURL(_ url: URL) {
        #if os(iOS)
        UIApplication.shared.open(url)
        #else
        NSWorkspace.shared.open(url)
        #endif
    }

    private func copyToPasteboard(_ string: String) {
        ClipboardHelper.copy(string)
    }
}

#Preview {
    let cashuLink = "https://example.com/cashu"
    let lightningLink = "https://example.com/lightning"

    List {
        HStack {
            PaymentChipView(paymentType: .cashu(cashuLink))
            PaymentChipView(paymentType: .lightning(lightningLink))
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets())
        .listRowBackground(EmptyView())
    }
    .environment(\.colorScheme, .light)

    List {
        HStack {
            PaymentChipView(paymentType: .cashu(cashuLink))
            PaymentChipView(paymentType: .lightning(lightningLink))
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets())
        .listRowBackground(EmptyView())
    }
    .environment(\.colorScheme, .dark)
}
