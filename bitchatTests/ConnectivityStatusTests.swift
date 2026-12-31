//
// ConnectivityStatusTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CoreBluetooth
import SwiftUI
import Testing
#if os(iOS)
import UIKit
#else
import AppKit
#endif
@testable import bitchat

struct ConnectivityIssueTests {

    @Test("Bluetooth problems outrank tor stall and transient tor states; healthy state shows nothing")
    func resolvePrioritizesBluetoothOverTor() {
        #expect(ConnectivityIssue.resolve(bluetoothState: .poweredOff, torBlocked: true, torTransientStatus: .restarting) == .bluetoothOff)
        #expect(ConnectivityIssue.resolve(bluetoothState: .unauthorized, torBlocked: false, torTransientStatus: .starting) == .bluetoothDenied)
        #expect(ConnectivityIssue.resolve(bluetoothState: .unsupported, torBlocked: false, torTransientStatus: .restarting) == .bluetoothUnsupported)
        #expect(ConnectivityIssue.resolve(bluetoothState: .poweredOn, torBlocked: true, torTransientStatus: .restarting) == .torBlocked)
        #expect(ConnectivityIssue.resolve(bluetoothState: .poweredOn, torBlocked: false, torTransientStatus: .starting) == .torStarting)
        #expect(ConnectivityIssue.resolve(bluetoothState: .poweredOn, torBlocked: false, torTransientStatus: .restarting) == .torRestarting)
        #expect(ConnectivityIssue.resolve(bluetoothState: .poweredOn, torBlocked: false) == nil)
    }

    @Test("A starting radio must not flash a false 'bluetooth is off' banner")
    func resolveStaysQuietWhileRadioIsStarting() {
        #expect(ConnectivityIssue.resolve(bluetoothState: .unknown, torBlocked: false) == nil)
        #expect(ConnectivityIssue.resolve(bluetoothState: .resetting, torBlocked: false) == nil)
        // A tor stall or active reconnect still surfaces once known, even while the radio starts.
        #expect(ConnectivityIssue.resolve(bluetoothState: .unknown, torBlocked: true) == .torBlocked)
        #expect(ConnectivityIssue.resolve(bluetoothState: .unknown, torBlocked: false, torTransientStatus: .restarting) == .torRestarting)
    }

    @Test("Tor-only resolution prefers blocked over transient connecting states")
    func resolveTorOnlyPriority() {
        #expect(ConnectivityIssue.resolveTorOnly(torBlocked: true, torTransientStatus: .restarting) == .torBlocked)
        #expect(ConnectivityIssue.resolveTorOnly(torBlocked: false, torTransientStatus: .starting) == .torStarting)
        #expect(ConnectivityIssue.resolveTorOnly(torBlocked: false, torTransientStatus: .restarting) == .torRestarting)
        #expect(ConnectivityIssue.resolveTorOnly(torBlocked: false, torTransientStatus: nil) == nil)
    }

    @Test("Transient flag distinguishes informational progress states from degraded alerts")
    func transientClassification() {
        #expect(ConnectivityIssue.torStarting.isTransient)
        #expect(ConnectivityIssue.torRestarting.isTransient)
        #expect(!ConnectivityIssue.torBlocked.isTransient)
        #expect(!ConnectivityIssue.bluetoothOff.isTransient)
        #expect(!ConnectivityIssue.bluetoothDenied.isTransient)
        #expect(!ConnectivityIssue.bluetoothUnsupported.isTransient)
        #expect(!ConnectivityIssue.panicWipeBlocked.isTransient)
    }

    @Test("Banner actions route Bluetooth issues to Settings, Tor stalls to retry, and transient states to none")
    func resolveBannerActions() {
        #expect(ConnectivityBannerAction.resolve(for: .bluetoothOff) == .openSettings(.bluetoothPower))
        #expect(ConnectivityBannerAction.resolve(for: .bluetoothDenied) == .openSettings(.bluetooth))
        #expect(ConnectivityBannerAction.resolve(for: .torBlocked) == .retryTor)
        #expect(ConnectivityBannerAction.resolve(for: .torStarting) == .none)
        #expect(ConnectivityBannerAction.resolve(for: .torRestarting) == .none)
        #expect(ConnectivityBannerAction.resolve(for: .bluetoothUnsupported) == .none)
        #expect(ConnectivityBannerAction.resolve(for: .panicWipeBlocked) == .none)
    }

