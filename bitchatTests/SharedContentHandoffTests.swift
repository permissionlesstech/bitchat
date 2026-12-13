import BitFoundation
import Foundation
import Security
import Testing
@testable import bitchat

@Suite("Share extension handoff", .serialized)
struct SharedContentHandoffTests {
    private func makeStore() -> (suite: String, defaults: UserDefaults, store: SharedContentStore) {
        let suite = "SharedContentHandoffTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (suite, defaults, SharedContentStore(defaults: defaults))
    }

    @Test("A staged share survives an inactive app and a late open")
    func stagedShareSurvivesLateOpen() throws {
        let context = makeStore()
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        let stagedAt = Date(timeIntervalSince1970: 1_000_000)
        let payload = SharedContentPayload.text("review me later", createdAt: stagedAt)

        try context.store.stage(payload, now: stagedAt)

        #expect(context.store.pending(now: stagedAt.addingTimeInterval(60 * 60)) == payload)
        #expect(context.defaults.data(forKey: SharedContentStore.storageKey) != nil)
    }

    @Test("Malformed, oversized, unsupported, and expired payloads are rejected and cleared")
    func invalidPayloadsAreRejectedAndCleared() throws {
        let context = makeStore()
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        let now = Date(timeIntervalSince1970: 2_000_000)

        context.defaults.set(Data("not-json".utf8), forKey: SharedContentStore.storageKey)
        #expect(context.store.pending(now: now) == nil)
        #expect(context.defaults.object(forKey: SharedContentStore.storageKey) == nil)

        context.defaults.set(
            Data(repeating: 0x41, count: SharedContentPayload.maxEnvelopeBytes + 1),
            forKey: SharedContentStore.storageKey
        )
        #expect(context.store.pending(now: now) == nil)
        #expect(context.defaults.object(forKey: SharedContentStore.storageKey) == nil)

        let oversized = SharedContentPayload.text(
            String(repeating: "x", count: SharedContentPayload.maxContentBytes + 1),
            createdAt: now
        )
        #expect(throws: SharedContentHandoffError.contentTooLarge) {
            try context.store.stage(oversized, now: now)
        }
        #expect(context.defaults.object(forKey: SharedContentStore.storageKey) == nil)

