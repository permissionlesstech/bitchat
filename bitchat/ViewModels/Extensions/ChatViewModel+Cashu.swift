//
// ChatViewModel+Cashu.swift
// bitchat
//
// Glue between the chat, the mesh and the wallet: `/pay <sats>` in a private
// chat pays the peer over the Noise session when its app speaks nearby
// payments (docs/cashu-nearby.md): swapped at once when the receiver reaches
// its mint, on device evidence when it does not (docs/cashu-attestation.md).
// Other peers get a bearer token (CommandProcessor).
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation

extension ChatViewModel {
    @MainActor
    func cashuStart() {
        let nearby = CashuNearby.shared
        nearby.mesh = meshService
        nearby.chatLine = { [weak self] peerID, text in self?.addLocalPrivateSystemMessage(text, to: peerID) }
        // The pocket wallet's ecash waits for its move, a token nobody took for its way back, and ecash received offline for its mint.
        Task { await CashuWallet.shared.sync() }
        #if DEBUG
        cashuRunDebugScript()
        #endif
    }

    /// False if this peer cannot be paid this way, so the caller falls back to a bearer token.
    @MainActor
    func cashuPay(amount: Int, to peerID: PeerID) -> Bool {
        // Members the wallet app's decoders do not know make it drop the message: only peers that advertise them get them.
        guard amount > 0, CashuWallet.shared.exists, meshService is MeshCashuPaying,
              meshService.peerCapabilities(peerID).contains(.cashuNearby) else { return false }
        let name = unifiedPeer(for: peerID)?.nickname ?? "anon"
        addLocalPrivateSystemMessage("paying \(walletSats(amount)) sat to \(name)…", to: peerID)
        Task { @MainActor in
            let outcome = await CashuNearby.shared.pay(amount, to: peerID)
            cashuDebugLog(outcome.debugLine)
            addLocalPrivateSystemMessage((outcome.good ? "✓ " : "") + outcome.words(name), to: peerID)
        }
        return true
    }

    // MARK: - /wallet

    @MainActor
    func cashuWallet(fund amount: Int?) {
        let destination = currentCommandDestination()
        let wallet = CashuWallet.shared
        Task { @MainActor in
            do {
                if let amount {
                    let invoice = try await wallet.fundingInvoice(amount: amount)
                    addCommandOutput("pay this lightning invoice, then run /wallet:\n\(invoice)", to: destination)
                    return
                }
                // Everything that needs the network is best-effort so /wallet works offline.
                let synced = await wallet.sync()
                if let problem = synced.problem { addCommandOutput(problem, to: destination) }
                let summary = try await wallet.summary()
                let hosts = summary.mints.isEmpty ? "no mint yet" : summary.mints.compactMap { URL(string: $0.url)?.host }.joined(separator: ", ")
                var lines = ["🥜 wallet: \(summary.balance) sat · \(hosts)"]
                if synced.minted > 0 { lines.append("topped up \(synced.minted) sat") }
                if synced.settled > 0 { lines.append("settled \(synced.settled) sat") }
                if summary.pending > 0 { lines.append("\(summary.pending) sat received offline, waiting to settle") }
                if summary.unconfirmed > 0 { lines.append("\(summary.unconfirmed) sat received unconfirmed — not yours until the mint settles it") }
                for bad in summary.doubleSpent { lines.append("⚠️ \(bad.amount) sat from \(bad.sender) was refused by the mint") }
                lines.append("/pay <sats> in a private chat pays that person")
                if wallet.offlineSending, !CashuDeviceAttestor.isReady(keychain: keychain) {
                    lines.append("this device can't attest payments yet: it can receive, and pay receivers that are online")
                }
                addCommandOutput(lines.joined(separator: "\n"), to: destination)
            } catch {
                addCommandOutput("wallet error: \(error.localizedDescription)", to: destination)
            }
        }
    }
}
