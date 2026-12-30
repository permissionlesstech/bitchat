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

import Observation
import SwiftUI

struct CashuWalletSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @ThemedPalette private var palette
    private let wallet: CashuWalletStore
    @State private var controller = ActionCoordinator()

    let onSendTokenToActiveChat: ((String) -> Void)?

    @MainActor
    init(
        wallet: CashuWalletStore,
        onSendTokenToActiveChat: ((String) -> Void)? = nil
    ) {
        self.wallet = wallet
        self.onSendTokenToActiveChat = onSendTokenToActiveChat
    }

    var body: some View {
        let spendable = Self.spendableBalancesByUnit(from: wallet)
        let summaries = Self.balanceSummaries(
            spendableByUnit: spendable,
            pendingByUnit: wallet.pendingClaimBalancesByUnit
        )
        VStack(spacing: 0) {
            ThemedSheetHeader(
                title: String(localized: "cashu.wallet.title", defaultValue: "Pocket Wallet", comment: "Title of the built-in offline Cashu ecash wallet sheet"),
                subtitle: String(localized: "cashu.wallet.subtitle", defaultValue: "Offline-capable Cashu ecash over Bluetooth and Tor.", comment: "Subtitle of the built-in Cashu wallet sheet"),
                onClose: {
                    controller.dismissSheet { dismiss() }
                }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    balanceCard(summaries)
                    if let statusBanner = controller.statusBanner {
                        bannerRow(text: statusBanner, tint: palette.accent)
                    }
                    if let errorBanner = controller.errorBanner {
                        bannerRow(text: errorBanner, tint: .orange)
                    }
                    receiveCard
                    sendCard(summaries.filter { $0.spendable > 0 })
                    if !wallet.transactions.isEmpty {
                        historyCard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .themedSheetBackground()
        .foregroundColor(palette.primary)
        .onAppear {
            controller.onAppear()
        }
        .onDisappear {
            controller.onDisappear()
        }
        .onChange(of: spendable, initial: true) { _, balances in
            controller.updateSendUnits(balances)
        }
        .onChange(of: onSendTokenToActiveChat != nil) { _, _ in
            controller.invalidatePendingSend()
        }
        .alert(
            String(localized: "cashu.wallet.receive_title", defaultValue: "Claim Cashu Token", comment: "Section title for claiming a Cashu bearer token"),
            isPresented: Binding(
                get: { controller.pendingUntrustedMintClaim != nil },
                set: { presented in
                    if !presented {
                        controller.cancelPendingUntrustedMintClaim()
                    }
                }
            )
        ) {
            Button(String(localized: "cashu.wallet.claim_button", defaultValue: "Claim to Wallet", comment: "Button to claim a pasted Cashu token")) {
                controller.confirmPendingUntrustedMintClaim(wallet: wallet)
            }
            Button(String(localized: "common.cancel", comment: "Cancel button"), role: .cancel) {
                controller.cancelPendingUntrustedMintClaim()
            }
        } message: {
            if let pending = controller.pendingUntrustedMintClaim {
                Text(verbatim: CashuWalletStore.untrustedMintAlertMessage(for: pending.mintURLs))
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 540)
        #endif
    }

    struct UnitBalanceSummary: Equatable, Identifiable, Sendable {
        let unit: String
        let spendable: Int
        let pendingOffline: Int

        var id: String { unit }
    }

    static func spendableBalancesByUnit(from wallet: CashuWalletStore) -> [String: Int] {
        let lockedIDs = wallet.pendingSwapInputIDs
        var totals: [String: Int] = [:]
        for entry in wallet.proofs where entry.status == .unspent && !lockedIDs.contains(entry.id) {
            totals[entry.unit] = CashuWalletStore.saturatingAdd(totals[entry.unit, default: 0], entry.proof.amount)
        }
        return totals
    }

    static func balanceSummaries(
        spendableByUnit: [String: Int],
        pendingByUnit: [String: Int]
    ) -> [UnitBalanceSummary] {
        let allUnits = Set(spendableByUnit.keys).union(pendingByUnit.keys)
        let nonZeroUnits = allUnits.filter { unit in
            (spendableByUnit[unit] ?? 0) > 0 || (pendingByUnit[unit] ?? 0) > 0
        }
        let sortedUnits = nonZeroUnits.sorted { lhs, rhs in
            if lhs == "sat" { return true }
            if rhs == "sat" { return false }
            return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }
        guard !sortedUnits.isEmpty else {
            return [UnitBalanceSummary(unit: "sat", spendable: 0, pendingOffline: 0)]
        }
        return sortedUnits.map { unit in
            UnitBalanceSummary(
                unit: unit,
                spendable: max(0, spendableByUnit[unit] ?? 0),
                pendingOffline: max(0, pendingByUnit[unit] ?? 0)
            )
        }
    }

    static func formattedSpendableSummary(
        spendableByUnit: [String: Int],
        pendingByUnit: [String: Int] = [:]
    ) -> String {
        let summaries = balanceSummaries(
            spendableByUnit: spendableByUnit,
            pendingByUnit: pendingByUnit
        )
        let nonZeroSpendable = summaries.filter { $0.spendable > 0 }
        if nonZeroSpendable.isEmpty {
            let primaryUnit = summaries.first?.unit ?? "sat"
            return "0 \(primaryUnit)"
        }
        return nonZeroSpendable
            .map { "\($0.spendable) \($0.unit)" }
            .joined(separator: " · ")
    }

    @MainActor
    static func formattedSpendableSummary(for wallet: CashuWalletStore) -> String {
        formattedSpendableSummary(
            spendableByUnit: spendableBalancesByUnit(from: wallet),
            pendingByUnit: wallet.pendingClaimBalancesByUnit
        )
    }

    // Cashu amounts stay in integer base units, including cents for USD and EUR.
    static func unitLabel(_ unit: String) -> String {
        switch unit {
        case "usd", "eur": return "\(unit) ¢"
        default: return unit
        }
    }

    private func balanceCard(_ summaries: [UnitBalanceSummary]) -> some View {
        let primarySummary = summaries.first ?? UnitBalanceSummary(unit: "sat", spendable: 0, pendingOffline: 0)
        let additionalSpendable = summaries.dropFirst().filter { $0.spendable > 0 }
        let pendingSummaries = summaries.filter { $0.pendingOffline > 0 }

        return ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(localized: "cashu.wallet.balance_label", defaultValue: "AVAILABLE BALANCE", comment: "Label above the user's confirmed Cashu balance"))
                            .bitchatFont(size: 11, weight: .semibold)
                            .foregroundColor(palette.secondary)
                        Text(verbatim: "\(primarySummary.spendable) \(Self.unitLabel(primarySummary.unit))")
                            .bitchatFont(size: 28, weight: .bold)
                            .foregroundColor(palette.primary)
                        if !additionalSpendable.isEmpty {
                            Text(verbatim: additionalSpendable.map { "\($0.spendable) \(Self.unitLabel($0.unit))" }.joined(separator: " · "))
                                .bitchatFont(size: 15, weight: .semibold)
                                .foregroundColor(palette.primary.opacity(0.85))
                        }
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

                ForEach(pendingSummaries) { summary in
                    if summary.unit == "sat" {
                        Text(
                            String(
                                format: String(localized: "cashu.wallet.pending_offline", defaultValue: "%lld sat saved offline — will lock automatically when online", comment: "Notice showing offline Cashu balance awaiting mint swap"),
                                locale: .current,
                                summary.pendingOffline
                            )
                        )
                        .bitchatFont(size: 12)
                        .foregroundColor(.orange)
                    } else {
                        Text(verbatim: "\(summary.pendingOffline) \(summary.unit) saved offline — will lock automatically when online")
                            .bitchatFont(size: 12)
                            .foregroundColor(.orange)
                    }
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
                    text: $controller.receiveTokenInput
                )
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled(true)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif

                Button {
                    controller.claimInputToken(wallet: wallet)
                } label: {
                    Text(String(localized: "cashu.wallet.claim_button", defaultValue: "Claim to Wallet", comment: "Button to claim a pasted Cashu token"))
                        .bitchatFont(size: 13, weight: .semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(palette.accent)
                        .foregroundColor(palette.accentForeground)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(controller.receiveTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || controller.isBusy)
            }
        }
    }

    private func sendCard(_ balances: [UnitBalanceSummary]) -> some View {
        let amountLabel = String(
            format: String(localized: "cashu.wallet.amount_placeholder", defaultValue: "Amount (%@)", comment: "Amount in the selected Cashu unit"),
            locale: .current,
            controller.sendUnit.map(Self.unitLabel) ?? "…"
        )
        return ThemedCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "cashu.wallet.send_title", defaultValue: "Create Ecash Token", comment: "Section title for creating a Cashu bearer token to send"))
                    .bitchatFont(size: 14, weight: .semibold)

                if controller.showsUnitPicker {
                    Menu {
                        ForEach(balances) { balance in
                            Button {
                                controller.selectSendUnit(balance.unit)
                            } label: {
                                Text(verbatim: Self.unitLabel(balance.unit))
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(verbatim: amountLabel)
                                .bitchatFont(size: 12, weight: .semibold)
                                .foregroundColor(palette.primary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.bitchatSystem(size: 10, weight: .semibold))
                                .foregroundColor(palette.secondary)
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .disabled(balances.isEmpty || controller.isBusy)
                }

                HStack(spacing: 8) {
                    TextField(
                        amountLabel,
                        text: $controller.sendAmountInput,
                        prompt: controller.showsUnitPicker ? Text(verbatim: "0") : nil
                    )
                    .disabled(controller.sendUnit == nil || controller.isBusy)
                    .textFieldStyle(.roundedBorder)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif

                    TextField(
                        String(localized: "cashu.wallet.memo_placeholder", defaultValue: "Memo (optional)", comment: "Placeholder for optional payment memo"),
                        text: $controller.sendMemoInput
                    )
                    .textFieldStyle(.roundedBorder)
                    .privacyAutocorrectionDisabled()
                    .disabled(controller.isBusy)
                }

                Button {
                    controller.createSendToken(
                        wallet: wallet,
                        onSendTokenToActiveChat: onSendTokenToActiveChat,
                        onDismiss: { dismiss() }
                    )
                } label: {
                    Text(
                        onSendTokenToActiveChat != nil
                            ? String(localized: "cashu.wallet.send_in_chat", defaultValue: "Send in Chat", comment: "Button to create a Cashu token and send it directly in the open chat")
                            : String(localized: "cashu.wallet.create_token", defaultValue: "Create & Copy Token", comment: "Button to create a Cashu bearer token and copy it")
                    )
                    .bitchatFont(size: 13, weight: .semibold)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(palette.accent)
                    .foregroundColor(palette.accentForeground)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(controller.sendUnit == nil || (Int(controller.sendAmountInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) <= 0 || controller.isBusy)

                if let generatedToken = controller.generatedToken {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: "\(generatedToken.amount) \(Self.unitLabel(generatedToken.unit))")
                                .bitchatFont(size: 12, weight: .semibold)
                            Text(verbatim: String(generatedToken.value.prefix(28)) + "…")
                                .bitchatFont(size: 11)
                                .foregroundColor(palette.secondary)
                        }
                        Spacer()
                        Button {
                            controller.copyGeneratedToken()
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

                ForEach(Self.historyRows(wallet.transactions)) { tx in
                    let status = Self.historyRowStatus(for: tx)
                    HStack(spacing: 10) {
                        Image(systemName: tx.direction == .sent ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                            .foregroundColor(tx.direction == .sent ? palette.accentBlue : palette.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: Self.historyRowLabel(for: tx))
                                .strikethrough(status == .notReceived)
                                .bitchatFont(size: 12, weight: .semibold)
                                .foregroundColor(status == .pending || status == .notReceived ? palette.secondary : palette.primary)
                            if let memo = tx.memo, !memo.isEmpty {
                                Text(verbatim: memo)
                                    .bitchatFont(size: 11)
                                    .foregroundColor(palette.secondary)
                            }
                        }
                        Spacer()
                        if let status {
                            Text(Self.historyStatusLabel(status))
                                .bitchatFont(size: 11)
                                .foregroundColor(palette.secondary)
                        }
                        if tx.isReclaimablePendingSend {
                            Button {
                                controller.reclaimTransaction(tx, wallet: wallet)
                            } label: {
                                Text(String(localized: "cashu.wallet.reclaim", defaultValue: "Reclaim", comment: "Button to reclaim an unclaimed outbound Cashu token"))
                                    .bitchatFont(size: 11, weight: .semibold)
                                    .foregroundColor(.orange)
                            }
                            .buttonStyle(.plain)
                            .disabled(controller.isBusy)
                        }
                    }
                }
            }
        }
    }

    /// What a history row says about its entry besides direction and amount. Without it
    /// a token the mint refused reads as money received.
    enum HistoryRowStatus: Equatable {
        /// A received token that has not settled with its mint yet. Not in the balance.
        case pending
        /// A received token the mint did not accept. It never reached the balance.
        case notReceived
        /// A send that was taken back, and the entry for the amount that came back.
        case reclaimed
    }

    static func historyRowLabel(for tx: CashuWalletTransaction) -> String {
        "\(tx.direction == .sent ? "-" : "+")\(tx.amount) \(unitLabel(tx.unit)) · \(tx.mintHost)"
    }

    static func historyRowStatus(for tx: CashuWalletTransaction) -> HistoryRowStatus? {
        switch (tx.direction, tx.state) {
        case (.received, .pendingOffline):
            return .pending
        case (.received, .failed):
            return .notReceived
        case (.sent, .failed), (.reclaimed, _):
            return .reclaimed
        default:
            return nil
        }
    }

    static func historyStatusLabel(_ status: HistoryRowStatus) -> String {
        switch status {
        case .pending:
            return String(localized: "cashu.wallet.history_pending", defaultValue: "Pending", comment: "Status on a wallet history row: a received Cashu token that has not settled with its mint yet")
        case .notReceived:
            return String(localized: "cashu.wallet.history_not_received", defaultValue: "Not received", comment: "Status on a wallet history row: a received Cashu token that the mint did not accept, so nothing was added to the balance")
        case .reclaimed:
            return String(localized: "cashu.wallet.history_reclaimed", defaultValue: "Reclaimed", comment: "Status on a wallet history row: a sent Cashu token that the sender took back, and the entry for the amount that came back")
        }
    }

    /// The newest entries, plus every older send that can still be reclaimed.
    static func historyRows(
        _ transactions: [CashuWalletTransaction],
        recentLimit: Int = CashuWalletStore.recentHistoryCount
    ) -> [CashuWalletTransaction] {
        transactions.enumerated()
            .filter { index, tx in index < recentLimit || tx.isReclaimablePendingSend }
            .map(\.element)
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

    /// Owns wallet sheet action state and fences in-flight sends against dismissal and re-entry.
    @Observable
    @MainActor
    final class ActionCoordinator {
        struct PendingUntrustedMintClaim: Equatable {
            let rawToken: String
            let mintURLs: [String]
        }

        struct GeneratedToken: Equatable {
            let value: String
            let amount: Int
            let unit: String
        }

        var receiveTokenInput = ""
        var sendAmountInput = ""
        var sendMemoInput = ""
        private(set) var showsUnitPicker = false
        private(set) var sendUnit: String? = "sat"
        private(set) var generatedToken: GeneratedToken?
        private(set) var statusBanner: String?
        private(set) var errorBanner: String?
        private(set) var pendingUntrustedMintClaim: PendingUntrustedMintClaim?
        private(set) var isBusy = false
        @ObservationIgnored private(set) var isPresented = true

        @ObservationIgnored var copyToClipboard: (String) -> Void = { ClipboardHelper.copy($0) }

        @ObservationIgnored private var activeActionID: UUID?
        @ObservationIgnored private var activeSendActionID: UUID?

        private static var copiedBannerText: String {
            String(
                localized: "cashu.wallet.copied",
                defaultValue: "Token copied to clipboard",
                comment: "Status banner after copying a generated Cashu token"
            )
        }

        func onAppear() {
            isPresented = true
        }

        func onDisappear() {
            isPresented = false
            pendingUntrustedMintClaim = nil
            invalidatePendingSend()
        }

        func dismissSheet(_ dismissAction: () -> Void) {
            onDisappear()
            dismissAction()
        }

        /// Fences any in-flight send from updating sheet UI or delivering to chat/clipboard
        /// without cancelling the underlying mint swap, so submitted `/v1/swap` requests
        /// still settle into stored proofs and a reclaimable pending send.
        func invalidatePendingSend() {
            guard let sendID = activeSendActionID else { return }
            activeSendActionID = nil
            if activeActionID == sendID {
                activeActionID = nil
                isBusy = false
            }
        }

        func copyGeneratedToken() {
            guard let generatedToken else { return }
            copyToClipboard(generatedToken.value)
            statusBanner = Self.copiedBannerText
        }

        func claimInputToken(wallet: CashuWalletStore) {
            guard isPresented, !isBusy else { return }
            let raw = receiveTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return }
            performClaimInputToken(raw: raw, wallet: wallet, allowUntrustedMint: false)
        }

        func confirmPendingUntrustedMintClaim(wallet: CashuWalletStore) {
            guard isPresented, !isBusy, let pending = pendingUntrustedMintClaim else { return }
            pendingUntrustedMintClaim = nil
            performClaimInputToken(raw: pending.rawToken, wallet: wallet, allowUntrustedMint: true)
        }

        func cancelPendingUntrustedMintClaim() {
            pendingUntrustedMintClaim = nil
        }

        private func performClaimInputToken(
            raw: String,
            wallet: CashuWalletStore,
            allowUntrustedMint: Bool
        ) {
            let actionID = beginAction(isSend: false)
            Task { @MainActor [weak self] in
                defer { self?.finishAction(actionID) }
                do {
                    let outcome = try await wallet.claimToken(
                        raw,
                        attemptOnlineSwap: true,
                        allowUntrustedMint: allowUntrustedMint
                    )
                    guard let self, self.isPresented, self.activeActionID == actionID else { return }
                    self.receiveTokenInput = ""
                    switch outcome {
                    case .claimedOnline(let amount, let unit, let host):
                        self.statusBanner = "+\(amount) \(unit) (\(host))"
                    case .savedOfflinePendingSwap(let amount, let unit, let host, _):
                        self.statusBanner = String(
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
                        self.statusBanner = String(localized: "cashu.chip.claimed", defaultValue: "Claimed in pocket wallet", comment: "Status shown on a Cashu payment chip after claiming into the built-in wallet")
                    }
                } catch CashuWalletError.untrustedMint(let mintURL) {
                    guard let self, self.isPresented, self.activeActionID == actionID else { return }
                    let untrusted = wallet.untrustedMintURLs(in: raw)
                    self.pendingUntrustedMintClaim = PendingUntrustedMintClaim(
                        rawToken: raw,
                        mintURLs: untrusted.isEmpty ? [mintURL] : untrusted
                    )
                } catch {
                    guard let self, self.isPresented, self.activeActionID == actionID else { return }
                    self.errorBanner = error.localizedDescription
                }
            }
        }

        func updateSendUnits(_ balances: [String: Int]) {
            // Once the sheet has offered a choice, keep the selected unit until the user changes it.
            guard !showsUnitPicker else { return }
            guard balances.contains(where: { $0.key != "sat" && $0.value > 0 }) else { return }
            showsUnitPicker = true
            if errorBanner == CashuWalletError.storageUnavailable.localizedDescription {
                errorBanner = nil
            }
            let spendableUnits = balances.compactMap { $0.value > 0 ? $0.key : nil }
            selectSendUnit(spendableUnits.count == 1 ? spendableUnits[0] : nil)
        }

        func selectSendUnit(_ unit: String?) {
            guard sendUnit != unit else { return }
            sendUnit = unit
            sendAmountInput = ""
        }

        func createSendToken(
            wallet: CashuWalletStore,
            onSendTokenToActiveChat: ((String) -> Void)?,
            onDismiss: @escaping () -> Void
        ) {
            guard isPresented, !isBusy else { return }
            guard wallet.reloadIfNeeded() else {
                statusBanner = nil
                errorBanner = CashuWalletError.storageUnavailable.localizedDescription
                return
            }
            updateSendUnits(CashuWalletSheetView.spendableBalancesByUnit(from: wallet))
            guard let unit = sendUnit else { return }
            guard let amount = Int(sendAmountInput.trimmingCharacters(in: .whitespacesAndNewlines)), amount > 0 else { return }
            let memo = sendMemoInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let actionID = beginAction(isSend: true)
            Task { @MainActor [weak self] in
                defer { self?.finishAction(actionID) }
                guard self?.isPresented == true,
                      self?.activeSendActionID == actionID else { return }
                do {
                    let token = try await wallet.prepareSendToken(
                        amount: amount,
                        unit: unit,
                        memo: memo.isEmpty ? nil : memo,
                        allowOnlineSplit: true,
                        maxEncodedUTF8Bytes: onSendTokenToActiveChat != nil
                            ? PrivateMessagePacket.maxContentUTF8Bytes
                            : nil
                    )
                    guard let self,
                          self.isPresented,
                          self.activeSendActionID == actionID else { return }
                    self.generatedToken = GeneratedToken(value: token, amount: amount, unit: unit)
                    self.sendAmountInput = ""
                    self.sendMemoInput = ""
                    if let onSendTokenToActiveChat {
                        self.isPresented = false
                        onSendTokenToActiveChat(token)
                        onDismiss()
                    } else {
                        self.copyToClipboard(token)
                        self.statusBanner = Self.copiedBannerText
                    }
                } catch {
                    guard let self,
                          self.isPresented,
                          self.activeSendActionID == actionID else { return }
                    self.errorBanner = error.localizedDescription
                }
            }
        }

        func reclaimTransaction(_ tx: CashuWalletTransaction, wallet: CashuWalletStore) {
            guard isPresented, !isBusy else { return }
            let actionID = beginAction(isSend: false)
            Task { @MainActor [weak self] in
                defer { self?.finishAction(actionID) }
                do {
                    let amount = try await wallet.reclaimSentTransaction(id: tx.id)
                    guard let self, self.isPresented, self.activeActionID == actionID else { return }
                    self.statusBanner = "+\(amount) \(CashuWalletSheetView.unitLabel(tx.unit))"
                } catch {
                    guard let self, self.isPresented, self.activeActionID == actionID else { return }
                    self.errorBanner = error.localizedDescription
                }
            }
        }

        private func beginAction(isSend: Bool) -> UUID {
            let actionID = UUID()
            isBusy = true
            activeActionID = actionID
            if isSend {
                activeSendActionID = actionID
            }
            errorBanner = nil
            statusBanner = nil
            return actionID
        }

        private func finishAction(_ actionID: UUID) {
            if activeSendActionID == actionID {
                activeSendActionID = nil
            }
            if activeActionID == actionID {
                activeActionID = nil
                isBusy = false
            }
        }
    }
}
