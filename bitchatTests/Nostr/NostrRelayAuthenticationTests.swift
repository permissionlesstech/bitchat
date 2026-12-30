//
// NostrRelayAuthenticationTests.swift
// bitchatTests
//
// Tests for NIP-42 proof creation (golden vector) and the single `@MainActor`
// `NostrRelayAuthentication` per-socket state machine for `#p` inbox `REQ`s.
//

import BitFoundation
import Foundation
import Testing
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
    func challengeAdvertisingSupportDoesNotDiscloseIdentityUntilRequired() throws {
        let identity = try fixedIdentity(suffix: "1")
        var auth = NostrRelayAuthentication()
        let initialChallenge = auth.onChallenge("challenge")
        #expect(initialChallenge.isEmpty)

        let firstResult = auth.onSubscriptionRejected("sub", identity: identity)
        let first = try #require(firstResult)
        #expect(first.actions.challenge == "challenge")
        #expect(first.actions.proofSubscriptionIds == Set(["sub"]))

        let recorded = auth.recordProof(identity: identity, challenge: "challenge", eventID: "proof")
        #expect(recorded)

        let duplicate = auth.onSubscriptionRejected("sub", identity: identity)
        #expect(duplicate?.actions.challenge == nil)

        let unrelatedOk = auth.onOk(eventId: "unrelated", accepted: true)
        #expect(unrelatedOk == nil)

        let acceptedResult = auth.onOk(eventId: "proof", accepted: true)
        let accepted = try #require(acceptedResult)
        #expect(accepted.actions.authResponse)
        #expect(accepted.actions.subscriptionIds == Set(["sub"]))

        let afterAccept = auth.onSubscriptionRejected("sub", identity: identity)
        #expect(afterAccept?.actions.subscriptionIds.isEmpty == true)
    }

    @Test
    func rejectionArrivingBeforeTheChallengeIsRetriedOnlyAfterMatchingSuccessfulProof() throws {
        let identity = try fixedIdentity(suffix: "1")
        var auth = NostrRelayAuthentication()
        let beforeChallenge = auth.onSubscriptionRejected("sub", identity: identity)
        #expect(beforeChallenge?.actions.challenge == nil)
        #expect(auth.isAwaitingAuth(forSubscription: "sub", identity: identity))
        #expect(auth.hasPendingAuth)

        let challenged = auth.onChallenge("challenge")
        #expect(challenged.count == 1)
        #expect(challenged[0].actions.challenge == "challenge")

        let recorded = auth.recordProof(identity: identity, challenge: "challenge", eventID: "proof")
        #expect(recorded)

        let otherOk = auth.onOk(eventId: "other-proof", accepted: true)
        #expect(otherOk == nil)

        let acceptedResult = auth.onOk(eventId: "proof", accepted: true)
        let accepted = try #require(acceptedResult)
        #expect(accepted.actions.subscriptionIds == Set(["sub"]))
        #expect(!auth.hasPendingAuth)

        let replayOk = auth.onOk(eventId: "proof", accepted: true)
        #expect(replayOk == nil)
    }

    @Test
    func unrecordedProofDoesNotConsumeAttemptOrJamLaterSubscriptionsOnSameChallenge() throws {
        let identity = try fixedIdentity(suffix: "1")
        var auth = NostrRelayAuthentication()
        auth.onChallenge("challenge")

        // First subscription requests a proof, but loses consent before `recordProof`.
        let firstResult = auth.onSubscriptionRejected("cancelled-sub", identity: identity)
        let first = try #require(firstResult)
        #expect(first.actions.challenge == "challenge")
        auth.forgetSubscription("cancelled-sub")

        // A later subscription on the same challenge must still be able to authenticate.
        let secondResult = auth.onSubscriptionRejected("live-sub", identity: identity)
        let second = try #require(secondResult)
        #expect(second.actions.challenge == "challenge")

        let recorded = auth.recordProof(identity: identity, challenge: "challenge", eventID: "proof")
        #expect(recorded)

        let acceptedResult = auth.onOk(eventId: "proof", accepted: true)
        let accepted = try #require(acceptedResult)
        #expect(accepted.actions.subscriptionIds == Set(["live-sub"]))
    }

    @Test
    func deniedIdentityAndRepeatedChallengesNeverCauseAnAuthenticationLoop() throws {
        let identity = try fixedIdentity(suffix: "1")
        var auth = NostrRelayAuthentication()
        auth.onChallenge("challenge")
        auth.onSubscriptionRejected("sub-1", identity: identity)

        let recorded = auth.recordProof(identity: identity, challenge: "challenge", eventID: "proof")
        #expect(recorded)

        let deniedResult = auth.onOk(eventId: "proof", accepted: false)
        let denied = try #require(deniedResult)
        #expect(denied.actions.rejected)
        #expect(denied.actions.subscriptionIds.isEmpty)
        #expect(denied.actions.rejectedSubscriptionIds == Set(["sub-1"]))
        #expect(!auth.hasPendingAuth)

        let sameChallenge = auth.onChallenge("challenge")
        #expect(sameChallenge.isEmpty)

        let laterSub = auth.onSubscriptionRejected("sub-2", identity: identity)
        #expect(laterSub?.actions.challenge == nil)
    }

    @Test
    func rotatedChallengeInvalidatesOldProofAndReplayGuards() throws {
        let identity = try fixedIdentity(suffix: "1")
        var auth = NostrRelayAuthentication()
        auth.onChallenge("old")
        auth.onSubscriptionRejected("sub", identity: identity)

        let oldRecorded = auth.recordProof(identity: identity, challenge: "old", eventID: "old-proof")
        #expect(oldRecorded)

        let rotated = auth.onChallenge("new")
        #expect(rotated.count == 1)
        #expect(rotated[0].actions.challenge == "new")

        let obsoleteRecorded = auth.recordProof(identity: identity, challenge: "old", eventID: "obsolete")
        #expect(!obsoleteRecorded)

        let oldOk = auth.onOk(eventId: "old-proof", accepted: true)
        #expect(oldOk == nil)

        let newRecorded = auth.recordProof(identity: identity, challenge: "new", eventID: "new-proof")
        #expect(newRecorded)

        let acceptedResult = auth.onOk(eventId: "new-proof", accepted: true)
        let accepted = try #require(acceptedResult)
        #expect(accepted.actions.subscriptionIds == Set(["sub"]))
    }

    @Test
    func lateAuthRequiredRejectionIsReplayedOnceOnAnAuthenticatedSession() throws {
        let identity = try fixedIdentity(suffix: "1")
        var auth = NostrRelayAuthentication()
        auth.onChallenge("challenge")
        auth.onSubscriptionRejected("first", identity: identity)

        let recorded = auth.recordProof(identity: identity, challenge: "challenge", eventID: "proof")
        #expect(recorded)
        auth.onOk(eventId: "proof", accepted: true)

        let lateFirst = auth.onSubscriptionRejected("late", identity: identity)
        #expect(lateFirst?.actions.subscriptionIds == Set(["late"]))

        let lateSecond = auth.onSubscriptionRejected("late", identity: identity)
        #expect(lateSecond?.actions.subscriptionIds.isEmpty == true)
    }

    @Test
    func unsubscribeRemovesBlockedSubscriptionBeforeAuthCompletes() throws {
        let identity = try fixedIdentity(suffix: "1")
        var auth = NostrRelayAuthentication()
        auth.onChallenge("challenge")
        auth.onSubscriptionRejected("removed", identity: identity)
        auth.onSubscriptionRejected("retained", identity: identity)

        let recorded = auth.recordProof(identity: identity, challenge: "challenge", eventID: "proof")
        #expect(recorded)
        auth.forgetSubscription("removed")

        let acceptedResult = auth.onOk(eventId: "proof", accepted: true)
        let accepted = try #require(acceptedResult)
        #expect(accepted.actions.subscriptionIds == Set(["retained"]))
    }

    @Test
    func freshConnectionRequiresItsOwnChallengeAndLimitsChallengeChurn() throws {
        let identity = try fixedIdentity(suffix: "1")
        var auth = NostrRelayAuthentication()
        auth.onSubscriptionRejected("sub", identity: identity)
        for index in 0..<3 {
            let challenge = "challenge-\(index)"
            let actions = auth.onChallenge(challenge)
            #expect(actions.count == 1)
            #expect(actions[0].actions.challenge == challenge)
            let recorded = auth.recordProof(identity: identity, challenge: challenge, eventID: "proof-\(index)")
            #expect(recorded)
        }
        let excess = auth.onChallenge("excess")
        #expect(excess.allSatisfy { $0.actions.challenge == nil })

        let oversized = auth.onChallenge(String(repeating: "x", count: 4097))
        #expect(oversized.isEmpty)

        var reconnected = NostrRelayAuthentication()
        let beforeFresh = reconnected.onSubscriptionRejected("sub", identity: identity)
        #expect(beforeFresh?.actions.challenge == nil)

        let fresh = reconnected.onChallenge("fresh")
        #expect(fresh.first?.actions.challenge == "fresh")
    }

    @Test
    func malformedAuthenticationFramesCannotBeCoercedIntoSuccessfulResponses() {
        #expect(NostrRelayAuthentication.isAuthRequired("auth-required: authenticate"))
        #expect(NostrRelayAuthentication.isAuthRequired("ERROR: auth-required: authenticate"))
        #expect(!NostrRelayAuthentication.isAuthRequired("ERROR: restricted: not a member"))
        #expect(!NostrRelayAuthentication.isAuthRequired("restricted: auth-required: authenticate"))
        #expect(!NostrRelayAuthentication.isAuthRequired("restricted: not a member"))
        #expect(!NostrRelayAuthentication.isAuthRequired(nil))
        #expect(NostrRelayAuthentication.isValidChallenge("challenge"))
        #expect(!NostrRelayAuthentication.isValidChallenge(""))
        #expect(!NostrRelayAuthentication.isValidChallenge(String(repeating: "x", count: 4097)))
    }

    @Test
    func closedFrameAcceptsFourthNIP01Element() {
        let parsed = ParsedInbound(.string(#"["CLOSED","sub1","rate-limited: slow down","2500"]"#))
        if let parsed, case .closed(let subscriptionId, let message) = parsed {
            #expect(subscriptionId == "sub1")
            #expect(message == "rate-limited: slow down")
        } else {
            Issue.record("Expected four-element CLOSED frame to parse")
        }

        let short = ParsedInbound(.string(#"["CLOSED","sub1"]"#))
        if short != nil {
            Issue.record("Expected short CLOSED frame to be rejected")
        }
    }

    @Test
    func acceptingOneKeyDoesNotAuthorizeOrReplayADifferentKeysSubscriptions() throws {
        var auth = NostrRelayAuthentication()
        let first = try fixedIdentity(suffix: "1")
        let second = try fixedIdentity(suffix: "2")
        auth.onChallenge("synthetic-challenge")
        auth.onSubscriptionRejected("first", identity: first)
        auth.onSubscriptionRejected("second", identity: second)

        let firstRecorded = auth.recordProof(identity: first, challenge: "synthetic-challenge", eventID: "first-proof")
        #expect(firstRecorded)
        let secondRecorded = auth.recordProof(identity: second, challenge: "synthetic-challenge", eventID: "second-proof")
        #expect(secondRecorded)

        let acceptedResult = auth.onOk(eventId: "first-proof", accepted: true)
        let accepted = try #require(acceptedResult)
        #expect(accepted.identity.publicKeyHex == first.publicKeyHex)
        #expect(accepted.actions.subscriptionIds == Set(["first"]))

        let deniedResult = auth.onOk(eventId: "second-proof", accepted: false)
        let denied = try #require(deniedResult)
        #expect(denied.identity.publicKeyHex == second.publicKeyHex)
        #expect(denied.actions.rejected)
        #expect(denied.actions.subscriptionIds.isEmpty)
        #expect(denied.actions.rejectedSubscriptionIds == Set(["second"]))
    }

    @Test
    func revokedSubscriptionCannotInitiateIdentityDisclosureOnALaterChallenge() throws {
        var auth = NostrRelayAuthentication()
        let first = try fixedIdentity(suffix: "1")
        auth.onSubscriptionRejected("revoked", identity: first)
        auth.forgetSubscription("revoked")

        let challenged = auth.onChallenge("synthetic-challenge")
        #expect(challenged.allSatisfy { $0.actions.challenge == nil })

        let foreignOk = auth.onOk(eventId: "foreign-proof", accepted: true)
        #expect(foreignOk == nil)
    }

    // MARK: - Fixtures

    /// Fixed test identity (31 zero bytes + 1 hex nibble).
    private func fixedIdentity(suffix: String) throws -> NostrIdentity {
        let keyData = Data(hexString: String(repeating: "0", count: 63) + suffix)
        guard let keyData else {
            throw NostrError.invalidEvent
        }
        return try NostrIdentity(privateKeyData: keyData)
    }
}
