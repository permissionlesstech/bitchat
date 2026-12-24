//
// MessageGroupingPolicy.swift
// bitchat
//
// Pure grouping rules for Liquid Glass chat timelines: determines which
// consecutive messages from the same sender form a single burst so rows can
// collapse repeated sender headers, intermediate timestamps, and inter-row
// spacing. Kept free of SwiftUI so the rules are unit-testable.
//

import BitFoundation
import Foundation

/// Position of a chat message within a burst of consecutive messages from the
/// same sender.
struct MessageGroupPosition: Equatable, Sendable {
    let isFirstInGroup: Bool
    let isLastInGroup: Bool

    static let standalone = MessageGroupPosition(isFirstInGroup: true, isLastInGroup: true)
}

/// Which Liquid Glass header/footer metadata elements a message row renders.
struct MessageMetadataVisibility: Equatable, Sendable {
    let showsHeader: Bool
    let showsFooterBridgedBadge: Bool
    let showsFooterTimestamp: Bool
    let showsFooterDeliveryStatus: Bool

    var showsFooterRow: Bool {
        showsFooterBridgedBadge || showsFooterTimestamp || showsFooterDeliveryStatus
    }
}

enum MessageGroupingPolicy {
    /// Maximum time from the first message of a visual burst to any later
    /// message in it (so also between consecutive messages). A burst shows
    /// one time, so this keeps that time close to every message it covers.
    static let groupIntervalSeconds: TimeInterval = 120

    /// Returns whether `current` continues the same visual group as `previous`.
    static func continuesGroup(
        previous: BitchatMessage,
        previousIsSelf: Bool,
        current: BitchatMessage,
        currentIsSelf: Bool,
        maxInterval: TimeInterval = groupIntervalSeconds
    ) -> Bool {
        guard previous.sender != "system", current.sender != "system" else {
            return false
        }
        guard previous.isBridged == current.isBridged,
              previous.isArchivedEcho == current.isArchivedEcho else {
            return false
        }
        let delta = current.timestamp.timeIntervalSince(previous.timestamp)
        guard delta >= 0, delta <= maxInterval else {
            return false
        }
        if previousIsSelf || currentIsSelf {
            return previousIsSelf && currentIsSelf
        }
        return previous.senderPeerID == current.senderPeerID
            && previous.sender == current.sender
    }

    /// Computes group positions for a visible, ordered slice of messages.
    ///
    /// A burst also ends at the first message more than `maxInterval` after
    /// the burst's first message. Without this limit a chain of short gaps
    /// formed one burst of any length, and its one shown time (the first
    /// row's header, or the last row's footer) could be many minutes off.
    static func positions(
        for messages: [BitchatMessage],
        isSelf: (BitchatMessage) -> Bool,
        maxInterval: TimeInterval = groupIntervalSeconds,
        firstBurstStart: Date? = nil
    ) -> [MessageGroupPosition] {
        guard !messages.isEmpty else { return [] }
        let selfFlags = messages.map(isSelf)
        var linkedToPrevious = Array(repeating: false, count: messages.count)
        var burstStart = firstBurstStart ?? messages[0].timestamp
        for index in 1..<messages.count {
            let linked = continuesGroup(
                previous: messages[index - 1],
                previousIsSelf: selfFlags[index - 1],
                current: messages[index],
                currentIsSelf: selfFlags[index],
                maxInterval: maxInterval
            ) && messages[index].timestamp.timeIntervalSince(burstStart) <= maxInterval
            linkedToPrevious[index] = linked
            if !linked {
                burstStart = messages[index].timestamp
            }
        }
        return (0..<messages.count).map { index in
            let isFirst = !linkedToPrevious[index]
            let isLast = (index + 1 == messages.count) || !linkedToPrevious[index + 1]
            return MessageGroupPosition(isFirstInGroup: isFirst, isLastInGroup: isLast)
        }
    }

    /// Compute from the full visible timeline once per revision, not once
    /// per render. Window changes must not re-anchor interior bursts.
    final class TimelineCache {
        private struct Key: Equatable {
            let context: String
            let revision: UInt64
            let meshPeerID: PeerID
            let geoPeerID: PeerID?

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.context == rhs.context && lhs.revision == rhs.revision
                    && lhs.meshPeerID == rhs.meshPeerID && lhs.geoPeerID == rhs.geoPeerID
            }
        }

        private var key: Key?
        private var rowsByID: [String: (position: MessageGroupPosition, burstStart: Date)] = [:]

