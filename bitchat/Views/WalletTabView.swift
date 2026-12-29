//
// WalletTabView.swift
// bitchat
//
// The wallet: one balance over all mints, receive and send over Lightning,
// as an ecash token or with a person nearby, the mints, and what happened.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

/// What the wallet screen shows, and the wallet calls behind its buttons.
@MainActor
@Observable
final class WalletModel {
    private(set) var summary: CashuWallet.Summary?
    /// True once the wallet is known to have no mint, not while it loads.
    var noMint: Bool { summary?.mints.isEmpty == true }
    private(set) var history: [CashuWallet.Entry] = []
    private(set) var syncing = false
    private(set) var busy = false
    /// The outcome of the last action. A good one shows with a checkmark.
    private(set) var notice: String?
    private(set) var good = false
    private(set) var invoice: String?
    private(set) var token: String?
    private(set) var quote: CashuWallet.LightningQuote?
    /// A token whose mint the wallet does not use yet, waiting for the user's word.
    private(set) var unknownMint: (mint: String, token: String)?
    private(set) var offline = false
    /// The recovery phrase, only while its sheet shows it.
    private(set) var phrase: [String]?

    private let wallet: CashuWallet
    private var polling: Task<Void, Never>?

    init(wallet: CashuWallet = .shared) { self.wallet = wallet }

    func say(_ text: String?, good: Bool = false) { (notice, self.good) = (text, good) }

    func refresh() async {
        summary = try? await wallet.summary()
        history = await wallet.history()
        offline = wallet.offlineSending
    }

    func sync() async {
        guard !syncing else { return }
        syncing = true
        await refresh()
        let synced = await wallet.sync()
        if synced.minted > 0 { say("topped up \(synced.minted) sat", good: true) }
        if synced.settled > 0 { say("settled \(synced.settled) sat", good: true) }
        await refresh()
        syncing = false
    }

    /// Runs one wallet action; whatever it throws becomes the notice.
    private func act(_ action: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        say(nil)
        Task {
            do { try await action() } catch { say(error.localizedDescription) }
            await refresh()
            busy = false
        }
    }

    func createInvoice(amount: Int, mint: String) {
        act { [self] in
            invoice = try await wallet.fundingInvoice(amount: amount, mint: mint)
            polling?.cancel()
            // The mint does not call back: ask while the invoice is on screen.
            polling = Task { [weak self] in
                while !Task.isCancelled, let self, self.invoice != nil {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard !Task.isCancelled, let minted = try? await self.wallet.claimFunding(), minted > 0 else { continue }
                    self.invoice = nil
                    self.say("topped up \(minted) sat", good: true)
                    await self.refresh()
                }
            }
        }
    }

    func claim(_ token: String) {
        act { [self] in
            do {
                say("claimed \(try await wallet.receiveToken(token)) sat", good: true)
                self.token = nil
            } catch let unknown as CashuUnknownMint {
                unknownMint = (unknown.mint, token)
            }
        }
    }

    func addMintAndClaim() {
        guard let pending = unknownMint else { return }
        act { [self] in
            try await wallet.addMint(pending.mint)
            unknownMint = nil
            say("claimed \(try await wallet.receiveToken(pending.token)) sat", good: true)
        }
    }

    func createToken(amount: Int, mint: String) {
        act { [self] in token = try await wallet.createToken(amount: amount, mint: mint) }
    }

    func requestQuote(invoice: String, mint: String) {
        act { [self] in quote = try await wallet.lightningQuote(invoice: invoice, mint: mint) }
    }

    func payQuote() {
        guard let quote else { return }
        act { [self] in
            self.quote = nil
            say("paid \(try await wallet.payLightning(quote)) sat", good: true)
        }
    }

    func addMint(_ url: String, then done: @escaping () -> Void) {
        act { [self] in
            try await wallet.addMint(url)
            done()
        }
    }

    func removeMint(_ url: String, then done: @escaping () -> Void) {
        act { [self] in
            try await wallet.removeMint(url)
            done()
        }
    }

    func makeDefault(_ url: String) {
        act { [self] in try await wallet.useMint(url) }
    }

    func showPhrase() {
        act { [self] in phrase = try await wallet.recoveryPhrase() }
    }

    func restore(_ words: String) {
        act { [self] in
            let found = try await wallet.restore(phrase: words)
            say(found > 0 ? "restored \(found) sat" : "no ecash found at the mints in your list", good: found > 0)
        }
    }

