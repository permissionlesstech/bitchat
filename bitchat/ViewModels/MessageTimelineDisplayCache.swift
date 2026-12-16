//
// MessageTimelineDisplayCache.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation

struct MessageDisplayItem: Identifiable, Equatable {
    let id: String
    let message: BitchatMessage
    var groupPosition: MessageGroupPosition
}

/// Memoizes and incrementally updates derived timeline display items across
/// SwiftUI `MessageListView` renders.
///
/// Re-renders triggered by UI state (`isAtBottom`, `unseenCount`, focus,
/// highlights) or in-place `deliveryStatus` updates reuse the cached item array
/// without re-filtering content, re-computing grouping, or re-allocating row
/// identifier strings. Tail appends (including steady-state sliding windows)
/// update only the boundary and new tail messages.
final class MessageTimelineDisplayCache {
    struct SelfIdentity: Equatable {
        let meshPeerID: PeerID
        let geoChatPeerID: PeerID?

        init(meshPeerID: PeerID, geoChatPeerID: PeerID? = nil) {
            self.meshPeerID = meshPeerID
            self.geoChatPeerID = geoChatPeerID
        }
    }

    private static let maxIncrementalShift = 16

    private var hasCachedResult = false
    private var lastContextKey: String?
    private var lastSelfIdentity: SelfIdentity?
    private var lastConsumedControlIDs: Set<String> = []
    private var lastWindowMessages: [BitchatMessage] = []
    private var cachedItems: [MessageDisplayItem] = []
    private var lastVisibleIsSelf: Bool?

    func items(
        contextKey: String,
        messages: [BitchatMessage],
        renderedWindowCount: Int,
        consumedControlMessageIDs: Set<String>,
        selfIdentity: SelfIdentity,
        isSelf: (BitchatMessage) -> Bool
    ) -> [MessageDisplayItem] {
        let sliceCount = min(messages.count, max(0, renderedWindowCount))
        guard sliceCount > 0 else {
            store(
                contextKey: contextKey,
                selfIdentity: selfIdentity,
                consumedControlMessageIDs: consumedControlMessageIDs,
                windowMessages: [],
                items: [],
                lastVisibleIsSelf: nil
            )
            return []
        }

        let sliceStart = messages.count - sliceCount
        let windowedSlice = messages[sliceStart..<messages.count]

        if hasCachedResult,
           lastContextKey == contextKey,
           lastSelfIdentity == selfIdentity,
           lastConsumedControlIDs == consumedControlMessageIDs {
            // Exact window hit (including in-place `deliveryStatus` mutations).
            if sliceCount == lastWindowMessages.count,
               windowedSlice.elementsEqual(lastWindowMessages, by: { $0 === $1 }) {
                return cachedItems
            }

            // Incremental tail append (with or without a small steady-state front slide).
            if let firstSliceMessage = windowedSlice.first,
               !lastWindowMessages.isEmpty {
                let maxShift = min(lastWindowMessages.count, Self.maxIncrementalShift)
                for shift in 0..<maxShift where lastWindowMessages[shift] === firstSliceMessage {
                    let overlapCount = lastWindowMessages.count - shift
                    if overlapCount <= sliceCount,
                       lastWindowMessages[shift...].elementsEqual(
                           windowedSlice.prefix(overlapCount),
                           by: { $0 === $1 }
                       ) {
                        var updated = survivingItems(afterDroppingWindowPrefix: shift)
                        let tailStart = messages.index(sliceStart, offsetBy: overlapCount)
                        var prevVisibleIsSelf = updated.isEmpty ? nil : lastVisibleIsSelf
                        for message in messages[tailStart..<messages.count] {
                            appendIfVisible(
                                message,
                                contextKey: contextKey,
                                consumedControlMessageIDs: consumedControlMessageIDs,
                                isSelf: isSelf,
                                into: &updated,
                                lastVisibleIsSelf: &prevVisibleIsSelf
                            )
                        }
                        store(
                            contextKey: contextKey,
                            selfIdentity: selfIdentity,
                            consumedControlMessageIDs: consumedControlMessageIDs,
                            windowMessages: Array(windowedSlice),
                            items: updated,
                            lastVisibleIsSelf: prevVisibleIsSelf
                        )
                        return updated
                    }
                    break
                }
            }
        }

        return rebuild(
            contextKey: contextKey,
            windowedSlice: windowedSlice,
            sliceCount: sliceCount,
            consumedControlMessageIDs: consumedControlMessageIDs,
            selfIdentity: selfIdentity,
            isSelf: isSelf
        )
    }

