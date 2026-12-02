import Foundation
import Testing
@testable import Tor

@Suite("TorURLSession Stream Isolation & Fail-Closed Configuration")
struct TorURLSessionTests {
    @Test func distinctIsolationContextsReturnDistinctEphemeralSessions() {
        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        manager.setProxyMode(useTor: true)

        let contexts = TorURLSession.IsolationContext.allCases
        #expect(contexts.count == 6)
        var seen: [ObjectIdentifier] = []
        for context in contexts {
            let session = manager.session(for: context)
            let id = ObjectIdentifier(session)
            #expect(!seen.contains(id), "Context \(context.rawValue) must have a distinct URLSession")
            seen.append(id)
            // Repeat lookups return the cached session for the same context.
            #expect(manager.session(for: context) === session)
            // Configuration must be ephemeral (no disk caches or shared cookie jars).
            #expect(session.configuration.urlCache == nil)
            #expect(session.configuration.httpCookieAcceptPolicy == .never)
            #expect(session.configuration.httpShouldSetCookies == false)
        }
    }

    @Test func rebuildRotatesEpochNonceAndInvalidatesCachedSessions() {
        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        manager.setProxyMode(useTor: true)

        let initialEpoch = manager.currentEpochNonce
        let initialNostr = manager.session(for: .nostr)
        let initialBlossom = manager.session(for: .blossom)

        manager.rebuild()

        let rotatedEpoch = manager.currentEpochNonce
        let rebuiltNostr = manager.session(for: .nostr)
        let rebuiltBlossom = manager.session(for: .blossom)

        #expect(rotatedEpoch != initialEpoch)
        #expect(rebuiltNostr !== initialNostr)
        #expect(rebuiltBlossom !== initialBlossom)
    }

    @Test func togglingProxyModeRebuildsAndRotatesEpoch() {
        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        manager.setProxyMode(useTor: true)
        let torEpoch = manager.currentEpochNonce
        let torSession = manager.session(for: .cashu)

        manager.setProxyMode(useTor: false)
        let directEpoch = manager.currentEpochNonce
        let directSession = manager.session(for: .cashu)

        #expect(directEpoch != torEpoch)
        #expect(directSession !== torSession)
    }
}