    func setOffline(_ on: Bool) {
        act { [self] in
            let moved = try await wallet.setOfflineSending(on)
            say("offline sending is \(on ? "on" : "off")" + (moved > 0 ? " · moved \(moved) sat" : ""), good: true)
        }
    }

    func clearSheet() {
        polling?.cancel()
        (invoice, token, quote, unknownMint, phrase) = (nil, nil, nil, nil, nil)
    }
}

struct WalletTabView: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.usesVerticalChromeRail) private var usesVerticalChromeRail
    @ScaledMetric(relativeTo: .body) private var topBarHeight: CGFloat = ChromeMetrics.barHeight
    @ThemedPalette private var palette

    let navItems: [SectionNavItem<AppRootTab>]
    let onSelectTab: (AppRootTab) -> Void

    @State private var model = WalletModel()
    @State private var sheet: WalletSheet?

    private enum WalletSheet: Identifiable {
        case receive, send, addMint, phrase, offline
        case mint(String)
        case token(String)

        var id: String {
            switch self {
            case .receive: "receive"
            case .send: "send"
            case .addMint: "addMint"
            case .phrase: "phrase"
            case .offline: "offline"
            case .mint(let url): "mint:" + url
            case .token(let token): "token:" + token
            }
        }
    }

    private var mints: [CashuWallet.MintBalance] { model.summary?.mints ?? [] }

    var body: some View {
        Group {
            if usesVerticalChromeRail {
                VStack(spacing: 0) {
                    CompactRailTitleHeader(title: "Wallet")
                    content.hideTopScrollEdgeEffect()
                }
            } else if theme.usesGlassChrome {
                content.overlay(alignment: .top) { topBar }
            } else {
                VStack(spacing: 0) {
                    topBar
                    content
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemedRootBackground())
        .task { await model.sync() }
        // A debug build asked for one of the Nearby states, for a screenshot. A sheet set while the app
        // is still coming on screen is never shown and blocks every later one, hence the wait.
        .task(id: CashuNearby.shared.preview) {
            guard let state = CashuNearby.shared.preview, state != "arrived" else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if state == "send-paid" { model.say("paid 2 100 sat to alice", good: true) }
            sheet = state.hasPrefix("receive") ? .receive : .send
        }
        // A nearby payment arrived: its sheet closes and the balance says the rest.
        .onChange(of: CashuNearby.shared.arrived?.words, initial: true) { _, _ in
            guard let arrived = CashuNearby.shared.arrived else { return }
            CashuNearby.shared.arrived = nil
            if case .receive = sheet { sheet = nil }
            model.say(arrived.words, good: arrived.good)
            Task { await model.refresh() }
        }
        .sheet(item: $sheet, onDismiss: { model.clearSheet() }) { sheet in
            WalletSheetView(model: model, title: title(sheet), close: { self.sheet = nil }) {
                switch sheet {
                case .receive: WalletReceiveForm(model: model, mints: mints, close: { self.sheet = nil })
                case .send: WalletSendForm(model: model, mints: mints)
                case .addMint: WalletAddMintForm(model: model, close: { self.sheet = nil })
                case .phrase: WalletPhraseForm(model: model)
                case .offline: WalletOfflineForm(model: model)
                case .mint(let url): WalletMintForm(model: model, mints: mints, url: url, close: { self.sheet = nil })
                case .token(let token): WalletTokenForm(model: model, token: token)
                }
            }
        }
    }

    private func title(_ sheet: WalletSheet) -> String {
        switch sheet {
        case .receive: "Receive"
        case .send: "Send"
        case .addMint: "Add mint"
        case .phrase: "Recovery phrase"
        case .offline: "Offline sending"
        case .mint(let url): walletHost(url)
        case .token: "Ecash token"
        }
    }

    /// A sheet starts without the outcome of whatever came before it.
    private func open(_ sheet: WalletSheet) {
        model.say(nil)
        self.sheet = sheet
    }

    private var topBar: some View {
        AppTopBar {
            SectionNavMenu(currentTab: .wallet, items: navItems, onSelect: onSelectTab)
        } trailing: {
            if model.syncing {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: ChromeMetrics.iconTapSize, height: ChromeMetrics.iconTapSize)
            } else {
                TopBarIconButton(systemImage: "arrow.triangle.2.circlepath", accessibilityLabel: "Sync with the mints") {
                    Task { await model.sync() }
                }
                .accessibilityIdentifier("bitchat.wallet.sync")
            }
        }
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                balance
                HStack(spacing: 10) {
                    WalletButton(title: "Receive", systemImage: "arrow.down.left") { open(.receive) }
                        .accessibilityIdentifier("bitchat.wallet.receive")
                    WalletButton(title: "Send", systemImage: "arrow.up.right") { open(.send) }
                        .accessibilityIdentifier("bitchat.wallet.send")
                }

                ThemedSectionLabel(text: "MINTS").padding(.top, 8)
                ThemedCard(padding: 0, spacing: 0) {
                    ForEach(Array(mints.enumerated()), id: \.element.id) { index, mint in
                        WalletRow(title: walletHost(mint.url), subtitle: index == 0 && mints.count > 1 ? "default" : nil,
                                  trailing: walletSats(mint.balance)) { open(.mint(mint.url)) }
                        Divider().opacity(0.35)
                    }
                    WalletRow(title: "+ add mint", titleColor: palette.accent) { open(.addMint) }
                        .accessibilityIdentifier("bitchat.wallet.add_mint")
                }
                if model.noMint { WalletHint(text: walletNoMint) }

                ThemedSectionLabel(text: "BACKUP").padding(.top, 8)
                ThemedCard(padding: 0, spacing: 0) {
                    WalletRow(title: "Recovery phrase",
                              subtitle: model.offline ? "does not cover ecash kept on this device" : "12 words that restore this wallet") { open(.phrase) }
                        .accessibilityIdentifier("bitchat.wallet.phrase")
                    Divider().opacity(0.35)
                    WalletRow(title: "Offline sending", subtitle: "pay people who have no internet",
                              trailing: model.offline ? "on" : "off") { open(.offline) }
                        .accessibilityIdentifier("bitchat.wallet.offline")
                }

                ThemedSectionLabel(text: "ACTIVITY").padding(.top, 8)
                if model.history.isEmpty {
                    Text(verbatim: "Nothing here yet. Pay people nearby from Send, or with /pay in a private chat.")
                        .bitchatFont(size: 12)
                        .foregroundColor(palette.secondary)
                } else {
                    ThemedCard(padding: 0, spacing: 0) {
                        ForEach(Array(model.history.enumerated()), id: \.offset) { index, entry in
                            if index > 0 { Divider().opacity(0.35) }
                            activityRow(entry)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, (!usesVerticalChromeRail && theme.usesGlassChrome) ? topBarHeight + 10 : 0)
            .padding(.bottom, 24)
        }
    }

    private var balance: some View {
        VStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: walletSats(model.summary?.balance ?? 0))
                    .bitchatFont(size: 40, weight: .bold)
                    .foregroundColor(palette.primary)
                    .contentTransition(.numericText())
                Text(verbatim: "sat")
                    .bitchatFont(size: 15)
                    .foregroundColor(palette.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("bitchat.wallet.balance")
            if let pending = model.summary?.pending, pending > 0 {
                Text(verbatim: "+ \(walletSats(pending)) sat received offline, settles when online")
                    .bitchatFont(size: 12)
                    .foregroundColor(palette.secondary)
            }
            if let unconfirmed = model.summary?.unconfirmed, unconfirmed > 0 {
                Text(verbatim: "\(walletSats(unconfirmed)) sat unconfirmed until the mint settles it")
                    .bitchatFont(size: 12)
                    .foregroundColor(.orange)
            }
            if let moving = model.summary?.moving, moving > 0 {
                Text(verbatim: "\(walletSats(moving)) sat on the move, arrives when its mint answers")
                    .bitchatFont(size: 12)
                    .foregroundColor(palette.secondary)
            }
            if sheet == nil { WalletOutcome(model: model) }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
    }

    private func activityRow(_ entry: CashuWallet.Entry) -> some View {
        let incoming = ["topup", "received", "claimed", "restored"].contains(entry.kind)
        let waiting = model.summary?.waiting.first { $0.id == entry.id }
        let refused = model.summary?.doubleSpent.contains { $0.id == entry.id } == true
        let tag = refused ? "refused by the mint" : waiting.map { $0.attested != false ? "pending" : "unconfirmed" }
        let kind = ["topup": "top-up", "sent": "sent", "received": "received", "token": "token made", "claimed": "token claimed", "paid": "lightning paid", "restored": "restored"][entry.kind] ?? entry.kind
        return WalletRow(
            title: [kind, entry.peer].compactMap { $0 }.joined(separator: " · "),
            subtitle: [tag, entry.time.formatted(date: .abbreviated, time: .shortened), walletHost(entry.mint)].compactMap { $0 }.joined(separator: " · "),
            trailing: (incoming ? "+" : "−") + walletSats(entry.amount),
            trailingColor: refused ? palette.alertRed : tag != nil ? .orange : incoming ? palette.accent : palette.primary,
            action: entry.token.map { token in { open(.token(token)) } }
        )
    }
}

// MARK: - Sheets

/// A sheet: header, the form, and the outcome of its last action.
private struct WalletSheetView<Form: View>: View {
    let model: WalletModel
    let title: String
    let close: () -> Void
    @ViewBuilder let form: () -> Form
    @State private var detent = PresentationDetent.medium

    var body: some View {
        VStack(spacing: 0) {
            ThemedSheetHeader(title: title, onClose: close)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    form()
                    if model.busy { WalletWaiting(text: "Working…") }
                    WalletOutcome(model: model)
                }
                .padding(16)
            }
        }
        .background(ThemedRootBackground())
        .presentationDetents([.medium, .large], selection: $detent)
        #if os(iOS)
        // At half height the keyboard covers the action under the field.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in detent = .large }
        #endif
    }
}