    private func survivingItems(afterDroppingWindowPrefix shift: Int) -> [MessageDisplayItem] {
        guard shift > 0 else { return cachedItems }
        var dropItemCount = 0
        for index in 0..<shift {
            if dropItemCount < cachedItems.count && cachedItems[dropItemCount].message === lastWindowMessages[index] {
                dropItemCount += 1
            }
        }
        guard dropItemCount > 0 else { return cachedItems }
        guard dropItemCount < cachedItems.count else { return [] }
        var surviving = Array(cachedItems[dropItemCount...])
        surviving[0].groupPosition = MessageGroupPosition(
            isFirstInGroup: true,
            isLastInGroup: surviving[0].groupPosition.isLastInGroup
        )
        return surviving
    }

    private func appendIfVisible(
        _ message: BitchatMessage,
        contextKey: String,
        consumedControlMessageIDs: Set<String>,
        isSelf: (BitchatMessage) -> Bool,
        into items: inout [MessageDisplayItem],
        lastVisibleIsSelf: inout Bool?
    ) {
        guard message.content.hasNonWhitespaceContent,
              !consumedControlMessageIDs.contains(message.id) else {
            return
        }
        let currentIsSelf = isSelf(message)
        let isFirst: Bool
        if let prevIndex = items.indices.last, let prevIsSelf = lastVisibleIsSelf {
            let prevItem = items[prevIndex]
            let linked = MessageGroupingPolicy.continuesGroup(
                previous: prevItem.message,
                previousIsSelf: prevIsSelf,
                current: message,
                currentIsSelf: currentIsSelf
            )
            items[prevIndex].groupPosition = MessageGroupPosition(
                isFirstInGroup: prevItem.groupPosition.isFirstInGroup,
                isLastInGroup: !linked
            )
            isFirst = !linked
        } else {
            isFirst = true
        }
        items.append(
            MessageDisplayItem(
                id: "\(contextKey)|\(message.id)",
                message: message,
                groupPosition: MessageGroupPosition(isFirstInGroup: isFirst, isLastInGroup: true)
            )
        )
        lastVisibleIsSelf = currentIsSelf
    }

    private func rebuild(
        contextKey: String,
        windowedSlice: ArraySlice<BitchatMessage>,
        sliceCount: Int,
        consumedControlMessageIDs: Set<String>,
        selfIdentity: SelfIdentity,
        isSelf: (BitchatMessage) -> Bool
    ) -> [MessageDisplayItem] {
        var rebuilt: [MessageDisplayItem] = []
        rebuilt.reserveCapacity(sliceCount)
        var previousVisible: BitchatMessage?
        var previousVisibleIsSelf = false
        var previousIsFirst = true

        for message in windowedSlice {
            guard message.content.hasNonWhitespaceContent,
                  !consumedControlMessageIDs.contains(message.id) else {
                continue
            }
            let currentIsSelf = isSelf(message)
            if let prev = previousVisible {
                let linked = MessageGroupingPolicy.continuesGroup(
                    previous: prev,
                    previousIsSelf: previousVisibleIsSelf,
                    current: message,
                    currentIsSelf: currentIsSelf
                )
                rebuilt.append(
                    MessageDisplayItem(
                        id: "\(contextKey)|\(prev.id)",
                        message: prev,
                        groupPosition: MessageGroupPosition(isFirstInGroup: previousIsFirst, isLastInGroup: !linked)
                    )
                )
                previousIsFirst = !linked
            } else {
                previousIsFirst = true
            }
            previousVisible = message
            previousVisibleIsSelf = currentIsSelf
        }

        if let lastVisible = previousVisible {
            rebuilt.append(
                MessageDisplayItem(
                    id: "\(contextKey)|\(lastVisible.id)",
                    message: lastVisible,
                    groupPosition: MessageGroupPosition(isFirstInGroup: previousIsFirst, isLastInGroup: true)
                )
            )
        }

        let tailIsSelf = previousVisible == nil ? nil : previousVisibleIsSelf
        store(
            contextKey: contextKey,
            selfIdentity: selfIdentity,
            consumedControlMessageIDs: consumedControlMessageIDs,
            windowMessages: Array(windowedSlice),
            items: rebuilt,
            lastVisibleIsSelf: tailIsSelf
        )
        return rebuilt
    }

    private func store(
        contextKey: String,
        selfIdentity: SelfIdentity,
        consumedControlMessageIDs: Set<String>,
        windowMessages: [BitchatMessage],
        items: [MessageDisplayItem],
        lastVisibleIsSelf: Bool?
    ) {
        hasCachedResult = true
        lastContextKey = contextKey
        lastSelfIdentity = selfIdentity
        lastConsumedControlIDs = consumedControlMessageIDs
        lastWindowMessages = windowMessages
        cachedItems = items
        self.lastVisibleIsSelf = lastVisibleIsSelf
    }
}
