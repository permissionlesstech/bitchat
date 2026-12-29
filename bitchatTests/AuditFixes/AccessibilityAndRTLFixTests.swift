//
// AccessibilityAndRTLFixTests.swift
// bitchatTests
//
// Regression tests for M31 (Accessibility, Dynamic Type, Matrix Dark contrast,
// Cashu multi-unit display), M32 (RTL chevrons, RTL slide-to-cancel gestures,
// PlacesTab split-layout & banner, MessageRowView group Mention/DM, AppInfo
// legend icons), and M34 (README / PRIVACY_POLICY / WHITEPAPER accuracy).
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CoreLocation
import Foundation
import SwiftUI
import XCTest
@testable import bitchat

final class AccessibilityAndRTLFixTests: XCTestCase {
    private static let repoRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // AuditFixes
        .deletingLastPathComponent() // bitchatTests
        .deletingLastPathComponent() // repo root

    // MARK: - M32: RTL Voice Slide-to-Cancel Gesture Math

    func test_voiceSlideCancelGestureLTRCancelsWhenDraggingLeft() {
        XCTAssertEqual(
            VoiceSlideCancelGesture.signedCancelTranslation(translationWidth: -70, layoutDirection: .leftToRight),
            -70
        )
        XCTAssertTrue(
            VoiceSlideCancelGesture.shouldCancel(
                translationWidth: -68,
                threshold: VoiceSlideCancelGesture.composerCancelThreshold,
                layoutDirection: .leftToRight
            )
        )
        XCTAssertFalse(
            VoiceSlideCancelGesture.shouldCancel(
                translationWidth: -67.9,
                threshold: VoiceSlideCancelGesture.composerCancelThreshold,
                layoutDirection: .leftToRight
            )
        )
        XCTAssertFalse(
            VoiceSlideCancelGesture.shouldCancel(
                translationWidth: 100,
                threshold: VoiceSlideCancelGesture.composerCancelThreshold,
                layoutDirection: .leftToRight
            ),
            "Dragging right in LTR must not trigger slide-to-cancel"
        )
        XCTAssertTrue(
            VoiceSlideCancelGesture.shouldCancel(
                translationWidth: -72,
                threshold: VoiceSlideCancelGesture.walkieCancelThreshold,
                layoutDirection: .leftToRight
            )
        )
    }

    func test_voiceSlideCancelGestureRTLCancelsWhenDraggingRight() {
        XCTAssertEqual(
            VoiceSlideCancelGesture.signedCancelTranslation(translationWidth: 70, layoutDirection: .rightToLeft),
            -70
        )
        XCTAssertTrue(
            VoiceSlideCancelGesture.shouldCancel(
                translationWidth: 68,
                threshold: VoiceSlideCancelGesture.composerCancelThreshold,
                layoutDirection: .rightToLeft
            ),
            "Dragging right past threshold in RTL must cancel"
        )
        XCTAssertFalse(
            VoiceSlideCancelGesture.shouldCancel(
                translationWidth: 67.9,
                threshold: VoiceSlideCancelGesture.composerCancelThreshold,
                layoutDirection: .rightToLeft
            )
        )
        XCTAssertFalse(
            VoiceSlideCancelGesture.shouldCancel(
                translationWidth: -100,
                threshold: VoiceSlideCancelGesture.composerCancelThreshold,
                layoutDirection: .rightToLeft
            ),
            "Dragging left in RTL must not trigger slide-to-cancel"
        )
        XCTAssertTrue(
            VoiceSlideCancelGesture.shouldCancel(
                translationWidth: 72,
                threshold: VoiceSlideCancelGesture.walkieCancelThreshold,
                layoutDirection: .rightToLeft
            )
        )
        XCTAssertFalse(
            VoiceSlideCancelGesture.shouldCancel(
                translationWidth: -72,
                threshold: VoiceSlideCancelGesture.walkieCancelThreshold,
                layoutDirection: .rightToLeft
            )
        )
    }

