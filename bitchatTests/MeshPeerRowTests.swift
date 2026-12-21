//
// MeshPeerRowTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Testing
@testable import bitchat

/// The People sheet may only claim encryption for a live session, and may only
/// count people who are on the mesh right now.
@MainActor
struct MeshPeerRowTests {

    @Test func verifiedPeerWithoutASessionShowsTheSealAndNoEncryptionClaim() {
        let row = makeRow(encryptionStatus: .noHandshake, verifiedOffline: true)

        #expect(row.showsVerifiedSeal)
        #expect(row.visibleSessionStatus == nil)
        #expect(!spoken(row).contains(EncryptionStatus.noiseVerified.accessibilityDescription))
    }

    @Test func failedHandshakeStaysVisibleBehindIdentityTrust() {
        let verified = makeRow(isReachable: true, encryptionStatus: EncryptionStatus.none, verifiedOffline: true)
        let vouched = makeRow(isConnected: true, encryptionStatus: EncryptionStatus.none, vouched: true)

        #expect(verified.showsVerifiedSeal)
        for row in [verified, vouched] {
            #expect(row.visibleSessionStatus == EncryptionStatus.none)
            #expect(spoken(row).contains(EncryptionStatus.none.accessibilityDescription))
        }
    }

    @Test func liveSessionIsShownAndSpoken() {
        for status in [EncryptionStatus.noiseHandshaking, .noiseSecured, .noiseVerified] {
            let row = makeRow(isConnected: true, encryptionStatus: status)

            #expect(row.visibleSessionStatus == status)
            #expect(row.showsVerifiedSeal == (status == .noiseVerified))
            #expect(spoken(row).contains(status.accessibilityDescription))
        }
    }

    @Test func blockedPeerShowsNoTrustOrSession() {
        let row = makeRow(isConnected: true, isBlocked: true, encryptionStatus: .noiseVerified)

        #expect(!row.showsVerifiedSeal)
        #expect(row.visibleSessionStatus == nil)
        #expect(!spoken(row).contains(EncryptionStatus.noiseVerified.accessibilityDescription))
    }

    @Test func onlyConnectedAndRelayedPeersAreOnTheMesh() {
        #expect(makeRow(isConnected: true).isOnMesh)
        #expect(makeRow(isReachable: true).isOnMesh)
        #expect(!makeRow(isNostrAvailable: true).isOnMesh)
        #expect(!makeRow().isOnMesh)
        #expect(!makeRow(isMe: true, isConnected: true).isOnMesh)
    }

    private func spoken(_ row: MeshPeerRow) -> [String] {
        MeshPeerList.accessibilityDescription(for: row).components(separatedBy: ", ")
    }

    private func makeRow(
        isMe: Bool = false,
        isConnected: Bool = false,
        isReachable: Bool = false,
        isNostrAvailable: Bool = false,
        isBlocked: Bool = false,
        encryptionStatus: EncryptionStatus = .noHandshake,
        verifiedOffline: Bool = false,
        vouched: Bool = false
    ) -> MeshPeerRow {
        MeshPeerRow(
            peerID: PeerID(str: "1112131415161718"),
            displayName: "alice",
            isMe: isMe,
            hasUnread: false,
            isBlocked: isBlocked,
            isFavorite: false,
            isConnected: isConnected,
            isReachable: isReachable,
            isNostrAvailable: isNostrAvailable,
            encryptionStatus: encryptionStatus,
            showsVerifiedBadgeWhenOffline: verifiedOffline,
            showsVouchedBadge: vouched
        )
    }
}
