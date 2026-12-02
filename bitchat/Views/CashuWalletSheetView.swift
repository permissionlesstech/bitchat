//
// CashuWalletSheetView.swift
// bitchat
//
// Built-in offline-capable Cashu ecash pocket wallet sheet: view balances
// across units/mints, claim tokens offline/online, mint send tokens for chat
// or QR/clipboard, sync pending offline claims over Tor, and reclaim unclaimed
// outbound transfers.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

struct CashuWalletSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @ThemedPalette private var palette
    @ObservedObject private var wallet = CashuWalletStore.shared

    let onSendTokenToActiveChat: ((String) -> Void)?

    @State private var receiveTokenInput = ""
    @State private var sendAmountInput = ""
    @State private var sendMemoInput = ""
    @State private var generatedToken: String?
    @State private var statusBanner: String?
    @State private var errorBanner: String?
    @State private var isBusy = false

    init(onSendTokenToActiveChat: ((String) -> Void)? = nil) {
        self.onSendTokenToActiveChat = onSendTokenToActiveChat
    }

    var body: some View {
        VStack(spacing: 0) {
            ThemedSheetHeader(
                title: String(localized: "cashu.wallet.title", defaultValue: "Pocket Wallet", comment: "Title of the built-in offline Cashu ecash wallet sheet"),
                subtitle: String(localized: "cashu.wallet.subtitle", defaultValue: "Offline-capable Cashu ecash over Bluetooth and Tor.", comment: "Subtitle of the built-in Cashu wallet sheet"),
                onClose: { dismiss() }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    balanceCard
                    if let statusBanner {
                        bannerRow(text: statusBanner, tint: palette.accent)
                    }
                    if let errorBanner {
                        bannerRow(text: errorBanner, tint: .orange)
                    }
                    receiveCard
                    sendCard
                    if !wallet.transactions.isEmpty {
                        historyCard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
        }
        .themedSheetBackground()
        .foregroundColor(palette.primary)
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 540)
        #endif
    }

    private var balanceCard: some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(localized: "cashu.wallet.balance_label", defaultValue: "AVAILABLE BALANCE", comment: "Label above the user's confirmed Cashu balance"))
                            .bitchatFont(size: 11, weight: .semibold)
                            .foregroundColor(palette.secondary)
                        let satBalance = wallet.spendableBalance(unit: "sat")
                        Text(verbatim: "\(satBalance) sat")
                            .bitchatFont(size: 28, weight: .bold)
                            .foregroundColor(palette.primary)
                    }
                    Spacer()
                    Button {
                        Task { await wallet.syncPendingWithMints() }
                    } label: {
                        HStack(spacing: 6) {
                            if wallet.isSyncing {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(String(localized: "cashu.wallet.sync", defaultValue: "Sync", comment: "Button to sync pending Cashu proofs with mints over Tor"))
                                .bitchatFont(size: 12, weight: .semibold)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(palette.accent.opacity(0.14))
                        .foregroundColor(palette.accent)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(wallet.isSyncing)
                }

                let pending = wallet.pendingClaimBalancesByUnit["sat"] ?? 0
                if pending > 0 {
                    Text(
                        String(
                            format: String(localized: "cashu.wallet.pending_offline", defaultValue: "%lld sat saved offline — will lock automatically when online", comment: "Notice showing offline Cashu balance awaiting mint swap"),
                            locale: .current,
                            pending
                        )
                    )
                    .bitchatFont(size: 12)
                    .foregroundColor(.orange)
                }

                if !wallet.activeMintURLs.isEmpty {
                    Text(verbatim: wallet.activeMintURLs.compactMap { URL(string: $0)?.host }.joined(separator: " · "))
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                }
            }
        }
    }

    private var receiveCard: some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "cashu.wallet.receive_title", defaultValue: "Claim Cashu Token", comment: "Section title for claiming a Cashu bearer token"))
                    .bitchatFont(size: 14, weight: .semibold)

                TextField(
                    String(localized: "cashu.wallet.receive_placeholder", defaultValue: "Paste cashuA… or cashuB… token", comment: "Placeholder for pasting a Cashu token"),
                    text: $receiveTokenInput
                )
                .textFieldStyle(.roundedBorder)

                Button {
                    claimInputToken()
                } label: {
                    Text(String(localized: "cashu.wallet.claim_button", defaultValue: "Claim to Wallet", comment: "Button to claim a pasted Cashu token"))
                        .bitchatFont(size: 13, weight: .semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(palette.accent)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(receiveTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
            }
        }
    }

    private var sendCard: some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "cashu.wallet.send_title", defaultValue: "Create Ecash Token", comment: "Section title for creating a Cashu bearer token to send"))
                    .bitchatFont(size: 14, weight: .semibold)

                HStack(spacing: 8) {
                    TextField(
                        String(localized: "cashu.wallet.amount_placeholder", defaultValue: "Amount (sat)", comment: "Placeholder for satoshi amount"),
                        text: $sendAmountInput
                    )
                    .textFieldStyle(.roundedBorder)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif

                    TextField(
                        String(localized: "cashu.wallet.memo_placeholder", defaultValue: "Memo (optional)", comment: "Placeholder for optional payment memo"),
                        text: $sendMemoInput
                    )
                    .textFieldStyle(.roundedBorder)
                }

                Button {
                    createSendToken()
                } label: {
                    Text(
                        onSendTokenToActiveChat != nil
                            ? String(localized: "cashu.wallet.send_in_chat", defaultValue: "Send in Chat", comment: "Button to create a Cashu token and send it directly in the open chat")
                            : String(localized: "cashu.wallet.create_token", defaultValue: "Create & Copy Token", comment: "Button to create a Cashu bearer token and copy it")
                    )
                    .bitchatFont(size: 13, weight: .semibold)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(palette.accentBlue)
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled((Int(sendAmountInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) <= 0 || isBusy)

                if let generatedToken {
                    HStack {
                        Text(verbatim: String(generatedToken.prefix(28)) + "…")
                            .bitchatFont(size: 11)
                            .foregroundColor(palette.secondary)
                        Spacer()
                        Button {
                            ClipboardHelper.copy(generatedToken)
                            statusBanner = String(localized: "cashu.wallet.copied", defaultValue: "Token copied to clipboard", comment: "Status banner after copying a generated Cashu token")
                        } label: {
                            Text(String(localized: "content.payment.copy_token", comment: "Context menu action copying a Cashu token to the pasteboard"))
                                .bitchatFont(size: 12, weight: .semibold)
                                .foregroundColor(palette.accent)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var historyCard: some View {
        ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "cashu.wallet.history_title", defaultValue: "Recent Activity", comment: "Section header for recent Cashu transactions"))
                    .bitchatFont(size: 14, weight: .semibold)

                ForEach(wallet.transactions.prefix(20)) { tx in
                    HStack(spacing: 10) {
                        Image(systemName: tx.direction == .sent ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                            .foregroundColor(tx.direction == .sent ? palette.accentBlue : palette.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: "\(tx.direction == .sent ? "-" : "+")\(tx.amount) \(tx.unit) · \(tx.mintHost)")
                                .bitchatFont(size: 12, weight: .semibold)
                            if let memo = tx.memo, !memo.isEmpty {
                                Text(verbatim: memo)
                                    .bitchatFont(size: 11)
                                    .foregroundColor(palette.secondary)
                            }
                        }
                        Spacer()
                        if tx.direction == .sent && tx.state == .pendingRecipient {
                            Button {
                                reclaimTransaction(tx.id)
                            } label: {
                                Text(String(localized: "cashu.wallet.reclaim", defaultValue: "Reclaim", comment: "Button to reclaim an unclaimed outbound Cashu token"))
                                    .bitchatFont(size: 11, weight: .semibold)
                                    .foregroundColor(.orange)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func bannerRow(text: String, tint: Color) -> some View {
        Text(verbatim: text)
            .bitchatFont(size: 12, weight: .medium)
            .foregroundColor(tint)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tint.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func claimInputToken() {
        let raw = receiveTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        isBusy = true
        errorBanner = nil
        statusBanner = nil
        Task {
            defer { isBusy = false }
            do {
                let outcome = try await wallet.claimToken(raw, attemptOnlineSwap: true)
                receiveTokenInput = ""
                switch outcome {
                case .claimedOnline(let amount, let unit, let host):
                    statusBanner = "+\(amount) \(unit) (\(host))"
                case .savedOfflinePendingSwap(let amount, let unit, let host, _):
                    statusBanner = String(
                        format: String(
                            localized: "cashu.wallet.claimed_offline_status",
                            defaultValue: "+%1$lld %2$@ (%3$@, offline)",
                            comment: "Status banner shown after saving an ecash token offline pending online swap (amount, unit, mint host)"
                        ),
                        locale: .current,
                        Int64(amount),
                        unit,
                        host
                    )
                case .alreadyClaimed:
                    statusBanner = String(localized: "cashu.chip.claimed", defaultValue: "Claimed in pocket wallet", comment: "Status shown on a Cashu payment chip after claiming into the built-in wallet")
                }
            } catch {
                errorBanner = error.localizedDescription
            }
        }
    }

    private func createSendToken() {
        guard let amount = Int(sendAmountInput.trimmingCharacters(in: .whitespacesAndNewlines)), amount > 0 else { return }
        let memo = sendMemoInput.trimmingCharacters(in: .whitespacesAndNewlines)
        isBusy = true
        errorBanner = nil
        statusBanner = nil
        Task {
            defer { isBusy = false }
            do {
                let token = try await wallet.prepareSendToken(
                    amount: amount,
                    unit: "sat",
                    memo: memo.isEmpty ? nil : memo,
                    allowOnlineSplit: true,
                    maxEncodedUTF8Bytes: onSendTokenToActiveChat != nil
                        ? PrivateMessagePacket.maxContentUTF8Bytes
                        : nil
                )
                generatedToken = token
                sendAmountInput = ""
                sendMemoInput = ""
                if let onSendTokenToActiveChat {
                    onSendTokenToActiveChat(token)
                    dismiss()
                } else {
                    ClipboardHelper.copy(token)
                    statusBanner = String(localized: "cashu.wallet.copied", defaultValue: "Token copied to clipboard", comment: "Status banner after copying a generated Cashu token")
                }
            } catch {
                errorBanner = error.localizedDescription
            }
        }
    }

    private func reclaimTransaction(_ txID: String) {
        isBusy = true
        errorBanner = nil
        Task {
            defer { isBusy = false }
            do {
                let amount = try await wallet.reclaimSentTransaction(id: txID)
                statusBanner = "+\(amount) sat"
            } catch {
                errorBanner = error.localizedDescription
            }
        }
    }
}
