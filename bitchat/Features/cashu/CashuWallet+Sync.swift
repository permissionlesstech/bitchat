//
// CashuWallet+Sync.swift
// bitchat
//
// What the wallet does whenever it may have the network, and the one-way move
// of ecash out of the pocket wallet (`CashuWalletStore`) this wallet replaces.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

extension CashuWallet {
    /// Moves in what the pocket wallet holds, takes back tokens nobody claimed, refreshes mint keys
    /// and attestation data, mints paid top-ups and settles ecash received offline. Every step is
    /// best-effort, so it also runs offline.
    @discardableResult
    func sync() async -> (minted: Int, settled: Int, problem: String?) {
        await CashuPocketMigration.run(into: self)
        // A wallet nobody has opened stays untouched: no mint learns about this device.
        guard exists else { return (0, 0, nil) }
        // A panic wipe that was cut short finishes before anything else reads the wallet.
        if FileManager.default.fileExists(atPath: scrubMarker.path) { await scrub() }
        await recover()
        await claimCarried()
        await retryTakeBacks()
        var problem: String?
        do { try await CashuRevocations.refresh() } catch { problem = "attestation security data could not refresh: \(error.localizedDescription)" }
        await refreshMintKeys()
        let minted = (try? await claimFunding()) ?? 0
        // Also stops counting the tokens this wallet handed out that were claimed since.
        let settled = await settle().amount
        // After the steps above: what they put under the other seed moves on with the rest.
        await sweep()
        #if os(iOS)
        try? await CashuDeviceAttestor.prepare(keychain: KeychainManager())
        #endif
        return (minted, settled, problem)
    }

    nonisolated var carriedFile: URL { directory.appendingPathComponent("carried.json") }

    // shortcut: a token its mint refuses for good is tried again on every sync. Upgrade if that is seen.
    /// Claims the tokens a panic wipe carried over from the pocket wallet, each once its mint answers.
    func claimCarried() async {
        guard var tokens = try? JSONDecoder().decode([String].self, from: Data(contentsOf: carriedFile)) else { return }
        for token in tokens {
            guard let mint = Self.tokenMint(token), await reachable(mint, patient: true), (try? await addMint(mint)) != nil,
                  (try? await receiveToken(token)) != nil else { continue }
            tokens.removeAll { $0 == token }
            try? JSONEncoder().encode(tokens).write(to: carriedFile, options: .atomic)
        }
        if tokens.isEmpty { try? FileManager.default.removeItem(at: carriedFile) }
    }
}

@MainActor
enum CashuPocketMigration {
    // shortcut: only sat ecash moves; other units stay in the pocket wallet's file. Upgrade if such balances exist in the field.
    /// Hands every sat the pocket wallet can spend to `wallet` as a bearer token, mint by mint, and
    /// returns the sats that arrived. A mint out of reach keeps its ecash where it is for the next run.
    @discardableResult
    static func run(into wallet: CashuWallet, from store: CashuWalletStore = .shared) async -> Int {
        guard !store.activeMintURLs.isEmpty else { return 0 }
        // Ecash the pocket wallet received offline becomes spendable here, where its mint answers.
        await store.syncPendingWithMints(respectingRecoveryBackoff: true)
        var moved = 0
        for mint in store.activeMintURLs {
            let amount = store.spendableBalance(unit: "sat", mintURL: mint)
            guard amount > 0, await wallet.reachable(mint),
                  // The whole balance is an exact amount: no swap, no fee on the pocket wallet's side.
                  let token = try? await store.prepareSendToken(amount: amount, unit: "sat", mintURL: mint, allowOnlineSplit: false) else { continue }
            do {
                // The user already trusted this mint with the ecash being moved.
                try await wallet.addMint(mint)
                moved += try await wallet.receiveToken(token, from: "pocket wallet")
            } catch {
                _ = store.cancelUnsentPreparedToken(token)
            }
        }
        return moved
    }

    // shortcut: ecash locked in an unfinished swap and units other than sat go with the pocket wallet.
    /// A panic wipe erases the pocket wallet. The sat ecash it could still spend is first written
    /// out as tokens, which `wallet` claims when their mint answers.
    static func carry(from store: CashuWalletStore, into wallet: CashuWallet = .shared) {
        let locked = store.pendingSwapInputIDs
        let spendable = store.proofs.filter { $0.status == .unspent && $0.unit == "sat" && !locked.contains($0.id) }
        guard !spendable.isEmpty else { return }
        var tokens = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: wallet.carriedFile))) ?? []
        for (mint, proofs) in Dictionary(grouping: spendable, by: \.mintURL) {
            guard let token = try? CashuProtocol.encodeV4Token(CashuToken(mintURL: mint, unit: "sat", memo: nil, proofs: proofs.map(\.proof))) else { continue }
            tokens.append(token)
        }
        try? FileManager.default.createDirectory(at: wallet.directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(tokens).write(to: wallet.carriedFile, options: .atomic)
    }
}
