//
// GroupModels.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Security

// MARK: - Models

/// A member of a private group as pinned in the creator-signed roster.
struct GroupMember: Codable, Equatable {
    /// SHA-256 fingerprint (64 hex chars) of the member's Noise static key.
    let fingerprint: String
    /// The member's Ed25519 signing public key (32 bytes, from their announce).
    let signingKey: Data
    /// Nickname at invite time; display fallback when the peer is offline.
    var nickname: String
    /// Optional 64-hex x-only Nostr public key distributed by the creator so
    /// group members who haven't added each other as 1:1 favorites can still
    /// deliver sealed group envelopes over Nostr.
    var nostrPubkeyHex: String?

    init(
        fingerprint: String,
        signingKey: Data,
        nickname: String,
        nostrPubkeyHex: String? = nil
    ) {
        self.fingerprint = fingerprint
        self.signingKey = signingKey
        self.nickname = nickname
        self.nostrPubkeyHex = nostrPubkeyHex
    }
}

/// Admin-managed encrypted group. Metadata only — the symmetric key lives
/// in the keychain (see `GroupStore`). Supports co-admins (so groups survive
/// founder device loss) and optional Offline Crew Mode (encrypted location
/// radar + structured check-ins).
struct BitchatGroup: Codable, Equatable {
    static let maxMembers = 64
    static let maxGroups = 64
    static let maxUnsolicitedGroupsPerCreator = 2
    static let maxTotalUnsolicitedGroups = 8
    static let maxEpoch: UInt32 = UInt32.max - 1
    static let maxEpochStep: UInt32 = 1_024
    static let maxNameLength = 40
    static let maxNameUTF8Bytes = 160
    static let groupIDLength = 16
    static let keyLength = 32

    /// 16 random bytes; travels in cleartext on group message packets so
    /// relays can dedup/filter without membership.
    let groupID: Data
    var name: String
    /// Bumps on every key rotation; messages are bound to the epoch they
    /// were sealed under.
    var epoch: UInt32
    var members: [GroupMember]
    /// Fingerprint of the original founder — permanently pinned for group identity.
    let creatorFingerprint: String
    /// Fingerprints authorized to rotate keys, invite/remove members, and manage
    /// co-admins. The founder (`creatorFingerprint`) always retains admin authority
    /// alongside any promoted co-admins listed here.
    var adminFingerprints: [String] {
        didSet { adminFingerprints = Self.normalizedAdmins(adminFingerprints, creator: creatorFingerprint) }
    }
    /// Enables Offline Crew Mode affordances (encrypted location radar & check-ins).
    var crewModeEnabled: Bool
    /// Fingerprint of the admin who signed this state, or nil when this device
    /// made it. Local bookkeeping, never sent.
    var stateSigner: String?
    /// Epoch of the newest state seen from the creator. Nil stands for `epoch`.
    /// Local bookkeeping, never sent.
    var lastCreatorEpoch: UInt32?

    init(
        groupID: Data,
        name: String,
        epoch: UInt32,
        members: [GroupMember],
        creatorFingerprint: String,
        adminFingerprints: [String]? = nil,
        crewModeEnabled: Bool = false
    ) {
        self.groupID = groupID
        self.name = name
        self.epoch = epoch
        self.members = members
        self.creatorFingerprint = creatorFingerprint
        self.adminFingerprints = Self.normalizedAdmins(adminFingerprints ?? [], creator: creatorFingerprint)
        self.crewModeEnabled = crewModeEnabled
    }

    private static func normalizedAdmins(_ admins: [String], creator: String) -> [String] {
        var seen = Set<String>()
        let unique = admins.filter { seen.insert($0).inserted }
        return seen.contains(creator) ? unique : [creator] + unique
    }

    private enum CodingKeys: String, CodingKey {
        case groupID, name, epoch, members, creatorFingerprint, adminFingerprints, crewModeEnabled
        case stateSigner, lastCreatorEpoch
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let groupID = try container.decode(Data.self, forKey: .groupID)
        let name = try container.decode(String.self, forKey: .name)
        let epoch = try container.decode(UInt32.self, forKey: .epoch)
        let members = try container.decode([GroupMember].self, forKey: .members)
        let creatorFingerprint = try container.decode(String.self, forKey: .creatorFingerprint)
        let adminFingerprints = try container.decodeIfPresent([String].self, forKey: .adminFingerprints)
        let crewModeEnabled = try container.decodeIfPresent(Bool.self, forKey: .crewModeEnabled) ?? false
        self.init(
            groupID: groupID,
            name: name,
            epoch: epoch,
            members: members,
            creatorFingerprint: creatorFingerprint,
            adminFingerprints: adminFingerprints,
            crewModeEnabled: crewModeEnabled
        )
        stateSigner = try container.decodeIfPresent(String.self, forKey: .stateSigner)
        lastCreatorEpoch = try container.decodeIfPresent(UInt32.self, forKey: .lastCreatorEpoch)
    }