    @Test("Places directory chrome policy and banner strip surface panic-wipe and Tor banners in both Explore and Feed modes")
    @MainActor
    func placesDirectoryChromePolicyResolvesBannersAndTopInset() {
        for mode in PlacesTabMode.allCases {
            #expect(
                PlacesTabSplitPolicy.directoryBannerIssues(
                    for: mode,
                    panicWipeBlocked: false,
                    torBlocked: false,
                    torTransientStatus: nil
                ).isEmpty
            )
            #expect(
                PlacesTabSplitPolicy.directoryBannerIssues(
                    for: mode,
                    panicWipeBlocked: false,
                    torBlocked: false,
                    torTransientStatus: .starting
                ) == [.torStarting]
            )
            #expect(
                PlacesTabSplitPolicy.directoryBannerIssues(
                    for: mode,
                    panicWipeBlocked: false,
                    torBlocked: true,
                    torTransientStatus: .restarting
                ) == [.torBlocked]
            )
            #expect(
                PlacesTabSplitPolicy.directoryBannerIssues(
                    for: mode,
                    panicWipeBlocked: true,
                    torBlocked: true,
                    torTransientStatus: .restarting
                ) == [.panicWipeBlocked, .torBlocked]
            )
        }

        // Liquid Glass overlay uses measured header+banner height (falling back to topBar+10);
        // vertical rail and stacked non-Glass chrome use 0 content-margin inset.
        #expect(
            PlacesTabSplitPolicy.directoryTopContentInset(
                usesVerticalChromeRail: false,
                usesGlassChrome: true,
                measuredTopChromeHeight: nil,
                fallbackTopInset: 54
            ) == 54
        )
        #expect(
            PlacesTabSplitPolicy.directoryTopContentInset(
                usesVerticalChromeRail: false,
                usesGlassChrome: true,
                measuredTopChromeHeight: 86,
                fallbackTopInset: 54
            ) == 86
        )
        #expect(
            PlacesTabSplitPolicy.directoryTopContentInset(
                usesVerticalChromeRail: true,
                usesGlassChrome: true,
                measuredTopChromeHeight: 86,
                fallbackTopInset: 54
            ) == 0
        )
        #expect(
            PlacesTabSplitPolicy.directoryTopContentInset(
                usesVerticalChromeRail: false,
                usesGlassChrome: false,
                measuredTopChromeHeight: 86,
                fallbackTopInset: 54
            ) == 0
        )

        func measuredHeight(mode: PlacesTabMode, panic: Bool, blocked: Bool, transient: TorTransientStatus?) -> CGFloat {
            let view = PlacesDirectoryBannersView(
                mode: mode,
                panicWipeBlocked: panic,
                torBlocked: blocked,
                torTransientStatus: transient
            )
            .frame(width: 390)
            #if os(iOS)
            return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 390, height: 400)).height
            #else
            let host = NSHostingView(rootView: view)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
            #endif
        }

        #expect(measuredHeight(mode: .feed, panic: false, blocked: false, transient: nil) == 0)
        let feedTransientHeight = measuredHeight(mode: .feed, panic: false, blocked: false, transient: .restarting)
        let exploreTransientHeight = measuredHeight(mode: .explore, panic: false, blocked: false, transient: .restarting)
        #expect(feedTransientHeight > 0)
        #expect(feedTransientHeight == exploreTransientHeight)

        let feedStackedHeight = measuredHeight(mode: .feed, panic: true, blocked: true, transient: .restarting)
        #expect(feedStackedHeight > feedTransientHeight)
    }
}