private enum WalletRail: String, CaseIterable {
    case lightning = "Lightning"
    case ecash = "Ecash"
    case nearby = "Nearby"

    /// The rail a sheet opens on.
    @MainActor static func first(_ rail: WalletRail) -> WalletRail { CashuNearby.shared.preview == nil ? rail : .nearby }
}

private struct WalletRailPicker: View {
    @Binding var rail: WalletRail
    let order: [WalletRail]

    var body: some View {
        Picker(selection: $rail) {
            ForEach(order, id: \.self) { Text(verbatim: $0.rawValue).tag($0) }
        } label: {
            Text(verbatim: "Rail")
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }
}

private struct WalletReceiveForm: View {
    let model: WalletModel
    let mints: [CashuWallet.MintBalance]
    let close: () -> Void
    @State private var rail = WalletRail.first(.lightning)
    @State private var amount = ""
    @State private var token = ""
    @State private var mint: String?

    /// The emoji check has the sheet to itself, as on Android.
    private var checking: Bool {
        if rail == .nearby, case .checking = CashuNearby.shared.receiving { return true }
        return false
    }

    var body: some View {
        if !checking {
            WalletRailPicker(rail: $rail, order: [.lightning, .ecash, .nearby])
                // The invoice was paid and minted: the balance behind the sheet says the rest.
                .onChange(of: model.invoice) { old, new in if old != nil, new == nil { close() } }
        }
        switch rail {
        case .lightning:
            if let invoice = model.invoice {
                WalletShareable(text: invoice)
                WalletWaiting(text: "Waiting for the payment. This closes by itself once it arrives.")
            } else if model.noMint {
                WalletHint(text: walletNoMint)
            } else {
                WalletField(text: $amount, label: "amount in sat", numeric: true, focus: true)
                WalletMintPicker(mints: mints, selected: $mint)
                WalletAction(title: "Create invoice", disabled: model.busy || Int(amount) == nil) {
                    model.createInvoice(amount: Int(amount) ?? 0, mint: mint ?? mints.first?.url ?? "")
                }
            }
        case .ecash:
            if let unknown = model.unknownMint {
                WalletHint(text: "This token is from \(walletHost(unknown.mint)), a mint your wallet doesn't use yet. A mint holds the money behind its ecash: add it only if you trust it.")
                WalletAction(title: "Add mint and claim", disabled: model.busy) { model.addMintAndClaim() }
            } else {
                WalletField(text: $token, label: "cashu token")
                WalletAction(title: "Claim", disabled: model.busy || token.isEmpty) { model.claim(token) }
            }
        case .nearby:
            // A token brings its mint along; an invoice and a request need one of ours.
            if model.noMint { WalletHint(text: walletNoMint) } else { WalletNearbyReceive() }
        }
    }
}

private struct WalletSendForm: View {
    let model: WalletModel
    let mints: [CashuWallet.MintBalance]
    @State private var rail = WalletRail.first(.ecash)
    @State private var amount = ""
    @State private var invoice = ""
    @State private var mint: String?

