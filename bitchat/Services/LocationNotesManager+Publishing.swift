import BitLogger
import Foundation

extension LocationNotesManager {
    /// One-shot dead-drop publish without holding a subscription: pins a
    /// note to `geohash` that expires via NIP-40. Returns false when no geo
    /// relays are known or signing fails.
    @MainActor
    static func postDrop(
        content: String,
        nickname: String,
        geohash: String,
        expiry: TimeInterval = TransportConfig.locationDropExpirySeconds,
        dependencies: LocationNotesDependencies = .live
    ) -> Bool {
        guard let trimmed = content.trimmedOrNilIfEmpty else { return false }
        let normalizedGeohash = geohash.lowercased()
        let relays = dependencies.relayLookup(normalizedGeohash, TransportConfig.nostrGeoRelayCount)
        guard dependencies.activationAllowed(), !relays.isEmpty else {
            SecureLogger.warning("LocationNotesManager: drop blocked, relays unavailable for geohash=\(normalizedGeohash)", category: .nostr)
            return false
        }
        do {
            let identity = try dependencies.deriveIdentity(normalizedGeohash)
            let event = try NostrProtocol.createGeohashTextNote(
                content: trimmed,
                geohash: normalizedGeohash,
                senderIdentity: identity,
                nickname: nickname,
                expiresAt: dependencies.now().addingTimeInterval(expiry)
            )
            dependencies.sendEvent(event, relays)
            return true
        } catch {
            SecureLogger.error("LocationNotesManager: failed to post drop: \(error)", category: .nostr)
            return false
        }
    }
}
