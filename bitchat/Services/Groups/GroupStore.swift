//
// GroupStore.swift
// bitchat
//
// Persistence for private groups: symmetric keys in the keychain, metadata
// (roster, name, epoch, verified Nostr bindings, who signed the states since
// the creator's last one, and the epoch and admins of a state that removed
// this device) sealed at rest with ChaCha20-Poly1305 in Application Support
// (RAM-only in Stealth Mode).
// Both are dropped by the panic wipe.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import CryptoKit
import Foundation
import Observation
import Security
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

@Observable
@MainActor
final class GroupStore {
    /// Who signed the states this device applied for a group. The creator's
    /// word on who is an admin is final, so a state the creator signs can
    /// replace later states whose signers do not trace back to the admins it
    /// names. Only the latest state is stored, so this record keeps who
    /// signed the earlier ones and which admins each of them names.
    struct StateLineage: Codable, Equatable, Sendable {
        /// A state that admins other than the creator signed.
        struct Step: Codable, Equatable, Sendable {
            let epoch: UInt32
            /// An admin who signed the state, as `adminID` gives it, or nil
            /// when this device made the change.
            private(set) var signer: String?
            /// The admins the state names, as `adminID` gives them.
            let admins: [String]
            /// The other admins who signed the same state, or nil when there
            /// are none. An admin sends the state it holds again under its own
            /// signature, and nothing in a state tells who made it. So the
            /// signers are kept together, in a fixed order that starts with
            /// `signer`, and not in the order in which they were heard.
            private(set) var otherSigners: [String]?
            /// What tells the state from another one of its epoch that names
            /// the same admins, as `keyTag` gives it: every change makes a
            /// new group key, and a copy has the key of the state it repeats.
            let keyTag: String?

            init(epoch: UInt32, signer: String?, admins: [String], keyTag: String? = nil) {
                self.epoch = epoch
                self.signer = signer
                self.admins = admins
                self.keyTag = keyTag
            }

            /// Everyone who signed the state, or no one when this device made
            /// the change.
            var signers: [String] { [signer].compactMap { $0 } + (otherSigners ?? []) }

            func isSameState(as other: Step) -> Bool {
                epoch == other.epoch && keyTag == other.keyTag && Set(admins) == Set(other.admins)
            }

            /// Adds the signers of `other`, which is the same state. This
            /// device knows which changes it made itself, so the others who
            /// sign one of those only send it on.
            mutating func addSigners(of other: Step) {
                guard signer != nil, other.signer != nil else {
                    signer = nil
                    otherSigners = nil
                    return
                }
                let all = Set(signers + other.signers).sorted().prefix(BitchatGroup.maxMembers)
                signer = all.first
                otherSigners = all.count > 1 ? Array(all.dropFirst()) : nil
            }
        }

        /// What stays of consecutive steps that left `steps`. Each step of a
        /// run names every admin that the previous step names. Either it names
        /// no one else, or the previous step names all of its signers. When
        /// one step of such a run counts, the later ones add nothing but the
        /// admins that the last one names. So `stands` reads a run as it reads
        /// its steps.
        struct Run: Codable, Equatable, Sendable {
            /// Everyone who signed one step of the run, and the epoch of that
            /// step. Later steps of the same signers take its place.
            struct Signers: Codable, Equatable, Sendable {
                /// One of them, or nil when this device made the change.
                let admin: String?
                let lastEpoch: UInt32
                /// The others, or nil when there are none.
                let otherAdmins: [String]?

                init(of step: Step) {
                    admin = step.signer
                    lastEpoch = step.epoch
                    otherAdmins = step.otherSigners
                }

                var all: [String] { [admin].compactMap { $0 } + (otherAdmins ?? []) }
            }

            /// The signers of the run, in the order of their last steps.
            var signers: [Signers]
            /// The admins that the last step of the run names.
            var admins: [String]
            /// The epoch of the first step of the run, or nil in a record
            /// that was stored before runs kept it.
            var firstEpoch: UInt32?

            /// Whether `epoch` lies between the first and the last step of
            /// the run. A run that does not know its first step answers for
            /// every epoch up to its last one.
            func covers(_ epoch: UInt32) -> Bool {
                guard let lastEpoch = signers.last?.lastEpoch else { return false }
                return (firstEpoch ?? 0) <= epoch && epoch <= lastEpoch
            }

            /// Whether `step`, the one after this run, belongs to it. A step
            /// of this device has no signer on record, so it belongs only
            /// when it names the same admins.
            func continues(with step: Step) -> Bool {
                let named = Set(step.admins)
                guard named.isSuperset(of: admins) else { return false }
                return named == Set(admins) || (step.signer != nil && step.signers.allSatisfy(admins.contains))
            }
        }

        static let maxSteps = 32
        /// The most admins that `earlierRuns` holds, the signers and the
        /// admins they name together: as many as `maxSteps` steps of a
        /// full group name.
        static let maxEarlierAdmins = maxSteps * BitchatGroup.maxMembers
        /// The most states that `unappliedSteps` holds.
        static let maxUnappliedSteps = maxSteps
        /// The most admins that `adminSinceEpochs` holds. A full record takes
        /// no other admin for new. A promotion that the new admin signs too
        /// then gives way to an older state from the creator, until the admin
        /// that made it sends it again.
        static let maxAdminSinceEpochs = maxEarlierAdmins

        /// How this record tells one admin from another: the fingerprint
        /// and the signing key that a state gives for it, as one value. A
        /// state carries the signing key of every member, and an admin
        /// writes those of all members but the creator. A later state then
        /// passes as signed by a member under the key that the stored
        /// state gives for it. So the fingerprint alone does not say who
        /// signed: an admin can give the fingerprint of another admin a
        /// key of its own and sign as that admin. With the key in the
        /// value, a state signed that way comes from an admin that only
        /// the first admin's states name. The creator's state gives the
        /// other admin its own key, so it does not name that one.
        static func adminID(fingerprint: String, signingKey: Data) -> String {
            (Data(fingerprint.utf8) + signingKey).sha256Hex()
        }

        /// The value for `fingerprint` under the signing key that `group`
        /// gives for it. A fingerprint that `group` has no member for has
        /// no key to sign under, so its value is the one of no signer.
        static func adminID(of fingerprint: String, in group: BitchatGroup) -> String {
            let signingKey = group.members.first { $0.fingerprint == fingerprint }?.signingKey
            return adminID(fingerprint: fingerprint, signingKey: signingKey ?? Data())
        }

        /// The values for the admins that `group` names.
        static func adminIDs(namedBy group: BitchatGroup) -> [String] {
            let signingKeys = Dictionary(
                group.members.map { ($0.fingerprint, $0.signingKey) },
                uniquingKeysWith: { first, _ in first }
            )
            return group.adminFingerprints.map {
                adminID(fingerprint: $0, signingKey: signingKeys[$0] ?? Data())
            }
        }

        /// The value that tells the group key of one state from that of
        /// another. The record keeps no keys.
        static func keyTag(_ key: Data) -> String {
            String((Data("bitchat group state key".utf8) + key).sha256Hex().prefix(32))
        }

        /// No state from the creator at or below this epoch replaces the
        /// stored one. It is the epoch this device joined at or first kept
        /// this record at, then the epoch of the last state from the creator,
        /// or the epoch before it when the stored state stood against it.
        var floorEpoch: UInt32
        /// The latest states applied above `floorEpoch` that the creator did
        /// not sign, oldest first, with one state for each epoch.
        var steps: [Step] = []
        /// The steps before `steps` as runs, oldest first, or nil when there
        /// are none. Their size follows the admins that signed and the runs
        /// they form, not the number of steps.
        var earlierRuns: [Run]?
        /// The last epoch of a run that `earlierRuns` had no room for. The
        /// record no longer shows who held the role before that epoch, so
        /// the stored state stands against no creator state below it.
        var incompleteBelowEpoch: UInt32?
        /// States from admins that this device does not hold, lowest epoch
        /// first, or nil when there are none: states that arrived after
        /// it already held a newer one, and states of an epoch at which
        /// it holds another one, and states that a state from the creator
        /// replaced. They were checked like any other state:
        /// their key and roster are not kept. What stays of each is that
        /// its signer named these admins at that epoch. A later state can
        /// come from an admin that only such a state names, and whether
        /// the stored state stands must not depend on which of the two
        /// arrived first. A signer of nil is this device.
        var unappliedSteps: [Step]?
        /// Since when each admin holds the role, as far as the states show
        /// that this device saw: the epoch of the first one that names it.
        /// It can have made the states of later epochs. This outlives the
        /// creator's states, because an admin that the creator removed can
        /// still be named by a state that an admin sends on afterwards. An
        /// admin that is missing here can have held the role at any time: the
        /// record was full, or it was stored before it kept this, and then
        /// this is nil.
        private(set) var adminSinceEpochs: [String: UInt32]?

        /// `admins` are the ones that the state at `floorEpoch` names, or nil
        /// when they are not known.
        init(floorEpoch: UInt32, naming admins: [String]? = nil) {
            self.floorEpoch = floorEpoch
            if let admins {
                adminSinceEpochs = [:]
                note(admins, asAdminsSince: floorEpoch)
            }
        }

        /// The epoch of the stored state this record describes.
        var currentEpoch: UInt32 { steps.last?.epoch ?? floorEpoch }

        private mutating func note(_ admins: [String], asAdminsSince epoch: UInt32) {
            guard var epochs = adminSinceEpochs else { return }
            for admin in admins {
                if let known = epochs[admin] {
                    epochs[admin] = min(known, epoch)
                } else if epochs.count < Self.maxAdminSinceEpochs {
                    epochs[admin] = epoch
                }
            }
            adminSinceEpochs = epochs
        }

        /// Notes who was an admin by the epoch of `step`. An admin that only
        /// this state names got the role with it. An admin that another state
        /// of the same epoch names too, or that signed this one and is not
        /// named by it, can have held the role before it.
        private mutating func noteAdmins(of step: Step) {
            let others = (steps + (unappliedSteps ?? [])).filter { $0.epoch == step.epoch && !$0.isSameState(as: step) }
            let earlierAdmins = step.admins.filter { admin in others.contains { $0.admins.contains(admin) } }
                + step.signers.filter { !step.admins.contains($0) }
            note(step.admins, asAdminsSince: step.epoch)
            note(earlierAdmins, asAdminsSince: max(step.epoch, 1) - 1)
        }

        private func isAdmin(_ admin: String, before epoch: UInt32) -> Bool {
            (adminSinceEpochs?[admin] ?? 0) < epoch
        }

