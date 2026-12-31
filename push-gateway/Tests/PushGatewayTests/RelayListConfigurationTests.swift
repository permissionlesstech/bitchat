//
// RelayListConfigurationTests.swift
// PushGatewayTests
//

import Foundation
import Testing
@testable import PushGatewayCore

struct RelayListConfigurationTests {
    @Test func unsetOrBlankValueGivesTheDefaultRelays() {
        #expect(RelayWatcher.relays(fromEnvironmentValue: nil) == RelayWatcher.defaultRelays)
        #expect(RelayWatcher.relays(fromEnvironmentValue: "") == RelayWatcher.defaultRelays)
        #expect(RelayWatcher.relays(fromEnvironmentValue: " \n") == RelayWatcher.defaultRelays)
    }

    @Test func valueWithRelaysGivesOnlyThoseRelays() {
        #expect(
            RelayWatcher.relays(fromEnvironmentValue: " wss://a.example , wss://b.example/path,")
                == ["wss://a.example", "wss://b.example/path"]
        )
        // An entry that is not `wss://` is left out, as before.
        #expect(
            RelayWatcher.relays(fromEnvironmentValue: "ws://plain.example,wss://a.example")
                == ["wss://a.example"]
        )
    }

    @Test func valueWithNoRelayIsAnErrorAndNotTheDefaultRelays() {
        // The operator named relays. The public default list must not replace them.
        #expect(RelayWatcher.relays(fromEnvironmentValue: "ws://private.example:7777") == nil)
        #expect(RelayWatcher.relays(fromEnvironmentValue: "relay.example.com, https://relay.example.com") == nil)
        #expect(RelayWatcher.relays(fromEnvironmentValue: ",") == nil)
    }
}
