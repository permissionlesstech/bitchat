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
    /// Maximum time gap between consecutive messages from the same sender to
    /// remain in one visual burst.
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

    /// Computes group positions for a visible, ordered slice of messages in a single pass.
    static func positions<C: RandomAccessCollection>(
        for messages: C,
        isSelf: (BitchatMessage) -> Bool,
        maxInterval: TimeInterval = groupIntervalSeconds
    ) -> [MessageGroupPosition] where C.Element == BitchatMessage {
        let count = messages.count
        guard count > 0 else { return [] }
        if count == 1 {
            return [.standalone]
        }

        var positions: [MessageGroupPosition] = []
        positions.reserveCapacity(count)

        var idx = messages.startIndex
        var previous = messages[idx]
        var previousIsSelf = isSelf(previous)
        var previousIsFirst = true
        messages.formIndex(after: &idx)

        while idx < messages.endIndex {
            let current = messages[idx]
            let currentIsSelf = isSelf(current)
            let linked = continuesGroup(
                previous: previous,
                previousIsSelf: previousIsSelf,
                current: current,
                currentIsSelf: currentIsSelf,
                maxInterval: maxInterval
            )
            positions.append(MessageGroupPosition(isFirstInGroup: previousIsFirst, isLastInGroup: !linked))
            previous = current
            previousIsSelf = currentIsSelf
            previousIsFirst = !linked
            messages.formIndex(after: &idx)
        }
        positions.append(MessageGroupPosition(isFirstInGroup: previousIsFirst, isLastInGroup: true))
        return positions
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