    func test_voiceSlideCancelVisualOffsetTracksCancelDirectionAndClamps() {
        // LTR: dragging left yields negative offset, clamped to -maxMagnitude.
        XCTAssertEqual(
            VoiceSlideCancelGesture.visualDragOffsetX(
                translationWidth: -40,
                damping: 0.35,
                maxMagnitude: 24,
                layoutDirection: .leftToRight
            ),
            -14,
            accuracy: 0.001
        )
        XCTAssertEqual(
            VoiceSlideCancelGesture.visualDragOffsetX(
                translationWidth: -200,
                damping: 0.35,
                maxMagnitude: 24,
                layoutDirection: .leftToRight
            ),
            -24,
            accuracy: 0.001
        )
        XCTAssertEqual(
            VoiceSlideCancelGesture.visualDragOffsetX(
                translationWidth: 50,
                damping: 0.35,
                maxMagnitude: 24,
                layoutDirection: .leftToRight
            ),
            0,
            accuracy: 0.001
        )

        // RTL: dragging right yields positive offset, clamped to +maxMagnitude.
        XCTAssertEqual(
            VoiceSlideCancelGesture.visualDragOffsetX(
                translationWidth: 40,
                damping: 0.25,
                maxMagnitude: 28,
                layoutDirection: .rightToLeft
            ),
            10,
            accuracy: 0.001
        )
        XCTAssertEqual(
            VoiceSlideCancelGesture.visualDragOffsetX(
                translationWidth: 200,
                damping: 0.25,
                maxMagnitude: 28,
                layoutDirection: .rightToLeft
            ),
            28,
            accuracy: 0.001
        )
        XCTAssertEqual(
            VoiceSlideCancelGesture.visualDragOffsetX(
                translationWidth: -50,
                damping: 0.25,
                maxMagnitude: 28,
                layoutDirection: .rightToLeft
            ),
            0,
            accuracy: 0.001
        )
    }

    func test_voiceSlideCancelDirectionalHintMirrorsArrowInRTL() {
        XCTAssertEqual(
            VoiceSlideCancelGesture.directionalHint("← Slide to cancel", layoutDirection: .leftToRight),
            "← Slide to cancel"
        )
        XCTAssertEqual(
            VoiceSlideCancelGesture.directionalHint("← اسحب للإلغاء", layoutDirection: .rightToLeft),
            "→ اسحب للإلغاء"
        )
    }

    // MARK: - M31: PaymentChipView Accessibility State Summaries

    @MainActor
    func test_paymentChipAccessibilityTextIncludesClaimedPendingAndErrorStates() {
        let claimable = PaymentChipView.buildAccessibilityText(
            typeLabel: "Cashu",
            primaryLabel: "500 sat · mint.example.com",
            memo: "coffee",
            isClaiming: false,
            claimStatus: nil,
            claimError: nil,
            isAlreadyClaimed: false,
            isPendingOfflineSwap: false,
            isClaimableCashu: true
        )
        XCTAssertTrue(claimable.contains("500 sat · mint.example.com"))
        XCTAssertTrue(claimable.contains("coffee"))
        XCTAssertTrue(claimable.contains(String(localized: "cashu.chip.claim_action", defaultValue: "Claim")))

        let claiming = PaymentChipView.buildAccessibilityText(
            typeLabel: "Cashu",
            primaryLabel: "500 sat",
            memo: nil,
            isClaiming: true,
            claimStatus: nil,
            claimError: nil,
            isAlreadyClaimed: false,
            isPendingOfflineSwap: false,
            isClaimableCashu: true
        )
        XCTAssertTrue(claiming.contains("Claiming"))

        let claimedOnline = PaymentChipView.buildAccessibilityText(
            typeLabel: "Cashu",
            primaryLabel: "500 sat",
            memo: nil,
            isClaiming: false,
            claimStatus: "Claimed 500 sat",
            claimError: nil,
            isAlreadyClaimed: true,
            isPendingOfflineSwap: false,
            isClaimableCashu: true
        )
        XCTAssertTrue(claimedOnline.contains("Claimed 500 sat"))

        let alreadyClaimed = PaymentChipView.buildAccessibilityText(
            typeLabel: "Cashu",
            primaryLabel: "500 sat",
            memo: nil,
            isClaiming: false,
            claimStatus: nil,
            claimError: nil,
            isAlreadyClaimed: true,
            isPendingOfflineSwap: false,
            isClaimableCashu: true
        )
        XCTAssertTrue(alreadyClaimed.contains(String(localized: "cashu.chip.claimed", defaultValue: "Claimed in pocket wallet")))

        let pendingOffline = PaymentChipView.buildAccessibilityText(
            typeLabel: "Cashu",
            primaryLabel: "500 sat",
            memo: nil,
            isClaiming: false,
            claimStatus: nil,
            claimError: nil,
            isAlreadyClaimed: true,
            isPendingOfflineSwap: true,
            isClaimableCashu: true
        )
        XCTAssertTrue(pendingOffline.contains("pending swap"))

        let errorState = PaymentChipView.buildAccessibilityText(
            typeLabel: "Cashu",
            primaryLabel: "500 sat",
            memo: nil,
            isClaiming: false,
            claimStatus: nil,
            claimError: "Mint unreachable",
            isAlreadyClaimed: false,
            isPendingOfflineSwap: false,
            isClaimableCashu: true
        )
        XCTAssertTrue(errorState.contains("Error: Mint unreachable"))

        let lightning = PaymentChipView.buildAccessibilityText(
            typeLabel: "Lightning",
            primaryLabel: "Lightning invoice",
            memo: nil,
            isClaiming: false,
            claimStatus: nil,
            claimError: nil,
            isAlreadyClaimed: false,
            isPendingOfflineSwap: false,
            isClaimableCashu: false
        )
        XCTAssertEqual(lightning, "Lightning: Lightning invoice")
    }