    /// Virtual conversation ID this group's chat is keyed under.
    var peerID: PeerID { PeerID(groupID: groupID) }

    var creator: GroupMember? {
        members.first { $0.fingerprint == creatorFingerprint }
    }

    func isMember(fingerprint: String) -> Bool {
        members.contains { $0.fingerprint == fingerprint }
    }

    func isAdmin(fingerprint: String) -> Bool {
        fingerprint == creatorFingerprint || adminFingerprints.contains(fingerprint)
    }

    func member(withSigningKey signingKey: Data) -> GroupMember? {
        members.first { $0.signingKey == signingKey }
    }

    /// Whether `other` names the same creator — fingerprint AND signing key —
    /// as this group. A group keeps the creator it was created with: state
    /// for a known groupID naming anyone else is a takeover attempt, however
    /// validly it is self-signed.
    func hasSameCreator(as other: BitchatGroup) -> Bool {
        guard let creator, let otherCreator = other.creator else { return false }
        return creator.fingerprint == otherCreator.fingerprint
            && creator.signingKey == otherCreator.signingKey
    }

    /// Whether every member present in both `self` and `other` (matched by Noise
    /// fingerprint) preserves the exact same Ed25519 signing key. Prevents a rogue
    /// co-admin from mutating another member's or co-admin's signing key to forge
    /// messages/Crew Radar SOS pins or retain admin control after removal.
    func preservesExistingMemberSigningKeys(in other: BitchatGroup) -> Bool {
        let existingByFingerprint = Dictionary(
            uniqueKeysWithValues: members.map { ($0.fingerprint, $0.signingKey) }
        )
        for member in other.members {
            if let pinnedKey = existingByFingerprint[member.fingerprint],
               pinnedKey != member.signingKey {
                return false
            }
        }
        return true
    }

    /// Whether `state`, the newest one seen from the creator, replaces this one
    /// although its epoch is not higher: it does not name the admin who signed
    /// this one, under the same signing key. So an admin the creator removed
    /// cannot keep members on a state of its own by picking a higher epoch or a
    /// smaller key.
    func givesWay(toCreatorState state: BitchatGroup, localFingerprint: String) -> Bool {
        guard state.epoch <= epoch, state.epoch > lastCreatorEpoch ?? epoch else { return false }
        let signer = stateSigner ?? localFingerprint
        func signingKey(in group: BitchatGroup) -> Data? {
            group.members.first { $0.fingerprint == signer }?.signingKey
        }
        return !state.isAdmin(fingerprint: signer) || signingKey(in: state) != signingKey(in: self)
    }

    /// Whether `other` names the same admins and members as this group.
    func hasSameRoster(as other: BitchatGroup) -> Bool {
        func identities(_ group: BitchatGroup) -> Set<[String]> {
            Set(group.members.map { [$0.fingerprint, $0.signingKey.hexEncodedString()] })
        }
        return Set(adminFingerprints) == Set(other.adminFingerprints) && identities(self) == identities(other)
    }
}

/// Compact 15-byte encrypted Crew Radar location beacon carried inside
/// a `GroupMessageEnvelope` (`InnerField.crewLocation`).
struct CrewLocationBeacon: Codable, Equatable, Sendable {
    static let wireByteCount = 15
    static let minTTLSeconds: UInt16 = 60
    static let maxTTLSeconds: UInt16 = 3600

    let latitude: Double
    let longitude: Double
    let accuracyMeters: UInt16
    /// Compass heading in degrees (`0...359`), or `nil` if unavailable.
    let headingDegrees: UInt16?
    /// Device battery percentage (`0...100`), or `nil` if unavailable.
    let batteryPercent: UInt8?
    /// Beacon validity lifetime in seconds (clamped to `60...3600`, default 1800 = 30 min).
    let ttlSeconds: UInt16

    init(
        latitude: Double,
        longitude: Double,
        accuracyMeters: UInt16 = 15,
        headingDegrees: UInt16? = nil,
        batteryPercent: UInt8? = nil,
        ttlSeconds: UInt16 = 1800
    ) {
        self.latitude = max(-90, min(90, latitude))
        self.longitude = max(-180, min(180, longitude))
        self.accuracyMeters = accuracyMeters
        self.headingDegrees = headingDegrees.map { $0 % 360 }
        self.batteryPercent = batteryPercent.map { min($0, 100) }
        self.ttlSeconds = min(max(Self.minTTLSeconds, ttlSeconds), Self.maxTTLSeconds)
    }