        let unsupportedURL = SharedContentPayload(
            kind: .url,
            content: "file:///private/tmp/secret.txt",
            createdAt: now
        )
        #expect(throws: SharedContentHandoffError.unsupportedURL) {
            try context.store.stage(unsupportedURL, now: now)
        }

        let misleadingControl = SharedContentPayload.text("safe\u{202E}txt", createdAt: now)
        #expect(throws: SharedContentHandoffError.invalidCharacters) {
            try context.store.stage(misleadingControl, now: now)
        }

        let asciiControl = SharedContentPayload.text("bad\u{0000}byte", createdAt: now)
        #expect(throws: SharedContentHandoffError.invalidCharacters) {
            try context.store.stage(asciiControl, now: now)
        }

        let zwjAndBidiMark = SharedContentPayload.text("family 👨‍👩‍👧‍👦 \u{200F}مرحبا\u{00AD}test\u{200C}!", createdAt: now)
        try context.store.stage(zwjAndBidiMark, now: now)
        #expect(context.store.pending(now: now) == zwjAndBidiMark)
        context.defaults.removeObject(forKey: SharedContentStore.storageKey)

        let expired = SharedContentPayload.text(
            "too old",
            createdAt: now.addingTimeInterval(-SharedContentPayload.retentionSeconds - 1)
        )
        context.defaults.set(try JSONEncoder().encode(expired), forKey: SharedContentStore.storageKey)
        #expect(context.store.pending(now: now) == nil)
        #expect(context.defaults.object(forKey: SharedContentStore.storageKey) == nil)
    }

    @Test("Mesh, geohash, and stale private selections resolve to explicit destinations")
    func destinationsAreExplicit() {
        let geohashChannel = ChannelID.location(
            GeohashChannel(level: .city, geohash: "9Q8YY")
        )
        let stalePeer = PeerID(str: "0011223344556677")

        #expect(SharedContentDestination.resolve(
            selectedPrivatePeerID: nil,
            privateDisplayName: nil,
            activeChannel: .mesh
        ) == .mesh)
        #expect(SharedContentDestination.resolve(
            selectedPrivatePeerID: nil,
            privateDisplayName: nil,
            activeChannel: geohashChannel
        ) == .geohash("9q8yy"))
        #expect(SharedContentDestination.resolve(
            selectedPrivatePeerID: stalePeer,
            privateDisplayName: "alice",
            activeChannel: geohashChannel
        ) == .privateConversation(peerID: stalePeer, displayName: "alice"))
    }

    @Test("A destination change requires a new confirmation and never consumes on the stale tap")
    @MainActor
    func staleDestinationCannotBeConfirmed() throws {
        let context = makeStore()
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        let now = Date(timeIntervalSince1970: 3_000_000)
        let payload = SharedContentPayload.text("do not auto-send", createdAt: now)
        let peer = PeerID(str: "8899aabbccddeeff")
        let privateDestination = SharedContentDestination.privateConversation(
            peerID: peer,
            displayName: "alice"
        )
        let model = SharedContentImportModel(store: context.store)
        try context.store.stage(payload, now: now)
        model.refresh(destination: privateDestination, now: now)

        #expect(model.confirm(destination: .mesh, now: now) == nil)
        #expect(model.offer?.destination == .mesh)
        #expect(context.store.pending(now: now) == payload)

        #expect(model.confirm(destination: .mesh, now: now) == payload.content)
        #expect(model.offer == nil)
        #expect(context.store.pending(now: now) == nil)
    }

    @Test("Confirmation consumes once and cancellation explicitly clears without producing composer text")
    @MainActor
    func oneTimeConfirmationAndCancellation() throws {
        let context = makeStore()
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        let now = Date(timeIntervalSince1970: 4_000_000)
        let model = SharedContentImportModel(store: context.store)

        let first = SharedContentPayload.text("confirmed", createdAt: now)
        try context.store.stage(first, now: now)
        model.refresh(destination: .geohash("u4pruy"), now: now)
        #expect(model.confirm(destination: .geohash("u4pruy"), now: now) == "confirmed")
        #expect(model.confirm(destination: .geohash("u4pruy"), now: now) == nil)

        let second = SharedContentPayload.text("cancelled", createdAt: now)
        try context.store.stage(second, now: now)
        model.refresh(destination: .mesh, now: now)
        model.cancel(destination: .mesh, now: now)
        #expect(model.offer == nil)
        #expect(context.store.pending(now: now) == nil)

        let third = SharedContentPayload.text("panic-wiped", createdAt: now)
        try context.store.stage(third, now: now)
        model.refresh(destination: .mesh, now: now)
        model.discardAll()
        #expect(model.offer == nil)
        #expect(context.store.pending(now: now) == nil)
    }

    @Test("Cancelling an old review never deletes a newer staged share")
    @MainActor
    func cancellationPreservesNewerShare() throws {
        let context = makeStore()
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        let now = Date(timeIntervalSince1970: 5_000_000)
        let model = SharedContentImportModel(store: context.store)
        let old = SharedContentPayload.text("old", createdAt: now)
        let newer = SharedContentPayload.text("new", createdAt: now)

        try context.store.stage(old, now: now)
        model.refresh(destination: .mesh, now: now)
        try context.store.stage(newer, now: now)
        model.cancel(destination: .mesh, now: now)

        #expect(model.offer?.payload == newer)
        #expect(context.store.pending(now: now) == newer)
    }

    @Test("The share sealing key uses its own Keychain group, not the push group")
    func shareKeyUsesItsOwnKeychainGroup() throws {
        #expect(SystemSharedContentKeyStore.resolvedAccessGroup(
            mainBundleID: "chat.bitchat",
            appIdentifierPrefix: nil,
            developmentTeamID: "ABCDE12345",
            shareKeychainGroup: "chat.bitchat.share"
        ) == "ABCDE12345.chat.bitchat.share")
        // A missing or unexpanded group key falls back to `<bundle ID>.share`, never `.push`.
        #expect(SystemSharedContentKeyStore.resolvedAccessGroup(
            mainBundleID: "chat.bitchat.TEAM",
            appIdentifierPrefix: nil,
            developmentTeamID: "ABCDE12345",
            shareKeychainGroup: "$(SHARE_KEYCHAIN_GROUP)"
        ) == "ABCDE12345.chat.bitchat.TEAM.share")
        #expect(SystemSharedContentKeyStore.resolvedAccessGroup(
            mainBundleID: "chat.bitchat",
            appIdentifierPrefix: "$(AppIdentifierPrefix)",
            developmentTeamID: "$(DEVELOPMENT_TEAM)",
            shareKeychainGroup: "chat.bitchat.share"
        ) == nil)

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // bitchatTests
            .deletingLastPathComponent() // repo root
        func plist(_ path: String) throws -> [String: Any] {
            let data = try Data(contentsOf: repoRoot.appendingPathComponent(path))
            return try #require(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            )
        }
        func keychainGroups(_ path: String) throws -> [String] {
            try #require(try plist(path)["keychain-access-groups"] as? [String])
        }
        for infoPlist in ["bitchat/Info.plist", "bitchatShareExtension/Info.plist"] {
            #expect(try plist(infoPlist)["ShareKeychainGroup"] as? String == "$(SHARE_KEYCHAIN_GROUP)")
        }
        // The share extension parses items from other apps, so it must not
        // hold the push group: that group stores the account Nostr private key.
        #expect(try keychainGroups("bitchatShareExtension/bitchatShareExtension.entitlements")
            == ["$(AppIdentifierPrefix)$(SHARE_KEYCHAIN_GROUP)"])
        let appGroups = try keychainGroups("bitchat/bitchat.entitlements")
        #expect(appGroups.first == "$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)")
        #expect(appGroups.contains("$(AppIdentifierPrefix)$(SHARE_KEYCHAIN_GROUP)"))

        // The release config names the same group the fallback derives.
        let config = try String(
            contentsOf: repoRoot.appendingPathComponent("Configs/Release.xcconfig"),
            encoding: .utf8
        )
        #expect(config.contains("PRODUCT_BUNDLE_IDENTIFIER = chat.bitchat\n"))
        #expect(config.contains("SHARE_KEYCHAIN_GROUP = chat.bitchat.share\n"))
    }

    @Test("A key read outside the expected group takes the share group before an old push-group key")
    func keyReadPrefersShareGroupOverPushGroup() {
        let name = SystemSharedContentKeyStore.shareGroupName(
            mainBundleID: "chat.bitchat",
            shareKeychainGroup: "chat.bitchat.share"
        )
        #expect(name == "chat.bitchat.share")
        #expect(SystemSharedContentKeyStore.shareGroupName(
            mainBundleID: "chat.bitchat",
            shareKeychainGroup: "$(SHARE_KEYCHAIN_GROUP)"
        ) == "chat.bitchat.share")

        // A signed prefix that is not `DEVELOPMENT_TEAM`, with an old share's
        // key still in the push group: the newer share-group key wins.
        #expect(SystemSharedContentKeyStore.preferredKeyGroup(
            among: ["OLDPREFIX1.chat.bitchat.push", "OLDPREFIX1.chat.bitchat.share"],
            shareGroupName: name
        ) == "OLDPREFIX1.chat.bitchat.share")
        // Only the old push-group key: the app still reads it.
        #expect(SystemSharedContentKeyStore.preferredKeyGroup(
            among: ["OLDPREFIX1.chat.bitchat.push"],
            shareGroupName: name
        ) == "OLDPREFIX1.chat.bitchat.push")
        #expect(SystemSharedContentKeyStore.preferredKeyGroup(
            among: ["OLDPREFIX1.chat.bitchat.sharelegacy", "OLDPREFIX1.chat.bitchat.share"],
            shareGroupName: name
        ) == "OLDPREFIX1.chat.bitchat.share")
        #expect(SystemSharedContentKeyStore.preferredKeyGroup(among: [], shareGroupName: name) == nil)
    }

    @Test("A failed Keychain save fails the stage instead of keeping the key in memory")
    func failedKeychainSaveFailsTheStage() {
        let context = makeStore()
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        let keyStore = SystemSharedContentKeyStore(
            scopeID: "failed-save-\(UUID().uuidString)",
            forceInMemory: false,
            writeItem: { _, _ in errSecInteractionNotAllowed }
        )
        let store = SharedContentStore(defaults: context.defaults, keyStore: keyStore)
        let now = Date(timeIntervalSince1970: 6_000_000)

        #expect(throws: SharedContentHandoffError.encodingFailed) {
            try store.stage(.text("keep me", createdAt: now), now: now)
        }
        #expect(context.defaults.object(forKey: SharedContentStore.storageKey) == nil)
    }

    @Test("App group ID prefers configured Info.plist AppGroupID and ignores unexpanded placeholders")
    func appGroupIDResolutionPrefersConfiguredValue() {
        #expect(BitchatApp.resolvedGroupID(
            infoDictionary: ["AppGroupID": "group.chat.bitchat.TEAM123"],
            bundleIdentifier: "chat.bitchat"
        ) == "group.chat.bitchat.TEAM123")

        #expect(BitchatApp.resolvedGroupID(
            infoDictionary: ["AppGroupID": "  group.custom.bitchat  "],
            bundleIdentifier: "chat.bitchat"
        ) == "group.custom.bitchat")

        #expect(BitchatApp.resolvedGroupID(
            infoDictionary: ["AppGroupID": "$(APP_GROUP_ID)"],
            bundleIdentifier: "chat.bitchat.local"
        ) == "group.chat.bitchat.local")

        #expect(BitchatApp.resolvedGroupID(
            infoDictionary: ["AppGroupID": "   "],
            bundleIdentifier: nil
        ) == "group.chat.bitchat")
    }

    @Test("Shared defaults are skipped when the App Group container is unavailable")
    func sharedUserDefaultsRequiresAvailableContainer() {
        var defaultsRequested = false
        let missing = BitchatApp.sharedUserDefaults(
            groupID: "group.chat.bitchat",
            containerURLProvider: { _ in nil },
            defaultsProvider: { _ in
                defaultsRequested = true
                return UserDefaults(suiteName: "should-not-be-called")
            }
        )
        #expect(missing == nil)
        #expect(!defaultsRequested)

        let context = makeStore()
        defer { context.defaults.removePersistentDomain(forName: context.suite) }
        var requestedGroupID: String?
        let available = BitchatApp.sharedUserDefaults(
            groupID: "group.chat.bitchat",
            containerURLProvider: { id in
                requestedGroupID = id
                return URL(fileURLWithPath: "/tmp/mock-app-group")
            },
            defaultsProvider: { _ in context.defaults }
        )
        #expect(requestedGroupID == "group.chat.bitchat")
        #expect(available === context.defaults)
    }
}