    /// The fullest mint: the one most likely to cover the amount.
    private var chosen: String { mint ?? mints.max { $0.balance < $1.balance }?.url ?? "" }

    var body: some View {
        if model.noMint { WalletHint(text: walletNoMint) } else { form }
    }

    @ViewBuilder private var form: some View {
        // The emoji check has the sheet to itself, as on Android.
        if !(rail == .nearby && CashuNearby.shared.payment?.phase == .checking) {
            WalletRailPicker(rail: $rail, order: [.ecash, .lightning, .nearby])
        }
        switch rail {
        case .ecash:
            if let token = model.token {
                WalletShareable(text: token)
                WalletHint(text: "Whoever has this token has the money. Send it only to the person you are paying.")
            } else {
                WalletField(text: $amount, label: "amount in sat", numeric: true, focus: true)
                WalletMintPicker(mints: mints, selected: Binding(get: { chosen }, set: { mint = $0 }))
                WalletAction(title: "Create token", disabled: model.busy || Int(amount) == nil) {
                    model.createToken(amount: Int(amount) ?? 0, mint: chosen)
                }
            }
        case .lightning:
            if let quote = model.quote {
                WalletAction(title: "Pay \(walletSats(quote.amount)) sat + up to \(walletSats(quote.fee)) sat fee", disabled: model.busy) { model.payQuote() }
            } else {
                WalletField(text: $invoice, label: "lightning invoice")
                WalletMintPicker(mints: mints, selected: Binding(get: { chosen }, set: { mint = $0 }))
                WalletAction(title: "Get quote", disabled: model.busy || invoice.isEmpty) { model.requestQuote(invoice: invoice, mint: chosen) }
            }
        case .nearby:
            WalletNearbySend(model: model)
        }
    }
}

/// The words, shown on request, and the way back in from them.
private struct WalletPhraseForm: View {
    let model: WalletModel
    @State private var words = ""
    @ThemedPalette private var palette