    // MARK: - M31: CashuWalletSheetView Multi-Unit Formatting

    @MainActor
    func test_cashuWalletBalanceSummariesShowAllNonZeroCurrencyUnits() {
        // Empty wallet defaults cleanly to 0 sat.
        let empty = CashuWalletSheetView.balanceSummaries(spendableByUnit: [:], pendingByUnit: [:])
        XCTAssertEqual(empty, [CashuWalletSheetView.UnitBalanceSummary(unit: "sat", spendable: 0, pendingOffline: 0)])
        XCTAssertEqual(CashuWalletSheetView.formattedSpendableSummary(spendableByUnit: [:]), "0 sat")

        // Non-sat only wallet shows that unit rather than hiding it behind "0 sat".
        let usdOnly = CashuWalletSheetView.balanceSummaries(spendableByUnit: ["usd": 250], pendingByUnit: [:])
        XCTAssertEqual(usdOnly, [CashuWalletSheetView.UnitBalanceSummary(unit: "usd", spendable: 250, pendingOffline: 0)])
        XCTAssertEqual(CashuWalletSheetView.formattedSpendableSummary(spendableByUnit: ["usd": 250]), "250 usd")

        // Multi-unit wallet puts "sat" first and remaining non-zero units alphabetically.
        let multi = CashuWalletSheetView.balanceSummaries(
            spendableByUnit: ["usd": 12, "sat": 500, "eur": 8, "msat": 0],
            pendingByUnit: ["usd": 5, "btc": 0]
        )
        XCTAssertEqual(
            multi,
            [
                CashuWalletSheetView.UnitBalanceSummary(unit: "sat", spendable: 500, pendingOffline: 0),
                CashuWalletSheetView.UnitBalanceSummary(unit: "eur", spendable: 8, pendingOffline: 0),
                CashuWalletSheetView.UnitBalanceSummary(unit: "usd", spendable: 12, pendingOffline: 5)
            ]
        )
        XCTAssertEqual(
            CashuWalletSheetView.formattedSpendableSummary(
                spendableByUnit: ["usd": 12, "sat": 500, "eur": 8],
                pendingByUnit: ["usd": 5]
            ),
            "500 sat · 8 eur · 12 usd"
        )

        // Pending-only multi-unit wallet still tracks offline units.
        let pendingOnly = CashuWalletSheetView.balanceSummaries(
            spendableByUnit: [:],
            pendingByUnit: ["eur": 42]
        )
        XCTAssertEqual(pendingOnly, [CashuWalletSheetView.UnitBalanceSummary(unit: "eur", spendable: 0, pendingOffline: 42)])
    }

    // MARK: - M31: WaveformView VoiceOver Scrubbing

