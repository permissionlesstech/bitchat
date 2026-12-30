import Testing
import Combine
import Foundation
@testable import bitchat

@MainActor
struct LocationNotesManagerTests {
    @Test
    func subscribeWithoutRelays_setsNoRelaysState() {
        var subscribeCalled = false
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in [] },
            subscribe: { _, _, _, _, _ in
                subscribeCalled = true
            },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in try NostrIdentity.generate() },
            now: { Date() }
        )

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)

        #expect(subscribeCalled == false)
        #expect(manager.state == .noRelays)
        #expect(manager.initialLoadComplete)
        #expect(manager.errorMessage == String(localized: "location_notes.error.no_relays"))
    }

    @Test
    func noRelays_resubscribesWhenDirectoryRefreshes() async throws {
        var relays: [String] = []
        var subscribeCount = 0
        let directorySubject = PassthroughSubject<Void, Never>()
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in relays },
            subscribe: { _, _, _, _, _ in
                subscribeCount += 1
            },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in try NostrIdentity.generate() },
            now: { Date() },
            relayDirectoryUpdates: directorySubject.eraseToAnyPublisher()
        )

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        #expect(manager.state == .noRelays)
        #expect(subscribeCount == 0)

        // Directory loads later (e.g. remote fetch finished after Tor came up).
        relays = ["wss://relay.one"]
        directorySubject.send(())

        let deadline = Date().addingTimeInterval(1.0)
        while manager.state == .noRelays && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(subscribeCount == 1)
        #expect(manager.state == .loading)
        #expect(manager.errorMessage == nil)
    }

    @Test
    func sendFeedPostWithoutRelays_surfacesNoRelaysError() {
        var sendCalled = false
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in [] },
            subscribe: { _, _, _, _, _ in },
            unsubscribe: { _ in },
            sendEvent: { _, _ in sendCalled = true },
            deriveIdentity: { _ in try NostrIdentity.generate() },
            now: { Date() }
        )

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        #expect(!manager.sendFeedPost(content: "hello", nickname: "tester"))

        #expect(sendCalled == false)
        #expect(manager.state == .noRelays)
        #expect(manager.errorMessage == String(localized: "location_notes.error.no_relays"))
    }

    @Test func subscribeUsesGeoRelaysAndAppendsNotes() throws {
        var relaysCaptured: [String] = []
        var storedHandler: ((NostrEvent) -> Void)?
        var storedEOSE: (() -> Void)?
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { filter, id, relays, handler, eose in
                #expect(filter.kinds == [1, 7, 5])
                #expect(!id.isEmpty)
                relaysCaptured = relays
                storedHandler = handler
                storedEOSE = eose
            },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { Date() }
        )

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        #expect(relaysCaptured == ["wss://relay.one"])
        #expect(manager.state == .loading)

        let identity = try NostrIdentity.generate()
        let event = NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: Date(),
            kind: .textNote,
            tags: [["g", "u4pruydq"]],
            content: "hi"
        )
        let signed = try event.sign(with: identity.schnorrSigningKey())
        storedHandler?(signed)
        storedEOSE?()

        #expect(manager.state == .ready)
        #expect(manager.notes.count == 1)
        #expect(manager.notes.first?.content == "hi")
    }

    @Test
    func refreshAndCancel_manageSubscriptions() {
        var subscribeIDs: [String] = []
        var unsubscribedIDs: [String] = []
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, id, _, _, _ in
                subscribeIDs.append(id)
            },
            unsubscribe: { id in
                unsubscribedIDs.append(id)
            },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in try NostrIdentity.generate() },
            now: { Date() }
        )

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        manager.refresh()
        manager.cancel()

        #expect(subscribeIDs.count == 2)
        #expect(unsubscribedIDs.count == 2)
        #expect(manager.state == .idle)
        #expect(manager.errorMessage == nil)
    }

    @Test
    func sendFeedPost_successCreatesLocalEchoAndClearsError() throws {
        var sentEvents: [NostrEvent] = []
        let identity = try NostrIdentity.generate()
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, _, _ in },
            unsubscribe: { _ in },
            sendEvent: { event, _ in
                sentEvents.append(event)
            },
            deriveIdentity: { _ in identity },
            now: { Date(timeIntervalSince1970: 123_456) }
        )

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        #expect(manager.sendFeedPost(content: "  hello note  ", nickname: "Builder"))

        #expect(sentEvents.count == 1)
        #expect(manager.state == .ready)
        #expect(manager.errorMessage == nil)
        #expect(manager.notes.first?.content == "hello note")
        #expect(manager.notes.first?.displayName.hasPrefix("Builder#") == true)
    }

    @Test
    func sendFeedPost_failureFormatsErrorMessageAndClearErrorRemovesIt() {
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, _, _ in },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { Date() }
        )

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        #expect(!manager.sendFeedPost(content: "hello", nickname: "Builder"))

        #expect(manager.errorMessage?.isEmpty == false)

        manager.clearError()

        #expect(manager.errorMessage == nil)
    }

    @Test
    func ingestDropsExpiredNotesAndKeepsUnexpiredOnes() throws {
        var storedHandler: ((NostrEvent) -> Void)?
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, handler, _ in
                storedHandler = handler
            },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { now }
        )

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        let identity = try NostrIdentity.generate()

        let expired = NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: now.addingTimeInterval(-3600),
            kind: .textNote,
            tags: [["g", "u4pruydq"], ["expiration", String(Int(now.timeIntervalSince1970) - 60)]],
            content: "gone"
        )
        storedHandler?(try expired.sign(with: identity.schnorrSigningKey()))

        let live = NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: now.addingTimeInterval(-3600),
            kind: .textNote,
            tags: [["g", "u4pruydq"], ["expiration", String(Int(now.timeIntervalSince1970) + 3600)]],
            content: "still here"
        )
        storedHandler?(try live.sign(with: identity.schnorrSigningKey()))

        #expect(manager.notes.count == 1)
        #expect(manager.notes.first?.content == "still here")
        #expect(manager.notes.first?.expiresAt == Date(timeIntervalSince1970: TimeInterval(Int(now.timeIntervalSince1970) + 3600)))
    }

    @Test
    func ingestIgnoresNonFiniteExpirationTagsAndPreservesValidFollowupTags() throws {
        var storedHandler: ((NostrEvent) -> Void)?
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, handler, _ in
                storedHandler = handler
            },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { currentNow }
        )

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        let identity = try NostrIdentity.generate()

        for (index, rawExpiry) in ["nan", "NaN", "inf", "+inf", "-inf", "-Infinity", "1e500", "soon"].enumerated() {
            let note = try NostrEvent(
                pubkey: identity.publicKeyHex,
                createdAt: currentNow.addingTimeInterval(TimeInterval(index)),
                kind: .textNote,
                tags: [["g", "u4pruydq"], ["expiration", rawExpiry]],
                content: "tag-\(rawExpiry)"
            ).sign(with: identity.schnorrSigningKey())
            storedHandler?(note)
        }

        // Invalid/non-finite expiration tags are ignored cleanly (`expiresAt == nil`).
        #expect(manager.notes.count == 8)
        #expect(manager.notes.allSatisfy { $0.expiresAt == nil })

        // A leading non-finite tag must not shadow a subsequent valid expiration tag.
        let pastFollowup = try NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: currentNow.addingTimeInterval(20),
            kind: .textNote,
            tags: [
                ["g", "u4pruydq"],
                ["expiration", "nan"],
                ["expiration", String(Int(currentNow.timeIntervalSince1970) - 60)]
            ],
            content: "expired-after-nan"
        ).sign(with: identity.schnorrSigningKey())
        storedHandler?(pastFollowup)
        #expect(!manager.notes.contains(where: { $0.id == pastFollowup.id.lowercased() }))

        let futureEpoch = Int(currentNow.timeIntervalSince1970) + 120
        let validFollowup = try NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: currentNow.addingTimeInterval(21),
            kind: .textNote,
            tags: [
                ["g", "u4pruydq"],
                ["expiration", "inf"],
                ["expiration", String(futureEpoch)]
            ],
            content: "expires-after-inf"
        ).sign(with: identity.schnorrSigningKey())
        storedHandler?(validFollowup)

        let storedValid = try #require(manager.notes.first(where: { $0.id == validFollowup.id.lowercased() }))
        #expect(storedValid.expiresAt == Date(timeIntervalSince1970: TimeInterval(futureEpoch)))

        currentNow = currentNow.addingTimeInterval(180)
        manager.pruneExpiredNotes()
        #expect(!manager.notes.contains(where: { $0.id == validFollowup.id.lowercased() }))
        #expect(manager.notes.count == 8)

        // Finite epoch <= 0 is still parsed as a past expiration and dropped at ingest.
        for pastEpoch in ["0", "-60"] {
            let pastNote = try NostrEvent(
                pubkey: identity.publicKeyHex,
                createdAt: currentNow,
                kind: .textNote,
                tags: [["g", "u4pruydq"], ["expiration", pastEpoch]],
                content: "past-\(pastEpoch)"
            ).sign(with: identity.schnorrSigningKey())
            storedHandler?(pastNote)
            #expect(!manager.notes.contains(where: { $0.id == pastNote.id.lowercased() }))
        }

        // Carried gateway replies with non-finite expiration tags keep nil expiresAt.
        let rootID = try #require(manager.notes.first?.id)
        let carriedReply = try NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: currentNow,
            kind: .textNote,
            tags: [["g", "u4pruydq"], ["e", rootID, "", "root"], ["expiration", "inf"]],
            content: "carried-reply-inf"
        ).sign(with: identity.schnorrSigningKey())
        manager.ingestCarriedEvent(carriedReply)
        let storedReply = try #require(manager.replies(forRootID: rootID).first(where: { $0.id == carriedReply.id.lowercased() }))
        #expect(storedReply.expiresAt == nil)

        // Direct Note initialization also drops non-finite dates instead of storing NaN/Inf.
        for nonFinite in [Date(timeIntervalSince1970: .nan), Date(timeIntervalSince1970: .infinity), Date(timeIntervalSince1970: -.infinity)] {
            let sanitized = LocationNotesManager.Note(
                id: "direct",
                pubkey: identity.publicKeyHex,
                content: "direct",
                createdAt: currentNow,
                nickname: nil,
                geohash: "u4pruydq",
                expiresAt: nonFinite
            )
            #expect(sanitized.expiresAt == nil)
        }
    }

    /// created_at is author-chosen: a note dated 2100 used to sort above
    /// every real note forever and survive the newest-first memory cap.
    @Test
    func ingestClampsFutureDatedNotesToTheBoardSkew() throws {
        var storedHandler: ((NostrEvent) -> Void)?
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var currentNow = start
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, handler, _ in
                storedHandler = handler
            },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { currentNow }
        )

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        let identity = try NostrIdentity.generate()
        let skew = TimeInterval(BoardStore.Limits.clockSkewMs) / 1000

        // Within the board's skew allowance the author's timestamp is kept,
        // so a bridged copy of a board post still dedupes against the post.
        let slightlyAhead = start.addingTimeInterval(30 * 60)
        let bridged = NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: slightlyAhead,
            kind: .textNote,
            tags: [["g", "u4pruydq"]],
            content: "bridged"
        )
        storedHandler?(try bridged.sign(with: identity.schnorrSigningKey()))
        #expect(manager.notes.first(where: { $0.content == "bridged" })?.createdAt == slightlyAhead)

        // Far-future timestamps are clamped to the edge of that allowance.
        let futureDated = NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: Date(timeIntervalSince1970: 4_102_444_800), // 2100-01-01
            kind: .textNote,
            tags: [["g", "u4pruydq"]],
            content: "pinned"
        )
        storedHandler?(try futureDated.sign(with: identity.schnorrSigningKey()))
        #expect(manager.notes.first(where: { $0.content == "pinned" })?.createdAt == start.addingTimeInterval(skew))

        // Once local time passes that edge, newer notes sort above it.
        currentNow = start.addingTimeInterval(skew + 120)
        let later = NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: start.addingTimeInterval(skew + 60),
            kind: .textNote,
            tags: [["g", "u4pruydq"]],
            content: "later"
        )
        storedHandler?(try later.sign(with: identity.schnorrSigningKey()))
        #expect(manager.notes.map(\.content) == ["later", "pinned", "bridged"])
    }

    @Test
    func pruneExpiredNotes_dropsNotesWhoseExpiryPassed() throws {
        var storedHandler: ((NostrEvent) -> Void)?
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, handler, _ in
                storedHandler = handler
            },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { currentNow }
        )

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        let identity = try NostrIdentity.generate()
        let note = NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: currentNow,
            kind: .textNote,
            tags: [["g", "u4pruydq"], ["expiration", String(Int(currentNow.timeIntervalSince1970) + 60)]],
            content: "short lived"
        )
        storedHandler?(try note.sign(with: identity.schnorrSigningKey()))
        #expect(manager.notes.count == 1)

        currentNow = currentNow.addingTimeInterval(120)
        manager.pruneExpiredNotes()

        #expect(manager.notes.isEmpty)
    }

    @Test
    func eoseWithoutConnectedRelays_showsConnectingInsteadOfEmpty() {
        var storedEOSE: (() -> Void)?
        var deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, _, eose in storedEOSE = eose },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { Date() }
        )
        deps.anyRelayConnected = { _ in false }

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        storedEOSE?()

        #expect(manager.state == .connecting)
        #expect(manager.initialLoadComplete)
    }

    @Test
    func eoseWithConnectedRelayAndNoNotes_isReadyEmpty() {
        var storedEOSE: (() -> Void)?
        var deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, _, eose in storedEOSE = eose },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { Date() }
        )
        deps.anyRelayConnected = { _ in true }

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        storedEOSE?()

        #expect(manager.state == .ready)
    }

    @Test
    func connectingState_retriesOnceARelayComesUp() {
        var storedEOSE: (() -> Void)?
        var subscribeCount = 0
        var relayUp = false
        var deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, _, eose in
                subscribeCount += 1
                storedEOSE = eose
            },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { Date() }
        )
        deps.anyRelayConnected = { _ in relayUp }

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        #expect(subscribeCount == 1)
        storedEOSE?()
        #expect(manager.state == .connecting)

        // Relay still down: no retry.
        manager.retryIfRelaysAvailable(relays: ["wss://relay.one"])
        #expect(subscribeCount == 1)

        // Relay up: re-subscribes for a fresh initial fetch.
        relayUp = true
        manager.retryIfRelaysAvailable(relays: ["wss://relay.one"])
        #expect(subscribeCount == 2)
        #expect(manager.state == .loading)
    }

    @Test @MainActor
    func networkBecameAvailable_refreshesConnectingNotesImmediately() async {
        var subscribeCount = 0
        var storedEOSE: (() -> Void)?
        let networkAvailable = PassthroughSubject<Void, Never>()
        var deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.geo"] },
            subscribe: { _, _, _, _, eose in
                subscribeCount += 1
                storedEOSE = eose
            },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { Date() }
        )
        deps.anyRelayConnected = { _ in false }
        deps.networkBecameAvailable = { networkAvailable.eraseToAnyPublisher() }

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        #expect(subscribeCount == 1)
        storedEOSE?()
        #expect(manager.state == .connecting)

        // Network returns online: manager refreshes immediately without waiting for poll.
        networkAvailable.send(())
        #expect(await TestHelpers.waitUntil({ subscribeCount == 2 && manager.state == .loading }))
    }

    @Test
    func inboundDeletionArrivingBeforeNote_suppressesMatchingAuthorOnly() throws {
        var storedHandler: ((NostrEvent) -> Void)?
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, handler, _ in storedHandler = handler },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { now }
        )

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        let author = try NostrIdentity.generate()
        let attacker = try NostrIdentity.generate()

        let deletedNote = try NostrProtocol.createGeohashTextNote(
            content: "retracted",
            geohash: "u4pruydq",
            senderIdentity: author,
            createdAt: now.addingTimeInterval(-60)
        )
        let keptNote = try NostrProtocol.createGeohashTextNote(
            content: "forged delete target",
            geohash: "u4pruydq",
            senderIdentity: author,
            createdAt: now.addingTimeInterval(-30)
        )

        // Relay delivers newer kind-5 deletions BEFORE older kind-1 notes.
        let genuineDelete = try NostrProtocol.createDeleteEvent(
            ofEventID: deletedNote.id,
            senderIdentity: author,
            geohash: "u4pruydq"
        )
        let forgedDelete = try NostrProtocol.createDeleteEvent(
            ofEventID: keptNote.id,
            senderIdentity: attacker,
            geohash: "u4pruydq"
        )
        storedHandler?(genuineDelete)
        storedHandler?(forgedDelete)

        // Now older kind-1 notes arrive in backfill.
        storedHandler?(deletedNote)
        storedHandler?(keptNote)

        #expect(manager.notes.map(\.id) == [keptNote.id.lowercased()])
    }

    @Test
    func inboundDeletionArrivingBeforeReaction_suppressesMatchingAuthorOnly() throws {
        var storedHandler: ((NostrEvent) -> Void)?
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, handler, _ in storedHandler = handler },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { now }
        )

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        let author = try NostrIdentity.generate()
        let reactor = try NostrIdentity.generate()
        let attacker = try NostrIdentity.generate()

        let note = try NostrProtocol.createGeohashTextNote(
            content: "hello",
            geohash: "u4pruydq",
            senderIdentity: author,
            createdAt: now.addingTimeInterval(-120)
        )
        let removedReaction = try NostrProtocol.createGeohashReactionEvent(
            emoji: "🔥",
            targetEventID: note.id,
            targetAuthorPubkey: author.publicKeyHex,
            geohash: "u4pruydq",
            senderIdentity: reactor,
            createdAt: now.addingTimeInterval(-60)
        )
        let keptReaction = try NostrProtocol.createGeohashReactionEvent(
            emoji: "👍",
            targetEventID: note.id,
            targetAuthorPubkey: author.publicKeyHex,
            geohash: "u4pruydq",
            senderIdentity: reactor,
            createdAt: now.addingTimeInterval(-50)
        )

        // Deliver kind-5 deletions before the kind-7 reactions arrive.
        storedHandler?(try NostrProtocol.createDeleteEvent(ofEventID: removedReaction.id, senderIdentity: reactor, geohash: "u4pruydq"))
        storedHandler?(try NostrProtocol.createDeleteEvent(ofEventID: keptReaction.id, senderIdentity: attacker, geohash: "u4pruydq"))
        storedHandler?(note)
        storedHandler?(removedReaction)
        storedHandler?(keptReaction)

        let reactions = manager.reactions(forNoteID: note.id)
        #expect(reactions.map(\.emoji) == ["👍"])
    }

    @Test
    func localDelete_survivesRefreshAndTagsNoteGeohash() throws {
        var storedHandler: ((NostrEvent) -> Void)?
        var sentEvents: [NostrEvent] = []
        let identity = try NostrIdentity.generate()
        let neighbor = try #require(Geohash.neighbors(of: "u4pruydq").first)
        var deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, handler, _ in storedHandler = handler },
            unsubscribe: { _ in },
            sendEvent: { event, _ in sentEvents.append(event) },
            deriveIdentity: { _ in try NostrIdentity.generate() },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        deps.publicIdentity = { identity }

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        let noteEvent = try NostrProtocol.createGeohashTextNote(
            content: "neighbor note",
            geohash: neighbor,
            senderIdentity: identity,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        storedHandler?(noteEvent)
        let note = try #require(manager.notes.first)
        #expect(manager.delete(note: note))
        #expect(manager.notes.isEmpty)

        // Deletion event must tag the note's own geohash (neighbor).
        let deletion = try #require(sentEvents.first { $0.kind == NostrProtocol.EventKind.deletion.rawValue })
        #expect(deletion.tags.contains(["g", neighbor]))

        // Refreshing and replaying the deleted event must not resurrect it.
        manager.refresh()
        storedHandler?(noteEvent)
        #expect(manager.notes.isEmpty)
    }

    @Test
    func staleSubscriptionCallbacks_areIgnoredAfterRefreshAndCancel() throws {
        var handlers: [(NostrEvent) -> Void] = []
        var eoses: [() -> Void] = []
        var deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, handler, eose in
                handlers.append(handler)
                if let eose { eoses.append(eose) }
            },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        deps.anyRelayConnected = { _ in false }

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        manager.refresh()
        #expect(handlers.count == 2)
        #expect(eoses.count == 2)

        // Firing the first subscription's stale EOSE must not mark the second subscription loaded/connecting.
        eoses[0]()
        #expect(!manager.initialLoadComplete)
        #expect(manager.state == .loading)

        // Cancelling must ignore late events from the cancelled subscription.
        manager.cancel()
        let identity = try NostrIdentity.generate()
        let lateEvent = try NostrProtocol.createGeohashTextNote(
            content: "late",
            geohash: "u4pruydq",
            senderIdentity: identity
        )
        handlers[1](lateEvent)
        #expect(manager.notes.isEmpty)
        #expect(manager.state == .idle)
    }

    @Test
    func sendFeedPost_failsWhenActivationDisallowed() throws {
        var sendCalled = false
        var deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, _, _ in },
            unsubscribe: { _ in },
            sendEvent: { _, _ in sendCalled = true },
            deriveIdentity: { _ in try NostrIdentity.generate() },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        deps.activationAllowed = { false }

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        #expect(!manager.sendFeedPost(content: "offline feed post", nickname: "alice"))
        #expect(!sendCalled)
        #expect(manager.notes.isEmpty)
        #expect(manager.errorMessage != nil)
    }

    @Test
    func pool_sharesOneManagerPerGeohash_andCancelsOnLastRelease() {
        var subscribeCount = 0
        var unsubscribeCount = 0
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, _, _ in subscribeCount += 1 },
            unsubscribe: { _ in unsubscribeCount += 1 },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let pool = LocationNotesPool(makeManager: { LocationNotesManager(geohash: $0, dependencies: deps) })

        let first = pool.acquire("u4pruydq")
        let second = pool.acquire("U4PRUYDQ")

        #expect(first === second)
        #expect(subscribeCount == 1)

        pool.release(first)
        #expect(unsubscribeCount == 0)
        #expect(first.state != .idle)

        pool.release(second)
        #expect(unsubscribeCount == 1)
        #expect(first.state == .idle)

        // An instance the pool never owned degrades to cancel.
        let stray = LocationNotesManager(geohash: "u4pruydp", dependencies: deps)
        pool.release(stray)
        #expect(unsubscribeCount == 2)
        #expect(stray.state == .idle)
    }

    @Test
    func pool_reacquireAfterFullRelease_bringsSubscriptionBackUp() {
        var subscribeCount = 0
        var unsubscribeCount = 0
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, _, _ in subscribeCount += 1 },
            unsubscribe: { _ in unsubscribeCount += 1 },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let pool = LocationNotesPool(makeManager: { LocationNotesManager(geohash: $0, dependencies: deps) })

        let first = pool.acquire("u4pruydq")
        #expect(subscribeCount == 1)

        pool.release(first)
        #expect(unsubscribeCount == 1)
        #expect(first.state == .idle)

        let second = pool.acquire("u4pruydq")
        #expect(subscribeCount == 2)
        #expect(second.state != .idle)

        pool.release(second)
        #expect(unsubscribeCount == 2)
    }

    /// The Home Feed keeps every saved place open. Relay posts for a place go to
    /// the mesh only while its own feed is on screen, or nearby peers could read
    /// the list of saved places from what a gateway passes on.
    @Test
    func pool_passesRelayPostsToMeshOnlyWhileThePlaceIsViewed() throws {
        var storedHandler: ((NostrEvent) -> Void)?
        var passedToMesh: [String] = []
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var now = start
        var deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, handler, _ in storedHandler = handler },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { now }
        )
        deps.rebroadcastToMesh = { event, geohash in
            #expect(geohash == "u4pruydq")
            passedToMesh.append(event.content)
        }
        let author = try NostrIdentity.generate()
        func receive(_ content: String, secondsAgo: TimeInterval = 0, expiresAt: Date? = nil) throws -> NostrEvent {
            let event = try NostrProtocol.createGeohashTextNote(
                content: content,
                geohash: "u4pruydq",
                senderIdentity: author,
                expiresAt: expiresAt,
                createdAt: now.addingTimeInterval(-secondsAgo)
            )
            storedHandler?(event)
            return event
        }
        let pool = LocationNotesPool(makeManager: { LocationNotesManager(geohash: $0, dependencies: deps) })

        let homeFeed = pool.acquire("u4pruydq")
        let deleted = try receive("deleted")
        pool.retractEvent(id: deleted.id, geohash: "u4pruydq")
        // These expire before the place is opened, the first ones while others arrive.
        for index in 1...5 {
            _ = try receive("expires soon \(index)", expiresAt: start.addingTimeInterval(30))
        }
        _ = try receive("expires later", expiresAt: start.addingTimeInterval(90))
        now = start.addingTimeInterval(60)
        // Relays send stored posts newest first, and more of them than are kept.
        _ = try receive("before")
        for index in 1...40 {
            _ = try receive("history \(index)", secondsAgo: TimeInterval(index) * 20)
        }
        // The gateway does not pass these on, so they must not push out the others.
        for index in 1...33 {
            _ = try receive("future \(index)", secondsAgo: -3_600)
            _ = try receive("old \(index)", secondsAgo: 3_600)
            _ = try receive("\(index) " + String(repeating: "😀", count: 5_000), secondsAgo: -1)
        }
        #expect(homeFeed.notes.filter { !$0.content.hasPrefix("expires") }.count == 140)
        #expect(passedToMesh.isEmpty)
        now = start.addingTimeInterval(120)

        // Opening the place passes on the newest of what arrived before, once:
        // 32 posts are kept, of which one has expired. The deleted one took no place.
        let placeFeed = pool.acquire("u4pruydq", forViewing: true)
        let secondWindow = pool.acquire("u4pruydq", forViewing: true)
        #expect(passedToMesh == ["before"] + (1...30).map { "history \($0)" })
        passedToMesh = ["before"]
        _ = try receive("viewed")
        #expect(passedToMesh == ["before", "viewed"])

        pool.release(secondWindow, forViewing: true)
        _ = try receive("still viewed")
        #expect(passedToMesh == ["before", "viewed", "still viewed"])

        pool.release(placeFeed, forViewing: true)
        _ = try receive("after")
        #expect(passedToMesh == ["before", "viewed", "still viewed"])
        pool.release(homeFeed)
    }

    @Test
    func poolRetractEvent_removesBridgedNoteFromCoveringManagers() throws {
        var storedHandler: ((NostrEvent) -> Void)?
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, handler, _ in storedHandler = handler },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let pool = LocationNotesPool(makeManager: { LocationNotesManager(geohash: $0, dependencies: deps) })
        let manager = pool.acquire("u4pruydq")

        let identity = try NostrIdentity.generate()
        let bridged = try NostrProtocol.createGeohashTextNote(
            content: "bridged notice",
            geohash: "u4pruydq",
            senderIdentity: identity,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        storedHandler?(bridged)
        #expect(manager.notes.count == 1)

        pool.retractEvent(id: bridged.id, geohash: "u4pruydq")
        #expect(manager.notes.isEmpty)

        // Replaying the retracted event must not resurrect it.
        storedHandler?(bridged)
        #expect(manager.notes.isEmpty)

        pool.release(manager)
    }

    @Test
    func inboundNote_ignoresUntrustedUrgentTagAndRejectsOversizedContent() throws {
        var storedHandler: ((NostrEvent) -> Void)?
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, handler, _ in storedHandler = handler },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { now }
        )

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        let identity = try NostrIdentity.generate()

        // Untrusted ["t", "urgent"] tag on public Nostr notes must not elevate urgency.
        let urgentSpoof = try NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: now,
            kind: .textNote,
            tags: [["g", "u4pruydq"], ["t", "urgent"]],
            content: "not actually urgent"
        ).sign(with: identity.schnorrSigningKey())
        storedHandler?(urgentSpoof)
        #expect(manager.notes.count == 1)
        #expect(manager.notes.first?.isUrgent == false)

        // Oversized event content must be dropped before state mutation.
        let oversized = try NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: now.addingTimeInterval(1),
            kind: .textNote,
            tags: [["g", "u4pruydq"]],
            content: String(repeating: "a", count: 16_001)
        ).sign(with: identity.schnorrSigningKey())
        storedHandler?(oversized)
        #expect(manager.notes.count == 1)
    }

    @Test
    func liveDeletionRetractionReactionToggleAndFeedPostSuccessPaths() throws {
        var storedHandler: ((NostrEvent) -> Void)?
        var sentEvents: [NostrEvent] = []
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let ownIdentity = try NostrIdentity.generate()
        let attacker = try NostrIdentity.generate()
        let replyAuthor = try NostrIdentity.generate()

        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, handler, _ in storedHandler = handler },
            unsubscribe: { _ in },
            sendEvent: { event, _ in sentEvents.append(event) },
            deriveIdentity: { _ in ownIdentity },
            now: { now }
        )

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)

        // 1. sendFeedPost publishes a kind-1 note and adds it locally.
        #expect(manager.sendFeedPost(content: "Feed hello", nickname: "alice"))
        #expect(sentEvents.count == 1)
        let rootNote = try #require(manager.notes.first)
        #expect(rootNote.content == "Feed hello")

        // 2. toggleReaction adds a kind-7 reaction, then toggles it off with a kind-5 deletion.
        #expect(manager.toggleReaction(emoji: "🔥", on: rootNote))
        #expect(sentEvents.count == 2)
        #expect(manager.reactions(forNoteID: rootNote.id).first(where: { $0.emoji == "🔥" })?.count == 1)

        #expect(manager.toggleReaction(emoji: "🔥", on: rootNote))
        #expect(sentEvents.count == 3)
        #expect(sentEvents.last?.kind == NostrProtocol.EventKind.deletion.rawValue)
        #expect(manager.reactions(forNoteID: rootNote.id).isEmpty)

        // 3. Inbound kind-7 reaction + kind-5 deletion: attacker cannot delete, actor can.
        let actorReaction = try NostrProtocol.createGeohashReactionEvent(
            emoji: "👍",
            targetEventID: rootNote.id,
            targetAuthorPubkey: rootNote.pubkey,
            geohash: "u4pruydq",
            senderIdentity: replyAuthor,
            createdAt: now.addingTimeInterval(2)
        )
        storedHandler?(actorReaction)
        #expect(manager.reactions(forNoteID: rootNote.id).first(where: { $0.emoji == "👍" })?.count == 1)

        let attackerDeleteReaction = try NostrProtocol.createDeleteEvent(
            ofEventID: actorReaction.id,
            senderIdentity: attacker,
            geohash: "u4pruydq"
        )
        storedHandler?(attackerDeleteReaction)
        #expect(manager.reactions(forNoteID: rootNote.id).first(where: { $0.emoji == "👍" })?.count == 1)

        let actorDeleteReaction = try NostrProtocol.createDeleteEvent(
            ofEventID: actorReaction.id,
            senderIdentity: replyAuthor,
            geohash: "u4pruydq"
        )
        storedHandler?(actorDeleteReaction)
        #expect(manager.reactions(forNoteID: rootNote.id).isEmpty)

        // 4. Inbound reply + author-scoped kind-5 deletion removes reply and cleans up map.
        let reply1 = try NostrEvent(
            pubkey: replyAuthor.publicKeyHex,
            createdAt: now.addingTimeInterval(5),
            kind: .textNote,
            tags: [["g", "u4pruydq"], ["e", rootNote.id, "", "root"]],
            content: "reply one"
        ).sign(with: replyAuthor.schnorrSigningKey())
        let reply2 = try NostrEvent(
            pubkey: replyAuthor.publicKeyHex,
            createdAt: now.addingTimeInterval(6),
            kind: .textNote,
            tags: [["g", "u4pruydq"], ["e", rootNote.id, "", "root"]],
            content: "reply two"
        ).sign(with: replyAuthor.schnorrSigningKey())
        storedHandler?(reply1)
        storedHandler?(reply2)
        #expect(manager.repliesByRootID[rootNote.id]?.count == 2)

        // Attacker cannot delete reply1; author can.
        storedHandler?(try NostrProtocol.createDeleteEvent(ofEventID: reply1.id, senderIdentity: attacker, geohash: "u4pruydq"))
        #expect(manager.repliesByRootID[rootNote.id]?.count == 2)
        storedHandler?(try NostrProtocol.createDeleteEvent(ofEventID: reply1.id, senderIdentity: replyAuthor, geohash: "u4pruydq"))
        #expect(manager.repliesByRootID[rootNote.id]?.count == 1)

        // retractLocalEvent removes remaining reply and cleans up empty bucket.
        manager.retractLocalEvent(id: reply2.id)
        #expect(manager.repliesByRootID[rootNote.id] == nil)

        // 5. Attacker cannot delete top-level note; author kind-5 deletes it.
        storedHandler?(try NostrProtocol.createDeleteEvent(ofEventID: rootNote.id, senderIdentity: attacker, geohash: "u4pruydq"))
        #expect(manager.notes.count == 1)
        storedHandler?(try NostrProtocol.createDeleteEvent(ofEventID: rootNote.id, senderIdentity: ownIdentity, geohash: "u4pruydq"))
        #expect(manager.notes.isEmpty)
    }

    @Test
    func pruneReactionState_dropsOwnReactionOnlyForEvictedNote() throws {
        var storedHandler: ((NostrEvent) -> Void)?
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let ownIdentity = try NostrIdentity.generate()
        let author = try NostrIdentity.generate()
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, handler, _ in storedHandler = handler },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in ownIdentity },
            now: { now }
        )
        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)

        let evictedEvent = try NostrProtocol.createGeohashTextNote(
            content: "old note",
            geohash: "u4pruydq",
            senderIdentity: author,
            createdAt: now.addingTimeInterval(-120)
        )
        let keptEvent = try NostrProtocol.createGeohashTextNote(
            content: "new note",
            geohash: "u4pruydq",
            senderIdentity: author,
            createdAt: now.addingTimeInterval(-60)
        )
        storedHandler?(evictedEvent)
        storedHandler?(keptEvent)
        let evicted = try #require(manager.notes.first { $0.id == evictedEvent.id.lowercased() })
        let kept = try #require(manager.notes.first { $0.id == keptEvent.id.lowercased() })
        #expect(manager.toggleReaction(emoji: "🔥", on: evicted))
        #expect(manager.toggleReaction(emoji: "🔥", on: kept))

        let evictedKey = LocationNotesManager.reactionTargetKey(targetID: evicted.id, emoji: "🔥")
        let keptKey = LocationNotesManager.reactionTargetKey(targetID: kept.id, emoji: "🔥")
        #expect(manager.ownReactionEventIDs.keys.sorted() == [evictedKey, keptKey].sorted())

        manager.pruneReactionState(forEvictedTargetIDs: [evicted.id])

        // Own-reaction keys are "target\u{0}emoji". A split on "|" kept the evicted key.
        #expect(manager.ownReactionEventIDs.keys.sorted() == [keptKey])
        #expect(manager.reactions(forNoteID: evicted.id).isEmpty)
        #expect(manager.reactions(forNoteID: kept.id).map(\.emoji) == ["🔥"])
    }

    @Test
    func onlineTransitions_skipsCurrentValueAndFiresWhenAFlagTurnsOn() {
        // Like @Published, CurrentValueSubject sends its current value on subscribe.
        let isConnected = CurrentValueSubject<Bool, Never>(true)
        let activationAllowed = CurrentValueSubject<Bool, Never>(true)
        var fired = 0
        let cancellable = LocationNotesDependencies.onlineTransitions(
            isConnected: isConnected.eraseToAnyPublisher(),
            activationAllowed: activationAllowed.eraseToAnyPublisher()
        ).sink { fired += 1 }

        #expect(fired == 0)
        isConnected.send(true)
        #expect(fired == 0)
        isConnected.send(false)
        isConnected.send(true)
        #expect(fired == 1)
        activationAllowed.send(false)
        activationAllowed.send(true)
        #expect(fired == 2)
        cancellable.cancel()
    }

    @Test @MainActor
    func firstOpenWhileOnline_subscribesOnce_andStillRefreshesWhenNetworkReturns() async throws {
        var subscribeCount = 0
        var unsubscribeCount = 0
        let isConnected = CurrentValueSubject<Bool, Never>(true)
        let activationAllowed = CurrentValueSubject<Bool, Never>(true)
        var deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.geo"] },
            subscribe: { _, _, _, _, _ in subscribeCount += 1 },
            unsubscribe: { _ in unsubscribeCount += 1 },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { Date() }
        )
        deps.networkBecameAvailable = {
            LocationNotesDependencies.onlineTransitions(
                isConnected: isConnected.eraseToAnyPublisher(),
                activationAllowed: activationAllowed.eraseToAnyPublisher()
            )
        }

        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        // Let any queued sink hop run before counting.
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(subscribeCount == 1)
        #expect(unsubscribeCount == 0)
        #expect(manager.state == .loading)

        // Still loading (no EOSE yet) and the network drops and returns: refresh once.
        isConnected.send(false)
        isConnected.send(true)
        #expect(await TestHelpers.waitUntil({ subscribeCount == 2 }))
        #expect(unsubscribeCount == 1)
        #expect(manager.state == .loading)
    }

    @Test @MainActor
    func offMainDeallocation_invalidatesExpiryAndConnectivityTimersSafely() async {
        final class ReleaseBox<Value>: @unchecked Sendable {
            var value: Value?
            init(_ value: Value) { self.value = value }
        }

        var storedEOSE: (() -> Void)?
        var unsubscribedIDs: [String] = []
        var deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.geo"] },
            subscribe: { _, _, _, _, onEOSE in storedEOSE = onEOSE },
            unsubscribe: { unsubscribedIDs.append($0) },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in throw TestError.shouldNotDerive },
            now: { Date() }
        )
        deps.anyRelayConnected = { _ in false }

        let (box, isDeallocated): (ReleaseBox<LocationNotesManager>, () -> Bool) = {
            let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
            // Arm both `expiryPruneTimer` and `connectivityRetryTimer`.
            manager.armExpiryPruneTimerIfNeeded()
            storedEOSE?()
            #expect(manager.state == .connecting)
            return (ReleaseBox(manager), { [weak manager] in manager == nil })
        }()

        let releasedOffMain = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let offMain = !Thread.isMainThread
                box.value = nil
                continuation.resume(returning: offMain)
            }
        }
        #expect(releasedOffMain)
        #expect(isDeallocated())

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        let unsubscribed = await TestHelpers.waitUntil { unsubscribedIDs.count == 1 }
        #expect(unsubscribed)
    }

    @Test
    func combiningMarkBombAndReactionCaps_preventMainThreadFreezeAndUnboundedGrowth() throws {
        var storedHandler: ((NostrEvent) -> Void)?
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let ownIdentity = try NostrIdentity.generate()
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, handler, _ in storedHandler = handler },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in ownIdentity },
            now: { now }
        )
        let manager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        let author = try NostrIdentity.generate()

        // 1. Single-grapheme combining-mark bomb exceeding 16,000 UTF-8 bytes is rejected.
        let bomb = "a" + String(repeating: "\u{0301}", count: 9_000)
        #expect(bomb.count == 1)
        let bombEvent = try NostrEvent(
            pubkey: author.publicKeyHex,
            createdAt: now,
            kind: .textNote,
            tags: [["g", "u4pruydq"]],
            content: bomb
        ).sign(with: author.schnorrSigningKey())
        storedHandler?(bombEvent)
        #expect(manager.notes.isEmpty)

        // 2. Combining marks within 16,000 UTF-8 bytes are clamped per cluster.
        let zalgo = "Z" + String(repeating: "\u{0301}", count: 200)
        let noteEvent = try NostrEvent(
            pubkey: author.publicKeyHex,
            createdAt: now.addingTimeInterval(1),
            kind: .textNote,
            tags: [["g", "u4pruydq"]],
            content: zalgo
        ).sign(with: author.schnorrSigningKey())
        storedHandler?(noteEvent)
        let note = try #require(manager.notes.first)
        #expect(note.content.unicodeScalars.count == 1 + String.maxCombiningMarksPerCluster)

        // 3. Combining-mark-stuffed emoji reactions are rejected, while `❤️`, keycap `1️⃣`,
        //    and multi-component ZWJ emoji like `🏳️‍⚧️` remain allowed.
        #expect(NostrProtocol.normalizeReactionContent("❤️\u{0301}") == nil)
        #expect(NostrProtocol.normalizeReactionContent("❤️\u{FE0F}") == nil)
        #expect(NostrProtocol.normalizeReactionContent("❤️\u{200D}\u{FE0F}") == nil)
        #expect(NostrProtocol.normalizeReactionContent("❤️\u{200D}") == nil)
        #expect(NostrProtocol.normalizeReactionContent("❤️") == "❤️")
        #expect(NostrProtocol.normalizeReactionContent("1️⃣") == "1️⃣")
        #expect(NostrProtocol.normalizeReactionContent("🏳️‍⚧️") == "🏳️‍⚧️")
        #expect(NostrProtocol.normalizeReactionContent("❤️‍🔥") == "❤️‍🔥")

        // 4. applyReaction enforces per-note distinct-emoji and per-emoji actor caps.
        let emojiScalars: [UInt32] = Array(0x1F600...(0x1F600 + 49))
        for (i, codePoint) in emojiScalars.enumerated() {
            let emoji = String(UnicodeScalar(codePoint)!)
            manager.applyReaction(
                targetID: note.id,
                emoji: emoji,
                actorPubkey: String(format: "%064x", i + 1),
                eventID: "react-emoji-\(i)"
            )
        }
        #expect(manager.reactions(forNoteID: note.id).count == LocationNotesManager.maxDistinctEmojisPerNote)

        let cappedEmoji = String(UnicodeScalar(emojiScalars[0])!)
        for actorIdx in 0..<(LocationNotesManager.maxActorsPerReaction + 50) {
            manager.applyReaction(
                targetID: note.id,
                emoji: cappedEmoji,
                actorPubkey: String(format: "%064x", 10_000 + actorIdx),
                eventID: "react-actor-\(actorIdx)"
            )
        }
        let firstCount = manager.reactions(forNoteID: note.id).first(where: { $0.emoji == cappedEmoji })?.count
        #expect(firstCount == LocationNotesManager.maxActorsPerReaction)

        // 5. React -> remove last actor -> re-add produces a single unique reaction entry (no duplicate ForEach IDs).
        let toggleTarget = "toggle-note-\(UUID().uuidString.lowercased())"
        let actorA = String(format: "%064x", 99_001)
        manager.applyReaction(targetID: toggleTarget, emoji: "🔥", actorPubkey: actorA, eventID: "toggle-1")
        manager.removeReaction(targetID: toggleTarget, emoji: "🔥", actorPubkey: actorA)
        #expect(manager.reactions(forNoteID: toggleTarget).isEmpty)
        manager.applyReaction(targetID: toggleTarget, emoji: "🔥", actorPubkey: actorA, eventID: "toggle-2")
        let toggledReactions = manager.reactions(forNoteID: toggleTarget)
        #expect(toggledReactions == [AggregatedReaction(emoji: "🔥", count: 1, includesCurrentUser: false)])
    }

    private enum TestError: Error {
        case shouldNotDerive
    }
}