    var body: some View {
        if model.offline {
            WalletHint(text: "Offline sending is on: your ecash is kept on this device only and no phrase can restore it. Turn offline sending off to bring it back under your recovery phrase.")
        } else if let phrase = model.phrase {
            ThemedCard(padding: 12, spacing: 0) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3), alignment: .leading, spacing: 10) {
                    ForEach(Array(phrase.enumerated()), id: \.offset) { index, word in
                        Text(verbatim: "\(index + 1) \(word)")
                            .bitchatFont(size: 13)
                            .foregroundColor(palette.primary)
                    }
                }
            }
            .accessibilityIdentifier("bitchat.wallet.phrase.words")
            WalletHint(text: "Write these words down and keep them off your devices. Anyone who has them can take your ecash.")
        } else {
            WalletHint(text: "12 words restore your ecash on a new phone, from the mints that issued it.")
            WalletAction(title: "Show the words", disabled: model.busy) { model.showPhrase() }
        }
        if !model.offline {
            ThemedSectionLabel(text: "RESTORE").padding(.top, 8)
            WalletField(text: $words, label: "recovery phrase", prose: true)
            WalletHint(text: "Searches the mints in your list, so add your mints first. A different phrase replaces this wallet's, which works only while the wallet is empty.")
            WalletAction(title: "Restore", disabled: model.busy || words.isEmpty) { model.restore(words) }
        }
    }
}

/// The opt-in to offline sending, with what it costs.
private struct WalletOfflineForm: View {
    let model: WalletModel
    @ThemedPalette private var palette

    var body: some View {
        if model.offline {
            WalletHint(text: "Offline sending is on. Your ecash is kept on this device only.")
            WalletHint(text: "Turning it off moves your ecash back under the recovery phrase. That needs the internet and costs the mint's fee.")
            WalletAction(title: "Turn off offline sending", disabled: model.busy) { model.setOffline(false) }
        } else {
            WalletHint(text: "Pay people nearby while neither of you has internet. You can always receive that way; sending it has a price:")
            Text(verbatim: "Your ecash moves to this phone only. The recovery phrase can no longer restore it: if the phone is lost or the app is deleted, the money is gone.")
                .bitchatFont(size: 13, weight: .semibold)
                .foregroundColor(palette.alertRed)
                .fixedSize(horizontal: false, vertical: true)
            WalletHint(text: "Switching needs the internet and costs the mint's fee.")
            WalletAction(title: "Turn on offline sending", disabled: model.busy) { model.setOffline(true) }
        }
    }
}

/// Receive › Nearby: asks while it is on screen and shows the payer's emoji check.
private struct WalletNearbyReceive: View {
    @State private var amount = ""
    private var nearby: CashuNearby { .shared }