    @MainActor
    func test_waveformViewAccessibilityScrubbingIncrementsDecrementsAndClamps() {
        XCTAssertEqual(
            WaveformView.adjustedProgress(current: 0.4, direction: .increment),
            0.5,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            WaveformView.adjustedProgress(current: 0.95, direction: .increment),
            1.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            WaveformView.adjustedProgress(current: 0.4, direction: .decrement),
            0.3,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            WaveformView.adjustedProgress(current: 0.05, direction: .decrement),
            0.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(WaveformView.accessibilityPercentageText(for: -0.2), "0%")
        XCTAssertEqual(WaveformView.accessibilityPercentageText(for: 0.456), "46%")
        XCTAssertEqual(WaveformView.accessibilityPercentageText(for: 1.4), "100%")
    }

    // MARK: - M31: ChatsInboxView Combined Row Accessibility Label

    @MainActor
    func test_chatsInboxAccessibilityDescriptionIncludesAllRowStates() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let row = InboxChatRow(
            peerID: PeerID(groupID: Data((0..<16).map(UInt8.init))),
            pinKey: "group:abc",
            displayName: "Field Crew",
            subtitle: "Meet at north gate",
            lastActivity: now.addingTimeInterval(-120),
            hasUnread: true,
            isPinned: true,
            isMuted: true,
            isGroup: true,
            memberCount: 5,
            isFavorite: false,
            reachability: .group,
            disappearingTimer: .hours24
        )

        let description = ChatsInboxView.accessibilityDescription(for: row, relativeTo: now)
        XCTAssertTrue(description.contains("Field Crew"))
        XCTAssertTrue(description.contains("5"))
        XCTAssertTrue(description.contains("Meet at north gate"))
        XCTAssertTrue(description.contains(String(localized: "encryption.status.secured")))
        XCTAssertTrue(description.contains(String(localized: "mesh_peers.state.unread")))
        XCTAssertTrue(description.contains("Pinned"))
        XCTAssertTrue(description.contains(String(localized: "walkie.action.muted", defaultValue: "Muted")))
        XCTAssertTrue(description.contains(DisappearingTimer.hours24.displayName))
    }

    // MARK: - M31: CrewRadarSheetView Canvas Accessibility Summary

    @MainActor
    func test_crewRadarAccessibilitySummaryDescribesEmptyAndActivePins() {
        let group = BitchatGroup(
            groupID: Data(repeating: 0x31, count: 16),
            name: "crew",
            epoch: 1,
            members: ["fp-me", "fp-alice"].map {
                GroupMember(fingerprint: $0, signingKey: Data(repeating: 1, count: 32), nickname: "alice")
            },
            creatorFingerprint: "fp-me"
        )
        let me = CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194)
        func summary(pins: [CrewMemberPin], ownPosition: CLLocationCoordinate2D?) -> String {
            CrewRadarScene(group: group, ownFingerprint: "fp-me", pins: pins, ownPosition: ownPosition)
                .accessibilitySummary(heading: nil)
        }
        let emptySummary = summary(pins: [], ownPosition: me)
        XCTAssertTrue(emptySummary.contains(CrewRadarText.title))
        XCTAssertTrue(emptySummary.contains(CrewRadarText.noPins))

        let now = Date()
        let pin = CrewMemberPin(
            memberFingerprint: "fp-alice",
            nickname: "alice",
            location: CrewLocationBeacon(latitude: 37.7850, longitude: -122.4094),
            locationExpiresAt: now.addingTimeInterval(600),
            checkIn: CrewCheckInPayload(status: .sos, batteryPercent: 18),
            checkInExpiresAt: now.addingTimeInterval(600),
            updatedAt: now
        )
        let activeSummary = summary(pins: [pin], ownPosition: me)
        XCTAssertTrue(activeSummary.contains("alice"))
        XCTAssertTrue(activeSummary.contains(CrewRadarText.direction(45)))
        XCTAssertTrue(activeSummary.contains(CrewRadarText.status(.sos)))

