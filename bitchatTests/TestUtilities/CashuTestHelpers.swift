//
// CashuTestHelpers.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
@testable import bitchat

extension CashuWalletStore {
    /// A store that ignores the process-wide privacy mode. The production default
    /// reads `UserDefaults.standard`, so a parallel test that switches it to Stealth
    /// would clear this store's history mid-test. Tests that check Stealth behaviour
    /// pass their own closure to `init` instead.
    static func makeForTesting(
        keychain: KeychainManagerProtocol,
        fileStore: AppSupportFileStore,
        mintClient: CashuMintClientProtocol = CashuMintClient.shared,
        now: @escaping () -> Date = Date.init,
        readData: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) }
    ) -> CashuWalletStore {
        CashuWalletStore(
            keychain: keychain,
            fileStore: fileStore,
            mintClient: mintClient,
            now: now,
            readData: readData,
            shouldPersistTransactionMetadata: { true }
        )
    }
}
