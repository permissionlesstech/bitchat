//
// CrewModeTests.swift
// bitchatTests
//
// Tests for Offline Crew Mode: co-admin groups (up to 64 members), encrypted
// Crew Radar location beacons & anti-spoofing signatures, structured check-ins,
// Haversine distance/bearing math, and CrewInvite universal link round-trip.
//

import BitFoundation
import CryptoKit
import Foundation
import Testing
@testable import bitchat

struct CrewModeTests {

    private func makeTestMember(_ name: String) -> (member: GroupMember, signingKey: Curve25519.Signing.PrivateKey, noisePub: Data) {
        let noisePriv = Curve25519.KeyAgreement.PrivateKey()
        let signingPriv = Curve25519.Signing.PrivateKey()
        let noisePub = noisePriv.publicKey.rawRepresentation
        let fp = noisePub.sha256Fingerprint()
        let member = GroupMember(
            fingerprint: fp,
            signingKey: signingPriv.publicKey.rawRepresentation,
            nickname: name
        )
        return (member, signingPriv, noisePub)
    }

    @Test func coAdminSignedGroupStateAndUnauthorizedRejection() throws {
        let founder = makeTestMember("Alice")
        let coAdmin = makeTestMember("Bob")
        let member = makeTestMember("Carol")
        let groupID = Data((0..<16).map { UInt8($0) })
        let key1 = Data(repeating: 0x11, count: 32)
        let key2 = Data(repeating: 0x22, count: 32)

        // Epoch 1: founder promotes Bob to co-admin and enables Crew Mode
        let groupV1 = BitchatGroup(
            groupID: groupID,
            name: "Basecamp Crew",
            epoch: 1,
            members: [founder.member, coAdmin.member, member.member],
            creatorFingerprint: founder.member.fingerprint,
            adminFingerprints: [founder.member.fingerprint, coAdmin.member.fingerprint],
            crewModeEnabled: true
        )
        let founderState = try #require(GroupStatePayload.makeSigned(
            group: groupV1,
            key: key1,
            signerFingerprint: founder.member.fingerprint,
            sign: { try? founder.signingKey.signature(for: $0) }
        ))
        let encoded1 = try #require(founderState.encode())
        let decoded1 = try #require(GroupStatePayload.decode(encoded1))
        #expect(decoded1.crewModeEnabled == true)
        #expect(decoded1.adminFingerprints.contains(coAdmin.member.fingerprint))
        #expect(decoded1.verifyAuthorizedSignature(authorizedAdmins: [founder.member.fingerprint]))

        // Epoch 2: co-admin Bob rotates key & removes Carol without founder present!
        let groupV2 = BitchatGroup(
            groupID: groupID,
            name: "Basecamp Crew",
            epoch: 2,
            members: [founder.member, coAdmin.member],
            creatorFingerprint: founder.member.fingerprint,
            adminFingerprints: [founder.member.fingerprint, coAdmin.member.fingerprint],
            crewModeEnabled: true
        )
        let coAdminState = try #require(GroupStatePayload.makeSigned(
            group: groupV2,
            key: key2,
            signerFingerprint: coAdmin.member.fingerprint,
            sign: { try? coAdmin.signingKey.signature(for: $0) }
        ))
        let encoded2 = try #require(coAdminState.encode())
        let decoded2 = try #require(GroupStatePayload.decode(encoded2))
        let storedAdmins = Set(decoded1.adminFingerprints)
        #expect(decoded2.verifyAuthorizedSignature(authorizedAdmins: storedAdmins))

        // Non-admin Carol attempting to sign epoch 3 MUST be rejected
        let rogueState = try #require(GroupStatePayload.makeSigned(
            group: groupV1,
            key: key2,
            signerFingerprint: member.member.fingerprint,
            sign: { try? member.signingKey.signature(for: $0) }
        ))
        #expect(!rogueState.verifyAuthorizedSignature(authorizedAdmins: storedAdmins))
    }

    @Test func sixtyFourMemberRosterEncodesAndDecodes() throws {
        let members = (0..<64).map { makeTestMember("peer\($0)").member }
        let encoded = try #require(GroupRosterCoding.encode(members))
        let decoded = try #require(GroupRosterCoding.decode(encoded))
        #expect(decoded.count == 64)
        #expect(decoded.last?.nickname == "peer63")
    }

    @Test func encryptedCrewLocationBeaconAndCheckInRoundTrip() throws {
        let alice = makeTestMember("Alice")
        let groupID = Data(repeating: 0xAB, count: 16)
        let key = Data(repeating: 0xCD, count: 32)
        let beacon = CrewLocationBeacon(
            latitude: 37.774929,
            longitude: -122.419416,
            accuracyMeters: 12,
            headingDegrees: 145,
            batteryPercent: 83,
            ttlSeconds: 1800
        )
        let checkIn = CrewCheckInPayload(status: .safe, batteryPercent: 83)

        let sealed = try GroupCrypto.sealMessage(
            content: "✅ Safe · 83%",
            messageID: "crew-msg-1",
            senderNickname: "Alice",
            senderSigningKey: alice.member.signingKey,
            crewLocation: beacon,
            crewCheckIn: checkIn,
            timestampMs: 1_700_000_000_000,
            groupID: groupID,
            epoch: 1,
            key: key,
            sign: { try? alice.signingKey.signature(for: $0) }
        )

        let envelope = try #require(GroupMessageEnvelope.decode(sealed))
        #expect(!envelope.isSilentTelemetry)
        let opened = try GroupCrypto.openMessage(envelope, key: key)
        #expect(opened.content == "✅ Safe · 83%")
        #expect(opened.crewCheckIn == checkIn)
        let decodedBeacon = try #require(opened.crewLocation)
        #expect(abs(decodedBeacon.latitude - beacon.latitude) < 0.00001)
        #expect(abs(decodedBeacon.longitude - beacon.longitude) < 0.00001)
        #expect(decodedBeacon.accuracyMeters == 12)
        #expect(decodedBeacon.headingDegrees == 145)
        #expect(decodedBeacon.batteryPercent == 83)

        // Silent Crew location-only beacon sets isSilentTelemetry = true
        let silentSealed = try GroupCrypto.sealMessage(
            content: "",
            messageID: "crew-pin-1",
            senderNickname: "Alice",
            senderSigningKey: alice.member.signingKey,
            crewLocation: beacon,
            crewCheckIn: nil,
            timestampMs: 1_700_000_000_001,
            groupID: groupID,
            epoch: 1,
            key: key,
            sign: { try? alice.signingKey.signature(for: $0) }
        )
        let silentEnvelope = try #require(GroupMessageEnvelope.decode(silentSealed))
        #expect(silentEnvelope.isSilentTelemetry)
    }

    @Test func crewLocationBeaconClampsTTLToSafeBoundsOnInitAndWireDecode() throws {
        // Too-short TTL clamps up to 60s; oversize TTL clamps down to 3600s.
        let tooShort = CrewLocationBeacon(latitude: 37.7749, longitude: -122.4194, ttlSeconds: 5)
        #expect(tooShort.ttlSeconds == CrewLocationBeacon.minTTLSeconds)

        let tooLong = CrewLocationBeacon(latitude: 37.7749, longitude: -122.4194, ttlSeconds: UInt16.max)
        #expect(tooLong.ttlSeconds == CrewLocationBeacon.maxTTLSeconds)

        // Raw wire beacon claiming ttlSeconds = 65535 (18.2 hours) clamps to 3600s on decode.
        var rawWire = tooLong.encode()
        rawWire[13] = 0xFF
        rawWire[14] = 0xFF
        let decoded = try #require(CrewLocationBeacon.decode(rawWire))
        #expect(decoded.ttlSeconds == CrewLocationBeacon.maxTTLSeconds)
    }

    @Test func oversizedCrewCheckInDoesNotTrapAndIsRejected() throws {
        let alice = makeTestMember("Alice")
        let groupID = Data(repeating: 0xAB, count: 16)
        let key = Data(repeating: 0xCD, count: 32)
        let epoch: UInt32 = 1
        let messageID = "oversized-checkin-1"
        let timestampMs: UInt64 = 1_700_000_000_000

        // Direct signing-content helper rejects >255B payloads without trapping
        #expect(GroupCrypto.crewTelemetrySigningContent(
            groupID: groupID,
            epoch: epoch,
            messageID: messageID,
            timestampMs: timestampMs,
            locationBytes: nil,
            checkInBytes: Data(count: 256)
        ) == nil)
        #expect(CrewCheckInPayload.decode(Data(count: 256)) == nil)

        // End-to-end encrypted group envelope with a crafted 256-byte crewCheckIn TLV (0x0B)
        // and 64-byte crewTelemetrySig (0x0C) must open safely without trapping and ignore the malformed check-in
        let content = "hello"
        let msgSigContent = GroupCrypto.messageSigningContent(
            groupID: groupID,
            epoch: epoch,
            messageID: messageID,
            timestampMs: timestampMs,
            content: content
        )
        let sig = try alice.signingKey.signature(for: msgSigContent)
        let msgSigContentV2 = GroupCrypto.messageSigningContentV2(
            groupID: groupID,
            epoch: epoch,
            messageID: messageID,
            senderNickname: "Alice",
            timestampMs: timestampMs,
            content: content
        )
        let sigV2 = try alice.signingKey.signature(for: msgSigContentV2)
        func putTLV(_ type: UInt8, _ value: Data, into out: inout Data) {
            out.append(type)
            let len = UInt16(value.count)
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
            out.append(value)
        }
        var inner = Data()
        putTLV(0x01, Data(messageID.utf8), into: &inner)
        putTLV(0x02, alice.member.signingKey, into: &inner)
        putTLV(0x03, Data("Alice".utf8), into: &inner)
        var tsBE = timestampMs.bigEndian
        putTLV(0x04, withUnsafeBytes(of: &tsBE) { Data($0) }, into: &inner)
        putTLV(0x05, Data(content.utf8), into: &inner)
        putTLV(0x06, sig, into: &inner)
        putTLV(0x0D, sigV2, into: &inner)
        putTLV(0x0B, Data(count: 256), into: &inner)
        putTLV(0x0C, Data(repeating: 0xAA, count: 64), into: &inner)

        var aad = groupID
        var epochBE = epoch.bigEndian
        aad.append(withUnsafeBytes(of: &epochBE) { Data($0) })
        let sealed = try ChaChaPoly.seal(inner, using: SymmetricKey(data: key), authenticating: aad)
        var ciphertext = sealed.ciphertext
        ciphertext.append(sealed.tag)
        let envelope = GroupMessageEnvelope(
            groupID: groupID,
            epoch: epoch,
            nonce: Data(sealed.nonce),
            ciphertext: ciphertext
        )

        let opened = try GroupCrypto.openMessage(envelope, key: key)
        #expect(opened.content == "hello")
        #expect(opened.crewCheckIn == nil)
    }

    @Test @MainActor func crewRadarDistanceBearingAndExpiry() {
        let now = Date()
        let store = CrewRadarStore(now: { now })
        let groupID = Data(repeating: 0x05, count: 16)
        let beacon = CrewLocationBeacon(latitude: 37.7759, longitude: -122.4194, ttlSeconds: 600)

        store.recordTelemetry(
            groupID: groupID,
            memberFingerprint: "fp-maya",
            nickname: "Maya",
            location: beacon,
            checkIn: CrewCheckInPayload(status: .atMeetup, batteryPercent: 72),
            timestamp: now
        )
        let pins = store.activePins(for: groupID)
        #expect(pins.count == 1)
        #expect(pins.first?.nickname == "Maya")

        // Moving ~111m due North from 37.7749 -> 37.7759
        let vec = CrewRadarStore.relativeVector(
            fromLat: 37.7749,
            fromLon: -122.4194,
            toLat: 37.7759,
            toLon: -122.4194
        )
        #expect(vec.distanceMeters > 100 && vec.distanceMeters < 125)
        #expect(vec.cardinalDirection == "N")

        store.wipe()
        #expect(store.activePins(for: groupID).isEmpty)
    }

    @Test @MainActor func crewRadarExpiresCoordinatesIndependentlyOfCheckIns() {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let store = CrewRadarStore(now: { clock })
        let groupID = Data(repeating: 0x09, count: 16)
        let shortBeacon = CrewLocationBeacon(latitude: 37.7759, longitude: -122.4194, ttlSeconds: 60)

        store.recordTelemetry(
            groupID: groupID,
            memberFingerprint: "fp-maya",
            nickname: "Maya",
            location: shortBeacon,
            checkIn: nil,
            timestamp: clock
        )
        #expect(store.activePins(for: groupID).first?.location != nil)
        #expect(store.nextExpiryDate(for: groupID) == clock.addingTimeInterval(60))

        // Advance past the 60s coordinate TTL and send a check-in without coordinates
        clock = clock.addingTimeInterval(65)
        store.recordTelemetry(
            groupID: groupID,
            memberFingerprint: "fp-maya",
            nickname: "Maya",
            location: nil,
            checkIn: CrewCheckInPayload(status: .safe, batteryPercent: 80),
            timestamp: clock
        )

        let pins = store.activePins(for: groupID)
        #expect(pins.count == 1)
        #expect(pins.first?.checkIn?.status == .safe)
        // Expired coordinate must NOT be revived or extended by a later check-in
        #expect(pins.first?.location == nil)
        #expect(store.nextExpiryDate(for: groupID) == clock.addingTimeInterval(1800))

        // Advance past check-in TTL -> pruneExpired clears the pin and nextExpiryDate becomes nil
        clock = clock.addingTimeInterval(1801)
        store.pruneExpired()
        #expect(store.activePins(for: groupID).isEmpty)
        #expect(store.nextExpiryDate(for: groupID) == nil)
    }

    @Test @MainActor func crewRadarStoreSyncsCoordinateCaptureAcrossSharingLifecycle() {
        var captureStates: [Bool] = []
        let store = CrewRadarStore(onCoordinateCaptureChanged: { enabled in
            captureStates.append(enabled)
        })
        let groupA = Data(repeating: 0xA1, count: 16)
        let groupB = Data(repeating: 0xB2, count: 16)
        let nonSharingGroup = Data(repeating: 0xC3, count: 16)

        store.setLocationSharing(true, for: groupA)
        #expect(captureStates == [true])

        store.setLocationSharing(true, for: groupB)
        #expect(captureStates.last == true)

        // Disabling one group keeps capture active while another group remains sharing.
        store.setLocationSharing(false, for: groupA)
        #expect(store.sharingGroupIDs == [groupB])
        #expect(captureStates.last == true)

        // Removing an unrelated non-sharing group leaves sharing and capture untouched.
        let countBeforeUnrelatedRemove = captureStates.count
        store.removeGroup(nonSharingGroup)
        #expect(captureStates.count == countBeforeUnrelatedRemove)
        #expect(store.sharingGroupIDs == [groupB])

        // Removing the last sharing group disables capture.
        store.removeGroup(groupB)
        #expect(store.sharingGroupIDs.isEmpty)
        #expect(captureStates.last == false)

        // Wiping clears sharing and disables capture.
        store.setLocationSharing(true, for: groupA)
        #expect(captureStates.last == true)
        store.wipe()
        #expect(store.sharingGroupIDs.isEmpty)
        #expect(captureStates.last == false)
    }

    @Test @MainActor func crewRadarPinBroadcastOutcomeHandlesAllPermissionStatesAndStealth() {
        // Denied and restricted never stall waiting for a GPS fix.
        #expect(
            CrewRadarSheetView.resolvePinBroadcast(
                isStealthMode: false,
                permissionState: .denied,
                hasFreshBeacon: false
            ) == .permissionDenied
        )
        #expect(
            CrewRadarSheetView.resolvePinBroadcast(
                isStealthMode: false,
                permissionState: .denied,
                hasFreshBeacon: true
            ) == .permissionDenied
        )
        #expect(
            CrewRadarSheetView.resolvePinBroadcast(
                isStealthMode: false,
                permissionState: .restricted,
                hasFreshBeacon: false
            ) == .permissionDenied
        )

        // Undetermined waits for the system prompt and first fix.
        #expect(
            CrewRadarSheetView.resolvePinBroadcast(
                isStealthMode: false,
                permissionState: .notDetermined,
                hasFreshBeacon: false
            ) == .waitForFix
        )
        #expect(
            CrewRadarSheetView.resolvePinBroadcast(
                isStealthMode: false,
                permissionState: .notDetermined,
                hasFreshBeacon: true
            ) == .waitForFix
        )

        // Authorized sends immediately only when a fresh beacon exists; otherwise waits.
        #expect(
            CrewRadarSheetView.resolvePinBroadcast(
                isStealthMode: false,
                permissionState: .authorized,
                hasFreshBeacon: true
            ) == .sendImmediately
        )
        #expect(
            CrewRadarSheetView.resolvePinBroadcast(
                isStealthMode: false,
                permissionState: .authorized,
                hasFreshBeacon: false
            ) == .waitForFix
        )

        // Stealth Mode always disables pin broadcasts regardless of permission state.
        for state: LocationStateManager.PermissionState in [.notDetermined, .denied, .restricted, .authorized] {
            #expect(
                CrewRadarSheetView.resolvePinBroadcast(
                    isStealthMode: true,
                    permissionState: state,
                    hasFreshBeacon: true
                ) == .disabledInStealth
            )
        }
    }

    @Test @MainActor func crewRadarDeniedLocationNoticeMatchesPermissionAndStealth() {
        #expect(CrewRadarSheetView.showsLocationPermissionDeniedNotice(isStealthMode: false, permissionState: .denied))
        #expect(CrewRadarSheetView.showsLocationPermissionDeniedNotice(isStealthMode: false, permissionState: .restricted))
        #expect(!CrewRadarSheetView.showsLocationPermissionDeniedNotice(isStealthMode: false, permissionState: .notDetermined))
        #expect(!CrewRadarSheetView.showsLocationPermissionDeniedNotice(isStealthMode: false, permissionState: .authorized))

        // Stealth Mode suppresses the location-settings prompt because sharing is hard-disabled.
        for state: LocationStateManager.PermissionState in [.notDetermined, .denied, .restricted, .authorized] {
            #expect(!CrewRadarSheetView.showsLocationPermissionDeniedNotice(isStealthMode: true, permissionState: state))
        }
    }

    @Test @MainActor func crewRadarBannerConfirmsOnlyWhatWasSent() {
        let pinSent = CrewRadarSheetView.pinBanner(for: .sent)
        let sos = "🆘 Need Help / SOS"
        #expect(CrewRadarSheetView.checkInBanner(sos, for: .sent) == sos)

        for status: DeliveryStatus in [.sending, .failed(reason: "not delivered")] {
            let pin = CrewRadarSheetView.pinBanner(for: status)
            #expect(pin != pinSent)
            #expect(pin == status.bitchatDescription)
            #expect(CrewRadarSheetView.checkInBanner(sos, for: status) == "\(sos) · \(status.bitchatDescription)")
        }
    }

    @Test @MainActor func crewRadarBannerIgnoresALateAnswerOfAnOlderSend() {
        func accepts(send: Int, latest: Int, shown: String?, banner: String?) -> Bool {
            CrewRadarSheetView.acceptsStatus(ofSend: send, latestSend: latest, shown: shown, banner: banner)
        }
        // The first status replaces whatever the banner shows.
        #expect(accepts(send: 1, latest: 1, shown: nil, banner: nil))
        #expect(accepts(send: 2, latest: 2, shown: nil, banner: "sending"))
        // The relay's answer follows while the banner still shows this send.
        #expect(accepts(send: 1, latest: 1, shown: "sending", banner: "sending"))
        // Two pins show the same text, so the text alone cannot tell them apart.
        #expect(!accepts(send: 1, latest: 2, shown: "sending", banner: "sending"))
        // Another message, such as "invite copied", took over the banner.
        #expect(!accepts(send: 1, latest: 1, shown: "sending", banner: "copied"))
        #expect(!accepts(send: 1, latest: 1, shown: "sending", banner: nil))
    }

    @Test func crewInviteUniversalURLRoundTripAndTamperRejection() throws {
        let founder = makeTestMember("Alice")
        let nostrID = try NostrIdentity.generate()
        let group = BitchatGroup(
            groupID: Data(repeating: 0x42, count: 16),
            name: "Tahoe Ski Crew",
            epoch: 1,
            members: [founder.member],
            creatorFingerprint: founder.member.fingerprint,
            crewModeEnabled: true
        )
        let invite = try #require(CrewInvite.makeSigned(
            group: group,
            inviterNickname: "Alice",
            inviterNoisePublicKey: founder.noisePub,
            inviterSigningPublicKey: founder.member.signingKey,
            inviterNostrIdentity: nostrID
        ))

        let universal = try #require(invite.universalURL)
        let universalComponents = try #require(URLComponents(url: universal, resolvingAgainstBaseURL: false))
        let encodedFragment = try #require(universalComponents.percentEncodedFragment)
        #expect(universal.scheme == "https")
        #expect(universal.host == "bitchat.free")
        #expect(universal.path == "/crew")
        #expect(universal.absoluteString.hasPrefix("https://bitchat.free/crew#"))
        #expect(universal.query == nil)
        #expect(universalComponents.percentEncodedQuery == nil)
        #expect(universal.fragment != nil)
        #expect(!universal.absoluteString.contains("?"))
        #expect(encodedFragment.contains("g=\(Base64URLCoding.encode(invite.groupID))"))
        #expect(encodedFragment.contains("k=\(Base64URLCoding.encode(invite.inviterNoisePublicKey))"))
        #expect(encodedFragment.contains("s=\(Base64URLCoding.encode(invite.inviterSigningPublicKey))"))
        #expect(encodedFragment.contains("p=\(invite.inviterNostrNpub)"))
        #expect(encodedFragment.contains("t=\(Base64URLCoding.encode(invite.inviteToken))"))
        #expect(encodedFragment.contains("b=\(Base64URLCoding.encode(invite.bindingSignature))"))
        #expect(CrewInvite.parse(url: universal) == invite)
        #expect(CrewInvite.parse(from: "Join our crew: \(universal.absoluteString)!") == invite)

        let legacyQuery = try #require(invite.universalURL(useFragment: false))
        #expect(legacyQuery.absoluteString.hasPrefix("https://bitchat.free/crew?"))
        #expect(CrewInvite.parse(url: legacyQuery) == invite)

        let custom = try #require(invite.customSchemeURL)
        #expect(custom.absoluteString.hasPrefix("bitchat://crew?"))
        #expect(CrewInvite.parse(from: "Join our crew: \(custom.absoluteString)!") == invite)

        // Tamper with group name -> Schnorr signature MUST reject
        let tampered = URL(string: universal.absoluteString.replacingOccurrences(of: "Tahoe", with: "Evil"))!
        #expect(CrewInvite.parse(url: tampered) == nil)
    }

    @Test func crewInviteParsesFragmentsAndQueriesAndRejectsCleartextHTTP() throws {
        let founder = makeTestMember("Alice")
        let nostrID = try NostrIdentity.generate()
        let group = BitchatGroup(
            groupID: Data(repeating: 0x55, count: 16),
            name: "Camp A+B & #1",
            epoch: 2,
            members: [founder.member],
            creatorFingerprint: founder.member.fingerprint,
            crewModeEnabled: true
        )
        let invite = try #require(CrewInvite.makeSigned(
            group: group,
            inviterNickname: "Alice + Co",
            inviterNoisePublicKey: founder.noisePub,
            inviterSigningPublicKey: founder.member.signingKey,
            inviterNostrIdentity: nostrID
        ))

        let fragmentUniversal = try #require(invite.universalURL)
        let components = try #require(URLComponents(url: fragmentUniversal, resolvingAgainstBaseURL: false))
        let encodedFragment = try #require(components.percentEncodedFragment)
        let encodedToken = Base64URLCoding.encode(invite.inviteToken)

        // Default universalURL keeps keys, invite token, and group metadata strictly in `#` and round-trips.
        #expect(fragmentUniversal.query == nil)
        #expect(fragmentUniversal.fragment != nil)
        #expect(components.query == nil)
        #expect(components.percentEncodedQuery == nil)
        #expect(encodedFragment.contains("g=\(Base64URLCoding.encode(invite.groupID))"))
        #expect(encodedFragment.contains("k=\(Base64URLCoding.encode(invite.inviterNoisePublicKey))"))
        #expect(encodedFragment.contains("p=\(invite.inviterNostrNpub)"))
        #expect(encodedFragment.contains("t=\(encodedToken)"))
        #expect(!fragmentUniversal.absoluteString.contains("?"))
        #expect(CrewInvite.parse(url: fragmentUniversal) == invite)
        #expect(CrewInvite.parse(from: "Join our crew: \(fragmentUniversal.absoluteString)!") == invite)

        // Both fragment (`#`) and legacy `?` query formats parse across apex, www, and stray #anchor.
        let legacyQueryUniversal = try #require(invite.universalURL(useFragment: false))
        #expect(legacyQueryUniversal.query != nil)
        #expect(legacyQueryUniversal.fragment == nil)
        #expect(CrewInvite.parse(url: legacyQueryUniversal) == invite)

        let fragmentWWWURL = try #require(URL(string: "https://www.bitchat.free/crew#\(encodedFragment)"))
        let queryURL = try #require(URL(string: "https://bitchat.free/crew?\(encodedFragment)"))
        let queryWWWURL = try #require(URL(string: "https://www.bitchat.free/crew?\(encodedFragment)"))
        let queryAnchoredURL = try #require(URL(string: "https://bitchat.free/crew?\(encodedFragment)#join"))
        let fragmentOverQueryURL = try #require(URL(string: "https://bitchat.free/crew?v=99&g=bad#\(encodedFragment)"))
        #expect(CrewInvite.parse(url: fragmentWWWURL) == invite)
        #expect(CrewInvite.parse(url: queryURL) == invite)
        #expect(CrewInvite.parse(url: queryWWWURL) == invite)
        #expect(CrewInvite.parse(url: queryAnchoredURL) == invite)
        #expect(CrewInvite.parse(url: fragmentOverQueryURL) == invite)
        // An anchor with `key=value` after `#` must not hide the `?` invite.
        for anchor in ["source=message", ":~:text=hello", "n=Eve", "_=_"] {
            let anchored = try #require(URL(string: "https://bitchat.free/crew?\(encodedFragment)#\(anchor)"))
            #expect(CrewInvite.parse(url: anchored) == invite, "anchor \(anchor)")
        }

        // Cleartext http:// Universal Links must be rejected.
        let httpFragmentURL = try #require(URL(string: "http://bitchat.free/crew#\(encodedFragment)"))
        let httpQueryURL = try #require(URL(string: "http://bitchat.free/crew?\(encodedFragment)"))
        let httpWWWURL = try #require(URL(string: "http://www.bitchat.free/crew#\(encodedFragment)"))
        #expect(CrewInvite.parse(url: httpFragmentURL) == nil)
        #expect(CrewInvite.parse(url: httpQueryURL) == nil)
        #expect(CrewInvite.parse(url: httpWWWURL) == nil)
    }
}