    var body: some View {
        Group {
            switch nearby.receiving {
            case .checking(let name, let emojis):
                WalletEmojiCheck(emojis: emojis, hint: "\(name) wants to pay you. They should see the same four.")
                WalletWaiting(text: "Waiting for \(name) to confirm…")
                WalletAction(title: "They don't match", disabled: false, destructive: true) { nearby.refuseCheck() }
            case .settling:
                WalletWaiting(text: "Receiving payment…")
            case .waiting, .connected, .matched, .failed:
                WalletField(text: $amount, label: "amount in sat (optional)", numeric: true)
                switch nearby.receiving {
                case .connected(let name): WalletWaiting(text: "\(name) connected…")
                case .matched(let name): WalletWaiting(text: "Matched. Waiting for \(name) to pay…")
                default:
                    switch nearby.hidden {
                    case nil:
                        if let most = nearby.offlineLimit {
                            WalletWaiting(text: "Visible nearby as \(nearby.mesh?.myNickname ?? ""). Your mint doesn't answer: only people who turned on offline sending can pay you, up to \(walletSats(most)) sat.")
                        } else {
                            WalletWaiting(text: "Visible nearby as \(nearby.mesh?.myNickname ?? ""). Keep this open while they pay.")
                        }
                    case .mint: WalletHint(text: "Your mint doesn't answer. Being paid nearby needs it.")
                    case .bluetooth: WalletHint(text: "Turn on Bluetooth to be paid nearby.")
                    // The request is not on air yet: the wallet is asking which of its mints answer.
                    case .closed: WalletWaiting(text: "Checking your mint…")
                    }
                    if nearby.receiving == .failed { WalletHint(text: "The payment could not be received.") }
                }
            }
        }
        // A changed amount is a new request; wait until the typing stops.
        .task(id: amount) {
            if !amount.isEmpty { try? await Task.sleep(nanoseconds: 700_000_000) }
            if !Task.isCancelled { nearby.ask(amount: Int(amount).flatMap { $0 > 0 ? $0 : nil }) }
        }
        .onDisappear { nearby.stopAsking() }
    }
}

/// Send › Nearby: the requests in reach, then the emoji check, the amount and the outcome.
private struct WalletNearbySend: View {
    let model: WalletModel
    @State private var amount = ""
    private var nearby: CashuNearby { .shared }

    var body: some View {
        Group {
            if let payment = nearby.payment {
                switch payment.phase {
                case .connecting:
                    WalletWaiting(text: "Connecting to \(payment.name)…")
                case .checking:
                    WalletEmojiCheck(emojis: payment.emojis, hint: "\(payment.name) should show the same four.")
                    WalletAction(title: "They match", disabled: payment.emojis.isEmpty) { nearby.answerCheck(match: true) }
                    WalletAction(title: "They don't match", disabled: false, destructive: true) { nearby.answerCheck(match: false) }
                case .amount, .sending:
                    let asked = payment.request?.amount
                    if asked == nil { WalletField(text: $amount, label: "amount in sat", numeric: true, focus: true) }
                    let sats = asked ?? Int(amount) ?? 0
                    WalletAction(title: sats > 0 ? "Pay \(payment.name) \(walletSats(sats)) sat" : "Pay \(payment.name)",
                                 disabled: sats <= 0 || payment.phase == .sending) { nearby.confirm(amount: sats) }
                    if payment.phase == .sending { WalletWaiting(text: "Paying \(payment.name)…") }
                }
            } else if nearby.bluetoothOff, nearby.preview == nil {
                WalletHint(text: "Turn on Bluetooth to pay nearby.")
            } else if nearby.list.isEmpty {
                // A payment that just went through has the sheet to itself.
                if !model.good { WalletWaiting(text: "Looking for payment requests nearby. The other person opens Receive and picks Nearby.") }
            } else {
                ThemedCard(padding: 0, spacing: 0) {
                    ForEach(Array(nearby.list.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { Divider().opacity(0.35) }
                        WalletRow(title: entry.name, subtitle: (entry.request.amount.map { "asks for \(walletSats($0)) sat" } ?? "any amount")
                                  + (entry.request.att == nil ? "" : " · offline")) {
                            model.say(nil)
                            amount = ""
                            Task {
                                let outcome = await nearby.pay(entry)
                                model.say(outcome.words(entry.name), good: outcome.good)
                                await model.refresh()
                            }
                        }
                    }
                }
            }
        }
        .onDisappear { nearby.leavePayment() }
    }
}

/// The four emojis both people compare, in code order, each with its name.
private struct WalletEmojiCheck: View {
    let emojis: [CashuNearbyEmoji]
    let hint: String
    @ThemedPalette private var palette

    var body: some View {
        Text(verbatim: "Check the emojis")
            .bitchatFont(size: 15, weight: .semibold)
            .foregroundColor(palette.primary)
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(emojis.enumerated()), id: \.offset) { _, emoji in
                VStack(spacing: 4) {
                    Text(verbatim: emoji.emoji).font(.bitchatSystem(size: 44))
                    Text(verbatim: emoji.label)
                        .bitchatFont(size: 12)
                        .foregroundColor(palette.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: emojis.map(\.label).joined(separator: ", ")))
        WalletHint(text: hint)
    }
}

private struct WalletAddMintForm: View {
    let model: WalletModel
    let close: () -> Void
    @State private var url = ""

