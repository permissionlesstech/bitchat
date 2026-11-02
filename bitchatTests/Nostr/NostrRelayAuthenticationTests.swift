//
// NostrRelayAuthenticationTests.swift
// bitchatTests
//
// Ports of the Android NostrRelayAuthenticationTest and
// NostrRelayAuthenticationSessionTest suites (bitchat-android #987):
// the NIP-42 proof golden vector, the per-identity state machine, and
// the per-socket session's independent-authorization semantics.
//

import Testing
import Foundation
import BitFoundation
@testable import bitchat

@MainActor
struct NostrRelayAuthenticationTests {

    @Test
    func authenticationProofMatchesLiteralNIP01HashAndVerifiesWithAccountKey() throws {
        let identity = try fixedIdentity(suffix: "1")
        let proof = try NostrProtocol.createRelayAuthentication(
            relayURL: "wss://relay.example/",
            challenge: "synthetic-challenge",
            identity: identity,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        #expect(proof.id == "7bd62f9e67246e6467dac414432c90e99694055a08ffd1b8dbfcf4f07788cba3")
        #expect(proof.pubkey == identity.publicKeyHex)
        #expect(proof.kind == NostrProtocol.EventKind.relayAuth.rawValue)
        #expect(proof.content == "")
        #expect(proof.isValidSignature())

        let wire = try JSONEncoder().encode(NostrRequest.auth(proof))
        let frame: [Any] = try #require(JSONSerialization.jsonObject(with: wire) as? [Any])
        #expect(frame[0] as? String == "AUTH")
        let eventJSON: [String: Any] = try #require(frame[1] as? [String: Any])
        #expect(eventJSON["id"] as? String == proof.id)
        #expect(eventJSON["pubkey"] as? String == proof.pubkey)
        #expect(eventJSON["created_at"] as? Int == 1_700_000_000)
        #expect(eventJSON["kind"] as? Int == 22242)
        #expect(eventJSON["content"] as? String == "")
        let tags: [[String]] = try #require(eventJSON["tags"] as? [[String]])
        #expect(tags == [["relay", "wss://relay.example/"], ["challenge", "synthetic-challenge"]])
        #expect(eventJSON["sig"] as? String == proof.sig)
    }

    @Test
    func challengeAdvertisingSupportDoesNotDiscloseIdentityUntilRequired() {
        let auth = NostrRelayAuthentication()
        #expect(auth.onChallenge("challenge").challenge == nil)
        #expect(auth.onSubscriptionRejected("sub").challenge == "challenge")
        #expect(auth.onSubscriptionRejected("sub").challenge == nil)
        #expect(auth.onEventRejected("event").challenge == nil)
        #expect(auth.recordProof(challenge: "challenge", eventId: "proof"))

        #expect(!auth.onOk(eventId: "unrelated", accepted: true).authResponse)
        let accepted = auth.onOk(eventId: "proof", accepted: true)
        #expect(accepted.authResponse)
        #expect(accepted.subscriptionIds == Set(["sub"]))
        #expect(accepted.eventIds == Set(["event"]))
        #expect(auth.onSubscriptionRejected("sub").subscriptionIds.isEmpty)
        #expect(auth.onEventRejected("event").eventIds.isEmpty)
    }

    @Test
    func rejectionArrivingBeforeTheChallengeIsRetiedOnlyAfterMatchingSuccessfulProof() {
        let auth = NostrRelayAuthentication()
        #expect(auth.onEventRejected("event").challenge == nil)
        #expect(auth.onChallenge("challenge").challenge == "challenge")
        #expect(auth.recordProof(challenge: "challenge", eventId: "proof"))
        #expect(auth.onOk(eventId: "other-proof", accepted: true).eventIds.isEmpty)
        #expect(auth.onOk(eventId: "proof", accepted: true).eventIds == Set(["event"]))
        #expect(!auth.onOk(eventId: "proof", accepted: true).authResponse)
    }

    @Test
    func deniedIdentityAndRepeatedChallengesNeverCauseAnAuthenticationLoop() {
        let auth = NostrRelayAuthentication()
        auth.onChallenge("challenge")
        auth.onEventRejected("event")
        #expect(auth.recordProof(challenge: "challenge", eventId: "proof"))
        let denied = auth.onOk(eventId: "proof", accepted: false)
        #expect(denied.rejected)
        #expect(denied.eventIds.isEmpty)
        #expect(auth.onChallenge("challenge").challenge == nil)
        #expect(auth.onEventRejected("event").challenge == nil)
        #expect(auth.onSubscriptionRejected("sub").challenge == nil)
    }

    @Test
    func rotatedChallengeInvalidatesOldProofAndReplayGuards() {
        let auth = NostrRelayAuthentication()
        auth.onChallenge("old")
        auth.onSubscriptionRejected("sub")
        #expect(auth.recordProof(challenge: "old", eventId: "old-proof"))
        #expect(auth.onChallenge("new").challenge == "new")
        #expect(!auth.recordProof(challenge: "old", eventId: "obsolete"))
        #expect(!auth.onOk(eventId: "old-proof", accepted: true).authResponse)
        #expect(auth.recordProof(challenge: "new", eventId: "new-proof"))
        #expect(auth.onOk(eventId: "new-proof", accepted: true).subscriptionIds == Set(["sub"]))
    }

    @Test
    func lateAuthRequiredRejectionIsReplayedOnceOnAnAuthenticatedSession() {
        let auth = NostrRelayAuthentication()
        auth.onChallenge("challenge")
        auth.onSubscriptionRejected("first")
        #expect(auth.recordProof(challenge: "challenge", eventId: "proof"))
        auth.onOk(eventId: "proof", accepted: true)
        #expect(auth.onSubscriptionRejected("late").subscriptionIds == Set(["late"]))
        #expect(auth.onEventRejected("event").eventIds == Set(["event"]))
        #expect(auth.onSubscriptionRejected("late").subscriptionIds.isEmpty)
        #expect(auth.onEventRejected("event").eventIds.isEmpty)
    }

    @Test
    func unsubscribeAndPrivacyPurgeRemoveBlockedOperationsBeforeAuthCompletes() {
        let auth = NostrRelayAuthentication()
        auth.onChallenge("challenge")
        auth.onSubscriptionRejected("removed")
        auth.onSubscriptionRejected("retained")
        auth.onEventRejected("revoked")
        auth.onEventRejected("manual")
        #expect(auth.recordProof(challenge: "challenge", eventId: "proof"))
        auth.forgetSubscription("removed")
        auth.forgetEvent("revoked")

        let accepted = auth.onOk(eventId: "proof", accepted: true)
        #expect(accepted.subscriptionIds == Set(["retained"]))
        #expect(accepted.eventIds == Set(["manual"]))
    }

    @Test
    func freshConnectionRequiresItsOwnChallengeAndLimitsChallengeChurn() {
        let auth = NostrRelayAuthentication()
        auth.onEventRejected("event")
        for index in 0..<3 {
            #expect(auth.onChallenge("challenge-\(index)").challenge == "challenge-\(index)")
        }
        #expect(auth.onChallenge("excess").challenge == nil)
        #expect(auth.onChallenge(String(repeating: "x", count: 4097)).challenge == nil)

        let reconnected = NostrRelayAuthentication()
        #expect(reconnected.onEventRejected("event").challenge == nil)
        #expect(reconnected.onChallenge("fresh").challenge == "fresh")
    }

    @Test
    func malformedAuthenticationFramesCannotBeCoercedIntoSuccessfulResponses() {
        #expect(NostrRelayAuthentication.isAuthRequired("auth-required: authenticate"))
        #expect(!NostrRelayAuthentication.isAuthRequired("restricted: not a member"))
        #expect(!NostrRelayAuthentication.isAuthRequired(nil))
        #expect(NostrRelayAuthentication.isValidChallenge("challenge"))
        #expect(!NostrRelayAuthentication.isValidChallenge(""))
        #expect(!NostrRelayAuthentication.isValidChallenge(String(repeating: "x", count: 4097)))
    }

    // MARK: - Per-socket session (Android: NostrRelayAuthenticationSessionTest)

    @Test
    func acceptingOneKeyDoesNotAuthorizeOrReplayADifferentKeysOperations() throws {
        let session = NostrRelayAuthenticationSession()
        let first = try fixedIdentity(suffix: "1")
        let second = try fixedIdentity(suffix: "2")
        session.onChallenge("synthetic-challenge")
        session.onSubscriptionRejected("first", identity: first)
        session.onEventRejected("1", identity: first)
        session.onSubscriptionRejected("second", identity: second)
        session.onEventRejected("2", identity: second)
        #expect(session.recordProof(identity: first, challenge: "synthetic-challenge", eventID: "first-proof"))
        #expect(session.recordProof(identity: second, challenge: "synthetic-challenge", eventID: "second-proof"))

        let accepted = try #require(session.onOk(eventId: "first-proof", accepted: true))
        #expect(accepted.identity.publicKeyHex == first.publicKeyHex)
        #expect(accepted.actions.subscriptionIds == Set(["first"]))
        #expect(accepted.actions.eventIds == Set(["1"]))
        let denied = try #require(session.onOk(eventId: "second-proof", accepted: false))
        #expect(denied.actions.rejected)
        #expect(denied.actions.subscriptionIds.isEmpty)
        #expect(denied.actions.eventIds.isEmpty)
    }

    @Test
    func sameSignedPublicationRetainsSeparateDeliveryContextsForDistinctIdentities() throws {
        let session = NostrRelayAuthenticationSession()
        let first = try fixedIdentity(suffix: "1")
        let second = try fixedIdentity(suffix: "2")
        session.onEventRejected("1", identity: first)
        session.onEventRejected("2", identity: second)
        let proofs = session.onChallenge("synthetic-challenge")
        #expect(Set(proofs.map(\.identity.publicKeyHex)) == Set([first.publicKeyHex, second.publicKeyHex]))
        #expect(proofs.allSatisfy { $0.actions.challenge == "synthetic-challenge" })
        #expect(session.recordProof(identity: first, challenge: "synthetic-challenge", eventID: "first-proof"))
        #expect(session.recordProof(identity: second, challenge: "synthetic-challenge", eventID: "second-proof"))
        session.forgetEvent("1")
        #expect(try #require(session.onOk(eventId: "first-proof", accepted: true)).actions.eventIds.isEmpty)
        #expect(try #require(session.onOk(eventId: "second-proof", accepted: true)).actions.eventIds == Set(["2"]))
    }

    @Test
    func revokedOperationsCannotInitiateIdentityDisclosureOnALaterChallenge() throws {
        let session = NostrRelayAuthenticationSession()
        let first = try fixedIdentity(suffix: "1")
        let second = try fixedIdentity(suffix: "2")
        session.onSubscriptionRejected("revoked", identity: first)
        session.onEventRejected("1", identity: second)
        session.forgetSubscription("revoked")
        session.forgetEvent("1")
        #expect(session.onChallenge("synthetic-challenge").allSatisfy { $0.actions.challenge == nil })
        #expect(session.onOk(eventId: "foreign-proof", accepted: true) == nil)
    }

    // MARK: - Fixtures

    /// Fixed test identity (Android: `NostrIdentity.fromPrivateKey("0".repeat(63) + n)`).
    private func fixedIdentity(suffix: String) throws -> NostrIdentity {
        let keyData = Data(hexString: String(repeating: "0", count: 63) + suffix)
        guard let keyData else {
            throw NostrError.invalidEvent
        }
        return try NostrIdentity(privateKeyData: keyData)
    }
}
