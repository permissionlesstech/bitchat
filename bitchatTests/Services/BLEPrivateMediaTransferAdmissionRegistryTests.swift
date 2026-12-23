//
// BLEPrivateMediaTransferAdmissionRegistryTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import bitchat

struct BLEPrivateMediaTransferAdmissionRegistryTests {
    private static let limit = 512

    @Test
    func cancelAllReleasesEveryActiveSlot() {
        let registry = BLEPrivateMediaTransferAdmissionRegistry { _ in }
        for index in 0..<Self.limit {
            #expect(registry.begin("old-\(index)") == .admitted)
        }
        #expect(registry.begin("too-many") == .capacityExhausted)

        registry.cancelAll()

        #expect(!registry.isActive("old-0"))
        #expect(registry.begin("old-0") == .alreadyKnown)
        #expect(registry.begin("new") == .admitted)
    }

    @Test
    func finishAfterCancelAllKeepsTheTombstoneLimit() {
        let registry = BLEPrivateMediaTransferAdmissionRegistry { _ in }
        for index in 0..<10 {
            #expect(registry.begin("old-\(index)") == .admitted)
        }

        registry.cancelAll()
        for index in 0..<10 {
            registry.finish("old-\(index)")
        }
        for index in 0..<(Self.limit + 10) {
            registry.cancel("cancelled-\(index)")
        }

        #expect(registry.count == Self.limit)
    }
}