    var body: some View {
        WalletField(text: $url, label: "mint address")
        WalletHint(text: "A mint holds the money behind its ecash. Add only mints you trust.")
        WalletAction(title: "Add mint", disabled: model.busy || url.isEmpty) {
            model.addMint(url.contains("://") ? url : "https://" + url, then: close)
        }
    }
}

private struct WalletMintForm: View {
    let model: WalletModel
    let mints: [CashuWallet.MintBalance]
    let url: String
    let close: () -> Void
    @ThemedPalette private var palette

    var body: some View {
        Text(verbatim: url)
            .bitchatFont(size: 13)
            .foregroundColor(palette.secondary)
            .textSelection(.enabled)
        Text(verbatim: "\(walletSats(mints.first { $0.url == url }?.balance ?? 0)) sat")
            .bitchatFont(size: 15, weight: .semibold)
            .foregroundColor(palette.primary)
        if mints.first?.url != url {
            WalletAction(title: "Make default", disabled: model.busy) {
                model.makeDefault(url)
                close()
            }
        }
        WalletAction(title: "Remove mint", disabled: model.busy, destructive: true) { model.removeMint(url, then: close) }
    }
}

private struct WalletTokenForm: View {
    let model: WalletModel
    let token: String

    var body: some View {
        WalletShareable(text: token)
        WalletHint(text: "Whoever has this token has the money. If nobody claimed it yet, you can take it back.")
        WalletAction(title: "Take back", disabled: model.busy) { model.claim(token) }
    }
}

// MARK: - Pieces

func walletSats(_ amount: Int) -> String {
    amount.formatted(.number.grouping(.automatic).locale(Locale(identifier: "en_US"))).replacingOccurrences(of: ",", with: " ")
}

func walletHost(_ mint: String) -> String { URL(string: mint)?.host ?? mint }

private let walletNoMint = "Add a mint first. A mint holds the money behind your ecash: pick one you trust."

private struct WalletButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void
    @ThemedPalette private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage).font(.bitchatSystem(size: 13, weight: .semibold))
                Text(verbatim: title).bitchatFont(size: 14, weight: .semibold)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundColor(palette.accentForeground)
            .background(palette.accent)
            .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// Primary action of a sheet. Dimmed and inert while `disabled`.
private struct WalletAction: View {
    let title: String
    let disabled: Bool
    var destructive = false
    let action: () -> Void
    @ThemedPalette private var palette

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .bitchatFont(size: 14, weight: .semibold)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundColor(destructive ? palette.alertRed : palette.accentForeground)
                .background(destructive ? palette.alertRed.opacity(0.12) : palette.accent)
                .clipShape(RoundedRectangle(cornerRadius: palette.buttonRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
    }
}

private struct WalletRow: View {
    let title: String
    var subtitle: String?
    var trailing: String?
    var titleColor: Color?
    var trailingColor: Color?
    var action: (() -> Void)?
    @ThemedPalette private var palette