    func encode() -> Data {
        var out = Data(capacity: Self.wireByteCount)
        let latMicro = Int32((latitude * 1_000_000).rounded()).bigEndian
        let lonMicro = Int32((longitude * 1_000_000).rounded()).bigEndian
        let acc = accuracyMeters.bigEndian
        let heading = (headingDegrees ?? 0xFFFF).bigEndian
        let battery = batteryPercent ?? 0xFF
        let ttl = ttlSeconds.bigEndian
        withUnsafeBytes(of: latMicro) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: lonMicro) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: acc) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: heading) { out.append(contentsOf: $0) }
        out.append(battery)
        withUnsafeBytes(of: ttl) { out.append(contentsOf: $0) }
        return out
    }

    static func decode(_ data: Data) -> CrewLocationBeacon? {
        guard data.count == Self.wireByteCount else { return nil }
        let b = [UInt8](data)
        let latMicro = Int32(bitPattern:
            (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3]))
        let lonMicro = Int32(bitPattern:
            (UInt32(b[4]) << 24) | (UInt32(b[5]) << 16) | (UInt32(b[6]) << 8) | UInt32(b[7]))
        let lat = Double(latMicro) / 1_000_000.0
        let lon = Double(lonMicro) / 1_000_000.0
        guard (-90.0...90.0).contains(lat), (-180.0...180.0).contains(lon) else { return nil }
        let acc = (UInt16(b[8]) << 8) | UInt16(b[9])
        let rawHeading = (UInt16(b[10]) << 8) | UInt16(b[11])
        let heading: UInt16? = rawHeading == 0xFFFF ? nil : (rawHeading % 360)
        let rawBattery = b[12]
        let battery: UInt8? = rawBattery == 0xFF ? nil : min(rawBattery, 100)
        let ttl = (UInt16(b[13]) << 8) | UInt16(b[14])
        return CrewLocationBeacon(
            latitude: lat,
            longitude: lon,
            accuracyMeters: acc,
            headingDegrees: heading,
            batteryPercent: battery,
            ttlSeconds: ttl
        )
    }
}

/// Structured Offline Crew Mode check-in status (encrypted inside group messages).
enum CrewCheckInStatus: UInt8, Codable, CaseIterable, Identifiable, Equatable, Sendable {
    case safe = 0
    case moving = 1
    case atMeetup = 2
    case needHelp = 3
    case sos = 4

    var id: UInt8 { rawValue }

    var emoji: String {
        switch self {
        case .safe: return "✅"
        case .moving: return "🚶"
        case .atMeetup: return "📍"
        case .needHelp: return "⚠️"
        case .sos: return "🆘"
        }
    }

    var fallbackText: String {
        switch self {
        case .safe: return "✅ Safe"
        case .moving: return "🚶 On the move"
        case .atMeetup: return "📍 At meetup"
        case .needHelp: return "⚠️ Need help"
        case .sos: return "🆘 SOS — Need immediate assistance"
        }
    }
}

struct CrewCheckInPayload: Codable, Equatable, Sendable {
    static let wireByteCount = 2

    let status: CrewCheckInStatus
    let batteryPercent: UInt8?

    func encode() -> Data {
        Data([status.rawValue, batteryPercent.map { min($0, 100) } ?? 0xFF])
    }

    static func decode(_ data: Data) -> CrewCheckInPayload? {
        guard data.count == Self.wireByteCount else { return nil }
        let idx0 = data.startIndex
        let idx1 = data.index(after: idx0)
        guard let status = CrewCheckInStatus(rawValue: data[idx0]) else { return nil }
        let battery: UInt8? = data[idx1] == 0xFF ? nil : min(data[idx1], 100)
        return CrewCheckInPayload(status: status, batteryPercent: battery)
    }
}

/// Decrypted, signature-verified inner content of a group message.
struct GroupMessagePlaintext: Equatable {
    let messageID: String
    let senderSigningKey: Data
    let senderNickname: String
    let timestampMs: UInt64
    let content: String
    /// Optional 64-char lowercase hex x-only Nostr public key attached by the
    /// sender inside the encrypted group envelope so BLE-formed groups learn
    /// each member's Nostr route automatically.
    let senderNostrPubkeyHex: String?
    /// Optional sender-signed encrypted Crew Radar location beacon.
    let crewLocation: CrewLocationBeacon?
    /// Optional sender-signed structured Crew check-in payload.
    let crewCheckIn: CrewCheckInPayload?

    init(
        messageID: String,
        senderSigningKey: Data,
        senderNickname: String,
        timestampMs: UInt64,
        content: String,
        senderNostrPubkeyHex: String? = nil,
        crewLocation: CrewLocationBeacon? = nil,
        crewCheckIn: CrewCheckInPayload? = nil
    ) {
        self.messageID = messageID
        self.senderSigningKey = senderSigningKey
        self.senderNickname = senderNickname
        self.timestampMs = timestampMs
        self.content = content
        self.senderNostrPubkeyHex = senderNostrPubkeyHex
        self.crewLocation = crewLocation
        self.crewCheckIn = crewCheckIn
    }
}
