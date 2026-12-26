//
// AppClipHandoffImporter.swift
// bitchat
//
// Imports a sealed App Clip BLE session (identity keys, nickname, verified
// peers, and recent messages) into the full app on first upgrade launch,
// before NoiseEncryptionService / BLEService / OnboardingSheetView boot.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import CryptoKit
import Foundation

struct ImportedAppClipSession: Equatable, Sendable {
    let nickname: String
    let peers: [AppClipHandoffPeer]
    let messages: [AppClipHandoffMessage]
    let lastActivePeerIDHex: String?
}

enum AppClipHandoffImporter {
    private static let noiseStaticKeyAccount = "noiseStaticKey"
    private static let ed25519SigningKeyAccount = "ed25519SigningKey"
    private static let nicknameDefaultsKey = "bitchat.nickname"

    /// Imports an App Clip handoff into the full app ONLY when this full-app
    /// install does not yet have its own persisted Noise identity key.
    ///
    /// Must run AFTER `PrivacyModeSettings.migrateLegacyInstallIfNeeded()` so
    /// writing `bitchat.nickname` never tricks legacy 1.x migration into
    /// misclassifying a fresh App Clip upgrade as a 1.x Stealth upgrade, and
    /// BEFORE `AppRuntime()` initializes `NoiseEncryptionService` / `BLEService`.
    @discardableResult
    static func importIfFreshInstall(
        store: AppClipHandoffStore? = AppClipHandoffStore.makeShared(),
        keychain: KeychainManagerProtocol = KeychainManager.makeDefault(),
        idBridge: NostrIdentityBridge = .shared,
        defaults: UserDefaults = .standard,
        now: Date = Date()
    ) -> ImportedAppClipSession? {
        guard let store else {
            SecureLogger.warning("App Clip handoff skipped: shared App Group container unavailable", category: .security)
            return nil
        }
        guard let payload = store.pending(now: now) else {
            return nil
        }

        // Never overwrite an existing full-app identity.
        switch keychain.getIdentityKeyWithResult(forKey: noiseStaticKeyAccount) {
        case .success:
            SecureLogger.info("App Clip handoff ignored: full app already has an identity", category: .security)
            store.discardAll()
            return nil
        case .deviceLocked, .accessDenied, .authenticationFailed, .otherError:
            // Leave envelope intact to retry once Keychain unlocks.
            return nil
        case .itemNotFound:
            break
        }

        guard keychain.saveIdentityKey(payload.noiseStaticPrivateKey, forKey: noiseStaticKeyAccount) else {
            return nil
        }
        guard keychain.saveIdentityKey(payload.ed25519SigningPrivateKey, forKey: ed25519SigningKeyAccount) else {
            _ = keychain.deleteIdentityKey(forKey: noiseStaticKeyAccount)
            return nil
        }

        if let nostrKey = payload.nostrPrivateKey,
           let nostrIdentity = try? NostrIdentity(privateKeyData: nostrKey) {
            _ = try? idBridge.importNostrIdentity(nostrIdentity, deviceSeed: nil)
        }

        if !payload.nickname.isEmpty {
            defaults.set(payload.nickname, forKey: nicknameDefaultsKey)
        }
        OnboardingState.markCompleted(in: defaults)
        store.discardAll()

        SecureLogger.info(
            "Imported App Clip BLE identity (@\(payload.nickname), peers=\(payload.peers.count), messages=\(payload.messages.count))",
            category: .security
        )
        return ImportedAppClipSession(
            nickname: payload.nickname,
            peers: payload.peers,
            messages: payload.messages,
            lastActivePeerIDHex: payload.lastActivePeerIDHex
        )
    }

    /// Restores peer cryptographic bindings and recent messages from the Clip
    /// session into the live `AppRuntime` stores so the user lands directly in
    /// the conversation they were having before upgrading.
    @MainActor
    static func applyImportedSession(
        _ session: ImportedAppClipSession,
        identityManager: SecureIdentityStateManagerProtocol,
        conversations: ConversationStore,
        appChromeModel: AppChromeModel,
        locationChannelsModel: LocationChannelsModel,
        chatViewModel: ChatViewModel
    ) {
        var noiseKeyByShortPeerHex: [String: Data] = [:]
        var nicknameByShortPeerHex: [String: String] = [:]

        for peer in session.peers {
            let fp = peer.noiseFingerprint
            let shortHex = String(fp.prefix(16)).lowercased()
            noiseKeyByShortPeerHex[shortHex] = peer.noisePublicKey
            nicknameByShortPeerHex[shortHex] = peer.nickname
            identityManager.upsertCryptographicIdentity(
                fingerprint: fp,
                noisePublicKey: peer.noisePublicKey,
                signingPublicKey: peer.signingPublicKey,
                claimedNickname: peer.nickname
            )
            if peer.isVerified {
                identityManager.setVerified(fingerprint: fp, verified: true)
            }
        }

        for msg in session.messages {
            let senderID = PeerID(str: msg.senderPeerIDHex)
            if let recipientHex = msg.recipientPeerIDHex?.lowercased(), !recipientHex.isEmpty {
                let targetPeerID: PeerID
                if let fullNoiseKey = noiseKeyByShortPeerHex[recipientHex] {
                    targetPeerID = PeerID(hexData: fullNoiseKey)
                } else {
                    targetPeerID = PeerID(str: recipientHex)
                }
                let recipientNick = nicknameByShortPeerHex[recipientHex]
                let deliveryStatus: DeliveryStatus
                if msg.isFromSelf {
                    if msg.isDelivered {
                        deliveryStatus = .delivered(to: recipientNick ?? recipientHex, at: msg.timestamp)
                    } else {
                        deliveryStatus = .sent
                    }
                } else {
                    deliveryStatus = .delivered(to: session.nickname, at: msg.timestamp)
                }
                let bitchatMsg = BitchatMessage(
                    id: msg.id,
                    sender: msg.senderNickname,
                    content: msg.content,
                    timestamp: msg.timestamp,
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: msg.isFromSelf ? recipientNick : session.nickname,
                    senderPeerID: senderID,
                    deliveryStatus: deliveryStatus
                )
                _ = conversations.append(bitchatMsg, to: .directPeer(targetPeerID))
            } else {
                let bitchatMsg = BitchatMessage(
                    id: msg.id,
                    sender: msg.senderNickname,
                    content: msg.content,
                    timestamp: msg.timestamp,
                    isRelay: false,
                    isPrivate: false,
                    senderPeerID: senderID
                )
                _ = conversations.append(bitchatMsg, to: .mesh)
            }
        }

        if let lastPeerHex = session.lastActivePeerIDHex?.lowercased(), !lastPeerHex.isEmpty {
            let targetPeerID: PeerID
            if let fullNoiseKey = noiseKeyByShortPeerHex[lastPeerHex] {
                targetPeerID = PeerID(hexData: fullNoiseKey)
            } else {
                targetPeerID = PeerID(str: lastPeerHex)
            }
            appChromeModel.requestRootTab(.chats)
            chatViewModel.startPrivateChat(with: targetPeerID)
        } else {
            locationChannelsModel.select(.mesh)
            appChromeModel.requestRootTab(.nearby)
        }
    }
}
