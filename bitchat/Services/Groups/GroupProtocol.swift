//
// GroupProtocol.swift
// bitchat
//
// Wire formats and crypto for private groups: creator-signed group state
// (invites and key updates over Noise) and ChaCha20-Poly1305 group messages
// broadcast as MessageType.groupMessage (0x25).
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitSecp256k1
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
    var adminFingerprints: [String]
    /// Enables Offline Crew Mode affordances (encrypted location radar & check-ins).
    var crewModeEnabled: Bool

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
        var resolvedAdmins = adminFingerprints ?? [creatorFingerprint]
        if resolvedAdmins.isEmpty {
            resolvedAdmins = [creatorFingerprint]
        }
        // Deduplicate preserving order
        var seen = Set<String>()
        self.adminFingerprints = resolvedAdmins.filter { seen.insert($0).inserted }
        self.crewModeEnabled = crewModeEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case groupID, name, epoch, members, creatorFingerprint, adminFingerprints, crewModeEnabled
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
}

// MARK: - TLV helpers

enum GroupTLVError: Error, Equatable {
    /// A TLV value exceeded the 16-bit length field. Encoding fails instead
    /// of silently truncating (which would ship a value the receiver drops).
    case valueTooLong
}

private enum GroupTLV {
    /// Appends a (type, 16-bit length, value) triple. Throws rather than
    /// truncating when `value` does not fit the 16-bit length field, so an
    /// oversize field surfaces a send failure instead of a silently truncated
    /// blob the recipient rejects during decrypt/verify.
    static func put(_ type: UInt8, _ value: Data, into out: inout Data) throws {
        guard value.count <= Int(UInt16.max) else { throw GroupTLVError.valueTooLong }
        out.append(type)
        let length = UInt16(value.count)
        out.append(UInt8((length >> 8) & 0xFF))
        out.append(UInt8(length & 0xFF))
        out.append(value)
    }

    /// Iterates (type, value) pairs; returns nil on malformed framing.
    static func parse(_ data: Data) -> [(type: UInt8, value: Data)]? {
        var fields: [(UInt8, Data)] = []
        var offset = data.startIndex
        while offset < data.endIndex {
            guard data.distance(from: offset, to: data.endIndex) >= 3 else { return nil }
            let type = data[offset]
            let high = Int(data[data.index(offset, offsetBy: 1)])
            let low = Int(data[data.index(offset, offsetBy: 2)])
            let length = (high << 8) | low
            let valueStart = data.index(offset, offsetBy: 3)
            guard data.distance(from: valueStart, to: data.endIndex) >= length else { return nil }
            let valueEnd = data.index(valueStart, offsetBy: length)
            fields.append((type, Data(data[valueStart..<valueEnd])))
            offset = valueEnd
        }
        return fields
    }

    static func epochData(_ epoch: UInt32) -> Data {
        var bigEndian = epoch.bigEndian
        return withUnsafeBytes(of: &bigEndian) { Data($0) }
    }

