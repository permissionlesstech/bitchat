import Foundation

/// Transient state for one retained (peer, message ID) pair. Removing the
/// attempt invalidates both callbacks. Confirmed relay receipts belong to
/// the durable outbox and survive relaunch.
struct PrivateDeliveryAttempt {
    private enum RelayState: Equatable {
        case idle
        case publishing(UUID)
        case unconfirmed
    }

    private enum ExternalRadioState: Equatable {
        case idle
        case queued(UUID)
        case transmitted
    }

    private var relay: RelayState = .idle
    private var bridgeToken: UUID?
    /// Set while a bridge deposit is open. Kept here because the recipient's
    /// key can no longer be looked up after a block.
    private(set) var bridgeRecipientKey: Data?
    private var externalRadio: ExternalRadioState = .idle

    /// Only a router-owned secure transmission needs another attempt after
    /// authentication. BLE drains its own pre-handshake queue.
    var sentOverSecureSession = false
    var failover: Task<Void, Never>?
    var nostrCourierFallback: Task<Void, Never>?

    var isPublishing: Bool {
        if case .publishing = relay { return true }
        return false
    }

    var needsRelayRetry: Bool { relay == .unconfirmed }

    mutating func beginRelayPublish() -> UUID? {
        guard !isPublishing else { return nil }
        let token = UUID()
        relay = .publishing(token)
        return token
    }

    mutating func finishRelayPublish(_ token: UUID, accepted: Bool) -> Bool {
        guard relay == .publishing(token) else { return false }
        relay = accepted ? .idle : .unconfirmed
        return true
    }

    mutating func beginBridgeDeposit(to recipientKey: Data) -> UUID? {
        guard bridgeToken == nil else { return nil }
        let token = UUID()
        bridgeToken = token
        bridgeRecipientKey = recipientKey
        return token
    }

    mutating func finishBridgeDeposit(_ token: UUID) -> Bool {
        guard bridgeToken == token else { return false }
        cancelBridgeDeposit()
        return true
    }

    mutating func cancelBridgeDeposit() {
        bridgeToken = nil
        bridgeRecipientKey = nil
    }

    mutating func beginExternalRadioBridge() -> UUID? {
        guard externalRadio == .idle else { return nil }
        let token = UUID()
        externalRadio = .queued(token)
        return token
    }

    func isWaitingForExternalRadio(_ token: UUID) -> Bool {
        externalRadio == .queued(token)
    }

    mutating func finishExternalRadioBridge(_ token: UUID, transmitted: Bool) -> Bool {
        guard isWaitingForExternalRadio(token) else { return false }
        externalRadio = transmitted ? .transmitted : .idle
        return true
    }

    mutating func cancelExternalRadioBridge() {
        guard case .queued = externalRadio else { return }
        externalRadio = .idle
    }

    mutating func cancelFailover() {
        failover?.cancel()
        failover = nil
    }

    mutating func cancelNostrCourierFallback() {
        nostrCourierFallback?.cancel()
        nostrCourierFallback = nil
    }

    mutating func cancelTimers() {
        cancelFailover()
        cancelNostrCourierFallback()
    }
}