        let noOwnFixSummary = summary(pins: [pin], ownPosition: nil)
        XCTAssertTrue(noOwnFixSummary.contains("Distances from alice"))
    }

    // MARK: - M32: PlacesTab Split Policy, Group Mention/DM Consistency, Legend Icons

    func test_placesTabSplitPolicyHidesModalGlobeWhenEmbeddedGlobeVisible() {
        XCTAssertFalse(
            PlacesTabSplitPolicy.showsModalGlobeButton(
                isSplitLayout: true,
                hasSplitLayout: true,
                hasActiveLocationChannel: false
            )
        )
        XCTAssertTrue(
            PlacesTabSplitPolicy.showsModalGlobeButton(
                isSplitLayout: false,
                hasSplitLayout: false,
                hasActiveLocationChannel: false
            )
        )
    }

    func test_messageRowShowsMentionAndDMActionsForPublicAndGroupChatsOnly() {
        let groupPeer = PeerID(groupID: Data((0..<16).map(UInt8.init)))
        let dmPeer = PeerID(str: "0102030405060708")

        XCTAssertTrue(MessageRowView.showsMentionAndDMActions(privatePeer: nil))
        XCTAssertTrue(MessageRowView.showsMentionAndDMActions(privatePeer: groupPeer))
        XCTAssertFalse(MessageRowView.showsMentionAndDMActions(privatePeer: dmPeer))
    }

    @MainActor
    func test_appInfoLegendUsesCurrentOfflineAndUnreadIconsWithoutDuplicates() {
        let icons = AppInfoView.Strings.Legend.items.map(\.icon)
        XCTAssertEqual(icons.count, Set(icons).count, "Legend icon IDs must stay unique for SwiftUI ForEach")
        XCTAssertTrue(icons.contains("antenna.radiowaves.left.and.right.slash"))
        XCTAssertFalse(icons.contains("person"))
        XCTAssertTrue(icons.contains("circle.fill"))
        XCTAssertFalse(icons.contains("envelope.fill"))
    }

    // MARK: - M31 / M32 Source-Level Regression Guards

    func test_allDirectionalChevronsFlipForRightToLeftLayoutDirection() throws {
        let filesToCheck = [
            "bitchat/Views/ContentHeaderView.swift",
            "bitchat/Views/PrivateChatSheetView.swift",
            "bitchat/Views/AppInfoView.swift",
            "bitchat/Views/AppInfo/AppInfoSettingsPane.swift",
            "bitchat/Views/ChatsInboxView.swift",
            "bitchat/Views/ContactDetailSheet.swift",
            "bitchat/Views/ContactDetailSheet+Sections.swift",
            "bitchat/Views/GeohashPeopleList.swift",
            "bitchat/Views/GroupChatList.swift",
            "bitchat/Views/HomeFeedView.swift",
            "bitchat/Views/MeshPeerList.swift",
            "bitchat/Views/PlacesTabView.swift",
            "bitchat/Views/RecentChatList.swift"
        ]

        let chevronPattern = try NSRegularExpression(pattern: #"Image\(systemName:\s*"chevron\.(left|right)""#)
        var missingFlip: [String] = []

        for relativePath in filesToCheck {
            let source = try String(
                contentsOf: Self.repoRoot.appendingPathComponent(relativePath),
                encoding: .utf8
            )
            let lines = source.components(separatedBy: "\n")
            let range = NSRange(source.startIndex..., in: source)
            chevronPattern.enumerateMatches(in: source, range: range) { match, _, _ in
                guard let match,
                      let matchRange = Range(match.range, in: source)
                else { return }
                let lineIndex = source[source.startIndex..<matchRange.lowerBound].count(where: { $0 == "\n" })
                let windowEnd = min(lines.count, lineIndex + 5)
                let window = lines[lineIndex..<windowEnd].joined(separator: "\n")
                if !window.contains(".flipsForRightToLeftLayoutDirection(true)") {
                    missingFlip.append("\(relativePath):\(lineIndex + 1)")
                }
            }
        }

        XCTAssertTrue(
            missingFlip.isEmpty,
            "Directional chevrons missing .flipsForRightToLeftLayoutDirection(true): \(missingFlip.joined(separator: ", "))"
        )
    }

    func test_floatingTopBarInsetsUseScaledMetricInsteadOfFixedBarHeight() throws {
        let filesToCheck = [
            "bitchat/Views/ChatsInboxView.swift",
            "bitchat/Views/PlacesTabView.swift",
            "bitchat/Views/AppInfoView.swift",
            "bitchat/Views/DuoSplitComponents.swift"
        ]

        for relativePath in filesToCheck {
            let source = try String(
                contentsOf: Self.repoRoot.appendingPathComponent(relativePath),
                encoding: .utf8
            )
            XCTAssertTrue(
                source.contains("@ScaledMetric(relativeTo: .body)"),
                "\(relativePath) must scale floating top-bar insets with @ScaledMetric(relativeTo: .body)"
            )
            XCTAssertFalse(
                source.contains("ChromeMetrics.barHeight + 10"),
                "\(relativePath) must not use a fixed ChromeMetrics.barHeight + 10 top inset"
            )
        }
    }

    func test_viewsUseDynamicTypeHelpersInsteadOfFixedSystemFonts() throws {
        let viewsRoot = Self.repoRoot.appendingPathComponent("bitchat/Views")
        let enumerator = FileManager.default.enumerator(
            at: viewsRoot,
            includingPropertiesForKeys: nil
        )
        // Only the 3D-projected Canvas globe renderer computes point sizes
        // geometrically from the globe projection radius (with halo `size * 0.09`).
        let allowedGeometricExceptions: Set<String> = ["GlobeRenderer.swift"]
        var offenders: [String] = []

        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "swift",
                  !allowedGeometricExceptions.contains(url.lastPathComponent) else { continue }
            let source = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in source.components(separatedBy: .newlines).enumerated() {
                if line.contains(".font(.system(size:") {
                    let relative = url.path.replacingOccurrences(of: Self.repoRoot.path + "/", with: "")
                    offenders.append("\(relative):\(index + 1)")
                }
            }
        }

        XCTAssertTrue(
            offenders.isEmpty,
            "Views should use Dynamic Type `.font(.bitchatSystem(size: ...))` or `.bitchatFont(size: ...)` instead of fixed `.font(.system(size: ...)`: \(offenders.joined(separator: ", "))"
        )
    }

    func test_primaryInteractiveControlsExposeStableAccessibilityIdentifiers() throws {
        let expectedIdentifiersByFile: [(String, [String])] = [
            ("bitchat/Views/ContentView.swift", [
                "bitchat.root.container",
                "bitchat.nav.tab.chats",
                "bitchat.nav.tab.nearby",
                "bitchat.nav.tab.places",
                "bitchat.nav.tab.settings"
            ]),
            ("bitchat/Views/ContentHeaderView.swift", [
                "bitchat.header.bar",
                "bitchat.header.back",
                "bitchat.header.people",
                "bitchat.header.search"
            ]),
            ("bitchat/Views/ContentComposerView.swift", [
                "bitchat.composer.input",
                "bitchat.composer.send",
                "bitchat.composer.attach",
                "bitchat.composer.voice_hold"
            ]),
            ("bitchat/Views/MessageListView.swift", [
                "bitchat.messages.list",
                "bitchat.messages.scroll_to_bottom"
            ]),
            ("bitchat/Views/AppInfoView.swift", [
                "bitchat.settings.pane_picker"
            ]),
            ("bitchat/Views/AppInfo/AppInfoSettingsPane.swift", [
                "bitchat.settings.privacy_mode",
                "bitchat.settings.panic_wipe"
            ]),
            ("bitchat/Views/ContentSheetViews.swift", [
                "bitchat.peers.list",
                "bitchat.peers.verify_qr"
            ]),
            ("bitchat/Views/MeshPeerList.swift", [
                "bitchat.peers.mesh_row.",
                "bitchat.peers.mesh_info."
            ]),
            ("bitchat/Views/OnboardingSheetView.swift", [
                "bitchat.onboarding.nickname",
                "bitchat.onboarding.mode.",
                "bitchat.onboarding.get_started",
                "bitchat.onboarding.add_friend"
            ])
        ]

        for (relativePath, identifiers) in expectedIdentifiersByFile {
            let source = try String(
                contentsOf: Self.repoRoot.appendingPathComponent(relativePath),
                encoding: .utf8
            )
            for identifier in identifiers {
                XCTAssertTrue(
                    source.contains(identifier),
                    "\(relativePath) is missing accessibilityIdentifier \"\(identifier)\""
                )
            }
        }
    }

    func test_auditedUIBugsRemainFixed() throws {
        let voiceNoteSource = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("bitchat/Views/Media/VoiceNoteView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(
            voiceNoteSource.contains("loadGeneration"),
            "VoiceNoteView must guard async WaveformCache callbacks with a monotonic loadGeneration"
        )

        for relativePath in ["bitchat/Views/AppInfoView.swift", "bitchat/Views/AppInfo/AppInfoSettingsPane.swift"] {
            let appInfoSource = try String(
                contentsOf: Self.repoRoot.appendingPathComponent(relativePath),
                encoding: .utf8
            )
            XCTAssertFalse(
                appInfoSource.contains("GroupStore(keychain:"),
                "\(relativePath) must not construct a throwaway GroupStore inline inside a SwiftUI view body"
            )
        }

        let textMessageSource = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("bitchat/Views/Components/TextMessageView.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(
            textMessageSource.contains("expandedMessageIDs"),
            "TextMessageView should track per-row expansion with a Bool instead of a redundant Set<String>"
        )
        XCTAssertTrue(
            textMessageSource.contains("@State private var isExpanded = false"),
            "TextMessageView must keep scalar @State private var isExpanded"
        )
    }
}
