//
// PushExtensionsMediaFixTests.swift
// bitchatTests
//
// Regression tests for full-app audit fixes across NSE notification filtering,
// canonical `dm-` thread identifiers, `[reply:...]` preview sanitization,
// Share Extension URL/title/attachment handling, ChaCha20-Poly1305 sealed
// `SharedContentStore` + Stealth/RAM-only retention, `ImageUtils` pixel scaling
// & source pixel bounds, `PushWakeupService` post-panic clearnet block, and
// `SystemPTTChannelManager` channel cache cleanup.
//

import BitFoundation
import CryptoKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import UserNotifications
#if os(iOS)
import UIKit
#endif
@testable import bitchat

@Suite("Audit Fixes — Push, Extensions, SharedContent & Media", .serialized)
struct PushExtensionsMediaFixTests {

    // MARK: - H6: NSE Entitlements, Empty Suppression Content & `gw_oversized` Quiet Fallback

    @Test("H6: NSE entitlements plists parse cleanly with filtering on shipping and non-filtering fallback for Local.xcconfig")
    func nseEntitlementsIncludeSharedGroups() throws {
        let sourceFile = URL(fileURLWithPath: #filePath)
        let repoRoot = sourceFile
            .deletingLastPathComponent() // AuditFixes
            .deletingLastPathComponent() // bitchatTests
            .deletingLastPathComponent() // repo root
        let nseDir = repoRoot.appendingPathComponent("bitchatNotificationServiceExtension")

        let shippingData = try Data(contentsOf: nseDir.appendingPathComponent("bitchatNotificationServiceExtension.entitlements"))
        let shippingPlist = try #require(
            PropertyListSerialization.propertyList(from: shippingData, format: nil) as? [String: Any]
        )
        #expect(shippingPlist["com.apple.security.application-groups"] as? [String] == ["$(APP_GROUP_ID)"])
        #expect(shippingPlist["keychain-access-groups"] as? [String] == ["$(AppIdentifierPrefix)$(PUSH_KEYCHAIN_GROUP)"])
        #expect(shippingPlist["com.apple.developer.usernotifications.filtering"] as? Bool == true)

        let localData = try Data(contentsOf: nseDir.appendingPathComponent("bitchatNotificationServiceExtension-Local.entitlements"))
        let localPlist = try #require(
            PropertyListSerialization.propertyList(from: localData, format: nil) as? [String: Any]
        )
        #expect(localPlist["com.apple.security.application-groups"] as? [String] == ["$(APP_GROUP_ID)"])
        #expect(localPlist["keychain-access-groups"] as? [String] == ["$(AppIdentifierPrefix)$(PUSH_KEYCHAIN_GROUP)"])
        #expect(localPlist["com.apple.developer.usernotifications.filtering"] == nil)
    }

    @Test("H6: NotificationServiceProcessor.deliveryContent returns genuinely empty UNNotificationContent when suppressed and quiet passive fallback on gw_oversized")
    func nseDeliveryContentEmptyOnSuppressAndPassiveOnOversized() throws {
        let sender = try NostrIdentity.generate()
        let muted = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let now = Date()

        let suite = TestEnvironment.scratchSuiteName("nse-h6")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: recipient.privateKey,
            hideMessagePreviews: false,
            persistPrivateHistory: false,
            peerNames: [sender.publicKeyHex.lowercased(): "Alice"],
            peerIDs: [sender.publicKeyHex.lowercased(): "0123456789abcdef"],
            blockedPubkeys: [],
            mutedPubkeys: [muted.publicKeyHex.lowercased()],
            in: defaults
        )

        // 1. Muted sender -> `deliveryContent` returns a brand-new empty `UNNotificationContent()`
        //    (no aps/userInfo/title/body/threadIdentifier) so iOS suppresses background remote alerts.
        let mutedWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "Muted ping",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: muted
        )
        let mutedMutable = UNMutableNotificationContent()
        mutedMutable.title = "bitchat"
        mutedMutable.body = "New private message"
        mutedMutable.sound = .default
        mutedMutable.interruptionLevel = .timeSensitive
        mutedMutable.userInfo = [
            "aps": ["alert": ["title": "bitchat", "body": "New private message"], "mutable-content": 1],
            "event_id": mutedWrap.id,
            "gw": ["p": mutedWrap.pubkey, "c": mutedWrap.content]
        ]
        _ = NotificationServiceProcessor.process(
            content: mutedMutable,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now
        )
        #expect(NotificationServiceProcessor.shouldSuppressNotification(mutedMutable))
        let suppressed = NotificationServiceProcessor.deliveryContent(for: mutedMutable)
        #expect(suppressed !== mutedMutable)
        #expect(suppressed.title.isEmpty)
        #expect(suppressed.subtitle.isEmpty)
        #expect(suppressed.body.isEmpty)
        #expect(suppressed.sound == nil)
        #expect(suppressed.badge == nil)
        #expect(suppressed.threadIdentifier.isEmpty)
        #expect(suppressed.userInfo.isEmpty)

        // 2. Normal unmuted DM -> `deliveryContent` returns the decrypted mutable content.
        let aliceWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "Hello!",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let aliceMutable = UNMutableNotificationContent()
        aliceMutable.userInfo = [
            "event_id": aliceWrap.id,
            "gw": ["p": aliceWrap.pubkey, "c": aliceWrap.content]
        ]
        _ = NotificationServiceProcessor.process(
            content: aliceMutable,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now
        )
        #expect(!NotificationServiceProcessor.shouldSuppressNotification(aliceMutable))
        let delivered = NotificationServiceProcessor.deliveryContent(for: aliceMutable)
        #expect(delivered === aliceMutable)
        #expect(delivered.title == "Alice")
        #expect(delivered.body == "Hello!")

        // 3. `gw_oversized: true` (when >4KB gift wrap had `gw` stripped by gateway)
        //    downgrades to passive silent delivery and strips `gw_oversized` from userInfo.
        let oversizedMutable = UNMutableNotificationContent()
        oversizedMutable.sound = .default
        oversizedMutable.interruptionLevel = .timeSensitive
        oversizedMutable.relevanceScore = 1.0
        oversizedMutable.userInfo = [
            "bitchat_wakeup": true,
            "event_id": String(repeating: "f", count: 64),
            "gw_oversized": true
        ]
        let oversizedResult = NotificationServiceProcessor.process(
            content: oversizedMutable,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now
        )
        #expect(oversizedResult == nil)
        #expect(oversizedMutable.sound == nil)
        #expect(oversizedMutable.interruptionLevel == .passive)
        #expect(oversizedMutable.relevanceScore == 0)
        #expect(oversizedMutable.userInfo["gw_oversized"] == nil)
    }

    // MARK: - M22 & L13: NSE `dm-` Thread Identifier Alignment & `[reply:...]` Header Sanitizer

    @Test("M22 + L13: NSE threadIdentifier matches NotificationService.directThreadID and sanitizePreviewText handles ']' inside reply quotes")
    func nseThreadIdentifierMatchesMainAppAndReplySanitizerHandlesNestedBrackets() throws {
        let mappedSender = try NostrIdentity.generate()
        let unmappedSender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let now = Date()

        let suite = TestEnvironment.scratchSuiteName("nse-m22")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let mappedPeerID = "deadbeefcafebabe"
        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: recipient.privateKey,
            hideMessagePreviews: false,
            persistPrivateHistory: false,
            peerNames: [mappedSender.publicKeyHex.lowercased(): "Bob"],
            peerIDs: [mappedSender.publicKeyHex.lowercased(): mappedPeerID],
            blockedPubkeys: [],
            mutedPubkeys: [],
            in: defaults
        )

        // Mapped peer -> `"dm-<mappedPeerID>"` matching `NotificationService.directThreadID`
        let wrap1 = try NostrProtocol.createNIP17PrivateMessage(
            content: "hi",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: mappedSender
        )
        let content1 = UNMutableNotificationContent()
        content1.userInfo = ["event_id": wrap1.id, "gw": ["p": wrap1.pubkey, "c": wrap1.content]]
        _ = NotificationServiceProcessor.process(
            content: content1,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now
        )
        #expect(content1.threadIdentifier == NotificationService.directThreadID(for: mappedPeerID))

        // Unmapped Nostr sender -> `"dm-nostr_<16hex>"` matching `PeerID(nostr_:)`
        let wrap2 = try NostrProtocol.createNIP17PrivateMessage(
            content: "hey",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: unmappedSender
        )
        let content2 = UNMutableNotificationContent()
        content2.userInfo = ["event_id": wrap2.id, "gw": ["p": wrap2.pubkey, "c": wrap2.content]]
        _ = NotificationServiceProcessor.process(
            content: content2,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now
        )
        let expectedNostrPeer = PeerID(nostr_: unmappedSender.publicKeyHex)
        #expect(content2.threadIdentifier == NotificationService.directThreadID(for: expectedNostrPeer.id))

        // L13: `[reply:...]` header containing `[image] pic.jpg` or `[bitchat-media:...]`
        // must strip up to the header line's closing `]\n`, never leaking snippet tail!
        #expect(
            NotificationServiceProcessor.sanitizePreviewText("[reply:msg1|alice|[image] pic.jpg]\nLooks great!")
                == "Looks great!"
        )
        #expect(
            NotificationServiceProcessor.sanitizePreviewText("[reply:msg2|alice|[bitchat-media:v1:secret]]\nPlain text reply")
                == "Plain text reply"
        )
        let cashuReply = "[reply:msg3|bob|[voice] a.m4a]\ncashuAeyJ0b2tlbiI6W3sibWludCI6Imh0dHBzOi8vbWludC5leGFtcGxlIiwicHJvb2ZzIjpbXX1dfQ=="
        #expect(NotificationServiceProcessor.sanitizePreviewText(cashuReply) == "Cashu ecash")
    }

    // MARK: - M23: Share Extension Standalone URL Detection, Title Sanitization, and Attachment Iteration

    @Test("M23: Share helpers preserve multi-paragraph text with embedded URLs, sanitize titles, and iterate past file:// attachments")
    @MainActor
    func shareHelpersPreserveSurroundingTextSanitizeTitlesAndSkipFileURLs() async throws {
        // 1. Standalone http/https URLs match; multi-paragraph text with embedded URLs or mailto: returns nil.
        #expect(SharedContentPayload.standaloneWebURL(from: "  https://bitchat.free/docs?x=1  ")?.absoluteString == "https://bitchat.free/docs?x=1")
        #expect(SharedContentPayload.standaloneWebURL(from: "Paragraph 1\nhttps://bitchat.free\nParagraph 2") == nil)
        #expect(SharedContentPayload.standaloneWebURL(from: "Check out https://bitchat.free today") == nil)
        #expect(SharedContentPayload.standaloneWebURL(from: "mailto:alice@example.com") == nil)
        #expect(SharedContentPayload.standaloneWebURL(from: "file:///tmp/local.txt") == nil)

        // 2. Webpage titles with newlines, tabs, bidi overrides, and >512 UTF-8 bytes sanitize cleanly and pass validate().
        let messyTitle = "  Breaking\nNews:\t\r\n\u{202E}Multi-line   <title> " + String(repeating: "🚀", count: 200)
        let sanitized = try #require(SharedContentPayload.sanitizeTitle(messyTitle))
        #expect(sanitized.utf8.count <= SharedContentPayload.maxTitleBytes)
        #expect(!sanitized.contains("\n"))
        #expect(!sanitized.contains("\t"))
        #expect(!sanitized.contains("\u{202E}"))
        #expect(sanitized.hasPrefix("Breaking News: Multi-line <title> "))

        let validatedURLPayload = SharedContentPayload(
            kind: .url,
            content: "https://example.com/article",
            title: sanitized
        )
        try validatedURLPayload.validate()

        // 3. `loadFirstWebURL` skips leading `file://` URL provider and finds subsequent `https://` provider!
        let localFileURL = URL(fileURLWithPath: "/tmp/local-preview.png")
        let validWebURL = URL(string: "https://bitchat.free/share-target")!
        let fileProvider = NSItemProvider(object: localFileURL as NSURL)
        let webProvider = NSItemProvider(object: validWebURL as NSURL)

        let extracted = await SharedContentShareExtractor.loadFirstWebURL(from: [fileProvider, webProvider])
        #expect(extracted == validWebURL)

        let onlyFileExtracted = await SharedContentShareExtractor.loadFirstWebURL(from: [fileProvider])
        #expect(onlyFileExtracted == nil)
    }

    // MARK: - M24: ChaCha20-Poly1305 Sealed `SharedContentStore` + Stealth / RAM-Only Ephemeral Retention

    @Test("M24: SharedContentStore seals App Group UserDefaults with ChaCha20-Poly1305, shreds keys on consume/discard, and enforces Stealth 5m retention")
    func sharedContentStoreSealsWithChaChaPolyAndHonorsEphemeralPrivacy() throws {
        let suite = TestEnvironment.scratchSuiteName("shared-sealed")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let keyStore = InMemorySharedContentKeyStore(scope: "test-\(UUID().uuidString)")
        let store = SharedContentStore(defaults: defaults, keyStore: keyStore)
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        let secretToken = "cashuAeyJ0b2tlbiI6W3sibWludCI6Imh0dHBzOi8vbWludC5leGFtcGxlIiwicHJvb2ZzIjpbXX1dfQ=="
        let payload = SharedContentPayload(
            kind: .url,
            content: "https://secret.example.com/invite?token=\(secretToken)",
            title: "Confidential Invite",
            createdAt: now
        )
        try store.stage(payload, now: now)

        // 1. Raw bytes in `UserDefaults` MUST be ChaCha20-Poly1305 ciphertext — zero plaintext substrings!
        let rawCiphertext = try #require(defaults.data(forKey: SharedContentStore.storageKey))
        #expect(rawCiphertext.range(of: Data("secret.example.com".utf8)) == nil)
        #expect(rawCiphertext.range(of: Data("Confidential Invite".utf8)) == nil)
        #expect(rawCiphertext.range(of: Data(secretToken.utf8)) == nil)
        #expect(keyStore.loadKey() != nil)

        // 2. Wrong key store cannot open the sealed ciphertext.
        let wrongKeyStore = InMemorySharedContentKeyStore(scope: "wrong-\(UUID().uuidString)")
        _ = wrongKeyStore.saveKey(SymmetricKey(size: .bits256))
        let wrongReaderSuite = TestEnvironment.scratchSuiteName("shared-wrong")
        let wrongDefaults = try #require(UserDefaults(suiteName: wrongReaderSuite))
        defer { wrongDefaults.removePersistentDomain(forName: wrongReaderSuite) }
        wrongDefaults.set(rawCiphertext, forKey: SharedContentStore.storageKey)
        let wrongStore = SharedContentStore(defaults: wrongDefaults, keyStore: wrongKeyStore)
        #expect(wrongStore.pending(now: now) == nil)
        #expect(wrongDefaults.data(forKey: SharedContentStore.storageKey) == nil)

        // 3. Matching key store reads cleanly within 2h retention and deletes BOTH ciphertext + key on consume!
        #expect(SharedContentPayload.retentionSeconds == 2 * 60 * 60)
        #expect(store.pending(now: now.addingTimeInterval(90 * 60)) == payload)
        let consumed = store.consume(id: payload.id, now: now.addingTimeInterval(90 * 60))
        #expect(consumed == payload)
        #expect(defaults.data(forKey: SharedContentStore.storageKey) == nil)
        #expect(keyStore.loadKey() == nil)

        // 4. Tampered ciphertext fails authentication and wipes both ciphertext and key.
        try store.stage(payload, now: now)
        var tampered = try #require(defaults.data(forKey: SharedContentStore.storageKey))
        tampered[tampered.count - 1] ^= 0xFF
        defaults.set(tampered, forKey: SharedContentStore.storageKey)
        #expect(store.pending(now: now) == nil)
        #expect(defaults.data(forKey: SharedContentStore.storageKey) == nil)
        #expect(keyStore.loadKey() == nil)

        // 5. Disabling persisted history / activating Stealth Mode immediately shreds any pending share
        //    and enforces the 5-minute `ephemeralRetentionSeconds` cap on subsequent shares.
        try store.stage(payload, now: now)
        #expect(store.pending(now: now) == payload)
        PushNotificationExtensionBridge.syncPersistPrivateHistory(false, in: defaults)
        #expect(store.isEphemeralPrivacyModeActive)
        #expect(defaults.data(forKey: SharedContentStore.storageKey) == nil)

        let ephemeralPayload = SharedContentPayload.text("ram-only handoff", createdAt: now)
        try store.stage(ephemeralPayload, now: now)
        #expect(store.pending(now: now.addingTimeInterval(4 * 60)) == ephemeralPayload)
        // Past 5 minutes (`ephemeralRetentionSeconds`), automatically purged!
        #expect(store.pending(now: now.addingTimeInterval(6 * 60)) == nil)
        #expect(defaults.data(forKey: SharedContentStore.storageKey) == nil)
        #expect(keyStore.loadKey() == nil)
    }

    // MARK: - M25, M6-push & L14: `ImageUtils` Pixel Scaling/Bounds, Post-Panic Tor Guard, and PTT Cache Reset

    @Test("M25: ImageUtils.validatedTargetPixelSize scales @2x/@3x pixel dimensions and enforces source pixel caps")
    func imageUtilsPixelScalingAndSourceBounds() throws {
        // 400x400 pt @3x == 1200x1200 px -> MUST downscale to 448x448 px (previously skipped because 400 <= 448)!
        let retina3x = try ImageUtils.validatedTargetPixelSize(
            pixelWidth: 1_200,
            pixelHeight: 1_200,
            maxDimension: 448
        )
        #expect(retina3x.needsDownscale)
        #expect(retina3x.targetPixelSize == CGSize(width: 448, height: 448))

        // Orientation-swapped (.right) 900x450 raw bitmap -> oriented 450x900 -> downscaled to 224x448!
        let rotated = try ImageUtils.validatedTargetPixelSize(
            pixelWidth: 900,
            pixelHeight: 450,
            swapsDimensionsForOrientation: true,
            maxDimension: 448
        )
        #expect(rotated.needsDownscale)
        #expect(rotated.targetPixelSize == CGSize(width: 224, height: 448))

        // 100x100 pt @3x == 300x300 px <= 448 -> kept at 300x300 px without downscaling.
        let smallRetina = try ImageUtils.validatedTargetPixelSize(
            pixelWidth: 300,
            pixelHeight: 300,
            maxDimension: 448
        )
        #expect(!smallRetina.needsDownscale)
        #expect(smallRetina.targetPixelSize == CGSize(width: 300, height: 300))

        // Exceeding `maxSourceDimensionPixels` (16,384) or `maxSourceTotalPixels` (100M) throws `.invalidImage`.
        #expect(throws: ImageUtilsError.invalidImage) {
            _ = try ImageUtils.validatedTargetPixelSize(
                pixelWidth: ImageUtils.maxSourceDimensionPixels + 1,
                pixelHeight: 100
            )
        }
        #expect(throws: ImageUtilsError.invalidImage) {
            _ = try ImageUtils.validatedTargetPixelSize(
                pixelWidth: 12_000,
                pixelHeight: 10_000 // 120M > 100M
            )
        }
        #expect(throws: ImageUtilsError.invalidImage) {
            _ = try ImageUtils.validatedTargetPixelSize(pixelWidth: 0, pixelHeight: 100)
        }

        #if os(iOS)
        let outDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("imageutils-retina-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outDir) }

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 3.0
        fmt.opaque = true
        let img3x = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 400), format: fmt).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 400))
        }
        #expect(img3x.size == CGSize(width: 400, height: 400))
        #expect(img3x.cgImage?.width == 1_200)

        let processedURL = try ImageUtils.processImage(img3x, maxDimension: 448, outputDirectory: outDir)
        let src = try #require(CGImageSourceCreateWithURL(processedURL as CFURL, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        #expect((props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue == 448)
        #expect((props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue == 448)
        #endif
    }

    #if os(iOS)
    @Test("L14: SystemPTTChannelManager clears cached channel display names on leaveCurrentChannel")
    @MainActor
    func systemPTTChannelManagerClearsCacheOnLeave() {
        let manager = SystemPTTChannelManager(
            isRuntimeAvailable: { true },
            isStealthModeProvider: { false }
        )
        let info = SystemPTTChannelInfo(
            channelKey: "group:secret-ops",
            displayName: "Secret Ops Crew",
            target: nil
        )
        manager.joinChannel(info)
        manager.leaveCurrentChannel()
        #expect(manager.activeChannel == nil)
        #expect(manager.status == .idle)
        #expect(manager.restoredChannelDescriptorName(for: info.channelUUID) == "bitchat")
    }
    #endif

    // MARK: - Push Keychain Access Group & Non-Filtering NSE Suppression

    @Test("Info.plists use DevelopmentTeamID + PushKeychainGroup instead of unexpanded AppIdentifierPrefix and keep NotificationFilteringEntitled synced with entitlements")
    func infoPlistsUseDevelopmentTeamIDAndSyncFilteringFlag() throws {
        let sourceFile = URL(fileURLWithPath: #filePath)
        let repoRoot = sourceFile
            .deletingLastPathComponent() // AuditFixes
            .deletingLastPathComponent() // bitchatTests
            .deletingLastPathComponent() // repo root

        let pushKeychainPlists = [
            "bitchat/Info.plist",
            "bitchatNotificationServiceExtension/Info.plist"
        ]
        for relative in pushKeychainPlists {
            let url = repoRoot.appendingPathComponent(relative)
            let data = try Data(contentsOf: url)
            let plist = try #require(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            )
            // `$(AppIdentifierPrefix)` is not expanded in Info.plist by Xcode and resolves to "".
            #expect(plist["AppIdentifierPrefix"] == nil, "\(relative) must not rely on unexpanded $(AppIdentifierPrefix)")
            #expect(plist["DevelopmentTeamID"] as? String == "$(DEVELOPMENT_TEAM)", "\(relative) must expose $(DEVELOPMENT_TEAM)")
            #expect(plist["PushKeychainGroup"] as? String == "$(PUSH_KEYCHAIN_GROUP)", "\(relative) must expose $(PUSH_KEYCHAIN_GROUP)")
        }

        // Share Extension must use a dedicated ShareKeychainGroup isolated from PushKeychainGroup
        // so it never gains access to the user's Nostr private key stored for NSE.
        let shareInfoData = try Data(contentsOf: repoRoot.appendingPathComponent("bitchatShareExtension/Info.plist"))
        let shareInfo = try #require(
            PropertyListSerialization.propertyList(from: shareInfoData, format: nil) as? [String: Any]
        )
        #expect(shareInfo["AppIdentifierPrefix"] == nil)
        #expect(shareInfo["DevelopmentTeamID"] as? String == "$(DEVELOPMENT_TEAM)")
        #expect(shareInfo["ShareKeychainGroup"] as? String == "$(SHARE_KEYCHAIN_GROUP)")
        #expect(shareInfo["PushKeychainGroup"] == nil, "bitchatShareExtension must not reference PushKeychainGroup")

        let shareEntitlementsData = try Data(contentsOf: repoRoot.appendingPathComponent("bitchatShareExtension/bitchatShareExtension.entitlements"))
        let shareEntitlements = try #require(
            PropertyListSerialization.propertyList(from: shareEntitlementsData, format: nil) as? [String: Any]
        )
        let shareGroups = shareEntitlements["keychain-access-groups"] as? [String] ?? []
        #expect(shareGroups == ["$(AppIdentifierPrefix)$(SHARE_KEYCHAIN_GROUP)"])
        #expect(!shareGroups.contains("$(AppIdentifierPrefix)$(PUSH_KEYCHAIN_GROUP)"))

        let nseInfoData = try Data(contentsOf: repoRoot.appendingPathComponent("bitchatNotificationServiceExtension/Info.plist"))
        let nseInfo = try #require(
            PropertyListSerialization.propertyList(from: nseInfoData, format: nil) as? [String: Any]
        )
        #expect(
            nseInfo["NotificationFilteringEntitled"] as? String == "$(NSE_NOTIFICATION_FILTERING_ENTITLED)",
            "bitchatNotificationServiceExtension/Info.plist must bind NotificationFilteringEntitled to $(NSE_NOTIFICATION_FILTERING_ENTITLED)"
        )
        #expect(
            !NotificationServiceProcessor.supportsNotificationFiltering(infoValue: nseInfo["NotificationFilteringEntitled"]),
            "Unexpanded $(NSE_NOTIFICATION_FILTERING_ENTITLED) placeholder must fail closed"
        )

        func parseXCConfig(_ relativePath: String) throws -> [String: String] {
            let text = try String(contentsOf: repoRoot.appendingPathComponent(relativePath), encoding: .utf8)
            var values: [String: String] = [:]
            for rawLine in text.components(separatedBy: .newlines) {
                let withoutComment = rawLine.components(separatedBy: "//").first ?? rawLine
                let line = withoutComment.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, !line.hasPrefix("#"),
                      let equals = line.firstIndex(of: "=") else {
                    continue
                }
                let key = line[..<equals].trimmingCharacters(in: .whitespaces)
                let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                values[key] = value
            }
            return values
        }

        let releaseConfig = try parseXCConfig("Configs/Release.xcconfig")
        let localConfig = try parseXCConfig("Configs/Local.xcconfig.example")

        let releaseEntitlementsPath = try #require(releaseConfig["NSE_CODE_SIGN_ENTITLEMENTS"])
        let localEntitlementsPath = try #require(localConfig["NSE_CODE_SIGN_ENTITLEMENTS"])
        #expect(releaseEntitlementsPath == "bitchatNotificationServiceExtension/bitchatNotificationServiceExtension.entitlements")
        #expect(localEntitlementsPath == "bitchatNotificationServiceExtension/bitchatNotificationServiceExtension-Local.entitlements")

        let releaseEntitlementsData = try Data(contentsOf: repoRoot.appendingPathComponent(releaseEntitlementsPath))
        let releaseEntitlements = try #require(
            PropertyListSerialization.propertyList(from: releaseEntitlementsData, format: nil) as? [String: Any]
        )
        let localEntitlementsData = try Data(contentsOf: repoRoot.appendingPathComponent(localEntitlementsPath))
        let localEntitlements = try #require(
            PropertyListSerialization.propertyList(from: localEntitlementsData, format: nil) as? [String: Any]
        )

        let releaseEntitled = (releaseEntitlements["com.apple.developer.usernotifications.filtering"] as? Bool) == true
        let releaseInfoFiltering = NotificationServiceProcessor.supportsNotificationFiltering(
            infoValue: releaseConfig["NSE_NOTIFICATION_FILTERING_ENTITLED"]
        )
        #expect(releaseEntitled, "Shipping NSE entitlements must enable com.apple.developer.usernotifications.filtering")
        #expect(releaseInfoFiltering == releaseEntitled)

        let localEntitled = (localEntitlements["com.apple.developer.usernotifications.filtering"] as? Bool) == true
        let localInfoFiltering = NotificationServiceProcessor.supportsNotificationFiltering(
            infoValue: localConfig["NSE_NOTIFICATION_FILTERING_ENTITLED"]
        )
        #expect(!localEntitled, "Local.xcconfig NSE entitlements must omit restricted com.apple.developer.usernotifications.filtering")
        #expect(localInfoFiltering == localEntitled)

        // Keep shared App Group and Keychain groups identical between shipping and local NSE entitlements.
        #expect(
            releaseEntitlements["com.apple.security.application-groups"] as? [String]
                == localEntitlements["com.apple.security.application-groups"] as? [String]
        )
        #expect(
            releaseEntitlements["keychain-access-groups"] as? [String]
                == localEntitlements["keychain-access-groups"] as? [String]
        )

        let pbxproj = try String(
            contentsOf: repoRoot.appendingPathComponent("bitchat.xcodeproj/project.pbxproj"),
            encoding: .utf8
        )
        let overriddenNSEOccurrences = pbxproj.components(separatedBy: "CODE_SIGN_ENTITLEMENTS = \"$(NSE_CODE_SIGN_ENTITLEMENTS)\";").count - 1
        #expect(overriddenNSEOccurrences == 2, "Both Debug and Release NSE configurations must use $(NSE_CODE_SIGN_ENTITLEMENTS)")
        #expect(
            !pbxproj.contains("CODE_SIGN_ENTITLEMENTS = bitchatNotificationServiceExtension/"),
            "NSE target must not hardcode its entitlements path"
        )
    }

    @Test("supportsNotificationFiltering parses Booleans and expanded xcconfig strings and fails closed on placeholders")
    func supportsNotificationFilteringParsesBoolAndXCConfigStrings() {
        #expect(NotificationServiceProcessor.supportsNotificationFiltering(infoValue: true))
        #expect(!NotificationServiceProcessor.supportsNotificationFiltering(infoValue: false))
        #expect(NotificationServiceProcessor.supportsNotificationFiltering(infoValue: "YES"))
        #expect(NotificationServiceProcessor.supportsNotificationFiltering(infoValue: " yes "))
        #expect(NotificationServiceProcessor.supportsNotificationFiltering(infoValue: "true"))
        #expect(NotificationServiceProcessor.supportsNotificationFiltering(infoValue: "TRUE"))
        #expect(NotificationServiceProcessor.supportsNotificationFiltering(infoValue: "1"))
        #expect(!NotificationServiceProcessor.supportsNotificationFiltering(infoValue: "NO"))
        #expect(!NotificationServiceProcessor.supportsNotificationFiltering(infoValue: "false"))
        #expect(!NotificationServiceProcessor.supportsNotificationFiltering(infoValue: "0"))
        #expect(!NotificationServiceProcessor.supportsNotificationFiltering(infoValue: ""))
        #expect(!NotificationServiceProcessor.supportsNotificationFiltering(infoValue: "$(NSE_NOTIFICATION_FILTERING_ENTITLED)"))
        #expect(!NotificationServiceProcessor.supportsNotificationFiltering(infoValue: nil))
    }

    @Test("Push Keychain group resolves cleanly from DevelopmentTeamID + PushKeychainGroup and rejects placeholders")
    func pushKeychainGroupResolvesFromDevelopmentTeamID() {
        #expect(
            KeychainManager.pushKeychainAccessGroup(
                primaryService: "chat.bitchat",
                appIdentifierPrefix: nil,
                developmentTeamID: "L3N5LHJD5Y",
                pushKeychainGroup: "chat.bitchat.push"
            ) == "L3N5LHJD5Y.chat.bitchat.push"
        )
        #expect(
            KeychainManager.pushKeychainAccessGroup(
                primaryService: "chat.bitchat.ABC123",
                appIdentifierPrefix: "$(AppIdentifierPrefix)",
                developmentTeamID: "ABC123",
                pushKeychainGroup: "chat.bitchat.ABC123.push"
            ) == "ABC123.chat.bitchat.ABC123.push"
        )
        #expect(
            KeychainManager.pushKeychainAccessGroup(
                primaryService: "chat.bitchat",
                appIdentifierPrefix: "",
                developmentTeamID: "$(DEVELOPMENT_TEAM)",
                pushKeychainGroup: "$(PUSH_KEYCHAIN_GROUP)"
            ) == nil
        )
        #expect(
            NotificationServiceProcessor.resolvePushKeychainAccessGroup(
                mainBundleID: "chat.bitchat",
                appIdentifierPrefix: nil,
                developmentTeamID: "L3N5LHJD5Y",
                pushKeychainGroup: "chat.bitchat.push"
            ) == "L3N5LHJD5Y.chat.bitchat.push"
        )
        #expect(
            NotificationServiceProcessor.resolvePushKeychainAccessGroup(
                mainBundleID: "chat.bitchat",
                appIdentifierPrefix: nil,
                developmentTeamID: "L3N5LHJD5Y",
                pushKeychainGroup: "$(PUSH_KEYCHAIN_GROUP)"
            ) == "L3N5LHJD5Y.chat.bitchat.push"
        )
        #expect(
            NotificationServiceProcessor.resolvePushKeychainAccessGroup(
                mainBundleID: "chat.bitchat",
                appIdentifierPrefix: nil,
                developmentTeamID: "$(DEVELOPMENT_TEAM)",
                pushKeychainGroup: "chat.bitchat.push"
            ) == nil
        )
    }

    @Test("Without filtering entitlement, suppressed controls return passive silent non-empty content and coalesce stale request IDs")
    func nonFilteringSuppressedControlsStayPassiveAndCoalesceStaleCards() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let now = Date()

        let suite = TestEnvironment.scratchSuiteName("nse-non-filtering")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let ackEmbedded = try #require(
            NostrEmbeddedBitChat.encodeAckForNostrNoRecipient(type: .readReceipt, messageID: "msg-read-1")
        )
        let ackWrap = try NostrProtocol.createPrivateMessage(
            content: ackEmbedded,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let mutable = UNMutableNotificationContent()
        mutable.title = "bitchat"
        mutable.body = "New private message"
        mutable.sound = .default
        mutable.interruptionLevel = .timeSensitive
        mutable.userInfo = [
            "event_id": ackWrap.id,
            "gw": ["p": ackWrap.pubkey, "c": ackWrap.content]
        ]

        _ = NotificationServiceProcessor.process(
            content: mutable,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now
        )
        #expect(NotificationServiceProcessor.shouldSuppressNotification(mutable))

        // With filtering entitlement enabled, deliveryContent returns a genuinely empty
        // UNNotificationContent() so iOS drops the suppressed push completely.
        let filtered = NotificationServiceProcessor.deliveryContent(
            for: mutable,
            supportsNotificationFiltering: true
        )
        #expect(filtered.title.isEmpty)
        #expect(filtered.subtitle.isEmpty)
        #expect(filtered.body.isEmpty)
        #expect(filtered.sound == nil)
        #expect(filtered.badge == nil)
        #expect(filtered.userInfo.isEmpty)

        // Without filtering entitlement, content must be non-empty + passive + silent
        // so iOS does not reject empty content and fall back to loud TIME SENSITIVE alerts.
        let quiet = NotificationServiceProcessor.deliveryContent(
            for: mutable,
            supportsNotificationFiltering: false
        )
        #expect(!quiet.title.isEmpty)
        #expect(!quiet.body.isEmpty)
        #expect(quiet.body != NotificationServiceProcessor.fallbackBody)
        #expect(quiet.sound == nil)
        #expect(quiet.badge == nil)
        #expect(quiet.interruptionLevel == .passive)
        #expect(quiet.relevanceScore == 0)
        #expect(quiet.threadIdentifier == NotificationServiceProcessor.suppressedThreadID)
        #expect((quiet.userInfo["bitchat_silent_control"] as? Bool) == true)

        // Burst of suppressed silent controls followed by a real DM removes each prior
        // suppressed request ID so Notification Center never accumulates duplicate cards.
        #expect(
            NotificationServiceProcessor.takeAndRecordSuppressedRequestIDs(
                currentRequestID: "req-ack-1",
                isCurrentSuppressed: true,
                in: defaults
            ).isEmpty
        )
        #expect(
            NotificationServiceProcessor.takeAndRecordSuppressedRequestIDs(
                currentRequestID: "req-ack-2",
                isCurrentSuppressed: true,
                in: defaults
            ) == ["req-ack-1"]
        )
        #expect(
            NotificationServiceProcessor.takeAndRecordSuppressedRequestIDs(
                currentRequestID: "req-real-dm",
                isCurrentSuppressed: false,
                in: defaults
            ) == ["req-ack-2"]
        )
        #expect(NotificationServiceProcessor.drainSuppressedRequestIDs(in: defaults).isEmpty)

        // A lone trailing suppressed request ID is drained when the app foregrounds.
        _ = NotificationServiceProcessor.takeAndRecordSuppressedRequestIDs(
            currentRequestID: "req-ack-trailing",
            isCurrentSuppressed: true,
            in: defaults
        )
        #expect(NotificationServiceProcessor.drainSuppressedRequestIDs(in: defaults) == ["req-ack-trailing"])
        #expect(NotificationServiceProcessor.drainSuppressedRequestIDs(in: defaults).isEmpty)
    }
}