    static func epoch(from data: Data) -> UInt32? {
        guard data.count == 4 else { return nil }
        return data.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    static func timestampData(_ timestampMs: UInt64) -> Data {
        var bigEndian = timestampMs.bigEndian
        return withUnsafeBytes(of: &bigEndian) { Data($0) }
    }

    static func timestamp(from data: Data) -> UInt64? {
        guard data.count == 8 else { return nil }
        return data.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
}

// MARK: - Roster wire form

enum GroupRosterCoding {
    private static let fingerprintLength = 32
    private static let signingKeyLength = 32
    private static let maxNicknameBytes = 64

    /// Deterministic roster blob: count byte, then per member the raw 32-byte
    /// fingerprint, 32-byte signing key, and length-prefixed UTF-8 nickname.
    /// The creator signature covers the SHA-256 of these exact bytes.
    static func encode(_ members: [GroupMember]) -> Data? {
        guard members.count <= BitchatGroup.maxMembers else { return nil }
        var out = Data([UInt8(members.count)])
        for member in members {
            guard let fingerprintData = Data(hexString: member.fingerprint),
                  fingerprintData.count == fingerprintLength,
                  member.signingKey.count == signingKeyLength else { return nil }
            out.append(fingerprintData)
            out.append(member.signingKey)
            // Truncate on a Character boundary so the byte prefix is always
            // valid UTF-8; a raw byte-prefix could split a multi-byte scalar
            // and make the whole signed roster undecodable on the recipient.
            let nickname = truncatedNicknameBytes(member.nickname)
            out.append(UInt8(nickname.count))
            out.append(nickname)
        }
        return out
    }

    static func decode(_ data: Data) -> [GroupMember]? {
        guard let count = data.first, count <= UInt8(BitchatGroup.maxMembers) else { return nil }
        var members: [GroupMember] = []
        var offset = data.index(after: data.startIndex)
        for _ in 0..<count {
            let fixed = fingerprintLength + signingKeyLength + 1
            guard data.distance(from: offset, to: data.endIndex) >= fixed else { return nil }
            let fingerprintEnd = data.index(offset, offsetBy: fingerprintLength)
            let fingerprint = Data(data[offset..<fingerprintEnd]).hexEncodedString()
            let signingKeyEnd = data.index(fingerprintEnd, offsetBy: signingKeyLength)
            let signingKey = Data(data[fingerprintEnd..<signingKeyEnd])
            let nickLength = Int(data[signingKeyEnd])
            let nickStart = data.index(after: signingKeyEnd)
            guard data.distance(from: nickStart, to: data.endIndex) >= nickLength else { return nil }
            let nickEnd = data.index(nickStart, offsetBy: nickLength)
            guard let nickname = String(data: Data(data[nickStart..<nickEnd]), encoding: .utf8) else { return nil }
            members.append(GroupMember(fingerprint: fingerprint, signingKey: signingKey, nickname: nickname))
            offset = nickEnd
        }
        guard offset == data.endIndex else { return nil }
        return members
    }

    /// UTF-8 bytes of `nickname` trimmed to at most `maxNicknameBytes`,
    /// dropping whole Characters so the result is never split mid-scalar.
    private static func truncatedNicknameBytes(_ nickname: String) -> Data {
        var candidate = nickname
        while Data(candidate.utf8).count > maxNicknameBytes {
            candidate.removeLast()
        }
        return Data(candidate.utf8)
    }
}

// MARK: - Group state payload (groupInvite / groupKeyUpdate over Noise)

/// Creator-signed group state. The same wire form serves invites (0x06) and
/// key updates (0x07); receivers verify the creator signature — computed over
/// "bitchat-group-v1" | groupID | epoch | SHA256(key) | SHA256(roster) —
/// against the creator's signing key pinned in the roster, and require the
/// Noise session peer to BE the creator before accepting any state. Both
/// checks are self-referential (the state names its own creator), so for a
/// group already held the creator must also match the stored one.
struct GroupStatePayload: Equatable {
    let groupID: Data
    let name: String
    /// Symmetric ChaCha20-Poly1305 group key (32 bytes) for `epoch`.
    let key: Data
    let epoch: UInt32
    let members: [GroupMember]
    let creatorFingerprint: String
    /// Authorized admin fingerprints (defaults to `[creatorFingerprint]` for v1 states).
    let adminFingerprints: [String]
    /// Fingerprint of the admin who signed this state update (defaults to `creatorFingerprint`).
    let signerFingerprint: String
    /// Whether Offline Crew Mode is active on this group.
    let crewModeEnabled: Bool
    /// Ed25519 signature by `signerFingerprint` over legacy v1/v2 bytes (`0x07`).
    let signature: Data
    /// Supplementary v3 Ed25519 signature (`0x0C`) covering `creatorFingerprint`
    /// and canonical `memberRouting`. Older clients ignore unknown TLV `0x0C`
    /// and continue verifying `signature` (`0x07`) during rolling upgrades.
    let signatureV3: Data?

    init(
        groupID: Data,
        name: String,
        key: Data,
        epoch: UInt32,
        members: [GroupMember],
        creatorFingerprint: String,
        adminFingerprints: [String]? = nil,
        signerFingerprint: String? = nil,
        crewModeEnabled: Bool = false,
        signature: Data,
        signatureV3: Data? = nil
    ) {
        self.groupID = groupID
        self.name = name
        self.key = key
        self.epoch = epoch
        self.members = members
        self.creatorFingerprint = creatorFingerprint
        self.adminFingerprints = adminFingerprints ?? [creatorFingerprint]
        self.signerFingerprint = signerFingerprint ?? creatorFingerprint
        self.crewModeEnabled = crewModeEnabled
        self.signature = signature
        self.signatureV3 = signatureV3
    }

    private enum FieldType: UInt8 {
        case groupID = 0x01
        case name = 0x02
        case key = 0x03
        case epoch = 0x04
        case roster = 0x05
        case creatorFingerprint = 0x06
        case signature = 0x07
        /// Optional creator-distributed Nostr routing map (`[fingerprint(32) || xonlyPubkey(32)]`).
        case memberRouting = 0x08
        /// Optional co-admin fingerprint list (`[count:1B][fingerprint(32)]*`).
        case adminFingerprints = 0x09
        /// Optional 32-byte fingerprint of the admin who signed this state update.
        case signerFingerprint = 0x0A
        /// Optional 1-byte flag (`0x01` = Offline Crew Mode active).
        case crewModeEnabled = 0x0B
        /// Optional 64-byte v3 signature covering `creatorFingerprint` and `memberRouting`.
        case signatureV3 = 0x0C
    }

    static let signingDomain = Data("bitchat-group-v1".utf8)
    static let signingDomainV2 = Data("bitchat-group-v2".utf8)
    static let signingDomainV3 = Data("bitchat-group-v3".utf8)

    private var usesV2Signing: Bool {
        signerFingerprint != creatorFingerprint
            || adminFingerprints != [creatorFingerprint]
            || crewModeEnabled
    }

    /// The v1 bytes signed by a creator-only state update (100% wire-compatible with v1 clients).
    static func signingContent(groupID: Data, epoch: UInt32, key: Data, rosterBlob: Data, name: String) -> Data {
        var content = signingDomain
        content.append(groupID)
        content.append(GroupTLV.epochData(epoch))
        content.append(key.sha256Hash())
        content.append(rosterBlob.sha256Hash())
        content.append(Data(name.utf8).sha256Hash())
        return content
    }

    /// The legacy v2 bytes signed by any authorized admin (100% wire-compatible with
    /// prior co-admin / Crew Mode releases).
    static func signingContentV2(
        groupID: Data,
        epoch: UInt32,
        key: Data,
        rosterBlob: Data,
        name: String,
        adminFingerprints: [String],
        signerFingerprint: String,
        crewModeEnabled: Bool
    ) -> Data {
        var content = signingDomainV2
        content.append(groupID)
        content.append(GroupTLV.epochData(epoch))
        content.append(key.sha256Hash())
        content.append(rosterBlob.sha256Hash())
        content.append(Data(name.utf8).sha256Hash())
        let adminsSorted = adminFingerprints.sorted().joined(separator: ",")
        content.append(Data(adminsSorted.utf8).sha256Hash())
        content.append(Data(signerFingerprint.utf8).sha256Hash())
        content.append(crewModeEnabled ? 0x01 : 0x00)
        return content
    }

    /// The v3 bytes signed by upgraded admins (extends v2 to also bind
    /// `creatorFingerprint` and canonical `memberRouting`).
    static func signingContentV3(
        groupID: Data,
        epoch: UInt32,
        key: Data,
        rosterBlob: Data,
        name: String,
        creatorFingerprint: String,
        adminFingerprints: [String],
        signerFingerprint: String,
        crewModeEnabled: Bool,
        memberRoutingBlob: Data?
    ) -> Data {
        var content = signingDomainV3
        content.append(groupID)
        content.append(GroupTLV.epochData(epoch))
        content.append(key.sha256Hash())
        content.append(rosterBlob.sha256Hash())
        content.append(Data(name.utf8).sha256Hash())
        content.append(Data(creatorFingerprint.utf8).sha256Hash())
        let adminsSorted = adminFingerprints.sorted().joined(separator: ",")
        content.append(Data(adminsSorted.utf8).sha256Hash())
        content.append(Data(signerFingerprint.utf8).sha256Hash())
        content.append(crewModeEnabled ? 0x01 : 0x00)
        content.append((memberRoutingBlob ?? Data()).sha256Hash())
        return content
    }

    /// Builds a signed state payload. Emits the backwards-compatible v1/v2 signature in
    /// TLV `0x07` so older clients verify seamlessly during rolling upgrades, plus a
    /// supplementary v3 signature in TLV `0x0C` binding `creatorFingerprint` and `memberRouting`.
    static func makeSigned(
        group: BitchatGroup,
        key: Data,
        signerFingerprint: String? = nil,
        sign: (Data) -> Data?
    ) -> GroupStatePayload? {
        guard let rosterBlob = GroupRosterCoding.encode(group.members) else { return nil }
        let resolvedSigner = signerFingerprint ?? group.creatorFingerprint
        let routingBlob = encodeMemberRouting(group.members)
        let isV2 = resolvedSigner != group.creatorFingerprint
            || group.adminFingerprints != [group.creatorFingerprint]
            || group.crewModeEnabled
        let legacyContent: Data
        if isV2 {
            legacyContent = signingContentV2(
                groupID: group.groupID,
                epoch: group.epoch,
                key: key,
                rosterBlob: rosterBlob,
                name: group.name,
                adminFingerprints: group.adminFingerprints,
                signerFingerprint: resolvedSigner,
                crewModeEnabled: group.crewModeEnabled
            )
        } else {
            legacyContent = signingContent(
                groupID: group.groupID,
                epoch: group.epoch,
                key: key,
                rosterBlob: rosterBlob,
                name: group.name
            )
        }
        let v3Content = signingContentV3(
            groupID: group.groupID,
            epoch: group.epoch,
            key: key,
            rosterBlob: rosterBlob,
            name: group.name,
            creatorFingerprint: group.creatorFingerprint,
            adminFingerprints: group.adminFingerprints,
            signerFingerprint: resolvedSigner,
            crewModeEnabled: group.crewModeEnabled,
            memberRoutingBlob: routingBlob
        )
        guard let signature = sign(legacyContent),
              let signatureV3 = sign(v3Content) else { return nil }
        return GroupStatePayload(
            groupID: group.groupID,
            name: group.name,
            key: key,
            epoch: group.epoch,
            members: group.members,
            creatorFingerprint: group.creatorFingerprint,
            adminFingerprints: group.adminFingerprints,
            signerFingerprint: resolvedSigner,
            crewModeEnabled: group.crewModeEnabled,
            signature: signature,
            signatureV3: signatureV3
        )
    }

    func encode() -> Data? {
        guard let rosterBlob = GroupRosterCoding.encode(members),
              let fingerprintData = Data(hexString: creatorFingerprint),
              fingerprintData.count == 32 else { return nil }
        var out = Data()
        do {
            try GroupTLV.put(FieldType.groupID.rawValue, groupID, into: &out)
            try GroupTLV.put(FieldType.name.rawValue, Data(name.utf8), into: &out)
            try GroupTLV.put(FieldType.key.rawValue, key, into: &out)
            try GroupTLV.put(FieldType.epoch.rawValue, GroupTLV.epochData(epoch), into: &out)
            try GroupTLV.put(FieldType.roster.rawValue, rosterBlob, into: &out)
            try GroupTLV.put(FieldType.creatorFingerprint.rawValue, fingerprintData, into: &out)
            try GroupTLV.put(FieldType.signature.rawValue, signature, into: &out)
            if let routingBlob = Self.encodeMemberRouting(members) {
                try GroupTLV.put(FieldType.memberRouting.rawValue, routingBlob, into: &out)
            }
            if usesV2Signing {
                if let adminsBlob = Self.encodeAdminFingerprints(adminFingerprints) {
                    try GroupTLV.put(FieldType.adminFingerprints.rawValue, adminsBlob, into: &out)
                }
                if let signerData = Data(hexString: signerFingerprint), signerData.count == 32 {
                    try GroupTLV.put(FieldType.signerFingerprint.rawValue, signerData, into: &out)
                }
                try GroupTLV.put(FieldType.crewModeEnabled.rawValue, Data([crewModeEnabled ? 0x01 : 0x00]), into: &out)
            }
            if let signatureV3, signatureV3.count == 64 {
                try GroupTLV.put(FieldType.signatureV3.rawValue, signatureV3, into: &out)
            }
        } catch {
            return nil
        }
        return out
    }

    static func decode(_ data: Data) -> GroupStatePayload? {
        guard let fields = GroupTLV.parse(data) else { return nil }
        var groupID: Data?
        var name: String?
        var key: Data?
        var epoch: UInt32?
        var rosterBlob: Data?
        var members: [GroupMember]?
        var creatorFingerprint: String?
        var signature: Data?
        var signatureV3: Data?
        var routingByFingerprint: [String: String] = [:]
        var adminFingerprints: [String]?
        var signerFingerprint: String?
        var crewModeEnabled = false

        for (type, value) in fields {
            switch FieldType(rawValue: type) {
            case .groupID where value.count == BitchatGroup.groupIDLength:
                groupID = value
            case .name:
                name = String(data: value, encoding: .utf8)
            case .key where value.count == BitchatGroup.keyLength:
                key = value
            case .epoch:
                epoch = GroupTLV.epoch(from: value)
            case .roster:
                rosterBlob = value
                members = GroupRosterCoding.decode(value)
            case .creatorFingerprint where value.count == 32:
                creatorFingerprint = value.hexEncodedString()
            case .signature where value.count == 64:
                signature = value
            case .memberRouting:
                if let decodedRouting = Self.decodeMemberRouting(value) {
                    routingByFingerprint = decodedRouting
                }
            case .adminFingerprints:
                adminFingerprints = Self.decodeAdminFingerprints(value)
            case .signerFingerprint where value.count == 32:
                signerFingerprint = value.hexEncodedString()
            case .crewModeEnabled where value.count == 1:
                crewModeEnabled = value[0] == 0x01
            case .signatureV3 where value.count == 64:
                signatureV3 = value
            default:
                break // forward compatible; ignore unknown TLVs
            }
        }

        guard let groupID, let name, let key, let epoch,
              rosterBlob != nil, var resolvedMembers = members, !resolvedMembers.isEmpty,
              let creatorFingerprint, let signature else { return nil }
        if !routingByFingerprint.isEmpty {
            for index in resolvedMembers.indices {
                if let pubkeyHex = routingByFingerprint[resolvedMembers[index].fingerprint] {
                    resolvedMembers[index].nostrPubkeyHex = pubkeyHex
                }
            }
        }
        return GroupStatePayload(
            groupID: groupID,
            name: name,
            key: key,
            epoch: epoch,
            members: resolvedMembers,
            creatorFingerprint: creatorFingerprint,
            adminFingerprints: adminFingerprints ?? [creatorFingerprint],
            signerFingerprint: signerFingerprint ?? creatorFingerprint,
            crewModeEnabled: crewModeEnabled,
            signature: signature,
            signatureV3: signatureV3
        )
    }

    private static func encodeAdminFingerprints(_ fps: [String]) -> Data? {
        let valid = fps.compactMap { fp -> Data? in
            guard let data = Data(hexString: fp), data.count == 32 else { return nil }
            return data
        }
        guard !valid.isEmpty, valid.count <= BitchatGroup.maxMembers else { return nil }
        var out = Data([UInt8(valid.count)])
        for data in valid {
            out.append(data)
        }
        return out
    }

    private static func decodeAdminFingerprints(_ data: Data) -> [String]? {
        guard let count = data.first, count > 0, count <= UInt8(BitchatGroup.maxMembers) else { return nil }
        guard data.count == 1 + Int(count) * 32 else { return nil }
        var fps: [String] = []
        var offset = data.index(after: data.startIndex)
        for _ in 0..<count {
            let end = data.index(offset, offsetBy: 32)
            fps.append(Data(data[offset..<end]).hexEncodedString())
            offset = end
        }
        return fps
    }

    private static func encodeMemberRouting(_ members: [GroupMember]) -> Data? {
        var entries: [(Data, Data)] = []
        for member in members {
            guard let hex = member.nostrPubkeyHex?.lowercased(),
                  hex.count == 64,
                  let fpData = Data(hexString: member.fingerprint),
                  fpData.count == 32,
                  let pubData = Data(hexString: hex),
                  pubData.count == 32 else {
                continue
            }
            entries.append((fpData, pubData))
        }
        guard !entries.isEmpty, entries.count <= BitchatGroup.maxMembers else { return nil }
        var out = Data([UInt8(entries.count)])
        for (fp, pub) in entries {
            out.append(fp)
            out.append(pub)
        }
        return out
    }

    private static func decodeMemberRouting(_ data: Data) -> [String: String]? {
        guard let count = data.first, count <= UInt8(BitchatGroup.maxMembers) else { return nil }
        let expectedBytes = 1 + Int(count) * 64
        guard data.count == expectedBytes else { return nil }
        var map: [String: String] = [:]
        var offset = data.index(after: data.startIndex)
        for _ in 0..<count {
            let fpEnd = data.index(offset, offsetBy: 32)
            let pubEnd = data.index(fpEnd, offsetBy: 32)
            let fp = Data(data[offset..<fpEnd]).hexEncodedString()
            let pub = Data(data[fpEnd..<pubEnd]).hexEncodedString()
            map[fp] = pub
            offset = pubEnd
        }
        return map
    }

    /// Verifies the state signature against the signer's key pinned in the roster.
    /// When `authorizedAdmins` is provided (for an existing group), requires
    /// `signerFingerprint` to belong to that authorized admin set.
    /// When `pinnedSignerSigningKey` is provided (for an existing group), requires
    /// the signer's Ed25519 key in the incoming roster to match the stored key
    /// and verifies the signature directly against that pinned key.
    func verifyAuthorizedSignature(
        authorizedAdmins: Set<String>? = nil,
        pinnedSignerSigningKey: Data? = nil
    ) -> Bool {
        guard members.count <= BitchatGroup.maxMembers,
              let signer = members.first(where: { $0.fingerprint == signerFingerprint }),
              let rosterBlob = GroupRosterCoding.encode(members) else { return false }
        if let authorizedAdmins {
            guard authorizedAdmins.contains(signerFingerprint) else { return false }
        } else {
            guard signerFingerprint == creatorFingerprint || adminFingerprints.contains(signerFingerprint) else {
                return false
            }
        }
        let verificationKey: Data
        if let pinnedSignerSigningKey {
            guard signer.signingKey == pinnedSignerSigningKey else { return false }
            verificationKey = pinnedSignerSigningKey
        } else {
            verificationKey = signer.signingKey
        }
        let legacyContent: Data
        if usesV2Signing {
            legacyContent = GroupStatePayload.signingContentV2(
                groupID: groupID,
                epoch: epoch,
                key: key,
                rosterBlob: rosterBlob,
                name: name,
                adminFingerprints: adminFingerprints,
                signerFingerprint: signerFingerprint,
                crewModeEnabled: crewModeEnabled
            )
        } else {
            legacyContent = GroupStatePayload.signingContent(
                groupID: groupID,
                epoch: epoch,
                key: key,
                rosterBlob: rosterBlob,
                name: name
            )
        }
        guard GroupCrypto.verify(signature: signature, for: legacyContent, publicKey: verificationKey) else {
            return false
        }
        if let signatureV3 {
            let v3Content = GroupStatePayload.signingContentV3(
                groupID: groupID,
                epoch: epoch,
                key: key,
                rosterBlob: rosterBlob,
                name: name,
                creatorFingerprint: creatorFingerprint,
                adminFingerprints: adminFingerprints,
                signerFingerprint: signerFingerprint,
                crewModeEnabled: crewModeEnabled,
                memberRoutingBlob: Self.encodeMemberRouting(members)
            )
            return GroupCrypto.verify(signature: signatureV3, for: v3Content, publicKey: verificationKey)
        }
        return true
    }

    /// Verifies the creator/signer signature (backward-compatible helper).
    func verifyCreatorSignature() -> Bool {
        verifyAuthorizedSignature(authorizedAdmins: nil)
    }

    var asGroup: BitchatGroup {
        BitchatGroup(
            groupID: groupID,
            name: name,
            epoch: epoch,
            members: members,
            creatorFingerprint: creatorFingerprint,
            adminFingerprints: adminFingerprints,
            crewModeEnabled: crewModeEnabled
        )
    }
}

// MARK: - Group message envelope (MessageType 0x25 payload)

/// Cleartext framing of a group message broadcast. Only the group ID, epoch,
/// and nonce are visible to relays; everything about the message — sender,
/// content, timestamps — is inside the ChaCha20-Poly1305 ciphertext.
struct GroupMessageEnvelope: Equatable {
    let groupID: Data
    let epoch: UInt32
    let nonce: Data
    /// ChaChaPoly ciphertext || 16-byte tag.
    let ciphertext: Data
    /// Set to `true` for silent Crew Radar telemetry beacons (no user-visible text)
    /// so on-device notification extensions avoid turning silent pings into alerts.
    let isSilentTelemetry: Bool

    init(
        groupID: Data,
        epoch: UInt32,
        nonce: Data,
        ciphertext: Data,
        isSilentTelemetry: Bool = false
    ) {
        self.groupID = groupID
        self.epoch = epoch
        self.nonce = nonce
        self.ciphertext = ciphertext
        self.isSilentTelemetry = isSilentTelemetry
    }

    private enum FieldType: UInt8 {
        case groupID = 0x01
        case epoch = 0x02
        case nonce = 0x03
        case ciphertext = 0x04
        case silentTelemetry = 0x05
    }

    func encode() throws -> Data {
        var out = Data()
        try GroupTLV.put(FieldType.groupID.rawValue, groupID, into: &out)
        try GroupTLV.put(FieldType.epoch.rawValue, GroupTLV.epochData(epoch), into: &out)
        try GroupTLV.put(FieldType.nonce.rawValue, nonce, into: &out)
        try GroupTLV.put(FieldType.ciphertext.rawValue, ciphertext, into: &out)
        if isSilentTelemetry {
            try GroupTLV.put(FieldType.silentTelemetry.rawValue, Data([0x01]), into: &out)
        }
        return out
    }

    static func decode(_ data: Data) -> GroupMessageEnvelope? {
        guard let fields = GroupTLV.parse(data) else { return nil }
        var groupID: Data?
        var epoch: UInt32?
        var nonce: Data?
        var ciphertext: Data?
        var isSilentTelemetry = false
        for (type, value) in fields {
            switch FieldType(rawValue: type) {
            case .groupID where value.count == BitchatGroup.groupIDLength:
                groupID = value
            case .epoch:
                epoch = GroupTLV.epoch(from: value)
            case .nonce where value.count == 12:
                nonce = value
            case .ciphertext where !value.isEmpty:
                ciphertext = value
            case .silentTelemetry where value == Data([0x01]):
                isSilentTelemetry = true
            default:
                break
            }
        }
        guard let groupID, let epoch, let nonce, let ciphertext else { return nil }
        return GroupMessageEnvelope(
            groupID: groupID,
            epoch: epoch,
            nonce: nonce,
            ciphertext: ciphertext,
            isSilentTelemetry: isSilentTelemetry
        )
    }
}

/// Compact 15-byte encrypted Crew Radar location beacon carried inside
/// a `GroupMessageEnvelope` (`InnerField.crewLocation`).
struct CrewLocationBeacon: Codable, Equatable, Sendable {
    static let wireByteCount = 15

    let latitude: Double
    let longitude: Double
    let accuracyMeters: UInt16
    /// Compass heading in degrees (`0...359`), or `nil` if unavailable.
    let headingDegrees: UInt16?
    /// Device battery percentage (`0...100`), or `nil` if unavailable.
    let batteryPercent: UInt8?
    /// Beacon validity lifetime in seconds (default 1800 = 30 min).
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
        self.ttlSeconds = max(60, ttlSeconds)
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

// MARK: - Crypto

enum GroupCryptoError: Error, Equatable {
    case malformedPayload
    case signingFailed
    case sealFailed
    case decryptionFailed
    case badSenderSignature
}

enum GroupCrypto {
    static let messageSigningDomain = Data("bitchat-group-msg-v1".utf8)
    static let nostrBindingDomain = Data("bitchat-group-nostr-bind-v1".utf8)
    static let crewTelemetryDomain = Data("bitchat-crew-v1".utf8)

    /// Bidirectional cryptographic proof binding a group member's pinned Ed25519
    /// `senderSigningKey` to their x-only Nostr public key:
    /// - `ed25519Signature` (by `senderSigningKey`): stops any other group member
    ///   who knows the shared epoch key from tampering with or injecting a route
    ///   into a decrypted message.
    /// - `schnorrSignature` (by `nostrPubkey`): stops a malicious member from
    ///   claiming another user's Nostr public key under their own signing key.
    struct SignedNostrBinding: Equatable {
        let nostrPubkey: Data
        let ed25519Signature: Data
        let schnorrSignature: Data

        var nostrPubkeyHex: String {
            nostrPubkey.hexEncodedString().lowercased()
        }
    }

    private enum InnerField: UInt8 {
        case messageID = 0x01
        case senderSigningKey = 0x02
        case senderNickname = 0x03
        case timestamp = 0x04
        case content = 0x05
        case signature = 0x06
        /// Optional 32-byte raw x-only Nostr public key (ignored by legacy clients).
        /// Accepted on open only when paired with valid `0x08` + `0x09` proofs.
        case senderNostrPubkey = 0x07
        /// 64-byte Ed25519 signature by `senderSigningKey` over `nostrBindingContent`.
        case senderNostrSigningSig = 0x08
        /// 64-byte BIP-340 Schnorr signature by `senderNostrPubkey` over `SHA256(nostrBindingContent)`.
        case senderNostrSchnorrSig = 0x09
        /// Optional 15-byte encrypted Crew Radar location beacon (signed by `0x0C`).
        case crewLocation = 0x0A
        /// Optional 2-byte structured Crew Check-In payload (signed by `0x0C`).
        case crewCheckIn = 0x0B
        /// 64-byte Ed25519 signature by `senderSigningKey` binding `0x0A` / `0x0B` to this message.
        case crewTelemetrySig = 0x0C
        /// Optional 64-byte Ed25519 signature over `messageSigningContentV2` binding
        /// `senderNickname` and length-prefixed fields; ignored by legacy clients so
        /// `0x06` remains wire-compatible during rolling upgrades.
        case signatureV2 = 0x0D
    }

    static func crewTelemetrySigningContent(
        groupID: Data,
        epoch: UInt32,
        messageID: String,
        timestampMs: UInt64,
        locationBytes: Data?,
        checkInBytes: Data?
    ) -> Data? {
        guard let locLen = UInt8(exactly: locationBytes?.count ?? 0),
              let checkLen = UInt8(exactly: checkInBytes?.count ?? 0) else {
            return nil
        }
        var data = crewTelemetryDomain
        data.append(groupID)
        data.append(GroupTLV.epochData(epoch))
        data.append(Data(messageID.utf8))
        data.append(GroupTLV.timestampData(timestampMs))
        data.append(locLen)
        if let locationBytes { data.append(locationBytes) }
        data.append(checkLen)
        if let checkInBytes { data.append(checkInBytes) }
        return data
    }

    /// Domain-separated preimage proving a bidirectional binding between a
    /// member's Ed25519 group signing key and their x-only Nostr public key.
    static func nostrBindingContent(senderSigningKey: Data, nostrPubkey: Data) -> Data {
        var data = nostrBindingDomain
        data.append(senderSigningKey)
        data.append(nostrPubkey)
        return data
    }

    /// Creates a bidirectional Ed25519 + BIP-340 Schnorr binding proof for
    /// embedding in sealed group messages.
    static func makeSignedNostrBinding(
        senderSigningKey: Data,
        nostrIdentity: NostrIdentity,
        signWithEd25519: (Data) -> Data?
    ) -> SignedNostrBinding? {
        guard senderSigningKey.count == 32,
              let nostrPubkey = Data(hexString: nostrIdentity.publicKeyHex),
              nostrPubkey.count == 32,
              let schnorrKey = try? nostrIdentity.schnorrSigningKey() else {
            return nil
        }
        let bindingContent = nostrBindingContent(
            senderSigningKey: senderSigningKey,
            nostrPubkey: nostrPubkey
        )
        guard let ed25519Sig = signWithEd25519(bindingContent), ed25519Sig.count == 64 else {
            return nil
        }
        var auxRand = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, auxRand.count, &auxRand) == errSecSuccess else {
            return nil
        }
        let digest = Data(SHA256.hash(data: bindingContent))
        guard let schnorrSig = try? schnorrKey.sign(message: Array(digest), auxiliaryRand: auxRand),
              schnorrSig.count == 64 else {
            return nil
        }
        return SignedNostrBinding(
            nostrPubkey: nostrPubkey,
            ed25519Signature: ed25519Sig,
            schnorrSignature: schnorrSig
        )
    }

    /// Verifies both directions of a group sender's Nostr binding proof.
    static func verifySignedNostrBinding(
        _ binding: SignedNostrBinding,
        senderSigningKey: Data
    ) -> Bool {
        guard senderSigningKey.count == 32,
              binding.nostrPubkey.count == 32,
              binding.ed25519Signature.count == 64,
              binding.schnorrSignature.count == 64 else {
            return false
        }
        let bindingContent = nostrBindingContent(
            senderSigningKey: senderSigningKey,
            nostrPubkey: binding.nostrPubkey
        )
        guard verify(signature: binding.ed25519Signature, for: bindingContent, publicKey: senderSigningKey) else {
            return false
        }
        let digest = Data(SHA256.hash(data: bindingContent))
        return BitSecp256k1.verifySchnorr(
            signature: binding.schnorrSignature,
            message: Array(digest),
            xonlyPublicKey: binding.nostrPubkey
        )
    }

    /// Legacy v1 message signing bytes (retained for backward-compatible verification).
    static func messageSigningContent(groupID: Data, epoch: UInt32, messageID: String, timestampMs: UInt64, content: String) -> Data {
        var data = messageSigningDomain
        data.append(groupID)
        data.append(GroupTLV.epochData(epoch))
        data.append(Data(messageID.utf8))
        data.append(GroupTLV.timestampData(timestampMs))
        data.append(Data(content.utf8))
        return data
    }

    private static let messageSigningDomainV2 = Data("bitchat-group-msg-v2".utf8)

    /// Hardened v2 message signing bytes: length-prefixes all variable-length fields
    /// and binds `senderNickname` so another member with the shared epoch key cannot
    /// spoof a sender's display name or shift field boundaries.
    static func messageSigningContentV2(
        groupID: Data,
        epoch: UInt32,
        messageID: String,
        senderNickname: String,
        timestampMs: UInt64,
        content: String
    ) -> Data {
        func appendLengthPrefixed(_ bytes: Data, into out: inout Data) {
            var len = UInt32(bytes.count).bigEndian
            withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
            out.append(bytes)
        }
        var data = messageSigningDomainV2
        data.append(groupID)
        data.append(GroupTLV.epochData(epoch))
        appendLengthPrefixed(Data(messageID.utf8), into: &data)
        appendLengthPrefixed(Data(senderNickname.utf8), into: &data)
        data.append(GroupTLV.timestampData(timestampMs))
        appendLengthPrefixed(Data(content.utf8), into: &data)
        return data
    }

    static func verify(signature: Data, for data: Data, publicKey: Data) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else { return false }
        return key.isValidSignature(signature, for: data)
    }

    /// Seals a group message: builds the signed inner TLV and encrypts it with
    /// the epoch key. The cleartext group ID and epoch are bound into the AEAD
    /// as additional data so ciphertext cannot be replayed across groups or
    /// epochs. Returns the encoded 0x25 packet payload.
    static func sealMessage(
        content: String,
        messageID: String,
        senderNickname: String,
        senderSigningKey: Data,
        senderNostrBinding: SignedNostrBinding? = nil,
        crewLocation: CrewLocationBeacon? = nil,
        crewCheckIn: CrewCheckInPayload? = nil,
        timestampMs: UInt64,
        groupID: Data,
        epoch: UInt32,
        key: Data,
        sign: (Data) -> Data?
    ) throws -> Data {
        let legacySigningContent = messageSigningContent(
            groupID: groupID,
            epoch: epoch,
            messageID: messageID,
            timestampMs: timestampMs,
            content: content
        )
        let v2SigningContent = messageSigningContentV2(
            groupID: groupID,
            epoch: epoch,
            messageID: messageID,
            senderNickname: senderNickname,
            timestampMs: timestampMs,
            content: content
        )
        guard let signature = sign(legacySigningContent), signature.count == 64,
              let signatureV2 = sign(v2SigningContent), signatureV2.count == 64 else {
            throw GroupCryptoError.signingFailed
        }

        var inner = Data()
        try GroupTLV.put(InnerField.messageID.rawValue, Data(messageID.utf8), into: &inner)
        try GroupTLV.put(InnerField.senderSigningKey.rawValue, senderSigningKey, into: &inner)
        try GroupTLV.put(InnerField.senderNickname.rawValue, Data(senderNickname.utf8), into: &inner)
        try GroupTLV.put(InnerField.timestamp.rawValue, GroupTLV.timestampData(timestampMs), into: &inner)
        try GroupTLV.put(InnerField.content.rawValue, Data(content.utf8), into: &inner)
        try GroupTLV.put(InnerField.signature.rawValue, signature, into: &inner)
        try GroupTLV.put(InnerField.signatureV2.rawValue, signatureV2, into: &inner)
        if let binding = senderNostrBinding,
           binding.nostrPubkey.count == 32,
           binding.ed25519Signature.count == 64,
           binding.schnorrSignature.count == 64 {
            try GroupTLV.put(InnerField.senderNostrPubkey.rawValue, binding.nostrPubkey, into: &inner)
            try GroupTLV.put(InnerField.senderNostrSigningSig.rawValue, binding.ed25519Signature, into: &inner)
            try GroupTLV.put(InnerField.senderNostrSchnorrSig.rawValue, binding.schnorrSignature, into: &inner)
        }
        if crewLocation != nil || crewCheckIn != nil {
            let locBytes = crewLocation?.encode()
            let checkBytes = crewCheckIn?.encode()
            guard let telemetryContent = crewTelemetrySigningContent(
                groupID: groupID,
                epoch: epoch,
                messageID: messageID,
                timestampMs: timestampMs,
                locationBytes: locBytes,
                checkInBytes: checkBytes
            ), let telemetrySig = sign(telemetryContent), telemetrySig.count == 64 else {
                throw GroupCryptoError.signingFailed
            }
            if let locBytes {
                try GroupTLV.put(InnerField.crewLocation.rawValue, locBytes, into: &inner)
            }
            if let checkBytes {
                try GroupTLV.put(InnerField.crewCheckIn.rawValue, checkBytes, into: &inner)
            }
            try GroupTLV.put(InnerField.crewTelemetrySig.rawValue, telemetrySig, into: &inner)
        }

        do {
            let symmetricKey = SymmetricKey(data: key)
            var aad = groupID
            aad.append(GroupTLV.epochData(epoch))
            let sealed = try ChaChaPoly.seal(inner, using: symmetricKey, authenticating: aad)
            var ciphertext = sealed.ciphertext
            ciphertext.append(sealed.tag)
            let isSilentTelemetry = content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && crewLocation != nil
                && crewCheckIn == nil
            let envelope = GroupMessageEnvelope(
                groupID: groupID,
                epoch: epoch,
                nonce: Data(sealed.nonce),
                ciphertext: ciphertext,
                isSilentTelemetry: isSilentTelemetry
            )
            return try envelope.encode()
        } catch {
            throw GroupCryptoError.sealFailed
        }
    }

    /// Opens a group message envelope with the epoch key: decrypts, parses the
    /// inner TLV, and verifies the sender's Ed25519 signature. Roster
    /// membership of the sender is the CALLER's check — this function only
    /// proves the payload was authored by `senderSigningKey`.
    static func openMessage(_ envelope: GroupMessageEnvelope, key: Data) throws -> GroupMessagePlaintext {
        let inner: Data
        do {
            let symmetricKey = SymmetricKey(data: key)
            var aad = envelope.groupID
            aad.append(GroupTLV.epochData(envelope.epoch))
            let nonce = try ChaChaPoly.Nonce(data: envelope.nonce)
            guard envelope.ciphertext.count > 16 else { throw GroupCryptoError.decryptionFailed }
            let tag = envelope.ciphertext.suffix(16)
            let body = envelope.ciphertext.prefix(envelope.ciphertext.count - 16)
            let sealedBox = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: body, tag: tag)
            inner = try ChaChaPoly.open(sealedBox, using: symmetricKey, authenticating: aad)
        } catch {
            throw GroupCryptoError.decryptionFailed
        }

        guard let fields = GroupTLV.parse(inner) else { throw GroupCryptoError.malformedPayload }
        var messageID: String?
        var senderSigningKey: Data?
        var senderNickname: String?
        var timestampMs: UInt64?
        var content: String?
        var signature: Data?
        var signatureV2: Data?
        var senderNostrPubkeyBytes: Data?
        var senderNostrSigningSig: Data?
        var senderNostrSchnorrSig: Data?
        var rawCrewLocation: Data?
        var rawCrewCheckIn: Data?
        var crewTelemetrySig: Data?
        for (type, value) in fields {
            switch InnerField(rawValue: type) {
            case .messageID:
                messageID = String(data: value, encoding: .utf8)
            case .senderSigningKey where value.count == 32:
                senderSigningKey = value
            case .senderNickname:
                senderNickname = String(data: value, encoding: .utf8)
            case .timestamp:
                timestampMs = GroupTLV.timestamp(from: value)
            case .content:
                content = String(data: value, encoding: .utf8)
            case .signature where value.count == 64:
                signature = value
            case .signatureV2 where value.count == 64:
                signatureV2 = value
            case .senderNostrPubkey where value.count == 32:
                senderNostrPubkeyBytes = value
            case .senderNostrSigningSig where value.count == 64:
                senderNostrSigningSig = value
            case .senderNostrSchnorrSig where value.count == 64:
                senderNostrSchnorrSig = value
            case .crewLocation where value.count == CrewLocationBeacon.wireByteCount:
                rawCrewLocation = value
            case .crewCheckIn where value.count == CrewCheckInPayload.wireByteCount:
                rawCrewCheckIn = value
            case .crewTelemetrySig where value.count == 64:
                crewTelemetrySig = value
            default:
                break
            }
        }
        guard let messageID, !messageID.isEmpty,
              let senderSigningKey,
              let senderNickname,
              let timestampMs,
              let content,
              let signature else { throw GroupCryptoError.malformedPayload }

        let signingContentV1 = messageSigningContent(
            groupID: envelope.groupID,
            epoch: envelope.epoch,
            messageID: messageID,
            timestampMs: timestampMs,
            content: content
        )
        guard verify(signature: signature, for: signingContentV1, publicKey: senderSigningKey) else {
            throw GroupCryptoError.badSenderSignature
        }
        if let signatureV2 {
            let signingContentV2 = messageSigningContentV2(
                groupID: envelope.groupID,
                epoch: envelope.epoch,
                messageID: messageID,
                senderNickname: senderNickname,
                timestampMs: timestampMs,
                content: content
            )
            guard verify(signature: signatureV2, for: signingContentV2, publicKey: senderSigningKey) else {
                throw GroupCryptoError.badSenderSignature
            }
        }

        // Verify sender's Ed25519 telemetry signature before trusting location or check-in pins.
        var verifiedLocation: CrewLocationBeacon?
        var verifiedCheckIn: CrewCheckInPayload?
        if let telemetrySig = crewTelemetrySig,
           (rawCrewLocation != nil || rawCrewCheckIn != nil),
           let telemetryContent = crewTelemetrySigningContent(
               groupID: envelope.groupID,
               epoch: envelope.epoch,
               messageID: messageID,
               timestampMs: timestampMs,
               locationBytes: rawCrewLocation,
               checkInBytes: rawCrewCheckIn
           ) {
            if verify(signature: telemetrySig, for: telemetryContent, publicKey: senderSigningKey) {
                verifiedLocation = rawCrewLocation.flatMap(CrewLocationBeacon.decode)
                verifiedCheckIn = rawCrewCheckIn.flatMap(CrewCheckInPayload.decode)
            }
        }

        // Only expose a learned Nostr route when backed by a valid bidirectional
        // Ed25519 + BIP-340 Schnorr proof so another group member who knows the
        // epoch key cannot inject or substitute a Nostr pubkey.
        let verifiedNostrPubkeyHex: String?
        if let nostrBytes = senderNostrPubkeyBytes,
           let edSig = senderNostrSigningSig,
           let schnorrSig = senderNostrSchnorrSig {
            let binding = SignedNostrBinding(
                nostrPubkey: nostrBytes,
                ed25519Signature: edSig,
                schnorrSignature: schnorrSig
            )
            verifiedNostrPubkeyHex = verifySignedNostrBinding(binding, senderSigningKey: senderSigningKey)
                ? binding.nostrPubkeyHex
                : nil
        } else {
            verifiedNostrPubkeyHex = nil
        }

        return GroupMessagePlaintext(
            messageID: messageID,
            senderSigningKey: senderSigningKey,
            senderNickname: senderNickname,
            timestampMs: timestampMs,
            content: content,
            senderNostrPubkeyHex: verifiedNostrPubkeyHex,
            crewLocation: verifiedLocation,
            crewCheckIn: verifiedCheckIn
        )
    }
}