        func update(
            context: String,
            revision: UInt64,
            messages: [BitchatMessage],
            consumedMessageIDs: Set<String>,
            meshPeerID: PeerID,
            geoPeerID: PeerID?
        ) {
            let nextKey = Key(context: context, revision: revision, meshPeerID: meshPeerID, geoPeerID: geoPeerID)
            guard nextKey != key else { return }
            let visible = messages.filter {
                $0.content.hasNonWhitespaceContent && !consumedMessageIDs.contains($0.id)
            }
            guard let first = visible.first else {
                rowsByID.removeAll(keepingCapacity: true)
                key = nextKey
                return
            }
            // The retained timeline itself can roll over at its capacity.
            // Preserve a clipped head burst's original time as well, so cap
            // evictions do not move every later boundary.
            let canReuseAnchor = key?.context == context && key?.meshPeerID == meshPeerID && key?.geoPeerID == geoPeerID
            let oldStart = canReuseAnchor ? rowsByID[first.id]?.burstStart : nil
            let firstStart = oldStart.flatMap { start in
                let elapsed = first.timestamp.timeIntervalSince(start)
                return (0...MessageGroupingPolicy.groupIntervalSeconds).contains(elapsed) ? start : nil
            } ?? first.timestamp
            let positions = MessageGroupingPolicy.positions(
                for: visible,
                isSelf: { $0.isOwn(myPeerID: meshPeerID, myGeoChatPeerID: geoPeerID) },
                firstBurstStart: firstStart
            )
            rowsByID.removeAll(keepingCapacity: true)
            var start = firstStart
            for (index, row) in zip(visible, positions).enumerated() {
                let (message, position) = row
                if index > 0 && position.isFirstInGroup { start = message.timestamp }
                rowsByID[message.id] = (position, start)
            }
            key = nextKey
        }

        func position(for id: String, isFirstVisible: Bool) -> MessageGroupPosition {
            let position = rowsByID[id]?.position ?? .standalone
            // Give the visible remainder of a clipped burst a sender header,
            // without re-anchoring any later groups in the window.
            return MessageGroupPosition(
                isFirstInGroup: isFirstVisible || position.isFirstInGroup,
                isLastInGroup: position.isLastInGroup
            )
        }
    }

    /// Delivery states that must stay visible on their own row even when the
    /// row is not the last message in an outgoing burst.
    static func forcesVisibleDeliveryStatus(_ status: DeliveryStatus) -> Bool {
        switch status {
        case .sending, .partiallyDelivered, .failed, .carried:
            return true
        case .notSentYet, .sent, .delivered, .read:
            return false
        }
    }

    /// Computes header and footer metadata visibility for a Liquid Glass row.
    ///
    /// - Incoming public/group rows show `[bridge] sender  timestamp` above
    ///   the first bubble of a burst and omit the footer entirely.
    /// - Self rows and 1:1 DM incoming rows omit the sender header and show
    ///   their footer timestamp on the last bubble of a burst.
    /// - Actionable delivery states (`.sending`, `.partiallyDelivered`,
    ///   `.failed`, `.carried`) always surface on their own row.
    static func metadataVisibility(
        isSelf: Bool,
        isOneToOneDM: Bool,
        isBridged: Bool,
        groupPosition: MessageGroupPosition,
        deliveryStatus: DeliveryStatus,
        showsDeliveryStatus: Bool
    ) -> MessageMetadataVisibility {
        let usesHeader = !isSelf && !isOneToOneDM
        let showsHeader = usesHeader && groupPosition.isFirstInGroup
        let showsFooterTimestamp = !usesHeader && groupPosition.isLastInGroup
        let showsFooterDeliveryStatus = showsDeliveryStatus
            && (groupPosition.isLastInGroup || forcesVisibleDeliveryStatus(deliveryStatus))
        let showsFooterBridgedBadge = !isSelf && isOneToOneDM && isBridged && groupPosition.isLastInGroup
        return MessageMetadataVisibility(
            showsHeader: showsHeader,
            showsFooterBridgedBadge: showsFooterBridgedBadge,
            showsFooterTimestamp: showsFooterTimestamp,
            showsFooterDeliveryStatus: showsFooterDeliveryStatus
        )
    }

    /// Accessibility label for a Liquid Glass row whose sender or time
    /// `metadataVisibility` hides on screen, or nil when the row shows both.
    ///
    /// Grouping leaves a row in the middle of a burst with no visible sender
    /// or time, so VoiceOver would read only its text. The row gives
    /// VoiceOver what it hides: `sender, time` for incoming public/group rows
    /// after the first, `time` for self and 1:1 DM rows before the last.
    static func hiddenMetadataAccessibilityLabel(
        sender: String,
        timestamp: String,
        isSelf: Bool,
        isOneToOneDM: Bool,
        groupPosition: MessageGroupPosition
    ) -> String? {
        let usesHeader = !isSelf && !isOneToOneDM
        if usesHeader {
            return groupPosition.isFirstInGroup ? nil : "\(sender), \(timestamp)"
        }
        return groupPosition.isLastInGroup ? nil : timestamp
    }
}