        /// Who can have made the state of `epoch` that `signers` signed, as
        /// groups of them. The state counts when everyone in one of the groups
        /// holds the role. An empty group is this device.
        ///
        /// One signer made the state and the others sent it on. An admin that
        /// got the role with this state did not make it. Any of the others can
        /// have made it, so they are one group. When every signer is new here,
        /// the record lacks the state that gave the author the role. Each is
        /// then a group of its own: one that holds the role is the author. A
        /// state keeps no more signers than a group has members. With that
        /// many, one of them may be missing, so this takes no one for new.
        private func possibleAuthors(among signers: [String], atEpoch epoch: UInt32) -> [[String]] {
            guard signers.count > 1, signers.count < BitchatGroup.maxMembers else { return [signers] }
            let earlierAdmins = signers.filter { isAdmin($0, before: epoch) }
            return earlierAdmins.isEmpty ? signers.map { [$0] } : [earlierAdmins]
        }

        /// Starts the record again at a state from the creator of `epoch` that
        /// names `admins` and that replaces the stored one. Who was an admin
        /// before stays on record, and so does who signed the states of later
        /// epochs, other than those in `earlierRuns`. An admin that the
        /// creator kept can send one of those again, and it then must not pass
        /// for a state of its own. A repeat of the creator's state replaces
        /// nothing from here on, so the two do not take turns.
        mutating func startAgain(atEpoch epoch: UInt32, naming admins: [String]) {
            var next = StateLineage(floorEpoch: epoch)
            next.adminSinceEpochs = adminSinceEpochs
            next.note(admins, asAdminsSince: epoch)
            for state in steps + (unappliedSteps ?? []) where state.epoch > epoch {
                next.keepAsUnapplied(state)
            }
            self = next
        }

        mutating func record(_ step: Step) {
            // Two admins can sign the same epoch. The state that wins the key
            // order replaces the other one as the state this device holds.
            // The other one still shows that its signer named its admins at
            // that epoch, as it does on a device that it reached second.
            noteAdmins(of: step)
            let replaced = steps.filter { $0.epoch == step.epoch }
            steps.removeAll { $0.epoch == step.epoch }
            var applied = step
            for other in replaced + (unappliedSteps ?? []) where other.isSameState(as: step) {
                applied.addSigners(of: other)
            }
            keepUnapplied { !$0.isSameState(as: step) }
            steps.append(applied)
            for other in replaced where other.epoch > floorEpoch && !other.isSameState(as: step) {
                keepAsUnapplied(other)
            }
            if steps.count > Self.maxSteps {
                moveToEarlierRuns(steps.removeFirst())
            }
        }

        /// Notes that the stored state stands against a state from the
        /// creator at `epoch` that names `admins`, who were admins by then.
        /// The creator's older states no longer count. A repeat of this one is
        /// still checked, because a state from an admin that it does not name
        /// can replace the stored one before then.
        mutating func raiseFloor(below epoch: UInt32, naming admins: [String] = []) {
            guard epoch <= currentEpoch else { return }
            note(admins, asAdminsSince: max(epoch, 1) - 1)
            guard epoch > floorEpoch else { return }
            floorEpoch = epoch - 1
            steps.removeAll { $0.epoch < epoch }
            let runs = (earlierRuns ?? []).compactMap { run -> Run? in
                var run = run
                run.signers.removeAll { $0.lastEpoch < epoch }
                return run.signers.isEmpty ? nil : run
            }
            earlierRuns = runs.isEmpty ? nil : runs
            if let incomplete = incompleteBelowEpoch, incomplete <= epoch {
                incompleteBelowEpoch = nil
            }
            // Only an unapplied state above the creator's epoch counts.
            keepUnapplied { $0.epoch > epoch }
        }

        /// Keeps what a state shows that this device did not apply when it
        /// arrived, because it arrived too late, because the state this
        /// device holds at that epoch stands against it, or because it is
        /// that state under another signature: `step.signer` named
        /// `step.admins` at `step.epoch`. Returns false when the state gets no
        /// place in the record, which then only notes who was an admin.
        ///
        /// A state that is on record already gets one more signer. Who made
        /// it stays open, and the signature that arrived first does not
        /// count for more than the others.
        ///
        /// There is no place for a state at or below the floor, within an
        /// earlier run, or below the epoch from which the record is complete.
        /// And there is none when the record is full of such states of higher
        /// epochs. So a signature that arrives after the state moved to an
        /// earlier run no longer counts.
        @discardableResult
        mutating func recordUnapplied(_ step: Step) -> Bool {
            guard step.signer != nil, step.epoch <= currentEpoch else { return false }
            noteAdmins(of: step)
            guard step.epoch > floorEpoch,
                  step.epoch > incompleteBelowEpoch ?? 0,
                  !(earlierRuns ?? []).contains(where: { $0.covers(step.epoch) }) else {
                return false
            }
            if let index = steps.firstIndex(where: { $0.isSameState(as: step) }) {
                steps[index].addSigners(of: step)
                return steps[index].signer != nil
            }
            return keepAsUnapplied(step)
        }

        @discardableResult
        private mutating func keepAsUnapplied(_ step: Step) -> Bool {
            var unapplied = unappliedSteps ?? []
            if let index = unapplied.firstIndex(where: { $0.isSameState(as: step) }) {
                unapplied[index].addSigners(of: step)
                unappliedSteps = unapplied
                return true
            }
            // Each state has an entry of its own, so that a later state
            // can be compared with what each one names. The admins of an
            // entry and the order of the entries are fixed: the same
            // entries make the same record, however they arrived.
            let admins = Array(Set(step.admins).sorted().prefix(BitchatGroup.maxMembers))
            var entry = Step(epoch: step.epoch, signer: step.signer, admins: admins, keyTag: step.keyTag)
            entry.addSigners(of: step)
            func place(_ entry: Step) -> (UInt32, String, String) {
                (entry.epoch, entry.admins.joined(separator: ","), entry.keyTag ?? "")
            }
            let index = unapplied.firstIndex { place($0) > place(entry) } ?? unapplied.endIndex
            unapplied.insert(entry, at: index)
            // With no room left, one state goes, which can be this one: the
            // highest when it lies above the stored state, so that states an
            // admin signed far ahead do not fill the record, otherwise the
            // lowest. It then gives no one the role, and the record no longer
            // knows who signed it.
            if unapplied.count > Self.maxUnappliedSteps {
                let isAhead = unapplied.last.map { $0.epoch > currentEpoch } == true
                let dropped = isAhead ? unapplied.removeLast() : unapplied.removeFirst()
                if dropped == entry { return false }
            }
            unappliedSteps = unapplied
            return true
        }

        private mutating func keepUnapplied(where isKept: (Step) -> Bool) {
            let kept = (unappliedSteps ?? []).filter(isKept)
            unappliedSteps = kept.isEmpty ? nil : kept
        }

        /// Moves the oldest step from `steps` to `earlierRuns`: into the
        /// last run when it belongs there, otherwise into a new one. The
        /// last step never moves, because another state can still replace
        /// it at its epoch. A step also starts a new run when an unapplied
        /// state lies between it and the last run, so that this state
        /// keeps its place between two runs. An unapplied state of the
        /// step's own epoch, or of the epoch of the last run's last step,
        /// does the same: the step it belongs to is then a run of its own,
        /// and the state is read with that step. When `earlierRuns` is
        /// full, its oldest run goes and `incompleteBelowEpoch` notes up
        /// to where.
        private mutating func moveToEarlierRuns(_ step: Step) {
            var runs = earlierRuns ?? []
            let signers = Run.Signers(of: step)
            let lastFoldedEpoch = runs.last?.signers.last?.lastEpoch ?? 0
            let unappliedBetween = (unappliedSteps ?? []).contains { $0.epoch >= lastFoldedEpoch && $0.epoch <= step.epoch }
            if let last = runs.indices.last, !unappliedBetween, runs[last].continues(with: step) {
                // An earlier step of the run adds nothing when this one counts
                // whenever that one does: everyone who signed this one signed
                // that one too, and can have made it.
                runs[last].signers.removeAll { earlier in
                    earlier.all.isEmpty == signers.all.isEmpty && signers.all.allSatisfy {
                        earlier.all.contains($0) && isAdmin($0, before: earlier.lastEpoch)
                    }
                }
                runs[last].signers.append(signers)
                runs[last].admins = step.admins
            } else {
                runs.append(Run(signers: [signers], admins: step.admins, firstEpoch: step.epoch))
            }
            func size(of run: Run) -> Int {
                run.signers.reduce(run.admins.count) { $0 + max($1.all.count, 1) }
            }
            while runs.reduce(0, { $0 + size(of: $1) }) > Self.maxEarlierAdmins {
                if let lastSigner = runs.removeFirst().signers.last {
                    incompleteBelowEpoch = lastSigner.lastEpoch
                }
            }
            earlierRuns = runs.isEmpty ? nil : runs
            if let incomplete = incompleteBelowEpoch {
                keepUnapplied { $0.epoch > incomplete }
            }
        }

