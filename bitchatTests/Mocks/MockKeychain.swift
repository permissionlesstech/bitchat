//
// MockKeychain.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import BitFoundation
@testable import bitchat

final class MockKeychain: KeychainManagerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var serviceStorage: [String: [String: Data]] = [:]

    // BCH-01-009: Configurable error simulation for testing
    private var _simulatedReadError: KeychainReadResult?
    private var _simulatedReadErrorKeys: Set<String>?
    private var _simulatedSaveError: KeychainSaveResult?
    private var _simulatedGenericReadError: KeychainReadResult?
    private var _simulatedDeleteAllResult = true
    private var _simulatedIdentityDeleteFailure = false
    private var _simulatedIdentitySaveFailure = false
    private var _simulatedGenericDeleteFailure = false
    private var _deleteAllCallCount = 0
    private var _saveIdentityKeyCallCount = 0
    private var _getIdentityKeyCallCount = 0
    private var _loadCallCount = 0

    var simulatedReadError: KeychainReadResult? {
        get { lock.withLock { _simulatedReadError } }
        set { lock.withLock { _simulatedReadError = newValue } }
    }
    var simulatedReadErrorKeys: Set<String>? {
        get { lock.withLock { _simulatedReadErrorKeys } }
        set { lock.withLock { _simulatedReadErrorKeys = newValue } }
    }
    var simulatedSaveError: KeychainSaveResult? {
        get { lock.withLock { _simulatedSaveError } }
        set { lock.withLock { _simulatedSaveError = newValue } }
    }
    var simulatedGenericReadError: KeychainReadResult? {
        get { lock.withLock { _simulatedGenericReadError } }
        set { lock.withLock { _simulatedGenericReadError = newValue } }
    }
    var simulatedDeleteAllResult: Bool {
        get { lock.withLock { _simulatedDeleteAllResult } }
        set { lock.withLock { _simulatedDeleteAllResult = newValue } }
    }
    /// When true, identity key deletes fail and delete nothing, as with a locked keychain.
    var simulatedIdentityDeleteFailure: Bool {
        get { lock.withLock { _simulatedIdentityDeleteFailure } }
        set { lock.withLock { _simulatedIdentityDeleteFailure = newValue } }
    }
    /// When true, `saveIdentityKey` fails and stores nothing.
    var simulatedIdentitySaveFailure: Bool {
        get { lock.withLock { _simulatedIdentitySaveFailure } }
        set { lock.withLock { _simulatedIdentitySaveFailure = newValue } }
    }
    /// When true, `delete(key:service:)` deletes nothing, as with a locked keychain.
    var simulatedGenericDeleteFailure: Bool {
        get { lock.withLock { _simulatedGenericDeleteFailure } }
        set { lock.withLock { _simulatedGenericDeleteFailure = newValue } }
    }
    var deleteAllCallCount: Int { lock.withLock { _deleteAllCallCount } }
    var saveIdentityKeyCallCount: Int { lock.withLock { _saveIdentityKeyCallCount } }
    var getIdentityKeyCallCount: Int { lock.withLock { _getIdentityKeyCallCount } }
    var loadCallCount: Int { lock.withLock { _loadCallCount } }

    func saveIdentityKey(_ keyData: Data, forKey key: String) -> Bool {
        lock.withLock {
            _saveIdentityKeyCallCount += 1
            guard !_simulatedIdentitySaveFailure else { return false }
            storage[key] = keyData
            return true
        }
    }

    func getIdentityKey(forKey key: String) -> Data? {
        lock.withLock {
            _getIdentityKeyCallCount += 1
            if simulatedReadFaultLocked(forKey: key) != nil {
                return nil
            }
            return storage[key]
        }
    }

    /// The simulated read error for `key`. With no key filter, it applies to every key.
    private func simulatedReadFaultLocked(forKey key: String) -> KeychainReadResult? {
        guard _simulatedReadErrorKeys?.contains(key) ?? true else { return nil }
        return _simulatedReadError
    }

    func deleteIdentityKey(forKey key: String) -> Bool {
        lock.withLock {
            guard !_simulatedIdentityDeleteFailure else { return false }
            storage.removeValue(forKey: key)
            return true
        }
    }

    func deleteIdentityKeys(withPrefix prefix: String) -> Bool {
        lock.withLock {
            guard !_simulatedIdentityDeleteFailure else { return false }
            storage = storage.filter { !$0.key.hasPrefix(prefix) }
            return true
        }
    }

    func deleteAllKeychainData() -> Bool {
        lock.withLock {
            _deleteAllCallCount += 1
            guard _simulatedDeleteAllResult else { return false }
            storage.removeAll()
            serviceStorage.removeAll()
            return true
        }
    }

    func secureClear(_ data: inout Data) {
        data = Data()
    }

    func verifyIdentityKeyExists() -> Bool {
        lock.withLock {
            storage["identity_noiseStaticKey"] != nil
        }
    }

    // BCH-01-009: New methods with proper error classification
    func getIdentityKeyWithResult(forKey key: String) -> KeychainReadResult {
        lock.withLock {
            _getIdentityKeyCallCount += 1
            if let simulated = simulatedReadFaultLocked(forKey: key) {
                return simulated
            }
            if let data = storage[key] {
                return .success(data)
            }
            return .itemNotFound
        }
    }

    func saveIdentityKeyWithResult(_ keyData: Data, forKey key: String) -> KeychainSaveResult {
        lock.withLock {
            _saveIdentityKeyCallCount += 1
            if let simulated = _simulatedSaveError {
                return simulated
            }
            storage[key] = keyData
            return .success
        }
    }

    // MARK: - Generic Data Storage (consolidated from KeychainHelper)

    func save(key: String, data: Data, service: String, accessible: CFString?) {
        lock.withLock {
            if serviceStorage[service] == nil {
                serviceStorage[service] = [:]
            }
            serviceStorage[service]?[key] = data
        }
    }

    func load(key: String, service: String) -> Data? {
        lock.withLock {
            _loadCallCount += 1
            if _simulatedGenericReadError != nil {
                return nil
            }
            return serviceStorage[service]?[key]
        }
    }

    func loadWithResult(key: String, service: String) -> KeychainReadResult {
        lock.withLock {
            _loadCallCount += 1
            if let simulated = _simulatedGenericReadError {
                return simulated
            }
            if let data = serviceStorage[service]?[key] {
                return .success(data)
            }
            return .itemNotFound
        }
    }

    func delete(key: String, service: String) {
        lock.withLock {
            guard !_simulatedGenericDeleteFailure else { return }
            _ = serviceStorage[service]?.removeValue(forKey: key)
        }
    }

    func deleteAll(service: String) {
        lock.withLock {
            _ = serviceStorage.removeValue(forKey: service)
        }
    }
}