    var body: some View {
        let row = HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .bitchatFont(size: 14, weight: .medium)
                    .foregroundColor(titleColor ?? palette.primary)
                    .lineLimit(1)
                if let subtitle {
                    Text(verbatim: subtitle)
                        .bitchatFont(size: 11)
                        .foregroundColor(palette.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let trailing {
                Text(verbatim: trailing)
                    .bitchatFont(size: 14, weight: .medium)
                    .foregroundColor(trailingColor ?? palette.primary)
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .padding(.vertical, 4)
        .contentShape(Rectangle())

        if let action {
            Button(action: action) { row }.buttonStyle(.plain)
        } else {
            row
        }
    }
}

private struct WalletHint: View {
    let text: String
    @ThemedPalette private var palette

    var body: some View {
        Text(verbatim: text)
            .bitchatFont(size: 12)
            .foregroundColor(palette.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Something is under way: a spinner and what it is.
private struct WalletWaiting: View {
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            WalletHint(text: text)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The outcome of the last action: a success stands out with a checkmark, anything else is a line of text.
private struct WalletOutcome: View {
    let model: WalletModel
    @ThemedPalette private var palette

    var body: some View {
        if let notice = model.notice {
            if model.good {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.bitchatSystem(size: 22))
                        .foregroundColor(palette.accent)
                    Text(verbatim: notice)
                        .bitchatFont(size: 14, weight: .semibold)
                        .foregroundColor(palette.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            } else {
                Text(verbatim: notice)
                    .bitchatFont(size: 12)
                    .foregroundColor(palette.accent)
            }
        }
    }
}

/// What pasted text means as a token, invoice or mint address: line breaks from mails and chats
/// and a `cashu:` / `lightning:` link prefix are not part of it.
func walletPasted(_ text: String) -> String {
    var clean = text.filter { !$0.isWhitespace }
    for scheme in ["cashu://", "cashu:", "lightning://", "lightning:"] where clean.lowercased().hasPrefix(scheme) {
        clean.removeFirst(scheme.count)
        break
    }
    return clean
}

/// Text entry of the wallet. Tokens, invoices and mint addresses arrive by paste: an empty field
/// offers a paste button, a filled one a clear button.
private struct WalletField: View {
    @Binding var text: String
    let label: String
    var numeric = false
    /// Words, not one unbroken string: the spaces between them stay.
    var prose = false
    /// The form cannot go on without this entry: it takes the keyboard as it appears.
    var focus = false
    @FocusState private var focused: Bool
    @ThemedPalette private var palette

    var body: some View {
        // A card like the ones on the wallet tab: under the glass theme a bare input has no outline.
        ThemedCard(padding: 0, spacing: 0) {
            HStack(spacing: 8) {
                TextField(label, text: $text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .bitchatFont(size: 14)
                    .foregroundColor(palette.primary)
                    .lineLimit(1...3)
                    .focused($focused)
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(numeric ? .numberPad : .asciiCapable)
                #endif
                    .accessibilityLabel(label)
                if !numeric {
                    if text.isEmpty {
                        // The system's button: read any other way, iOS asks for permission on every paste.
                        PasteButton(payloadType: String.self) { pasted in
                            let clean = prose ? pasted.first ?? "" : walletPasted(pasted.first ?? "")
                            Task { @MainActor in text = clean }
                        }
                        .labelStyle(.titleAndIcon)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                        .tint(palette.accent)
                    } else {
                        Button { text = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.bitchatSystem(size: 18))
                                .foregroundColor(palette.secondary)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(verbatim: "Clear"))
                    }
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, numeric ? 14 : 8)
            .padding(.vertical, 8)
            .frame(minHeight: 48)
        }
        .task { if focus { focused = true } }
        .onChange(of: text) { _, new in
            let clean = numeric ? String(new.filter(\.isNumber).prefix(9)) : prose ? new : walletPasted(new)
            if clean != new { text = clean }
        }
    }
}

/// Which mint an action uses. Hidden while the wallet holds one mint.
private struct WalletMintPicker: View {
    let mints: [CashuWallet.MintBalance]
    @Binding var selected: String?
    @ThemedPalette private var palette

    init(mints: [CashuWallet.MintBalance], selected: Binding<String?>) {
        (self.mints, _selected) = (mints, selected)
    }

    init(mints: [CashuWallet.MintBalance], selected: Binding<String>) {
        self.init(mints: mints, selected: Binding<String?>(get: { selected.wrappedValue }, set: { if let url = $0 { selected.wrappedValue = url } }))
    }

    var body: some View {
        if mints.count > 1 {
            VStack(spacing: 0) {
                ForEach(mints) { mint in
                    let isSelected = mint.url == (selected ?? mints.first?.url)
                    Button { selected = mint.url } label: {
                        HStack(spacing: 10) {
                            Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                                .font(.bitchatSystem(size: 13))
                                .foregroundColor(palette.accent)
                            Text(verbatim: walletHost(mint.url))
                                .bitchatFont(size: 13)
                                .foregroundColor(palette.primary)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(verbatim: walletSats(mint.balance))
                                .bitchatFont(size: 13)
                                .foregroundColor(palette.secondary)
                        }
                        .frame(minHeight: 36)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
    }
}

/// An invoice or token: as a QR code when it fits one, as text, and a copy action.
private struct WalletShareable: View {
    let text: String
    @State private var copied = false
    @ThemedPalette private var palette

    var body: some View {
        VStack(spacing: 12) {
            // Past this length a phone screen cannot show a QR code another phone can read.
            if text.count <= 1200 {
                QRCodeImage(data: text, size: 220)
                    .padding(10)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            Text(verbatim: text)
                .bitchatFont(size: 11)
                .foregroundColor(palette.secondary)
                .lineLimit(3)
                .truncationMode(.middle)
            WalletAction(title: copied ? "Copied" : "Copy", disabled: false) {
                ClipboardHelper.copy(text)
                copied = true
            }
        }
        .frame(maxWidth: .infinity)
    }
}