        /// Whether the stored state stands once the creator has signed a state
        /// at `epoch` that names `admins`. It stands when its signer holds the
        /// role by the creator's word: as one of `admins`, or because a state
        /// above `epoch` names it whose own signer held the role by then. Every
        /// such state counts alike, whether this device applied it or not, and
        /// it gives the role to the admins it names for the states of later
        /// epochs. It takes the role from no one. Which states this device
        /// applied depends on the order in which they arrived, and the answer
        /// must not. An admin that another one demoted is stopped earlier: a
        /// device takes no state from an admin that its stored state does not
        /// name.
        ///
        /// A state whose signer has no such role gives no one the role, and it
        /// does not count against a later one either. A state is a full copy
        /// of the group and does not say which state it replaced, so the
        /// stored one stands on its own signer. A state at `epoch` itself was
        /// made without the creator's state, so it gives no one the role. As
        /// the stored state it stands only when the creator's state names its
        /// signer, and the key order then decides. An earlier run counts when
        /// one of its steps above `epoch` does, which is the answer that its
        /// steps give.
        ///
        /// Where several admins signed one state, this asks for the role of
        /// each that can have made it, see `possibleAuthors`: one of them may
        /// be an admin that the creator removed, and the others may only have
        /// sent its state on. The creator's state wins where that stays open.
        /// `admins` and `localSigner`, this device, are values as `adminID`
        /// gives them.
        func stands(
            againstCreatorStateAt epoch: UInt32,
            naming admins: [String],
            localSigner: String
        ) -> Bool {
            guard epoch > floorEpoch, epoch <= currentEpoch else { return true }
            /// Whether `holders` has everyone who can have made the state of
            /// `stateEpoch` that `signers` signed.
            func isMade(by signers: [String], atEpoch stateEpoch: UInt32, among holders: Set<String>) -> Bool {
                possibleAuthors(among: signers, atEpoch: stateEpoch).contains { group in
                    group.isEmpty ? holders.contains(localSigner) : group.allSatisfy(holders.contains)
                }
            }
            func isMade(_ step: Step, among holders: Set<String>) -> Bool {
                isMade(by: step.signers, atEpoch: step.epoch, among: holders)
            }
            // Everyone who holds the role by the creator's word.
            var authorized = Set(admins)
            if epoch == currentEpoch, let stored = steps.last {
                return isMade(stored, among: authorized)
            }
            if let incomplete = incompleteBelowEpoch, epoch < incomplete {
                return false
            }
            var unapplied = (unappliedSteps ?? []).filter { $0.epoch > epoch }[...]
            // Reads the unapplied states of `stateEpoch`. `holders` held
            // the role before that epoch.
            func readUnapplied(atEpoch stateEpoch: UInt32, heldBy holders: Set<String>) {
                while let state = unapplied.first, state.epoch == stateEpoch {
                    unapplied.removeFirst()
                    if isMade(state, among: holders) {
                        authorized.formUnion(state.admins)
                    }
                }
            }
            func readUnapplied(below limit: UInt32) {
                while let first = unapplied.first, first.epoch < limit {
                    readUnapplied(atEpoch: first.epoch, heldBy: authorized)
                }
            }
            for run in earlierRuns ?? [] {
                // No unapplied state lies between the steps of a run.
                readUnapplied(below: run.firstEpoch ?? 0)
                let holders = authorized
                let counts = run.signers.contains {
                    $0.lastEpoch > epoch && isMade(by: $0.all, atEpoch: $0.lastEpoch, among: holders)
                }
                if counts {
                    authorized.formUnion(run.admins)
                }
                // A run of one step can have unapplied states of its epoch.
                if let firstEpoch = run.firstEpoch, run.signers.last?.lastEpoch == firstEpoch {
                    readUnapplied(atEpoch: firstEpoch, heldBy: holders)
                }
            }
            var storedSignerHoldsRole = false
            for step in steps where step.epoch > epoch {
                readUnapplied(below: step.epoch)
                let holders = authorized
                storedSignerHoldsRole = isMade(step, among: holders)
                if storedSignerHoldsRole {
                    authorized.formUnion(step.admins)
                }
                readUnapplied(atEpoch: step.epoch, heldBy: holders)
            }
            return storedSignerHoldsRole
        }
    }

    struct VerifiedMemberNostrBinding: Codable, Equatable, Sendable {
        let signingKey: Data
        let nostrPubkeyHex: String
    }

    struct PendingKeyDelivery: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Equatable, Sendable {
            case invite
            case keyUpdate
        }