/// Typealias for backwards compatibility with tests using MockKeychainHelper
typealias MockKeychainHelper = MockKeychain

/// Mock keychain that tracks secureClear calls for testing DH secret clearing
final class TrackingMockKeychain: KeychainManagerProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var serviceStorage: [String: [String: Data]] = [:]
    private var _secureClearDataCallCount = 0

    // BCH-01-009: Configurable error simulation for testing
    private var _simulatedReadError: KeychainReadResult?
    private var _simulatedSaveError: KeychainSaveResult?

    // periphery:ignore - test double fault-injection API
    var simulatedReadError: KeychainReadResult? {
        get { lock.withLock { _simulatedReadError } }
        set { lock.withLock { _simulatedReadError = newValue } }
    }
    // periphery:ignore - test double fault-injection API
    var simulatedSaveError: KeychainSaveResult? {
        get { lock.withLock { _simulatedSaveError } }
        set { lock.withLock { _simulatedSaveError = newValue } }
    }

    var secureClearDataCallCount: Int {
        lock.withLock { _secureClearDataCallCount }
    }

    var totalSecureClearCallCount: Int {
        secureClearDataCallCount
    }

    func resetCounts() {
        lock.withLock { _secureClearDataCallCount = 0 }
    }

    func saveIdentityKey(_ keyData: Data, forKey key: String) -> Bool {
        lock.withLock {
            storage[key] = keyData
            return true
        }
    }

    func getIdentityKey(forKey key: String) -> Data? {
        lock.withLock { storage[key] }
    }

    func deleteIdentityKey(forKey key: String) -> Bool {
        lock.withLock {
            storage.removeValue(forKey: key)
            return true
        }
    }

    func deleteAllKeychainData() -> Bool {
        lock.withLock {
            storage.removeAll()
            serviceStorage.removeAll()
            return true
        }
    }

    func secureClear(_ data: inout Data) {
        lock.withLock { _secureClearDataCallCount += 1 }
        data = Data()
    }

    func verifyIdentityKeyExists() -> Bool {
        lock.withLock { storage["identity_noiseStaticKey"] != nil }
    }

    // BCH-01-009: New methods with proper error classification
    func getIdentityKeyWithResult(forKey key: String) -> KeychainReadResult {
        lock.withLock {
            if let simulated = _simulatedReadError {
                return simulated
            }
            if let data = storage[key] {
                return .success(data)
            }
            return .itemNotFound
        }
    }

    func saveIdentityKeyWithResult(_ keyData: Data, forKey key: String) -> KeychainSaveResult {
        lock.withLock {
            if let simulated = _simulatedSaveError {
                return simulated
            }
            storage[key] = keyData
            return .success
        }
    }

    func save(key: String, data: Data, service: String, accessible: CFString?) {
        lock.withLock {
            if serviceStorage[service] == nil {
                serviceStorage[service] = [:]
            }
            serviceStorage[service]?[key] = data
        }
    }

    func load(key: String, service: String) -> Data? {
        lock.withLock { serviceStorage[service]?[key] }
    }

    func delete(key: String, service: String) {
        lock.withLock { _ = serviceStorage[service]?.removeValue(forKey: key) }
    }

    func deleteAll(service: String) {
        lock.withLock { _ = serviceStorage.removeValue(forKey: service) }
    }
}
