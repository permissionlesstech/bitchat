//
// PreviewKeychainManager.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

#if DEBUG
import BitFoundation
import Foundation
import Synchronization

final class PreviewKeychainManager: KeychainManagerProtocol, Sendable {
    private struct State {
        var storage: [String: Data] = [:]
        var serviceStorage: [String: [String: Data]] = [:]
    }

    // Locked: KeychainManager.makeDefault() hands one shared instance to
    // every default-constructed component under test, which access it from
    // arbitrary threads.
    private let state = Mutex(State())
    private let installAccessGate: KeychainInstallAccessGate
    private let reconcileInstallAccess: @Sendable () -> Bool

    init(
        installAccessGate: KeychainInstallAccessGate = KeychainInstallAccessGate(),
        reconcileInstallAccess: @escaping @Sendable () -> Bool = { true }
    ) {
        self.installAccessGate = installAccessGate
        self.reconcileInstallAccess = reconcileInstallAccess
    }

    private func installAccessAllowed() -> Bool {
        installAccessGate.allowsAccess(reconcile: reconcileInstallAccess)
    }

    func saveIdentityKey(_ keyData: Data, forKey key: String) -> Bool {
        guard installAccessAllowed() else { return false }
        return state.withLock { state in
            state.storage[key] = keyData
            return true
        }
    }

    func getIdentityKey(forKey key: String) -> Data? {
        guard installAccessAllowed() else { return nil }
        return state.withLock { $0.storage[key] }
    }

    func deleteIdentityKey(forKey key: String) -> Bool {
        guard installAccessAllowed() else { return false }
        return state.withLock { state in
            state.storage.removeValue(forKey: key)
            return true
        }
    }

    func deleteIdentityKeys(withPrefix prefix: String) -> Bool {
        guard installAccessAllowed() else { return false }
        return state.withLock { state in
            state.storage = state.storage.filter { !$0.key.hasPrefix(prefix) }
            return true
        }
    }

    func deleteAllKeychainData() -> Bool {
        state.withLock { state in
            state.storage.removeAll()
            state.serviceStorage.removeAll()
            return true
        }
    }

    func secureClear(_ data: inout Data) {}

    func verifyIdentityKeyExists() -> Bool {
        guard installAccessAllowed() else { return false }
        return state.withLock { $0.storage["identity_noiseStaticKey"] != nil }
    }

    // BCH-01-009: New methods with proper error classification
    func getIdentityKeyWithResult(forKey key: String) -> KeychainReadResult {
        guard installAccessAllowed() else { return .accessDenied }
        return state.withLock { state in
            if let data = state.storage[key] {
                return .success(data)
            }
            return .itemNotFound
        }
    }

    func saveIdentityKeyWithResult(_ keyData: Data, forKey key: String) -> KeychainSaveResult {
        guard installAccessAllowed() else { return .accessDenied }
        return state.withLock { state in
            state.storage[key] = keyData
            return .success
        }
    }

    // MARK: - Generic Data Storage (consolidated from KeychainHelper)

    func save(key: String, data: Data, service: String, accessible: CFString?) {
        guard installAccessAllowed() else { return }
        state.withLock { state in
            state.serviceStorage[service, default: [:]][key] = data
        }
    }

    func load(key: String, service: String) -> Data? {
        guard case .success(let data) = loadWithResult(key: key, service: service) else {
            return nil
        }
        return data
    }

    func loadWithResult(key: String, service: String) -> KeychainReadResult {
        guard installAccessAllowed() else { return .accessDenied }
        return state.withLock { state in
            guard let data = state.serviceStorage[service]?[key] else {
                return .itemNotFound
            }
            return .success(data)
        }
    }

    func delete(key: String, service: String) {
        guard installAccessAllowed() else { return }
        state.withLock { state in
            _ = state.serviceStorage[service]?.removeValue(forKey: key)
        }
    }

    func deleteAll(service: String) {
        guard installAccessAllowed() else { return }
        state.withLock { state in
            _ = state.serviceStorage.removeValue(forKey: service)
        }
    }
}
#endif
