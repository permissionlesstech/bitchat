//
// CashuDebugHook.swift
// bitchat
//
// DEBUG-only automation for on-device testing without touching the screen:
//   -cashuDebug "dev;mint=https://…;fund=2100;wallet;selftest;optin=on;nearby=21"
// Steps run in order after launch; progress is printed with a CASHUDBG prefix.
//   -cashuPreview <state> shows one state of the Nearby screens for a screenshot.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CoreBluetooth
import Foundation
import Network
import Tor
#if os(iOS)
import UIKit
#endif

func cashuDebugLog(_ message: String) {
    #if DEBUG
    print("CASHUDBG \(message)")
    #endif
}

#if DEBUG
/// What the script answers at the emoji check (`nearbycheck`).
@MainActor
private final class CashuDebugCheck {
    var match = true
}

extension ChatViewModel {
    @MainActor
    func cashuRunDebugScript() {
        // Read from the raw arguments: the UserDefaults argument domain may parse the value instead of returning it as typed.
        let arguments = ProcessInfo.processInfo.arguments
        let nearby = CashuNearby.shared
        if let flag = arguments.firstIndex(of: "-cashuPreview"), arguments.indices.contains(flag + 1) {
            nearby.show(preview: arguments[flag + 1])
        }
        guard let flag = arguments.firstIndex(of: "-cashuDebug"), arguments.indices.contains(flag + 1) else { return }
        let script = arguments[flag + 1]
        let wallet = CashuWallet.shared
        func summary() async -> String {
            guard let summary = try? await wallet.summary() else { return "wallet unavailable" }
            return "balance=\(summary.balance) pending=\(summary.pending) unconfirmed=\(summary.unconfirmed) moving=\(summary.moving) offline=\(wallet.offlineSending) refused=\(summary.doubleSpent.count) mints=\(summary.mints.map { "\($0.url)=\($0.balance)" }) offline=\(await wallet.offlineMints())"
        }
        Task { @MainActor in
            let check = CashuDebugCheck()
            var refusing: Task<Void, Error>?
            for step in script.split(separator: ";").map(String.init) {
                let parts = step.split(separator: "=", maxSplits: 1).map(String.init)
                let argument = parts.count > 1 ? parts[1] : ""
                cashuDebugLog("step \(step)")
                do {
                    switch parts[0] {
                    case "mint":
                        try await wallet.useMint(argument)
                    case "addmint":
                        cashuDebugLog("added \(try await wallet.addMint(argument))")
                    case "offline":
                        UserDefaults.standard.set(argument != "off", forKey: "cashu.debugOffline")
                    case "fund":
                        _ = try await wallet.fundingInvoice(amount: Int(argument) ?? 0)
                        var minted = 0
                        for _ in 0..<30 where minted == 0 {
                            try await Task.sleep(nanoseconds: 1_000_000_000)
                            do { minted = try await wallet.claimFunding() } catch { cashuDebugLog("claim failed: \(error)") }
                        }
                        cashuDebugLog("minted \(minted)")
                    case "token":
                        cashuDebugLog("token \(try await wallet.createToken(amount: Int(argument) ?? 0))")
                    case "claim":
                        cashuDebugLog("claimed \(try await wallet.receiveToken(argument))")
                    case "exact":
                        // Picks the proofs a payment of this amount would send, asking the mint for change if needed, and keeps them.
                        struct Kept: Error {}
                        do {
                            _ = try await wallet.send(amount: Int(argument) ?? 0, accepted: await wallet.mints()) { mint, proofs -> Bool in
                                cashuDebugLog("exact \(proofs.map(\.amount)) at \(mint)")
                                throw Kept()
                            }
                        } catch is Kept {}
                    case "optin":
                        do {
                            let moved = try await wallet.setOfflineSending(argument != "off")
                            cashuDebugLog("optin on=\(wallet.offlineSending) moved=\(moved)")
                        } catch { cashuDebugLog("optin failed: \(error.localizedDescription)") }
                    case "phrase":
                        // The words themselves stay out of the log; a fingerprint shows whether a seed is still the same one.
                        let prints = ["phrase", "device"].map { key in
                            keychain.load(key: key, service: "chat.bitchat.cashu.seed").map { $0.sha256Hash().hexEncodedString().prefix(6) } ?? "none"
                        }
                        cashuDebugLog("phrase words=\((try await wallet.recoveryPhrase())?.count ?? 0) offlineSending=\(wallet.offlineSending) seeds=\(prints)")
                    case "restore":
                        let words = (try await wallet.recoveryPhrase() ?? []).joined(separator: " ")
                        cashuDebugLog("restore found \(try await wallet.restore(phrase: words)) \(await summary())")
                    case "panic":
                        // The whole panic wipe, as the triple tap runs it. Erases this install's identity and chats.
                        panicClearAllData()
                    case "scrub":
                        await wallet.scrub()
                        cashuDebugLog("scrubbed history=\(await wallet.history().count) \(await summary())")
                    case "history":
                        for entry in await wallet.history() {
                            cashuDebugLog("history \(entry.kind) \(entry.amount) \(entry.peer ?? "") \(URL(string: entry.mint)?.host ?? "")")
                        }
                    case "migrate":
                        cashuDebugLog("pocket wallet holds \(CashuWalletStore.shared.spendableBalance(unit: "sat")) sat at \(CashuWalletStore.shared.activeMintURLs)")
                        cashuDebugLog("migrated \(await CashuPocketMigration.run(into: wallet)) \(await summary())")
                    case "wallet":
                        let synced = await wallet.sync()
                        cashuDebugLog("synced minted=\(synced.minted) settled=\(synced.settled) problem=\(synced.problem ?? "-")")
                        cashuDebugLog("summary \(await summary())")
                    case "probe":
                        // What the mint probe really does on this network, with its timing.
                        let start = Date()
                        cashuDebugLog("probe reachable=\(await wallet.reachable(await wallet.mints().first ?? "")) \(Date().timeIntervalSince(start))s")
                    case "tor":
                        // Whether a request leaves through Tor: by the mint probe's session, and by the bridge the wallet library uses.
                        let check = URL(string: "https://check.torproject.org/api/ip")!
                        func isTor(_ data: Data?) -> String {
                            ((try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any])?["IsTor"].map { "\($0)" } ?? "failed"
                        }
                        let ready = await CashuTor.ready(within: 60)
                        let session = try? await BoundedHTTPDataReader.fetch(request: URLRequest(url: check), using: TorURLSession.shared, context: .cashu, maximumBytes: 4096)
                        var bridge: Data?
                        if let address = try? CashuTor.proxy(), let parts = URLComponents(string: address),
                           let port = NWEndpoint.Port(rawValue: UInt16(parts.port ?? 0)) {
                            let proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))
                            proxy.applyCredential(username: parts.user ?? "", password: parts.password ?? "")
                            let configuration = URLSessionConfiguration.ephemeral
                            configuration.proxyConfigurations = [proxy]
                            do { bridge = try await URLSession(configuration: configuration).data(from: check).0 } catch { cashuDebugLog("tor bridge check: \(error.localizedDescription)") }
                        }
                        cashuDebugLog("tor wanted=\((try? CashuTor.proxy()) != nil) ready=\(ready) session=\(isTor(session)) bridge=\(isTor(bridge))")
                    case "dev":
                        // Accept development App Attest keys and debug-signed Android builds on this test device.
                        UserDefaults.standard.set(argument != "off", forKey: "cashu.debugDevelopmentPolicy")
                    case "selftest":
                        // Makes evidence on this device and checks it with the receiver's verifier.
                        do {
                            #if os(iOS)
                            try await CashuDeviceAttestor.prepare(keychain: keychain)
                            let k = try CashuEnvelope.publicKey(CashuEnvelope.randomBytes(32))
                            let secrets = ["synthetic-selftest"]
                            let digest = try CashuAttestationVerifier.paymentDigest(k: k, secrets: secrets)
                            try CashuAttestationVerifier.verify(try await CashuDeviceAttestor.evidence(digest: digest, keychain: keychain), k: k, secrets: secrets)
                            cashuDebugLog("selftest ok")
                            #else
                            throw CashuAttestationError.unsupported
                            #endif
                        } catch { cashuDebugLog("selftest failed: \(error.localizedDescription)") }
                    case "pay":
                        var target: PeerID?
                        for _ in 0..<90 where target == nil {
                            target = meshService.currentPeerSnapshots().first {
                                $0.isConnected && meshService.peerCapabilities($0.peerID).contains(.cashuNearby)
                            }?.peerID
                            if target == nil { try await Task.sleep(nanoseconds: 1_000_000_000) }
                        }
                        guard let target else { cashuDebugLog("no capable peer"); continue }
                        cashuDebugLog("paying \(argument) to \(target.id)")
                        cashuDebugLog(await nearby.pay(Int(argument) ?? 0, to: target).debugLine)
                    case "nearby":
                        refusing?.cancel()
                        guard argument != "off" else { nearby.stopAsking(); continue }
                        nearby.ask(amount: Int(argument).flatMap { $0 > 0 ? $0 : nil })
                        // The receiver's side of `nearbycheck=stop`.
                        refusing = Task { @MainActor in
                            while true {
                                if !check.match, case .checking = nearby.receiving {
                                    try await Task.sleep(nanoseconds: 4_000_000_000)
                                    nearby.refuseCheck()
                                }
                                try await Task.sleep(nanoseconds: 300_000_000)
                            }
                        }
                    case "nearbylist":
                        for _ in 0..<(Int(argument) ?? 1) {
                            let entries = nearby.list.map {
                                "\($0.name)|\($0.id)|\($0.request.amount.map(String.init) ?? "any")|\($0.request.mints.count)" + ($0.request.att == nil ? "" : "|offline")
                            }
                            cashuDebugLog("nearby list [\(entries.joined(separator: ", "))]")
                            try await Task.sleep(nanoseconds: 2_000_000_000)
                        }
                    case "nearbycheck":
                        check.match = argument != "stop"
                    case "nearbypay":
                        let wanted = argument.split(separator: ",", maxSplits: 1).map(String.init)
                        var found: CashuNearby.Entry?
                        for _ in 0..<80 where found == nil {
                            found = nearby.list.first { wanted.count < 2 || $0.name.localizedCaseInsensitiveContains(wanted[1]) }
                            if found == nil { try await Task.sleep(nanoseconds: 500_000_000) }
                        }
                        guard let entry = found else { cashuDebugLog("nearby pay result=failed:no request amount=0 takenBack=false"); continue }
                        let answers = Task { @MainActor in
                            while nearby.payment?.emojis.isEmpty != false { try await Task.sleep(nanoseconds: 200_000_000) }
                            try await Task.sleep(nanoseconds: 4_000_000_000)
                            nearby.answerCheck(match: check.match)
                            while nearby.payment?.phase != .amount { try await Task.sleep(nanoseconds: 200_000_000) }
                            nearby.confirm(amount: entry.request.amount ?? Int(wanted.first ?? "") ?? 0)
                        }
                        let outcome = await nearby.pay(entry)
                        answers.cancel()
                        cashuDebugLog(outcome.debugLine)
                    case "peers":
                        #if os(iOS)
                        cashuDebugLog("btAuth=\(CBManager.authorization.rawValue) activation=\(networkActivationAllowed)")
                        #endif
                        for _ in 0..<(Int(argument) ?? 1) {
                            #if os(iOS)
                            // appState 0 = active; bt 5 = powered on, 4 = off.
                            cashuDebugLog("appState=\(UIApplication.shared.applicationState.rawValue) bt=\(bluetoothState.rawValue)")
                            #endif
                            let peers = meshService.currentPeerSnapshots().map {
                                "\($0.peerID.id.prefix(8)) \($0.nickname) conn=\($0.isConnected) caps=\(meshService.peerCapabilities($0.peerID).rawValue) session=\(meshService.noiseSessionPublicKeyData(for: $0.peerID) != nil)"
                            }
                            cashuDebugLog("peers \(peers)")
                            try await Task.sleep(nanoseconds: 3_000_000_000)
                        }
                    case "sleep":
                        try await Task.sleep(nanoseconds: (UInt64(argument) ?? 1) * 1_000_000_000)
                    default:
                        cashuDebugLog("unknown step")
                    }
                } catch {
                    cashuDebugLog("step \(step) failed: \(error)")
                }
            }
            cashuDebugLog("script done")
        }
    }
}
#endif
