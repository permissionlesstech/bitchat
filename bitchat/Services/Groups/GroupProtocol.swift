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
import CryptoKit
import Foundation
import Security


// MARK: - TLV helpers

enum GroupTLVError: Error, Equatable {
    /// A TLV value exceeded the 16-bit length field. Encoding fails instead
    /// of silently truncating (which would ship a value the receiver drops).
    case valueTooLong
}

enum GroupTLV {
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
        var seenFingerprints = Set<String>()
        var seenSigningKeys = Set<Data>()
        var offset = data.index(after: data.startIndex)
        for _ in 0..<count {
            let fixed = fingerprintLength + signingKeyLength + 1
            guard data.distance(from: offset, to: data.endIndex) >= fixed else { return nil }
            let fingerprintEnd = data.index(offset, offsetBy: fingerprintLength)
            let fingerprint = Data(data[offset..<fingerprintEnd]).hexEncodedString()
            let signingKeyEnd = data.index(fingerprintEnd, offsetBy: signingKeyLength)
            let signingKey = Data(data[fingerprintEnd..<signingKeyEnd])
            guard seenFingerprints.insert(fingerprint).inserted,
                  seenSigningKeys.insert(signingKey).inserted else { return nil }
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
    /// True whenever a v3-signed `memberRouting` (`TLV 0x08`) was decoded or any
    /// roster member carries a Nostr routing key, requiring `signatureV3` (`TLV 0x0C`).
    /// Decode drops a `TLV 0x08` that has no `signatureV3`.
    private let hasMemberRoutingField: Bool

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
        signatureV3: Data? = nil,
        hasMemberRoutingField: Bool? = nil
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
        self.hasMemberRoutingField = hasMemberRoutingField ?? (Self.encodeMemberRouting(members) != nil)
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

    /// Non-usable sentinel key used exclusively for `notifyRemovedMember` payloads.
    /// Receiving members whose fingerprint is still in `members` reject this key so a
    /// removal notice can never install a known key or win equal-epoch tie-breaking,
    /// while legacy clients also never prefer `0xFF...FF` under `lexicographicallyPrecedes`.
    static let removalNoticeKey = Data(repeating: 0xFF, count: BitchatGroup.keyLength)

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
        if let signatureV3, signatureV3.count != 64 {
            return nil
        }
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
                guard let adminsBlob = Self.encodeAdminFingerprints(adminFingerprints),
                      let signerData = Data(hexString: signerFingerprint),
                      signerData.count == 32 else { return nil }
                try GroupTLV.put(FieldType.adminFingerprints.rawValue, adminsBlob, into: &out)
                try GroupTLV.put(FieldType.signerFingerprint.rawValue, signerData, into: &out)
                try GroupTLV.put(FieldType.crewModeEnabled.rawValue, Data([crewModeEnabled ? 0x01 : 0x00]), into: &out)
            }
            if let signatureV3 {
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
        var rawMemberRouting: Data?
        var routingByFingerprint: [String: String] = [:]
        var adminFingerprints: [String]?
        var signerFingerprint: String?
        var crewModeEnabled: Bool?

        for (type, value) in fields {
            guard let fieldType = FieldType(rawValue: type) else {
                continue // forward compatible; ignore unknown TLVs
            }
            switch fieldType {
            case .groupID:
                guard groupID == nil, value.count == BitchatGroup.groupIDLength else { return nil }
                groupID = value
            case .name:
                guard name == nil, let decodedName = String(data: value, encoding: .utf8) else { return nil }
                name = decodedName
            case .key:
                guard key == nil, value.count == BitchatGroup.keyLength else { return nil }
                key = value
            case .epoch:
                guard epoch == nil, let decodedEpoch = GroupTLV.epoch(from: value) else { return nil }
                epoch = decodedEpoch
            case .roster:
                guard rosterBlob == nil, let decodedMembers = GroupRosterCoding.decode(value) else { return nil }
                rosterBlob = value
                members = decodedMembers
            case .creatorFingerprint:
                guard creatorFingerprint == nil, value.count == 32 else { return nil }
                creatorFingerprint = value.hexEncodedString()
            case .signature:
                guard signature == nil, value.count == 64 else { return nil }
                signature = value
            case .memberRouting:
                guard rawMemberRouting == nil,
                      let decodedRouting = Self.decodeMemberRouting(value),
                      !decodedRouting.isEmpty else { return nil }
                rawMemberRouting = value
                routingByFingerprint = decodedRouting
            case .adminFingerprints:
                guard adminFingerprints == nil,
                      let decodedAdmins = Self.decodeAdminFingerprints(value) else { return nil }
                adminFingerprints = decodedAdmins
            case .signerFingerprint:
                guard signerFingerprint == nil, value.count == 32 else { return nil }
                signerFingerprint = value.hexEncodedString()
            case .crewModeEnabled:
                guard crewModeEnabled == nil,
                      value.count == 1,
                      value[0] == 0x00 || value[0] == 0x01 else { return nil }
                crewModeEnabled = value[0] == 0x01
            case .signatureV3:
                guard value.count == 64, signatureV3 == nil else { return nil }
                signatureV3 = value
            }
        }

        guard let groupID, let name, let key, let epoch,
              epoch >= 1, epoch <= BitchatGroup.maxEpoch,
              rosterBlob != nil, var resolvedMembers = members, !resolvedMembers.isEmpty,
              let creatorFingerprint, let signature else { return nil }
        // v2.0.0 and v2.1.0 send TLV 0x08 with only the legacy signature. Drop
        // that unsigned routing and keep the rest of the state, so invites and
        // key updates from those admins still apply. Routing is then never
        // taken from an unsigned field.
        if rawMemberRouting != nil, signatureV3 == nil {
            rawMemberRouting = nil
            routingByFingerprint = [:]
        }
        let resolvedAdmins = adminFingerprints ?? [creatorFingerprint]
        guard resolvedMembers.contains(where: { $0.fingerprint == creatorFingerprint }),
              resolvedAdmins.contains(creatorFingerprint) else {
            return nil
        }
        if let rawMemberRouting {
            for index in resolvedMembers.indices {
                if let pubkeyHex = routingByFingerprint[resolvedMembers[index].fingerprint] {
                    resolvedMembers[index].nostrPubkeyHex = pubkeyHex
                }
            }
            // Reject duplicate, non-roster, or non-canonical TLV 0x08 payloads.
            // A v3 signature is present here and binds the routing.
            guard Self.encodeMemberRouting(resolvedMembers) == rawMemberRouting else {
                return nil
            }
        }
        return GroupStatePayload(
            groupID: groupID,
            name: name,
            key: key,
            epoch: epoch,
            members: resolvedMembers,
            creatorFingerprint: creatorFingerprint,
            adminFingerprints: resolvedAdmins,
            signerFingerprint: signerFingerprint ?? creatorFingerprint,
            crewModeEnabled: crewModeEnabled ?? false,
            signature: signature,
            signatureV3: signatureV3,
            hasMemberRoutingField: rawMemberRouting != nil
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
        var seen = Set<String>()
        var offset = data.index(after: data.startIndex)
        for _ in 0..<count {
            let end = data.index(offset, offsetBy: 32)
            let fp = Data(data[offset..<end]).hexEncodedString()
            guard seen.insert(fp).inserted else { return nil }
            fps.append(fp)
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
              Set(members.map(\.fingerprint)).count == members.count,
              Set(members.map(\.signingKey)).count == members.count,
              members.contains(where: { $0.fingerprint == creatorFingerprint }),
              adminFingerprints.contains(creatorFingerprint),
              let signer = members.first(where: { $0.fingerprint == signerFingerprint }),
              let rosterBlob = GroupRosterCoding.encode(members) else { return false }
        if let authorizedAdmins {
            guard authorizedAdmins.contains(signerFingerprint) else { return false }
        } else {
            guard signerFingerprint == creatorFingerprint || adminFingerprints.contains(signerFingerprint) else {
                return false
            }
        }
        if let pinnedSignerSigningKey {
            guard signer.signingKey == pinnedSignerSigningKey else { return false }
        }
        let verificationKey = signer.signingKey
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
        let routingBlob = Self.encodeMemberRouting(members)
        // Require `signatureV3` whenever `memberRouting` is present OR on an unpinned
        // multi-admin / co-admin invite (`authorizedAdmins == nil`), because legacy v2
        // signing content does not bind `creatorFingerprint` and without a stored creator
        // pin a MITM could strip TLV 0x0C and rewrite `creatorFingerprint` to another admin.
        let requiresV3ForCreatorBinding = authorizedAdmins == nil
            && (adminFingerprints.count > 1 || signerFingerprint != creatorFingerprint)
        let requiresV3 = hasMemberRoutingField || routingBlob != nil || requiresV3ForCreatorBinding
        if requiresV3 || signatureV3 != nil {
            guard let signatureV3, signatureV3.count == 64 else { return false }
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
                memberRoutingBlob: routingBlob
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

// MARK: - Authenticated key-sync request (carried over Noise / Nostr groupKeyUpdate)

/// Member-signed request asking a reachable group admin to replay the latest
/// `GroupStatePayload` after observing an undecryptable or newer-epoch message.
/// Prefixed with a magic header so `GroupStatePayload.decode` rejects it cleanly
/// on older clients without ambiguity.
struct GroupKeySyncRequestPayload: Equatable, Sendable {
    static let magic = Data("BCKS1\0".utf8)
    static let signingDomain = Data("bitchat-group-keysync-v1".utf8)

    let groupID: Data
    let currentEpoch: UInt32
    let observedEpoch: UInt32
    let requesterFingerprint: String
    let timestampMs: UInt64
    let signature: Data

    private enum FieldType: UInt8 {
        case groupID = 0x01
        case currentEpoch = 0x02
        case observedEpoch = 0x03
        case requesterFingerprint = 0x04
        case timestampMs = 0x05
        case signature = 0x06
    }

    static func signingContent(
        groupID: Data,
        currentEpoch: UInt32,
        observedEpoch: UInt32,
        requesterFingerprintData: Data,
        timestampMs: UInt64
    ) -> Data {
        var out = signingDomain
        out.append(groupID)
        out.append(GroupTLV.epochData(currentEpoch))
        out.append(GroupTLV.epochData(observedEpoch))
        out.append(requesterFingerprintData)
        out.append(GroupTLV.timestampData(timestampMs))
        return out
    }

    static func makeSigned(
        groupID: Data,
        currentEpoch: UInt32,
        observedEpoch: UInt32,
        requesterFingerprint: String,
        timestampMs: UInt64,
        sign: (Data) -> Data?
    ) -> GroupKeySyncRequestPayload? {
        guard groupID.count == BitchatGroup.groupIDLength,
              let fpData = Data(hexString: requesterFingerprint),
              fpData.count == 32 else {
            return nil
        }
        let content = signingContent(
            groupID: groupID,
            currentEpoch: currentEpoch,
            observedEpoch: observedEpoch,
            requesterFingerprintData: fpData,
            timestampMs: timestampMs
        )
        guard let sig = sign(content), sig.count == 64 else { return nil }
        return GroupKeySyncRequestPayload(
            groupID: groupID,
            currentEpoch: currentEpoch,
            observedEpoch: observedEpoch,
            requesterFingerprint: requesterFingerprint.lowercased(),
            timestampMs: timestampMs,
            signature: sig
        )
    }

    func encode() -> Data? {
        guard groupID.count == BitchatGroup.groupIDLength,
              let fpData = Data(hexString: requesterFingerprint),
              fpData.count == 32,
              signature.count == 64 else {
            return nil
        }
        var out = Self.magic
        do {
            try GroupTLV.put(FieldType.groupID.rawValue, groupID, into: &out)
            try GroupTLV.put(FieldType.currentEpoch.rawValue, GroupTLV.epochData(currentEpoch), into: &out)
            try GroupTLV.put(FieldType.observedEpoch.rawValue, GroupTLV.epochData(observedEpoch), into: &out)
            try GroupTLV.put(FieldType.requesterFingerprint.rawValue, fpData, into: &out)
            try GroupTLV.put(FieldType.timestampMs.rawValue, GroupTLV.timestampData(timestampMs), into: &out)
            try GroupTLV.put(FieldType.signature.rawValue, signature, into: &out)
        } catch {
            return nil
        }
        return out
    }

    static func decode(_ data: Data) -> GroupKeySyncRequestPayload? {
        guard data.starts(with: magic) else { return nil }
        let body = Data(data.dropFirst(magic.count))
        guard let fields = GroupTLV.parse(body) else { return nil }
        var groupID: Data?
        var currentEpoch: UInt32?
        var observedEpoch: UInt32?
        var requesterFingerprint: String?
        var timestampMs: UInt64?
        var signature: Data?
        for (type, value) in fields {
            switch FieldType(rawValue: type) {
            case .groupID where value.count == BitchatGroup.groupIDLength:
                groupID = value
            case .currentEpoch:
                currentEpoch = GroupTLV.epoch(from: value)
            case .observedEpoch:
                observedEpoch = GroupTLV.epoch(from: value)
            case .requesterFingerprint where value.count == 32:
                requesterFingerprint = value.hexEncodedString().lowercased()
            case .timestampMs:
                timestampMs = GroupTLV.timestamp(from: value)
            case .signature where value.count == 64:
                signature = value
            default:
                break
            }
        }
        guard let groupID, let currentEpoch, let observedEpoch,
              let requesterFingerprint, let timestampMs, let signature else {
            return nil
        }
        return GroupKeySyncRequestPayload(
            groupID: groupID,
            currentEpoch: currentEpoch,
            observedEpoch: observedEpoch,
            requesterFingerprint: requesterFingerprint,
            timestampMs: timestampMs,
            signature: signature
        )
    }

    func verifySignature(publicKey: Data) -> Bool {
        guard let fpData = Data(hexString: requesterFingerprint),
              fpData.count == 32 else {
            return false
        }
        let content = Self.signingContent(
            groupID: groupID,
            currentEpoch: currentEpoch,
            observedEpoch: observedEpoch,
            requesterFingerprintData: fpData,
            timestampMs: timestampMs
        )
        return GroupCrypto.verify(signature: signature, for: content, publicKey: publicKey)
    }
}