        let kind: Kind
        let epoch: UInt32
    }

    /// An epoch floor without a group key, roster, or conversation history.
    private struct RemovedMembership: Codable, Sendable {
        let groupID: Data
        let epoch: UInt32
        /// The admins named by the group state that removed this device, or
        /// nil when the user left the group or an earlier version stored
        /// the removal.
        let admins: [String]?
    }

    private struct PersistedEnvelope: Codable, Sendable {
        static let currentVersion = 1

        let version: Int
        let removedMemberships: [RemovedMembership]
        let groups: [BitchatGroup]
        let verifiedMemberBindingsByGroupHex: [String: [String: VerifiedMemberNostrBinding]]
        let stateLineagesByGroupHex: [String: StateLineage]
        let locallyParticipatedGroupHexes: [String]
        let pendingKeyDeliveriesByGroupHex: [String: [String: PendingKeyDelivery]]
        let inviterFingerprintsByGroupHex: [String: String]

        private enum CodingKeys: String, CodingKey {
            case version
            case removedMemberships
            case groups
            case verifiedMemberBindingsByGroupHex
            case stateLineagesByGroupHex
            case locallyParticipatedGroupHexes
            case pendingKeyDeliveriesByGroupHex
            case inviterFingerprintsByGroupHex
        }

        init(
            version: Int,
            removedMemberships: [RemovedMembership] = [],
            groups: [BitchatGroup],
            verifiedMemberBindingsByGroupHex: [String: [String: VerifiedMemberNostrBinding]],
            stateLineagesByGroupHex: [String: StateLineage] = [:],
            locallyParticipatedGroupHexes: [String],
            pendingKeyDeliveriesByGroupHex: [String: [String: PendingKeyDelivery]] = [:],
            inviterFingerprintsByGroupHex: [String: String] = [:]
        ) {
            self.version = version
            self.removedMemberships = removedMemberships
            self.groups = groups
            self.verifiedMemberBindingsByGroupHex = verifiedMemberBindingsByGroupHex
            self.stateLineagesByGroupHex = stateLineagesByGroupHex
            self.locallyParticipatedGroupHexes = locallyParticipatedGroupHexes
            self.pendingKeyDeliveriesByGroupHex = pendingKeyDeliveriesByGroupHex
            self.inviterFingerprintsByGroupHex = inviterFingerprintsByGroupHex
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.removedMemberships = try container.decodeIfPresent([RemovedMembership].self, forKey: .removedMemberships) ?? []
            self.version = try container.decode(Int.self, forKey: .version)
            self.groups = try container.decode([BitchatGroup].self, forKey: .groups)
            self.verifiedMemberBindingsByGroupHex = try container.decodeIfPresent(
                [String: [String: VerifiedMemberNostrBinding]].self,
                forKey: .verifiedMemberBindingsByGroupHex
            ) ?? [:]
            self.stateLineagesByGroupHex = try container.decodeIfPresent(
                [String: StateLineage].self,
                forKey: .stateLineagesByGroupHex
            ) ?? [:]
            self.locallyParticipatedGroupHexes = try container.decodeIfPresent(
                [String].self,
                forKey: .locallyParticipatedGroupHexes
            ) ?? []
            self.pendingKeyDeliveriesByGroupHex = try container.decodeIfPresent(
                [String: [String: PendingKeyDelivery]].self,
                forKey: .pendingKeyDeliveriesByGroupHex
            ) ?? [:]
            self.inviterFingerprintsByGroupHex = try container.decodeIfPresent(
                [String: String].self,
                forKey: .inviterFingerprintsByGroupHex
            ) ?? [:]
        }
    }

    private nonisolated static let sealedMagic = Data("BCGS1\0".utf8)
    private nonisolated static let encryptionKeychainKey = "groupStoreEncryptionKey"
    /// Start of every per-group key name; see `keychainKey(for:)`.
    private nonisolated static let groupKeyPrefix = "groupKey-"

    nonisolated static var keyScrubRecoveryNotifications: [Notification.Name] {
        var names: [Notification.Name] = [EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification]
        #if os(iOS)
        names.append(UIApplication.willEnterForegroundNotification)
        names.append(UIApplication.didBecomeActiveNotification)
        #elseif os(macOS)
        names.append(NSApplication.didBecomeActiveNotification)
        #endif
        return names
    }

    /// All groups this device is a member of, in creation/join order.
    private(set) var groups: [BitchatGroup] = [] {
        didSet { verifiedMemberIndexDirty = true }
    }

    @ObservationIgnored private let keychain: KeychainManagerProtocol
    @ObservationIgnored private let fileStore: AppSupportFileStore
    @ObservationIgnored private let sealedStore: SealedFileStore
    typealias RosterReadCompletion = @Sendable (Result<Data?, Error>) -> Void
    @ObservationIgnored private let readRosterAsync: (@escaping RosterReadCompletion) -> Void
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private nonisolated(unsafe) var privacyModeObserver: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) var keyScrubRecoveryObservers: [NSObjectProtocol] = []
    /// True when a key scrub (RAM-only switch or `wipe()`) failed because the
    /// keychain was locked or blocked. See `retryKeyScrubIfPending()`.
    @ObservationIgnored private var keyScrubPending = false
    @ObservationIgnored private var lastPersistenceEnabled: Bool
    @ObservationIgnored private var cachedEncryptionKey: SymmetricKey?
    @ObservationIgnored private var keyCache: [Data: Data] = [:]
    private(set) var verifiedMemberBindingsByGroupID: [Data: [String: VerifiedMemberNostrBinding]] = [:] {
        didSet { verifiedMemberIndexDirty = true }
    }
    /// Reverse index (`lowercasedNostrPubkeyHex -> [(group, member)]`) rebuilt
    /// lazily on read whenever `groups` or `verifiedMemberBindingsByGroupID` mutates.
    @ObservationIgnored private var verifiedMemberIndexDirty = true
    @ObservationIgnored private var verifiedMembersByNostrPubkey: [String: [(group: BitchatGroup, member: GroupMember)]] = [:]
    @ObservationIgnored private var stateLineagesByGroupID: [Data: StateLineage] = [:]
    /// Latest-wins write coalescing gate so bursty group mutations skip stale
    /// queued JSON + ChaChaPoly off-main writes without stalling callers.
    @ObservationIgnored private let writeGate = GenerationFence()
    private(set) var locallyParticipatedGroupIDs: Set<Data> = []
    /// The authenticated sender of each unsolicited invite. The invite quota
    /// counts by this, because a new group's creator is only a claim: a
    /// co-admin signs its own invite and can name anyone as the creator.
    @ObservationIgnored private var inviterFingerprintsByGroupID: [Data: String] = [:]
    @ObservationIgnored private var pendingKeyDeliveriesByGroupID: [Data: [String: PendingKeyDelivery]] = [:]
    @ObservationIgnored private var removedMemberships: [RemovedMembership] = []
    @ObservationIgnored private var lifecycleGeneration: UInt64 = 0
    /// True when initial disk or keychain load failed with a transient error
    /// (such as locked background boot). Prevents `persist()` from overwriting
    /// durable group metadata on disk with a truncated in-memory roster.
    private var loadUnavailable = false
    private var isInitialLoadPending = false
    @ObservationIgnored private nonisolated(unsafe) var rosterWaiters: [CheckedContinuation<Bool, Never>] = []
    @ObservationIgnored private var needsPersistAfterLoad = false
    /// Group IDs explicitly removed while `loadUnavailable` or initial async
    /// load was pending so a subsequent load completion does not resurrect them.
    @ObservationIgnored private var removedGroupIDsWhileUnavailable: Set<Data> = []

    /// True once initial disk/keychain load has settled with a complete roster.
    /// Callers must not prune cross-store state (such as `GroupOutboxStore`)
    /// against `groups` while this is false.
    var hasCompleteRosterState: Bool {
        let pending = isInitialLoadPending
        let unavailable = loadUnavailable
        return !pending && !unavailable
    }

    /// True once the initial asynchronous load has finished, even if
    /// transient disk or keychain unavailability left `loadUnavailable` set.
    var isInitialLoadSettled: Bool {
        !isInitialLoadPending
    }

    private var shouldPersistToDisk: Bool {
        fileStore.fileURL != nil && PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
    }

    /// - Parameters:
    ///   - fileURL: Overrides the on-disk location (tests). Ignored when `persistsToDisk` is false.
    ///   - defaults: `UserDefaults` read for Stealth / RAM-only persistence policy.
    ///   - loadSynchronously: Pass `false` on production cold launch to avoid main-thread disk reads.
    init(
        keychain: KeychainManagerProtocol,
        persistsToDisk: Bool = true,
        fileURL: URL? = nil,
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default,
        loadSynchronously: Bool = true,
        readRosterAsync: ((@escaping RosterReadCompletion) -> Void)? = nil
    ) {
        self.keychain = keychain
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        self.lastPersistenceEnabled = PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
        let fileStore = AppSupportFileStore(
            persistsToDisk: persistsToDisk,
            fileURL: fileURL,
            subdirectory: "groups",
            fileName: "groups.json",
            protection: .untilFirstUserAuthentication
        )
        self.fileStore = fileStore
        self.sealedStore = SealedFileStore(
            fileStore: fileStore,
            keychainKey: Self.encryptionKeychainKey,
            magic: Self.sealedMagic,
            aad: Self.sealedMagic
        )
        self.readRosterAsync = readRosterAsync ?? fileStore.readRawAsync
        if persistsToDisk {
            privacyModeObserver = notificationCenter.addObserver(
                forName: PrivacyModeSettings.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handlePrivacyModeChanged()
                }
            }
            keyScrubRecoveryObservers = Self.keyScrubRecoveryNotifications.map { name in
                notificationCenter.addObserver(
                    forName: name,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        if name == EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification {
                            self?.handleProtectedDataAvailable()
                        } else {
                            self?.retryKeyScrubIfPending()
                        }
                    }
                }
            }
        }
        if !PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            // Stealth / RAM-only mode: never restore durable disk history and
            // securely scrub any leftover on-disk group metadata.
            if let diskURL = self.fileStore.fileURL {
                AppSupportFileStore.performOffMain {
                    SealedFileStore.secureDeleteFile(at: diskURL)
                }
            }
            scrubDurableKeys()
        } else if loadSynchronously {
            loadFromDisk()
        } else {
            loadFromDiskAsync()
        }
    }

    deinit {
        for waiter in rosterWaiters {
            waiter.resume(returning: false)
        }
        if let privacyModeObserver {
            notificationCenter.removeObserver(privacyModeObserver)
        }
        for observer in keyScrubRecoveryObservers {
            notificationCenter.removeObserver(observer)
        }
    }

    // MARK: - Reads

    /// Share the background roster read across simultaneous group arrivals.
    /// A locked keychain leaves relay events eligible for the next delivery.
    func waitForInboundState() async -> Bool {
        if hasCompleteRosterState { return true }
        if !isInitialLoadPending { loadFromDiskAsync() }
        guard isInitialLoadPending else { return hasCompleteRosterState }
        return await withCheckedContinuation { rosterWaiters.append($0) }
    }

    private func finishRosterWaiters(ready: Bool) {
        let waiters = rosterWaiters
        rosterWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: ready) }
    }

    func isRemoved(groupID: Data, throughEpoch epoch: UInt32) -> Bool {
        removedMemberships.contains { $0.groupID == groupID && epoch <= $0.epoch }
    }

    /// The admins named by the group state that removed this device from a
    /// group. Only they bring the group back, as only they could change it
    /// while it was stored. Nil when no such state is on record.
    func adminsNamedAtRemoval(fromGroupID groupID: Data) -> [String]? {
        removedMemberships.first { $0.groupID == groupID }?.admins
    }

    func group(withID groupID: Data) -> BitchatGroup? {
        groups.first { $0.groupID == groupID }
    }

    func group(for peerID: PeerID) -> BitchatGroup? {
        guard let groupID = peerID.groupIDData else { return nil }
        return group(withID: groupID)
    }

    /// Current-epoch symmetric key for the group, cached in memory after first keychain read.
    func key(forGroupID groupID: Data) -> Data? {
        if let cached = keyCache[groupID] {
            return cached
        }
        guard PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults),
              let fetched = keychain.getIdentityKey(forKey: Self.keychainKey(for: groupID)) else {
            return nil
        }
        keyCache[groupID] = fetched
        return fetched
    }

    /// Who signed the stored state of a group. A group whose state was stored
    /// without this record starts at its stored epoch, so no earlier state
    /// from the creator can replace it.
    func stateLineage(forGroupID groupID: Data) -> StateLineage? {
        group(withID: groupID).map(lineage(of:))
    }

    private func lineage(of group: BitchatGroup) -> StateLineage {
        if let stored = stateLineagesByGroupID[group.groupID], stored.currentEpoch == group.epoch {
            return stored
        }
        return StateLineage(floorEpoch: group.epoch, naming: StateLineage.adminIDs(namedBy: group))
    }

    /// Records who signed the state just stored for `group` with `key`: an
    /// admin's fingerprint, or nil when this device made the change. The record
    /// keeps the signer and the admins that `group` names under the signing
    /// keys that `group` gives for them, see `StateLineage.adminID`.
    /// `previous` is the state it replaced, or nil for a new group.
    func noteAppliedState(
        of group: BitchatGroup,
        key: Data,
        signedBy signer: String?,
        replacing previous: BitchatGroup?
    ) {
        guard groups.contains(where: { $0.groupID == group.groupID }) else { return }
        var updated = lineage(of: previous ?? group)
        if signer == group.creatorFingerprint {
            updated.startAgain(atEpoch: group.epoch, naming: StateLineage.adminIDs(namedBy: group))
        } else {
            updated.record(StateLineage.Step(
                epoch: group.epoch,
                signer: signer.map { StateLineage.adminID(of: $0, in: group) },
                admins: StateLineage.adminIDs(namedBy: group),
                keyTag: StateLineage.keyTag(key)
            ))
        }
        guard stateLineagesByGroupID[group.groupID] != updated else { return }
        stateLineagesByGroupID[group.groupID] = updated
        persist()
    }

    /// Records what `state`, a state from an admin with the group key `key`,
    /// shows that passed every check and changed nothing, because the stored
    /// state is newer, stands against it at its epoch, or is the same one:
    /// the admin with the fingerprint `signer` named its admins at its epoch,
    /// each under the signing key that `state` gives for it.
    func noteUnappliedState(_ state: BitchatGroup, key: Data, signedBy signer: String) {
        guard let current = stateLineage(forGroupID: state.groupID) else { return }
        var updated = current
        updated.recordUnapplied(StateLineage.Step(
            epoch: state.epoch,
            signer: StateLineage.adminID(of: signer, in: state),
            admins: StateLineage.adminIDs(namedBy: state),
            keyTag: StateLineage.keyTag(key)
        ))
        guard updated != current else { return }
        stateLineagesByGroupID[state.groupID] = updated
        persist()
    }

    /// Records that the stored state of a group stands against `state`, which
    /// the creator signed.
    func noteCreatorState(_ state: BitchatGroup) {
        guard let current = stateLineage(forGroupID: state.groupID) else { return }
        var updated = current
        updated.raiseFloor(below: state.epoch, naming: StateLineage.adminIDs(namedBy: state))
        guard updated != current else { return }
        stateLineagesByGroupID[state.groupID] = updated
        persist()
    }

    /// Returns a member's x-only Nostr pubkey (64-hex) ONLY when that exact member
    /// (`member.fingerprint` + `member.signingKey`) cryptographically proved ownership
    /// via a bidirectional Ed25519 + BIP-340 Schnorr `SignedNostrBinding`.
    /// Unverified third-party `GroupStatePayload.memberRouting` assertions return `nil`.
    func verifiedMemberNostrPubkeyHex(inGroup groupID: Data, member: GroupMember) -> String? {
        guard let binding = verifiedMemberBindingsByGroupID[groupID]?[member.fingerprint],
              binding.signingKey == member.signingKey else {
            return nil
        }
        return binding.nostrPubkeyHex
    }

    /// O(1) reverse lookup of every `(group, member)` whose verified Nostr binding
    /// matches `normalizedHex` (64-hex lowercased). Callers still apply live trust
    /// and block checks on the matched candidates.
    func verifiedMembers(forNostrPubkeyHex normalizedHex: String) -> [(group: BitchatGroup, member: GroupMember)] {
        if verifiedMemberIndexDirty {
            rebuildVerifiedMemberNostrIndex()
        }
        return verifiedMembersByNostrPubkey[normalizedHex] ?? []
    }

    private func rebuildVerifiedMemberNostrIndex() {
        verifiedMemberIndexDirty = false
        verifiedMembersByNostrPubkey.removeAll(keepingCapacity: true)
        guard !verifiedMemberBindingsByGroupID.isEmpty, !groups.isEmpty else { return }
        for group in groups {
            guard let bindings = verifiedMemberBindingsByGroupID[group.groupID], !bindings.isEmpty else {
                continue
            }
            for member in group.members {
                if let binding = bindings[member.fingerprint],
                   binding.signingKey == member.signingKey {
                    verifiedMembersByNostrPubkey[binding.nostrPubkeyHex, default: []].append((group, member))
                }
            }
        }
    }

    /// True when the local user created, managed, or sent messages in `groupID`.
    /// Unsolicited zero-click BLE `groupInvite`s from strangers remain `false`
    /// until local participation so they cannot force internet/Nostr activation.
    func isLocallyParticipated(groupID: Data) -> Bool {
        locallyParticipatedGroupIDs.contains(groupID)
    }

    /// The authenticated sender recorded for an unsolicited invite, if any.
    func inviterFingerprint(forGroupID groupID: Data) -> String? {
        inviterFingerprintsByGroupID[groupID]
    }

    /// True when this user agreed to the group: they created or used it, or
    /// `isTrustedInviter` accepts the person who sent the invite.
    /// `creatorFingerprint` gives no trust here, because the sender of a new
    /// invite chooses it. A group without a recorded sender needs local use.
    func hasLocalConsent(groupID: Data, isTrustedInviter: (String) -> Bool) -> Bool {
        if isLocallyParticipated(groupID: groupID) { return true }
        guard let inviter = inviterFingerprint(forGroupID: groupID) else { return false }
        return isTrustedInviter(inviter)
    }

    func markLocallyParticipated(groupID: Data) {
        guard groups.contains(where: { $0.groupID == groupID }) else { return }
        guard locallyParticipatedGroupIDs.insert(groupID).inserted else { return }
        persist()
    }

    // MARK: - Durable Pending Key Deliveries

    func pendingKeyDeliveries(forGroupID groupID: Data) -> [String: PendingKeyDelivery] {
        pendingKeyDeliveriesByGroupID[groupID] ?? [:]
    }

    func pendingKeyDelivery(groupID: Data, memberFingerprint: String) -> PendingKeyDelivery? {
        pendingKeyDeliveriesByGroupID[groupID]?[memberFingerprint]
    }

    func pendingKeyDeliveries(forMemberFingerprint fingerprint: String) -> [(groupID: Data, delivery: PendingKeyDelivery)] {
        guard !fingerprint.isEmpty else { return [] }
        var matches: [(groupID: Data, delivery: PendingKeyDelivery)] = []
        for group in groups {
            if let delivery = pendingKeyDeliveriesByGroupID[group.groupID]?[fingerprint] {
                matches.append((group.groupID, delivery))
            }
        }
        return matches
    }

    func hasPendingKeyDeliveries(forMemberFingerprint fingerprint: String) -> Bool {
        guard !fingerprint.isEmpty else { return false }
        return pendingKeyDeliveriesByGroupID.values.contains { $0[fingerprint] != nil }
    }

    /// Returns any member fingerprints with pending key deliveries whose 16-hex
    /// BLE short peer ID matches `peerID`. Used on BLE connect before lazy Noise
    /// authentication completes so the sender can trigger a handshake immediately.
    func pendingKeyDeliveryFingerprints(matchingShortPeerID peerID: PeerID) -> [String] {
        let prefix = peerID.bare.lowercased()
        guard prefix.count == 16 else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for map in pendingKeyDeliveriesByGroupID.values {
            for fp in map.keys where fp.lowercased().hasPrefix(prefix) && seen.insert(fp).inserted {
                result.append(fp)
            }
        }
        return result
    }

    func recordPendingKeyDelivery(
        groupID: Data,
        memberFingerprint: String,
        kind: PendingKeyDelivery.Kind,
        epoch: UInt32
    ) {
        recordPendingKeyDeliveries(
            groupID: groupID,
            entries: [(memberFingerprint: memberFingerprint, kind: kind, epoch: epoch)]
        )
    }

    func recordPendingKeyDeliveries(
        groupID: Data,
        entries: [(memberFingerprint: String, kind: PendingKeyDelivery.Kind, epoch: UInt32)]
    ) {
        guard !entries.isEmpty, let group = group(withID: groupID) else { return }
        var changed = false
        for item in entries {
            guard group.isMember(fingerprint: item.memberFingerprint) else { continue }
            let existing = pendingKeyDeliveriesByGroupID[groupID]?[item.memberFingerprint]
            // Keep `.invite` sticky if the member never received their initial invite
            // before a subsequent rotation bumped the epoch.
            let effectiveKind: PendingKeyDelivery.Kind = (existing?.kind == .invite) ? .invite : item.kind
            let effectiveEpoch = max(existing?.epoch ?? 0, item.epoch)
            let next = PendingKeyDelivery(kind: effectiveKind, epoch: effectiveEpoch)
            guard existing != next else { continue }
            pendingKeyDeliveriesByGroupID[groupID, default: [:]][item.memberFingerprint] = next
            changed = true
        }
        if changed {
            persist()
        }
    }

    func clearPendingKeyDelivery(groupID: Data, memberFingerprint: String) {
        clearPendingKeyDeliveries(groupID: groupID, memberFingerprints: [memberFingerprint])
    }

    func clearPendingKeyDeliveries(groupID: Data, memberFingerprints: [String]) {
        guard !memberFingerprints.isEmpty,
              var groupPending = pendingKeyDeliveriesByGroupID[groupID] else {
            return
        }
        var changed = false
        for fp in memberFingerprints {
            if groupPending.removeValue(forKey: fp) != nil {
                changed = true
            }
        }
        guard changed else { return }
        if groupPending.isEmpty {
            pendingKeyDeliveriesByGroupID.removeValue(forKey: groupID)
        } else {
            pendingKeyDeliveriesByGroupID[groupID] = groupPending
        }
        persist()
    }

    func clearAllPendingKeyDeliveries(forGroupID groupID: Data) {
        guard pendingKeyDeliveriesByGroupID.removeValue(forKey: groupID) != nil else { return }
        persist()
    }

    // MARK: - Mutations

    /// Creates a new group with a random 16-byte ID and 32-byte key at
    /// epoch 1, with the creator as sole member. Returns nil when key
    /// generation or persistence fails.
    func createGroup(named name: String, creator: GroupMember) -> BitchatGroup? {
        guard let groupID = Self.randomBytes(BitchatGroup.groupIDLength),
              let key = Self.randomBytes(BitchatGroup.keyLength) else { return nil }
        let group = BitchatGroup(
            groupID: groupID,
            name: name,
            epoch: 1,
            members: [creator],
            creatorFingerprint: creator.fingerprint
        )
        locallyParticipatedGroupIDs.insert(groupID)
        guard upsert(group, key: key) else {
            locallyParticipatedGroupIDs.remove(groupID)
            return nil
        }
        return group
    }

    /// Batch-restores groups from an identity recovery backup, persisting the
    /// sealed group envelope once instead of once per group. A group in
    /// `participatedGroupIDs` keeps its local participation, so it does not
    /// count as an unsolicited invite after the restore. A group in
    /// `inviterFingerprintsByGroupID` keeps its invite sender, so the quota
    /// still counts it for that sender and not for the creator it names.
    func restoreFromBackupBatch(
        _ items: [(group: BitchatGroup, key: Data)],
        participatedGroupIDs: Set<Data> = [],
        inviterFingerprintsByGroupID restoredInviters: [Data: String] = [:]
    ) {
        guard !items.isEmpty else { return }
        if (isInitialLoadPending || loadUnavailable) && PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            loadFromDisk()
        }
        var restoredAny = false
        for item in items {
            if let current = self.group(withID: item.group.groupID), current.epoch > item.group.epoch {
                continue
            }
            let newlyParticipated = participatedGroupIDs.contains(item.group.groupID)
                && locallyParticipatedGroupIDs.insert(item.group.groupID).inserted
            if upsert(item.group, key: item.key, shouldPersist: false) {
                restoredAny = true
                // A sender this device recorded itself wins over the backup's.
                if inviterFingerprintsByGroupID[item.group.groupID] == nil,
                   let inviter = restoredInviters[item.group.groupID] {
                    inviterFingerprintsByGroupID[item.group.groupID] = inviter
                }
            } else if newlyParticipated {
                locallyParticipatedGroupIDs.remove(item.group.groupID)
            }
        }
        if restoredAny {
            persist()
        }
    }

    /// Inserts or replaces a group and its current key. Rejects rosters over
    /// the hard cap, groups whose creator is missing from the roster, new
    /// groups beyond the store cap, and any change to the creator (fingerprint
    /// or signing key) of a group already held, so no caller can hand a known
    /// groupID to a different creator.
    @discardableResult
    func upsert(
        _ group: BitchatGroup,
        key: Data,
        signedByCreator: Bool = false,
        isUnsolicitedInvite: Bool = false,
        inviterFingerprint: String? = nil
    ) -> Bool {
        upsert(
            group,
            key: key,
            signedByCreator: signedByCreator,
            isUnsolicitedInvite: isUnsolicitedInvite,
            inviterFingerprint: inviterFingerprint,
            shouldPersist: true
        )
    }

    @discardableResult
    private func upsert(
        _ group: BitchatGroup,
        key: Data,
        signedByCreator: Bool = false,
        isUnsolicitedInvite: Bool = false,
        inviterFingerprint: String? = nil,
        shouldPersist: Bool
    ) -> Bool {
        guard key.count == BitchatGroup.keyLength,
              key != GroupStatePayload.removalNoticeKey,
              Self.isWellFormed(group) else { return false }
        if loadUnavailable && PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            removedGroupIDsWhileUnavailable.remove(group.groupID)
            loadFromDisk()
        }
        if isRemoved(groupID: group.groupID, throughEpoch: group.epoch) { return false }
        let existingIndex = groups.firstIndex(where: { $0.groupID == group.groupID })
        if let existingIndex {
            let existing = groups[existingIndex]
            if !existing.hasSameCreator(as: group) {
                SecureLogger.warning(
                    "Refusing group state: creator \(group.creatorFingerprint.prefix(8))… does not match stored creator \(existing.creatorFingerprint.prefix(8))…",
                    category: .security
                )
                return false
            }
            if !signedByCreator, !existing.preservesExistingMemberSigningKeys(in: group) {
                SecureLogger.warning(
                    "Refusing group state for \(group.groupID.hexEncodedString().prefix(8))…: existing member signing key changed",
                    category: .security
                )
                return false
            }
        } else {
            if isUnsolicitedInvite {
                let unsolicitedGroups = groups.filter { !locallyParticipatedGroupIDs.contains($0.groupID) }
                // Count by who sent the invite. A group stored without a
                // sender counts for the creator it names, as before.
                let inviter = inviterFingerprint ?? group.creatorFingerprint
                let fromInviterCount = unsolicitedGroups.filter {
                    (inviterFingerprintsByGroupID[$0.groupID] ?? $0.creatorFingerprint) == inviter
                }.count
                if fromInviterCount >= BitchatGroup.maxUnsolicitedGroupsPerCreator {
                    SecureLogger.warning(
                        "Refusing unsolicited group invite from \(inviter.prefix(8))…: per-sender quota (\(BitchatGroup.maxUnsolicitedGroupsPerCreator)) reached",
                        category: .security
                    )
                    return false
                }
                if unsolicitedGroups.count >= BitchatGroup.maxTotalUnsolicitedGroups {
                    SecureLogger.warning(
                        "Refusing unsolicited group invite \(group.groupID.hexEncodedString().prefix(8))…: unsolicited group quota (\(BitchatGroup.maxTotalUnsolicitedGroups)) reached",
                        category: .security
                    )
                    return false
                }
            }
            if groups.count >= BitchatGroup.maxGroups {
                SecureLogger.warning(
                    "Refusing new group \(group.groupID.hexEncodedString().prefix(8))…: group store at cap (\(BitchatGroup.maxGroups))",
                    category: .security
                )
                return false
            }
        }
        if PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            retryKeyScrubIfPending(repersistEverydayState: false)
            // While the scrub is pending, keep the key in RAM only. The retry
            // saves it after the stale keys are deleted.
            if !keyScrubPending,
               !keychain.saveIdentityKey(key, forKey: Self.keychainKey(for: group.groupID)) {
                SecureLogger.error("Failed to store group key in keychain", category: .security)
                return false
            }
        }
        removedMemberships.removeAll { $0.groupID == group.groupID }
        keyCache[group.groupID] = key
        var sanitized = group
        reconcileVerifiedBindings(for: &sanitized)
        reconcilePendingKeyDeliveries(for: sanitized)
        if let existingIndex {
            groups[existingIndex] = sanitized
        } else {
            if isUnsolicitedInvite, let inviterFingerprint {
                inviterFingerprintsByGroupID[group.groupID] = inviterFingerprint
            }
            groups.append(sanitized)
        }
        if shouldPersist {
            persist()
        }
        return true
    }

    /// Updates the roster of an existing group without changing key or epoch
    /// (creator-side invite). Enforces the member cap and keeps the creator's
    /// roster entry (fingerprint and signing key) pinned.
    @discardableResult
    func updateRoster(groupID: Data, members: [GroupMember]) -> BitchatGroup? {
        guard let index = groups.firstIndex(where: { $0.groupID == groupID }) else { return nil }
        var updated = groups[index]
        updated.members = members
        guard Self.isWellFormed(updated), groups[index].hasSameCreator(as: updated) else { return nil }
        reconcileVerifiedBindings(for: &updated)
        reconcilePendingKeyDeliveries(for: updated)
        groups[index] = updated
        persist()
        return updated
    }

    /// Records a member's cryptographically proven x-only Nostr public key (verified
    /// via `GroupCrypto.SignedNostrBinding` against `signingKey`), superseding any
    /// unverified third-party `memberRouting` assertion for that member or conflicting
    /// unverified claim on another roster slot.
    @discardableResult
    func recordVerifiedMemberNostrPubkey(
        groupID: Data,
        memberFingerprint: String,
        signingKey: Data,
        nostrPubkeyHex: String
    ) -> Bool {
        guard signingKey.count == 32,
              let normalized = Self.validatedNostrPubkeyHex(nostrPubkeyHex),
              let index = groups.firstIndex(where: { $0.groupID == groupID }) else {
            return false
        }
        var updated = groups[index]
        guard let memberIndex = updated.members.firstIndex(where: {
            $0.fingerprint == memberFingerprint && $0.signingKey == signingKey
        }) else {
            return false
        }
        // Reject only if another member in this group already proved ownership of the same Nostr key.
        if let existingVerified = verifiedMemberBindingsByGroupID[groupID],
           existingVerified.contains(where: { $0.key != memberFingerprint && $0.value.nostrPubkeyHex == normalized }) {
            return false
        }
        var changed = false
        // Scrub any unverified `TLV 0x08` assertion on another member claiming this proven Nostr key.
        for idx in updated.members.indices where idx != memberIndex {
            if FavoritesPersistenceService.nostrPubkeyHex(from: updated.members[idx].nostrPubkeyHex) == normalized,
               verifiedMemberBindingsByGroupID[groupID]?[updated.members[idx].fingerprint]?.nostrPubkeyHex != normalized {
                updated.members[idx].nostrPubkeyHex = nil
                changed = true
            }
        }
        let nextBinding = VerifiedMemberNostrBinding(signingKey: signingKey, nostrPubkeyHex: normalized)
        if verifiedMemberBindingsByGroupID[groupID]?[memberFingerprint] != nextBinding {
            verifiedMemberBindingsByGroupID[groupID, default: [:]][memberFingerprint] = nextBinding
            changed = true
        }
        if updated.members[memberIndex].nostrPubkeyHex != normalized {
            updated.members[memberIndex].nostrPubkeyHex = normalized
            changed = true
        }
        guard changed else { return false }
        groups[index] = updated
        persist()
        return true
    }

    /// Records learned Nostr x-only public keys (64-hex) for roster members
    /// without rotating the epoch. Existing keys are preserved unless
    /// `overwriteExisting` is true (used when authoritative favorite records
    /// supply a newer key). Returns true if any member changed.
    @discardableResult
    func updateMemberNostrPubkeys(
        groupID: Data,
        updates: [String: String],
        overwriteExisting: Bool = false
    ) -> Bool {
        guard !updates.isEmpty,
              let index = groups.firstIndex(where: { $0.groupID == groupID }) else { return false }
        var updated = groups[index]
        var changed = false
        for memberIndex in updated.members.indices {
            let fp = updated.members[memberIndex].fingerprint
            guard let rawHex = updates[fp],
                  let normalized = Self.validatedNostrPubkeyHex(rawHex) else { continue }
            if updated.members[memberIndex].nostrPubkeyHex == nil || overwriteExisting {
                if updated.members[memberIndex].nostrPubkeyHex != normalized {
                    updated.members[memberIndex].nostrPubkeyHex = normalized
                    // If an authoritative local favorite overwrote a stale verified binding,
                    // drop the superseded binding entry unless it matches.
                    if let existingBinding = verifiedMemberBindingsByGroupID[groupID]?[fp],
                       existingBinding.nostrPubkeyHex != normalized {
                        verifiedMemberBindingsByGroupID[groupID]?.removeValue(forKey: fp)
                    }
                    changed = true
                }
            }
        }
        guard changed else { return false }
        groups[index] = updated
        persist()
        return true
    }

    /// True when the user belongs to any multi-member group.
    var hasActiveMultiMemberGroup: Bool {
        groups.contains { $0.members.count > 1 }
    }

    private static func validatedNostrPubkeyHex(_ raw: String) -> String? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.count == 64, Data(hexString: lower)?.count == 32 else { return nil }
        return lower
    }

    /// Rotates the group key (admin-side removal/rotation/admin change): new random key,
    /// epoch + 1, and updated roster/admins/crewMode. Returns the updated group and new key.
    func rotateKey(
        groupID: Data,
        members: [GroupMember],
        adminFingerprints: [String]? = nil,
        crewModeEnabled: Bool? = nil
    ) -> (group: BitchatGroup, key: Data)? {
        guard let existing = group(withID: groupID),
              existing.epoch < BitchatGroup.maxEpoch,
              let newKey = Self.randomBytes(BitchatGroup.keyLength) else { return nil }
        var rotated = existing
        rotated.epoch = existing.epoch + 1
        rotated.members = members
        let memberFPs = Set(members.map(\.fingerprint))
        let nextAdmins = (adminFingerprints ?? existing.adminFingerprints).filter { memberFPs.contains($0) }
        rotated.adminFingerprints = nextAdmins.isEmpty ? [existing.creatorFingerprint] : nextAdmins
        if let crewModeEnabled {
            rotated.crewModeEnabled = crewModeEnabled
        }
        guard upsert(rotated, key: newKey) else { return nil }
        noteAppliedState(of: rotated, key: newKey, signedBy: nil, replacing: existing)
        return (rotated, newKey)
    }

    /// Drops a group and keeps the epoch through which no state brings it
    /// back. `admins` are the admins named by the group state that removed
    /// this device, when one did.
    func removeGroup(withID groupID: Data, throughEpoch removalEpoch: UInt32? = nil, namingAdmins admins: [String]? = nil) {
        if loadUnavailable && PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            loadFromDisk()
        }
        if loadUnavailable || isInitialLoadPending {
            removedGroupIDsWhileUnavailable.insert(groupID)
        }
        if let epoch = removalEpoch ?? group(withID: groupID)?.epoch {
            rememberRemoval(RemovedMembership(groupID: groupID, epoch: epoch, admins: admins))
        }
        groups.removeAll { $0.groupID == groupID }
        stateLineagesByGroupID.removeValue(forKey: groupID)
        keyCache.removeValue(forKey: groupID)
        verifiedMemberBindingsByGroupID.removeValue(forKey: groupID)
        locallyParticipatedGroupIDs.remove(groupID)
        inviterFingerprintsByGroupID.removeValue(forKey: groupID)
        pendingKeyDeliveriesByGroupID.removeValue(forKey: groupID)
        _ = keychain.deleteIdentityKey(forKey: Self.keychainKey(for: groupID))
        persist()
    }

    /// Panic wipe: drop all group keys and metadata from memory and disk.
    /// (The panic flow also nukes the whole keychain; deleting per-group keys
    /// here keeps the store safe to wipe on its own.)
    func wipe() {
        lifecycleGeneration &+= 1
        writeGate.advance()
        finishRosterWaiters(ready: false)
        isInitialLoadPending = false
        needsPersistAfterLoad = false
        loadUnavailable = false
        removedGroupIDsWhileUnavailable.removeAll()
        // Delete by prefix: groups with a pending or failed load are not in `groups`.
        scrubDurableKeys()
        for group in groups {
            _ = keychain.deleteIdentityKey(forKey: Self.keychainKey(for: group.groupID))
        }
        cachedEncryptionKey = nil
        groups.removeAll()
        stateLineagesByGroupID.removeAll()
        keyCache.removeAll()
        removedMemberships.removeAll()
        verifiedMemberBindingsByGroupID.removeAll()
        locallyParticipatedGroupIDs.removeAll()
        inviterFingerprintsByGroupID.removeAll()
        pendingKeyDeliveriesByGroupID.removeAll()
        AppSupportFileStore.drainPendingWrites()
        if let fileURL = fileStore.fileURL {
            SealedFileStore.secureDeleteFile(at: fileURL)
        }
        fileStore.removeIgnoringErrors()
    }

    // MARK: - Internals

    private nonisolated static func keychainKey(for groupID: Data) -> String {
        "\(groupKeyPrefix)\(groupID.hexEncodedString())"
    }

    /// Structural invariants every stored group satisfies: a well-sized ID,
    /// a non-empty bounded name, a non-empty roster within the cap, and the
    /// creator in that roster.
    private nonisolated static func isWellFormed(_ group: BitchatGroup) -> Bool {
        let trimmedName = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return group.groupID.count == BitchatGroup.groupIDLength
            && group.epoch <= BitchatGroup.maxEpoch
            && !trimmedName.isEmpty
            && trimmedName.count <= BitchatGroup.maxNameLength
            && group.name.utf8.count <= BitchatGroup.maxNameUTF8Bytes
            && !group.members.isEmpty
            && group.members.count <= BitchatGroup.maxMembers
            && group.creator != nil
    }

    private static func randomBytes(_ count: Int) -> Data? {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let baseAddress = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, baseAddress)
        }
        return status == errSecSuccess ? bytes : nil
    }

    private func loadOrCreateEncryptionKey() -> SymmetricKey? {
        SealedFileStore.loadOrCreateKey(
            in: keychain,
            key: Self.encryptionKeychainKey,
            cached: &cachedEncryptionKey,
            onUnavailable: { loadUnavailable = true }
        )
    }

    private func handlePrivacyModeChanged() {
        let persistenceEnabled = PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
        guard persistenceEnabled != lastPersistenceEnabled else { return }
        lastPersistenceEnabled = persistenceEnabled
        if !persistenceEnabled {
            // Transitioning into Stealth / RAM-only mode: keep live groups in RAM
            // for the active session, but scrub durable disk and Keychain artifacts.
            lifecycleGeneration &+= 1
            finishRosterWaiters(ready: false)
            isInitialLoadPending = false
            needsPersistAfterLoad = false
            loadUnavailable = false
            cachedEncryptionKey = nil
            // Delete by prefix: groups with a pending or failed load are not in `groups`.
            scrubDurableKeys()
            for group in groups {
                _ = keychain.deleteIdentityKey(forKey: Self.keychainKey(for: group.groupID))
            }
            if let fileURL = fileStore.fileURL {
                AppSupportFileStore.performOffMain {
                    SealedFileStore.secureDeleteFile(at: fileURL)
                }
            }
        } else if keyScrubPending {
            retryKeyScrubIfPending()
        } else if !groups.isEmpty || !removedMemberships.isEmpty {
            // Re-entering persistent Everyday Mode: seal current in-memory groups.
            saveCachedGroupKeys()
            persist()
        }
    }

    private func saveCachedGroupKeys() {
        for group in groups {
            if let key = keyCache[group.groupID] {
                _ = keychain.saveIdentityKey(key, forKey: Self.keychainKey(for: group.groupID))
            }
        }
    }

    /// Deletes the store key and the key of every group. The deletion goes by
    /// name prefix, because the IDs of unloaded groups were only in the deleted
    /// file. A failure stays pending for `retryKeyScrubIfPending()`.
    private func scrubDurableKeys() {
        let storeKeyDeleted = keychain.deleteIdentityKey(forKey: Self.encryptionKeychainKey)
        let groupKeysDeleted = keychain.deleteIdentityKeys(withPrefix: Self.groupKeyPrefix)
        keyScrubPending = !(storeKeyDeleted && groupKeysDeleted)
    }

    /// Finishes a failed key scrub once the keychain unlocks. In Everyday Mode,
    /// live in-memory group keys are saved again after the stale keys are deleted.
    private func retryKeyScrubIfPending(repersistEverydayState: Bool = true) {
        guard keyScrubPending else { return }
        cachedEncryptionKey = nil
        scrubDurableKeys()
        guard !keyScrubPending else { return }
        if PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            saveCachedGroupKeys()
            if repersistEverydayState, !groups.isEmpty || !removedMemberships.isEmpty {
                persist()
            }
        }
    }

    private func reconcileVerifiedBindings(for group: inout BitchatGroup) {
        guard var bindings = verifiedMemberBindingsByGroupID[group.groupID] else { return }
        var keptBindings: [String: VerifiedMemberNostrBinding] = [:]
        for index in group.members.indices {
            let fp = group.members[index].fingerprint
            let signingKey = group.members[index].signingKey
            if let verified = bindings[fp], verified.signingKey == signingKey {
                keptBindings[fp] = verified
                // Preserve member-proven Nostr key if incoming state omitted or tried to alter it.
                if group.members[index].nostrPubkeyHex == nil {
                    group.members[index].nostrPubkeyHex = verified.nostrPubkeyHex
                }
            }
        }
        bindings = keptBindings
        if bindings.isEmpty {
            verifiedMemberBindingsByGroupID.removeValue(forKey: group.groupID)
        } else {
            verifiedMemberBindingsByGroupID[group.groupID] = bindings
        }
    }

    private func reconcilePendingKeyDeliveries(for group: BitchatGroup) {
        guard let pending = pendingKeyDeliveriesByGroupID[group.groupID] else { return }
        let memberFPs = Set(group.members.map(\.fingerprint))
        let kept = pending.filter { memberFPs.contains($0.key) }
        if kept.isEmpty {
            pendingKeyDeliveriesByGroupID.removeValue(forKey: group.groupID)
        } else {
            pendingKeyDeliveriesByGroupID[group.groupID] = kept
        }
    }

    private func rememberRemoval(_ removal: RemovedMembership) {
        guard removal.groupID.count == BitchatGroup.groupIDLength else { return }
        if let previous = removedMemberships.firstIndex(where: { $0.groupID == removal.groupID }) {
            guard removedMemberships[previous].epoch < removal.epoch else { return }
            removedMemberships.remove(at: previous)
        }
        removedMemberships.append(removal)
        if removedMemberships.count > BitchatGroup.maxGroups * 2 {
            removedMemberships.removeFirst()
        }
    }

    private func makePersistedEnvelope() -> PersistedEnvelope {
        let validGroupIDs = Set(groups.map(\.groupID))
        var encodedLineages: [String: StateLineage] = [:]
        for (groupID, stored) in stateLineagesByGroupID where validGroupIDs.contains(groupID) {
            encodedLineages[groupID.hexEncodedString()] = stored
        }
        var encodedBindings: [String: [String: VerifiedMemberNostrBinding]] = [:]
        for (groupID, map) in verifiedMemberBindingsByGroupID where validGroupIDs.contains(groupID) && !map.isEmpty {
            encodedBindings[groupID.hexEncodedString()] = map
        }
        let participatedHexes = locallyParticipatedGroupIDs
            .filter { validGroupIDs.contains($0) }
            .map { $0.hexEncodedString() }
            .sorted()
        var encodedPendingDeliveries: [String: [String: PendingKeyDelivery]] = [:]
        for (groupID, map) in pendingKeyDeliveriesByGroupID where validGroupIDs.contains(groupID) && !map.isEmpty {
            encodedPendingDeliveries[groupID.hexEncodedString()] = map
        }
        var encodedInviters: [String: String] = [:]
        for (groupID, inviter) in inviterFingerprintsByGroupID where validGroupIDs.contains(groupID) {
            encodedInviters[groupID.hexEncodedString()] = inviter
        }
        return PersistedEnvelope(
            version: PersistedEnvelope.currentVersion,
            removedMemberships: removedMemberships,
            groups: groups,
            verifiedMemberBindingsByGroupHex: encodedBindings,
            stateLineagesByGroupHex: encodedLineages,
            locallyParticipatedGroupHexes: participatedHexes,
            pendingKeyDeliveriesByGroupHex: encodedPendingDeliveries,
            inviterFingerprintsByGroupHex: encodedInviters
        )
    }

    private func persist() {
        retryKeyScrubIfPending(repersistEverydayState: false)
        guard let fileURL = fileStore.fileURL else { return }
        let expectedWrite = writeGate.advance()
        let gate = writeGate
        if !shouldPersistToDisk {
            AppSupportFileStore.performOffMain {
                guard gate.isCurrent(expectedWrite) else { return }
                SealedFileStore.secureDeleteFile(at: fileURL)
            }
            return
        }
        guard !keyScrubPending else {
            SecureLogger.warning("⚠️ Skipping group store save while a key scrub is pending", category: .security)
            return
        }
        if isInitialLoadPending {
            needsPersistAfterLoad = true
            return
        }
        if loadUnavailable {
            loadFromDisk()
        }
        guard !loadUnavailable else {
            needsPersistAfterLoad = true
            SecureLogger.warning("⚠️ Skipping group store save while prior disk/keychain load was unavailable", category: .security)
            return
        }
        if groups.isEmpty && removedMemberships.isEmpty {
            AppSupportFileStore.performOffMain {
                guard gate.isCurrent(expectedWrite) else { return }
                SealedFileStore.secureDeleteFile(at: fileURL)
            }
            return
        }
        guard let encryptionKey = loadOrCreateEncryptionKey() else {
            SecureLogger.error("Failed to obtain group store encryption key", category: .security)
            return
        }
        let envelope = makePersistedEnvelope()
        let store = fileStore
        let sealed = sealedStore
        AppSupportFileStore.performOffMain {
            guard gate.isCurrent(expectedWrite) else { return }
            do {
                let payload = try sealed.sealJSON(envelope, using: encryptionKey)
                guard gate.isCurrent(expectedWrite) else { return }
                try store.writeRaw(payload)
            } catch {
                SecureLogger.error("Failed to persist sealed group store: \(error)", category: .session)
            }
        }
    }

    private func handleProtectedDataAvailable() {
        retryKeyScrubIfPending()
        if loadUnavailable && !isInitialLoadPending && shouldPersistToDisk {
            loadFromDiskAsync()
        }
    }

    private func loadFromDisk() {
        lifecycleGeneration &+= 1
        isInitialLoadPending = false
        defer { finishRosterWaiters(ready: hasCompleteRosterState) }
        AppSupportFileStore.drainPendingWrites()
        guard let fileURL = fileStore.fileURL else {
            loadUnavailable = false
            removedGroupIDsWhileUnavailable.removeAll()
            return
        }
        guard shouldPersistToDisk else {
            loadUnavailable = false
            removedGroupIDsWhileUnavailable.removeAll()
            SealedFileStore.secureDeleteFile(at: fileURL)
            return
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: fileURL)
        } catch {
            if AppSupportFileStore.isMissingFileError(error) {
                loadUnavailable = false
                removedGroupIDsWhileUnavailable.removeAll()
            } else {
                loadUnavailable = true
                SecureLogger.warning("⚠️ Group store disk read unavailable at launch; deferring writes: \(error)", category: .security)
            }
            return
        }

        if rawData.starts(with: Self.sealedMagic) {
            switch SealedFileStore.lookupExistingKey(in: keychain, key: Self.encryptionKeychainKey) {
            case .available(let symKey):
                cachedEncryptionKey = symKey
                do {
                    let envelope = try sealedStore.openJSON(PersistedEnvelope.self, from: rawData, using: symKey)
                    applyLoadedEnvelope(envelope, migratedFromPlaintext: false)
                } catch {
                    loadUnavailable = true
                    SecureLogger.warning("⚠️ Group store sealed envelope corrupt or unreadable; deferring writes: \(error)", category: .security)
                }
            case .missing:
                // Keychain was wiped while the sealed metadata file remained; drop orphaned metadata.
                loadUnavailable = false
                removedGroupIDsWhileUnavailable.removeAll()
                SealedFileStore.secureDeleteFile(at: fileURL)
            case .unavailable:
                loadUnavailable = true
                SecureLogger.warning("⚠️ Group store encryption key unavailable at launch; deferring writes", category: .security)
            }
        } else {
            // Backward-compatible migration from legacy unencrypted `groups.json`.
            let legacyGroups: [BitchatGroup]
            do {
                legacyGroups = try JSONDecoder().decode([BitchatGroup].self, from: rawData)
            } catch {
                loadUnavailable = true
                SecureLogger.warning("⚠️ Legacy group store JSON corrupt; deferring writes: \(error)", category: .security)
                return
            }
            let migratedEnvelope = PersistedEnvelope(
                version: PersistedEnvelope.currentVersion,
                groups: legacyGroups,
                verifiedMemberBindingsByGroupHex: [:],
                locallyParticipatedGroupHexes: legacyGroups.map { $0.groupID.hexEncodedString() }
            )
            applyLoadedEnvelope(migratedEnvelope, migratedFromPlaintext: true)
        }
    }

    private func loadFromDiskAsync() {
        guard shouldPersistToDisk else {
            isInitialLoadPending = false
            loadUnavailable = false
            if let fileURL = fileStore.fileURL {
                AppSupportFileStore.performOffMain {
                    SealedFileStore.secureDeleteFile(at: fileURL)
                }
            }
            return
        }
        let generation = lifecycleGeneration
        isInitialLoadPending = true
        let keychainRef = keychain
        let sealed = sealedStore
        readRosterAsync { [weak self] result in
            enum PreloadedResult {
                case loaded(
                    pairs: [(BitchatGroup, Data)],
                    removedMemberships: [RemovedMembership],
                    verifiedBindings: [Data: [String: VerifiedMemberNostrBinding]],
                    lineages: [String: StateLineage],
                    participatedIDs: Set<Data>,
                    pendingDeliveries: [Data: [String: PendingKeyDelivery]],
                    inviters: [Data: String],
                    encryptionKey: SymmetricKey?,
                    migratedFromPlaintext: Bool
                )
                case orphanedKeychainWiped
                case keyReadUnavailable
                case empty
                case readFailure(Error)
            }

            let preloaded: PreloadedResult = {
                switch result {
                case .success(nil):
                    return .empty
                case .success(let rawData?):
                    let envelope: PersistedEnvelope
                    let loadedSymKey: SymmetricKey?
                    let migrated: Bool
                    if rawData.starts(with: Self.sealedMagic) {
                        switch SealedFileStore.lookupExistingKey(in: keychainRef, key: Self.encryptionKeychainKey) {
                        case .available(let symKey):
                            do {
                                envelope = try sealed.openJSON(PersistedEnvelope.self, from: rawData, using: symKey)
                                loadedSymKey = symKey
                                migrated = false
                            } catch {
                                return .readFailure(error)
                            }
                        case .missing:
                            return .orphanedKeychainWiped
                        case .unavailable:
                            return .keyReadUnavailable
                        }
                    } else {
                        do {
                            let legacyGroups = try JSONDecoder().decode([BitchatGroup].self, from: rawData)
                            envelope = PersistedEnvelope(
                                version: PersistedEnvelope.currentVersion,
                                groups: legacyGroups,
                                verifiedMemberBindingsByGroupHex: [:],
                                locallyParticipatedGroupHexes: legacyGroups.map { $0.groupID.hexEncodedString() }
                            )
                            loadedSymKey = nil
                            migrated = true
                        } catch {
                            return .readFailure(error)
                        }
                    }

                    var pairs: [(BitchatGroup, Data)] = []
                    pairs.reserveCapacity(envelope.groups.count)
                    var seenIDs = Set<Data>()
                    for group in envelope.groups {
                        guard Self.isWellFormed(group), seenIDs.insert(group.groupID).inserted else { continue }
                        switch keychainRef.getIdentityKeyWithResult(forKey: Self.keychainKey(for: group.groupID)) {
                        case .success(let keyData):
                            pairs.append((group, keyData))
                        case .itemNotFound:
                            continue
                        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                            return .keyReadUnavailable
                        }
                    }

                    var decodedBindings: [Data: [String: VerifiedMemberNostrBinding]] = [:]
                    for (groupHex, map) in envelope.verifiedMemberBindingsByGroupHex {
                        if let gid = Data(hexString: groupHex), gid.count == BitchatGroup.groupIDLength {
                            decodedBindings[gid] = map
                        }
                    }
                    var decodedParticipated: Set<Data> = []
                    for groupHex in envelope.locallyParticipatedGroupHexes {
                        if let gid = Data(hexString: groupHex), gid.count == BitchatGroup.groupIDLength {
                            decodedParticipated.insert(gid)
                        }
                    }
                    var decodedPending: [Data: [String: PendingKeyDelivery]] = [:]
                    for (groupHex, map) in envelope.pendingKeyDeliveriesByGroupHex {
                        if let gid = Data(hexString: groupHex), gid.count == BitchatGroup.groupIDLength {
                            decodedPending[gid] = map
                        }
                    }
                    var decodedInviters: [Data: String] = [:]
                    for (groupHex, inviter) in envelope.inviterFingerprintsByGroupHex {
                        if let gid = Data(hexString: groupHex), gid.count == BitchatGroup.groupIDLength {
                            decodedInviters[gid] = inviter
                        }
                    }
                    return .loaded(
                        pairs: pairs,
                        removedMemberships: envelope.removedMemberships,
                        verifiedBindings: decodedBindings,
                        lineages: envelope.stateLineagesByGroupHex,
                        participatedIDs: decodedParticipated,
                        pendingDeliveries: decodedPending,
                        inviters: decodedInviters,
                        encryptionKey: loadedSymKey,
                        migratedFromPlaintext: migrated
                    )
                case .failure(let error):
                    return .readFailure(error)
                }
            }()

            Task { @MainActor [weak self] in
                guard let self, self.lifecycleGeneration == generation else { return }
                self.isInitialLoadPending = false
                var shouldFlush = self.needsPersistAfterLoad
                self.needsPersistAfterLoad = false
                switch preloaded {
                case .loaded(let pairs, let removals, let bindings, let lineages, let participatedIDs, let pendingDeliveries, let inviters, let encryptionKey, let migratedFromPlaintext):
                    if let encryptionKey {
                        self.cachedEncryptionKey = encryptionKey
                    }
                    for removal in removals where self.group(withID: removal.groupID) == nil {
                        self.rememberRemoval(removal)
                    }
                    var seenGroupIDs = Set(self.groups.map(\.groupID))
                    var loaded: [BitchatGroup] = []
                    for (var group, keyData) in pairs {
                        guard !self.removedGroupIDsWhileUnavailable.contains(group.groupID),
                              seenGroupIDs.insert(group.groupID).inserted else { continue }
                        self.stateLineagesByGroupID[group.groupID] = lineages[group.groupID.hexEncodedString()]
                        if let groupBindings = bindings[group.groupID] {
                            self.verifiedMemberBindingsByGroupID[group.groupID] = groupBindings
                            self.reconcileVerifiedBindings(for: &group)
                        }
                        if participatedIDs.contains(group.groupID) {
                            self.locallyParticipatedGroupIDs.insert(group.groupID)
                        }
                        if let inviter = inviters[group.groupID] {
                            self.inviterFingerprintsByGroupID[group.groupID] = inviter
                        }
                        if let groupPending = pendingDeliveries[group.groupID] {
                            self.pendingKeyDeliveriesByGroupID[group.groupID] = groupPending
                            self.reconcilePendingKeyDeliveries(for: group)
                        }
                        self.keyCache[group.groupID] = keyData
                        loaded.append(group)
                    }
                    self.loadUnavailable = false
                    self.removedGroupIDsWhileUnavailable.removeAll()
                    if !loaded.isEmpty {
                        self.groups = loaded + self.groups
                    }
                    if migratedFromPlaintext {
                        shouldFlush = true
                    }
                case .orphanedKeychainWiped:
                    self.loadUnavailable = false
                    self.removedGroupIDsWhileUnavailable.removeAll()
                    if let fileURL = self.fileStore.fileURL {
                        AppSupportFileStore.performOffMain {
                            SealedFileStore.secureDeleteFile(at: fileURL)
                        }
                    }
                case .keyReadUnavailable:
                    self.loadUnavailable = true
                    SecureLogger.warning("⚠️ Group key keychain read unavailable at launch; deferring writes", category: .security)
                case .empty:
                    self.loadUnavailable = false
                    self.removedGroupIDsWhileUnavailable.removeAll()
                case .readFailure(let error):
                    if AppSupportFileStore.isMissingFileError(error) {
                        self.loadUnavailable = false
                        self.removedGroupIDsWhileUnavailable.removeAll()
                    } else {
                        self.loadUnavailable = true
                        SecureLogger.warning("⚠️ Group store disk read unavailable at launch; deferring writes: \(error)", category: .security)
                    }
                }
                if shouldFlush && !self.loadUnavailable {
                    self.persist()
                }
                self.finishRosterWaiters(ready: self.hasCompleteRosterState)
            }
        }
    }

    private func applyLoadedEnvelope(_ envelope: PersistedEnvelope, migratedFromPlaintext: Bool) {
        for removal in envelope.removedMemberships where group(withID: removal.groupID) == nil {
            rememberRemoval(removal)
        }
        var decodedBindings: [Data: [String: VerifiedMemberNostrBinding]] = [:]
        for (groupHex, map) in envelope.verifiedMemberBindingsByGroupHex {
            if let gid = Data(hexString: groupHex), gid.count == BitchatGroup.groupIDLength {
                decodedBindings[gid] = map
            }
        }
        var decodedParticipated: Set<Data> = []
        for groupHex in envelope.locallyParticipatedGroupHexes {
            if let gid = Data(hexString: groupHex), gid.count == BitchatGroup.groupIDLength {
                decodedParticipated.insert(gid)
            }
        }
        var decodedPending: [Data: [String: PendingKeyDelivery]] = [:]
        for (groupHex, map) in envelope.pendingKeyDeliveriesByGroupHex {
            if let gid = Data(hexString: groupHex), gid.count == BitchatGroup.groupIDLength {
                decodedPending[gid] = map
            }
        }
        var decodedInviters: [Data: String] = [:]
        for (groupHex, inviter) in envelope.inviterFingerprintsByGroupHex {
            if let gid = Data(hexString: groupHex), gid.count == BitchatGroup.groupIDLength {
                decodedInviters[gid] = inviter
            }
        }

        var seenGroupIDs = Set(groups.map(\.groupID))
        var loaded: [BitchatGroup] = []
        for var group in envelope.groups {
            guard Self.isWellFormed(group),
                  !removedGroupIDsWhileUnavailable.contains(group.groupID),
                  seenGroupIDs.insert(group.groupID).inserted else { continue }
            switch keychain.getIdentityKeyWithResult(forKey: Self.keychainKey(for: group.groupID)) {
            case .success(let keyData):
                stateLineagesByGroupID[group.groupID] = envelope.stateLineagesByGroupHex[group.groupID.hexEncodedString()]
                if let groupBindings = decodedBindings[group.groupID] {
                    verifiedMemberBindingsByGroupID[group.groupID] = groupBindings
                    reconcileVerifiedBindings(for: &group)
                }
                if decodedParticipated.contains(group.groupID) {
                    locallyParticipatedGroupIDs.insert(group.groupID)
                }
                if let inviter = decodedInviters[group.groupID] {
                    inviterFingerprintsByGroupID[group.groupID] = inviter
                }
                if let groupPending = decodedPending[group.groupID] {
                    pendingKeyDeliveriesByGroupID[group.groupID] = groupPending
                    reconcilePendingKeyDeliveries(for: group)
                }
                keyCache[group.groupID] = keyData
                loaded.append(group)
            case .itemNotFound:
                continue
            case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                loadUnavailable = true
                SecureLogger.warning("⚠️ Group key keychain read unavailable at launch; deferring writes", category: .security)
                return
            }
        }
        loadUnavailable = false
        removedGroupIDsWhileUnavailable.removeAll()
        if !loaded.isEmpty {
            groups = loaded + groups
        }
        if migratedFromPlaintext {
            persist()
        }
    }
}
