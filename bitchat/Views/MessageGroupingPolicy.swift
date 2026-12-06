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
        maxInterval: TimeInterval = groupIntervalSeconds
    ) -> [MessageGroupPosition] {
        guard !messages.isEmpty else { return [] }
        let selfFlags = messages.map(isSelf)
        var linkedToPrevious = Array(repeating: false, count: messages.count)
        var burstStart = messages[0].timestamp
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
}
