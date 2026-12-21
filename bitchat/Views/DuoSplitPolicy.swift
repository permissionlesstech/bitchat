//
// DuoSplitPolicy.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import SwiftUI

/// Trailing pane modes for the Nearby Live Mesh Cockpit on iPhone Duo.
enum NearbyCockpitMode: String, CaseIterable, Identifiable {
    case peers
    case topology
    case walkieTalkie

    var id: String { rawValue }
}

/// Pure decision policy separating user-initiated people-sheet dismissals from
/// layout-driven dismissals (unfolding into book split mode) and scene/alert
/// reconciliation, so folding/unfolding never drops an open DM.
enum PeopleSheetPresentationPolicy {
    static func shouldPresentPeopleSheet(
        isSplitLayout: Bool,
        showWalkieTalkieSheet: Bool,
        isRootImagePreviewPresented: Bool = false,
        showSidebar: Bool,
        selectedPrivatePeerID: PeerID?
    ) -> Bool {
        guard !isSplitLayout, !showWalkieTalkieSheet, !isRootImagePreviewPresented else { return false }
        return showSidebar || selectedPrivatePeerID != nil
    }

    static func shouldEndConversationOnSheetDismiss(
        scenePhase: ScenePhase,
        isBluetoothAlertPresented: Bool,
        isVoiceAlertPresented: Bool,
        isShareImportAlertPresented: Bool = false,
        isSplitLayout: Bool
    ) -> Bool {
        guard !isSplitLayout else { return false }
        return scenePhase == .active
            && !isBluetoothAlertPresented
            && !isVoiceAlertPresented
            && !isShareImportAlertPresented
    }

    /// Clearing the contact-detail target when the people/DM sheet dismisses
    /// prevents a swipe-down dismissal from falling through to the root sheet
    /// presentation. Unfolding into split layout keeps the inline DM open.
    static func shouldClearContactDetailOnPeopleSheetDismiss(
        scenePhase: ScenePhase,
        isBluetoothAlertPresented: Bool,
        isVoiceAlertPresented: Bool,
        isShareImportAlertPresented: Bool = false,
        isSplitLayout: Bool,
        selectedPrivatePeerID: PeerID?
    ) -> Bool {
        guard !isSplitLayout else { return false }
        return shouldEndConversationOnSheetDismiss(
            scenePhase: scenePhase,
            isBluetoothAlertPresented: isBluetoothAlertPresented,
            isVoiceAlertPresented: isVoiceAlertPresented,
            isShareImportAlertPresented: isShareImportAlertPresented,
            isSplitLayout: isSplitLayout
        ) || selectedPrivatePeerID == nil
    }

    static func shouldPresentRootContactDetailSheet(
        showingContactFor: PeerID?,
        isPeopleSheetPresented: Bool,
        showWalkieTalkieSheet: Bool,
        showPlacePeopleSheet: Bool = false
    ) -> Bool {
        showingContactFor != nil
            && !isPeopleSheetPresented
            && !showWalkieTalkieSheet
            && !showPlacePeopleSheet
    }
}

/// Pure transition rules governing fold/unfold, tab switches, and GeoDM scope
/// safety in BitChat 2.1's tab-native master-detail Duo layout.
enum SplitTransitionPolicy {
    /// Sidebar sheet flag after transitioning between compact and book split.
    /// Entering split always clears `showSidebar`; folding back to compact
    /// keeps `showSidebar = false` so folding from Nearby Peers stays on
    /// `#mesh` instead of popping a sheet, while an open DM automatically
    /// re-presents via `selectedPrivatePeerID != nil`.
    static func showSidebarAfterLayoutChange(
        toSplit: Bool,
        selectedPrivatePeerID: PeerID?
    ) -> Bool {
        // Entering split always clears the compact sidebar sheet; folding back
        // to compact keeps `showSidebar = false` so Nearby Peers doesn't pop an
        // unrequested sheet, while an open DM re-presents via selectedPrivatePeerID.
        return toSplit ? false : (selectedPrivatePeerID == nil ? false : false)
    }

    /// Switching root tabs while unfolded clears an open DM so each tab opens
    /// cleanly in its own master-detail pair (Chats, Nearby Cockpit, Places
    /// Globe/Town Square, Settings).
    static func shouldClearPrivateConversationOnTabSwitch(
        isSplitLayout: Bool,
        from oldTab: AppRootTab,
        to newTab: AppRootTab,
        selectedPrivatePeerID: PeerID?
    ) -> Bool {
        guard isSplitLayout, oldTab != newTab, selectedPrivatePeerID != nil else {
            return false
        }
        return true
    }

    /// Selecting a different Place in the Places leading pane while a GeoDM is
    /// open auto-closes the GeoDM so replies never sign under the wrong
    /// geohash identity.
    static func shouldCloseGeoDMOnPlaceChange(
        oldGeohash: String?,
        newGeohash: String?,
        selectedPrivatePeerID: PeerID?
    ) -> Bool {
        guard let peer = selectedPrivatePeerID, peer.isGeoDM else { return false }
        return oldGeohash?.lowercased() != newGeohash?.lowercased()
    }
}
