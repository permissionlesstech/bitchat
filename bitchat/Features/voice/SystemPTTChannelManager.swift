//
// SystemPTTChannelManager.swift
// bitchat
//
// Bridges bitchat's live push-to-talk channels to Apple's iOS 16+ PushToTalk
// framework (`PTChannelManager`) for Lock Screen, Dynamic Island, and headset
// button walkie-talkie control. Degrades cleanly when running on macOS, on the
// Simulator, or when the Push-to-Talk capability has not yet been provisioned.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Observation
#if os(iOS)
import AVFoundation
import BitLogger
import CryptoKit
import UIKit
#if canImport(PushToTalk)
import PushToTalk
#endif
#endif

#if os(iOS)
/// Describes a bitchat walkie-talkie channel pinned to iOS system Push-to-Talk.
struct SystemPTTChannelInfo: Equatable, Sendable {
    let channelKey: String
    let displayName: String
    let target: VoiceNoteTarget?

    var channelUUID: UUID {
        Self.deterministicUUID(for: channelKey)
    }

    static func deterministicUUID(for channelKey: String) -> UUID {
        let digest = SHA256.hash(data: Data("chat.bitchat.ptt.channel.\(channelKey)".utf8))
        var bytes = Array(digest.prefix(16))
        // Mark as RFC 4122 variant / v5-shaped deterministic UUID.
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let tuple: uuid_t = (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuid: tuple)
    }
}
#endif

@Observable
@MainActor
final class SystemPTTChannelManager {
    static let shared = SystemPTTChannelManager()

    #if os(iOS)
    enum Status: Equatable {
        case idle
        case connecting
        case active(channelName: String)
        case unavailable(reason: String)
    }

    private(set) var status: Status = .idle
    private(set) var activeChannel: SystemPTTChannelInfo?
    private(set) var isSystemTransmitting = false

    /// Callbacks wired by the app root (`ContentView`) so Lock Screen / Dynamic
    /// Island / headset PTT presses drive the exact same capture pipeline.
    @ObservationIgnored var onSystemTransmitBegan: (@MainActor (VoiceNoteTarget?) -> Void)?
    @ObservationIgnored var onSystemTransmitEnded: (@MainActor () -> Void)?
    #if os(iOS)
    /// Invoked instead of `onSystemTransmitEnded` when leaving the channel
    /// during a panic wipe or cross-persona identity reset so an active
    /// capture aborts rather than finalizing and sending.
    @ObservationIgnored var onSystemTransmitCanceled: (@MainActor () -> Void)?
    #endif
    /// Test hook capturing `(redactedOrVisibleSpeakerName, channelUUID)` updates
    /// that would be sent to `PTChannelManager.setActiveRemoteParticipant`.
    @ObservationIgnored var setRemoteParticipantHandler: ((String?, UUID) throws -> Void)?

    /// Thread-safe cache of last joined channel metadata for synchronous
    /// `PTChannelRestorationDelegate` queries.
    private final class ChannelNameCache: @unchecked Sendable {
        private let lock = NSLock()
        private var namesByUUID: [UUID: String] = [:]

        func set(_ name: String, for uuid: UUID) {
            lock.withLock { namesByUUID[uuid] = name }
        }

        func name(for uuid: UUID) -> String? {
            lock.withLock { namesByUUID[uuid] }
        }

        func removeAll() {
            lock.withLock { namesByUUID.removeAll() }
        }
    }

    private let channelNameCache = ChannelNameCache()
    let isRuntimeSupported: Bool
    private nonisolated let isStealthModeProvider: @Sendable () -> Bool
    private let leaveSystemChannelHandler: ((UUID) -> Void)?
    private let redactSystemChannelHandler: ((UUID) -> Void)?
    private let joinSystemChannelHandler: ((UUID, String) throws -> Void)?
    @ObservationIgnored private var pendingJoinActivation: (channelUUID: UUID, action: @MainActor () -> Void)?
    @ObservationIgnored private var joinedChannelUUID: UUID?
    @ObservationIgnored private var pendingLeaveUUIDs: Set<UUID> = []
    @ObservationIgnored private var joinGeneration: UInt64 = 0
    @ObservationIgnored private var desiredRemoteSpeakerNickname: String?
    private struct RemoteParticipantRequest {
        let id = UUID()
        let channelUUID: UUID
        let speakerName: String?
        var failed = false
    }
    @ObservationIgnored private var latestRemoteParticipantRequest: RemoteParticipantRequest?
    /// Speaker updates wait for the previous PushToTalk completion, so a clear
    /// never overtakes an older set. Plain completion handlers on the main
    /// queue, like `ensureChannelManagerStorage`: no Swift tasks or
    /// continuations around PushToTalk callbacks.
    @ObservationIgnored private var queuedRemoteParticipantUpdates: [(request: RemoteParticipantRequest, generation: UInt64)] = []
    @ObservationIgnored private var inFlightRemoteParticipantRequestID: UUID?

    private nonisolated static let cachedRuntimeAvailability: Bool = {
        #if canImport(PushToTalk)
        if ProcessInfo.processInfo.isiOSAppOnMac {
            return false
        }
        if #available(iOS 26.1, *), ProcessInfo.processInfo.isiOSAppOnVision {
            return false
        }
        return NSClassFromString("PTChannelManager") != nil
            && NSClassFromString("PTChannelDescriptor") != nil
            && NSClassFromString("PTParticipant") != nil
            && NSClassFromString("PTPushResult") != nil
        #else
        return false
        #endif
    }()

    /// Returns `true` when Apple's iOS `PushToTalk` runtime classes are present.
    /// When the iOS binary runs on Apple Silicon macOS (or Apple Vision Pro), the
    /// host OS either ships an empty stub `PushToTalk.framework` or omits it;
    /// weak-linking prevents a launch-time `dyld` abort, and this check prevents
    /// touching weak-imported `PT*` symbols at runtime.
    nonisolated static func defaultRuntimeAvailability() -> Bool {
        cachedRuntimeAvailability
    }

    nonisolated static var redactedChannelName: String {
        String(
            localized: "walkie.system_ptt.redacted_channel",
            defaultValue: "Live voice · PTT",
            comment: "Redacted Lock Screen and Dynamic Island Push-to-Talk channel label used in Stealth Mode; omits peer, group, and app names"
        )
    }

    nonisolated static var redactedSpeakerName: String {
        String(
            localized: "walkie.system_ptt.redacted_speaker",
            defaultValue: "Active speaker",
            comment: "Redacted Lock Screen and Dynamic Island Push-to-Talk remote speaker label used in Stealth Mode; omits the speaker nickname"
        )
    }

    nonisolated static func lockScreenChannelName(for displayName: String, isStealthMode: Bool) -> String {
        isStealthMode ? redactedChannelName : "\(displayName) · PTT"
    }

    nonisolated static func lockScreenSpeakerName(for nickname: String?, isStealthMode: Bool) -> String? {
        guard let nickname else { return nil }
        return isStealthMode ? redactedSpeakerName : nickname
    }

    nonisolated static var iosOnlyUnavailableReason: String {
        String(
            localized: "walkie.system_ptt.ios_only",
            defaultValue: "Lock-Screen PTT is available on iPhone.",
            comment: "Status shown on platforms without iOS PushToTalk framework"
        )
    }

    nonisolated static var capabilityRequiredReason: String {
        String(
            localized: "walkie.system_ptt.capability_required",
            defaultValue: "Lock-Screen PTT requires the Push to Talk capability on a physical iPhone.",
            comment: "Status shown when iOS PushToTalk framework cannot activate due to simulator or missing entitlement"
        )
    }
    #endif

    #if os(iOS) && canImport(PushToTalk)
    struct ChannelManagerBox: @unchecked Sendable {
        let value: AnyObject
    }

    private enum ChannelManagerCreationError: LocalizedError {
        case unavailable

        var errorDescription: String? {
            "PushToTalk channel manager unavailable"
        }
    }

    // Type-erased storage keeps SystemPTTChannelManager's Swift class metadata
    // free of direct references to weak-linked PushToTalk Objective-C classes.
    @ObservationIgnored private var channelManagerStorage: AnyObject?
    @ObservationIgnored private var delegateProxyStorage: AnyObject?
    @ObservationIgnored private var isCreatingChannelManager = false
    @ObservationIgnored private var pendingManagerCompletions: [@MainActor (Result<ChannelManagerBox, Error>) -> Void] = []
    @ObservationIgnored private let channelManagerLoader: ((@escaping @Sendable (Result<ChannelManagerBox, Error>) -> Void) -> Void)?
    @ObservationIgnored private var pendingSystemTransmit = false
    @ObservationIgnored private var isAudioSessionExternallyActive = false
    @ObservationIgnored private var hasStartedSystemCapture = false

    private var channelManager: PTChannelManager? {
        guard isRuntimeSupported else { return nil }
        return channelManagerStorage as? PTChannelManager
    }
    #endif

    #if os(iOS)
    #if canImport(PushToTalk)
    init(
        isRuntimeAvailable: @escaping () -> Bool = SystemPTTChannelManager.defaultRuntimeAvailability,
        isStealthModeProvider: @escaping @Sendable () -> Bool = { PrivacyModeSettings.currentMode() == .stealth },
        leaveSystemChannelHandler: ((UUID) -> Void)? = nil,
        redactSystemChannelHandler: ((UUID) -> Void)? = nil,
        joinSystemChannelHandler: ((UUID, String) throws -> Void)? = nil,
        channelManagerLoader: ((@escaping @Sendable (Result<ChannelManagerBox, Error>) -> Void) -> Void)? = nil
    ) {
        self.isRuntimeSupported = isRuntimeAvailable()
        self.joinSystemChannelHandler = joinSystemChannelHandler
        self.isStealthModeProvider = isStealthModeProvider
        self.leaveSystemChannelHandler = leaveSystemChannelHandler
        self.redactSystemChannelHandler = redactSystemChannelHandler
        self.channelManagerLoader = channelManagerLoader
    }
    #else
    init(
        isRuntimeAvailable: () -> Bool = SystemPTTChannelManager.defaultRuntimeAvailability,
        isStealthModeProvider: @escaping @Sendable () -> Bool = { PrivacyModeSettings.currentMode() == .stealth },
        leaveSystemChannelHandler: ((UUID) -> Void)? = nil,
        redactSystemChannelHandler: ((UUID) -> Void)? = nil,
        joinSystemChannelHandler: ((UUID, String) throws -> Void)? = nil
    ) {
        self.isRuntimeSupported = isRuntimeAvailable()
        self.isStealthModeProvider = isStealthModeProvider
        self.leaveSystemChannelHandler = leaveSystemChannelHandler
        self.redactSystemChannelHandler = redactSystemChannelHandler
        self.joinSystemChannelHandler = joinSystemChannelHandler
    }
    #endif
    #else
    private init() {}
    #endif

    #if os(iOS)
    var isActive: Bool {
        if case .active = status { return true }
        return false
    }

    /// Instantiates `PTChannelManager` early on launch as required by Apple's
    /// PushToTalk framework so active channels and background triggers survive
    /// background/restore transitions.
    func warmUpIfNeeded() {
        #if canImport(PushToTalk)
        guard isRuntimeSupported,
              channelManagerStorage == nil else { return }
        if channelManagerLoader != nil {
            ensureChannelManagerStorage { result in
                if case .failure(let error) = result {
                    SecureLogger.debug("PTT: launch PTChannelManager warmup skipped: \(error.localizedDescription)", category: .voice)
                }
            }
            return
        }
        #if !targetEnvironment(simulator)
        guard !TestEnvironment.isRunningTests else { return }
        ensureChannelManagerStorage { result in
            if case .failure(let error) = result {
                SecureLogger.debug("PTT: launch PTChannelManager warmup skipped: \(error.localizedDescription)", category: .voice)
            }
        }
        #endif
        #endif
    }

    /// Joins or switches the iOS system Push-to-Talk channel (Lock Screen /
    /// Dynamic Island Talk button). `onActivated` runs only after the channel
    /// actually transitions to `.active` so failed/unsupported joins never flip
    /// persistent user preferences.
    func joinChannel(
        _ info: SystemPTTChannelInfo,
        onActivated: (@MainActor () -> Void)? = nil
    ) {
        guard isRuntimeSupported else {
            SecureLogger.debug("PTT: system PushToTalk runtime unavailable on host platform", category: .voice)
            pendingJoinActivation = nil
            clearRemoteParticipantIfNeeded()
            desiredRemoteSpeakerNickname = nil
            activeChannel = nil
            joinedChannelUUID = nil
            status = .unavailable(reason: Self.iosOnlyUnavailableReason)
            return
        }

        let descriptorName = Self.lockScreenChannelName(
            for: info.displayName,
            isStealthMode: isStealthModeProvider()
        )
        pendingLeaveUUIDs.remove(info.channelUUID)

        if let joinSystemChannelHandler {
            if let currentUUID = activeChannel?.channelUUID, currentUUID != info.channelUUID {
                clearRemoteParticipantIfNeeded(for: currentUUID)
                desiredRemoteSpeakerNickname = nil
            }
            joinGeneration &+= 1
            let generation = joinGeneration
            let previousUUID = activeChannel?.channelUUID ?? joinedChannelUUID
            cacheChannelName(descriptorName, for: info.channelUUID)
            pendingJoinActivation = onActivated.map { (channelUUID: info.channelUUID, action: $0) }
            status = .connecting
            do {
                if let previousUUID, previousUUID != info.channelUUID {
                    pendingLeaveUUIDs.insert(previousUUID)
                    requestSystemLeave(for: previousUUID)
                }
                activeChannel = info
                joinedChannelUUID = info.channelUUID
                try joinSystemChannelHandler(info.channelUUID, descriptorName)
            } catch {
                guard joinGeneration == generation else { return }
                failJoinForMissingCapability(error: error)
            }
            return
        }

        guard !TestEnvironment.isRunningTests else {
            if let currentUUID = activeChannel?.channelUUID, currentUUID != info.channelUUID {
                clearRemoteParticipantIfNeeded(for: currentUUID)
                desiredRemoteSpeakerNickname = nil
            }
            pendingJoinActivation = nil
            cacheChannelName(descriptorName, for: info.channelUUID)
            activeChannel = info
            joinedChannelUUID = info.channelUUID
            status = .active(channelName: info.displayName)
            reconcileActiveRemoteParticipant()
            onActivated?()
            return
        }

        #if canImport(PushToTalk)
        if let currentUUID = activeChannel?.channelUUID, currentUUID != info.channelUUID {
            clearRemoteParticipantIfNeeded(for: currentUUID)
            desiredRemoteSpeakerNickname = nil
        }
        joinGeneration &+= 1
        let generation = joinGeneration
        let previousUUID = activeChannel?.channelUUID ?? joinedChannelUUID
        cacheChannelName(descriptorName, for: info.channelUUID)
        pendingJoinActivation = onActivated.map { (channelUUID: info.channelUUID, action: $0) }
        // Pre-configure exclusive `.playAndRecord` off the main thread while still
        // in the foreground (without activating) so iOS PushToTalk can activate the
        // session cleanly when Talk is pressed from the Lock Screen.
        AudioSessionCoordinator.shared.schedulePrepareForExternalActivation(.capture)
        status = .connecting
        ensureChannelManager { [weak self] result in
            guard let self, self.joinGeneration == generation else { return }
            switch result {
            case .success(let manager):
                if let previousUUID, previousUUID != info.channelUUID {
                    self.clearRemoteParticipantIfNeeded(for: previousUUID)
                    self.pendingLeaveUUIDs.insert(previousUUID)
                    self.requestSystemLeave(for: previousUUID)
                }
                let descriptor = PTChannelDescriptor(
                    name: descriptorName,
                    image: Self.channelAvatarImage()
                )
                if self.activeChannel?.channelUUID != info.channelUUID {
                    self.desiredRemoteSpeakerNickname = nil
                }
                self.activeChannel = info
                self.joinedChannelUUID = info.channelUUID
                manager.requestJoinChannel(channelUUID: info.channelUUID, descriptor: descriptor)
            case .failure(let error):
                self.failJoinForMissingCapability(error: error)
            }
        }
        #else
        pendingJoinActivation = nil
        status = .unavailable(reason: Self.iosOnlyUnavailableReason)
        #endif
    }

    private func failJoinForMissingCapability(error: Error) {
        SecureLogger.warning("PTT: system PushToTalk unavailable: \(error.localizedDescription)", category: .voice)
        pendingJoinActivation = nil
        latestRemoteParticipantRequest = nil
        desiredRemoteSpeakerNickname = nil
        activeChannel = nil
        joinedChannelUUID = nil
        channelNameCache.removeAll()
        status = .unavailable(reason: Self.capabilityRequiredReason)
    }
    #endif

    /// Leaves the active iOS system Push-to-Talk channel (also called on panic wipe,
    /// cross-persona identity restore, and when switching into Stealth Mode).
    func leaveCurrentChannel(abortActiveCapture: Bool = false) {
        #if os(iOS) && canImport(PushToTalk)
        clearRemoteParticipantIfNeeded()
        desiredRemoteSpeakerNickname = nil
        joinGeneration &+= 1
        var uuidsToLeave = pendingLeaveUUIDs
        if let currentUUID = activeChannel?.channelUUID ?? joinedChannelUUID {
            uuidsToLeave.insert(currentUUID)
            pendingLeaveUUIDs.insert(currentUUID)
        }
        let wasCapturing = hasStartedSystemCapture
        pendingJoinActivation = nil
        channelNameCache.removeAll()
        activeChannel = nil
        joinedChannelUUID = nil
        isSystemTransmitting = false
        pendingSystemTransmit = false
        isAudioSessionExternallyActive = false
        hasStartedSystemCapture = false
        status = .idle
        if wasCapturing {
            if abortActiveCapture {
                onSystemTransmitCanceled?()
            } else {
                onSystemTransmitEnded?()
            }
        }
        for uuid in uuidsToLeave {
            requestSystemLeave(for: uuid)
        }
        #elseif os(iOS)
        _ = abortActiveCapture
        clearRemoteParticipantIfNeeded()
        desiredRemoteSpeakerNickname = nil
        joinGeneration &+= 1
        var uuidsToLeave = pendingLeaveUUIDs
        if let currentUUID = activeChannel?.channelUUID ?? joinedChannelUUID {
            uuidsToLeave.insert(currentUUID)
            pendingLeaveUUIDs.insert(currentUUID)
        }
        pendingJoinActivation = nil
        channelNameCache.removeAll()
        activeChannel = nil
        joinedChannelUUID = nil
        isSystemTransmitting = false
        status = .idle
        for uuid in uuidsToLeave {
            requestSystemLeave(for: uuid)
        }
        #else
        _ = abortActiveCapture
        #endif
    }

    /// Updates the Dynamic Island / Lock Screen active remote speaker banner.
    func reportRemoteSpeaker(_ nickname: String?) {
        #if os(iOS)
        desiredRemoteSpeakerNickname = nickname
        reconcileActiveRemoteParticipant()
        #else
        _ = nickname
        #endif
    }

    #if os(iOS)
    private func reconcileActiveRemoteParticipant() {
        // Require an `.active` joined `activeChannel` (known channel scope, post-join)
        // so neither `.connecting` pre-join channels nor iOS-restored channels with
        // unknown targets receive premature or unredacted speaker updates.
        guard isActive,
              let uuid = activeChannel?.channelUUID,
              joinedChannelUUID == uuid,
              !pendingLeaveUUIDs.contains(uuid) else { return }
        let speakerName = Self.lockScreenSpeakerName(
            for: desiredRemoteSpeakerNickname,
            isStealthMode: isStealthModeProvider()
        )
        let current = latestRemoteParticipantRequest
        if let current, current.channelUUID == uuid,
           current.speakerName == speakerName, !current.failed {
            return
        }
        // A new channel has no speaker to clear. A failed nil request on the
        // current channel still needs retrying: iOS may be showing the old name.
        guard speakerName != nil || current?.channelUUID == uuid else { return }
        let request = RemoteParticipantRequest(channelUUID: uuid, speakerName: speakerName)
        latestRemoteParticipantRequest = request
        sendRemoteParticipantUpdate(request, generation: joinGeneration)
    }

    private func clearRemoteParticipantIfNeeded(for specificUUID: UUID? = nil) {
        guard let current = latestRemoteParticipantRequest else { return }
        if let specificUUID, current.channelUUID != specificUUID { return }
        latestRemoteParticipantRequest = nil
        guard current.speakerName != nil || current.failed else { return }
        sendRemoteParticipantUpdate(
            RemoteParticipantRequest(channelUUID: current.channelUUID, speakerName: nil),
            generation: joinGeneration
        )
    }

    private func recordRemoteParticipantFailure(_ error: Error, requestID: UUID) {
        if latestRemoteParticipantRequest?.id == requestID {
            latestRemoteParticipantRequest?.failed = true
        }
        SecureLogger.debug("PTT: failed updating remote speaker on system banner: \(error.localizedDescription)", category: .voice)
    }

    private func sendRemoteParticipantUpdate(_ request: RemoteParticipantRequest, generation: UInt64) {
        let speakerName = request.speakerName
        let uuid = request.channelUUID
        if let setRemoteParticipantHandler {
            do {
                try setRemoteParticipantHandler(speakerName, uuid)
            } catch {
                recordRemoteParticipantFailure(error, requestID: request.id)
            }
            return
        }
        #if canImport(PushToTalk)
        guard !TestEnvironment.isRunningTests,
              channelManager != nil else { return }
        queuedRemoteParticipantUpdates.append((request: request, generation: generation))
        sendNextRemoteParticipantUpdateIfIdle()
        #endif
    }

    #if canImport(PushToTalk)
    private func sendNextRemoteParticipantUpdateIfIdle() {
        while inFlightRemoteParticipantRequestID == nil, !queuedRemoteParticipantUpdates.isEmpty {
            let (request, generation) = queuedRemoteParticipantUpdates.removeFirst()
            let uuid = request.channelUUID
            // A set waits for its channel to be active and unchanged; a clear
            // always goes out, so an old name never stays on the Lock Screen.
            if request.speakerName != nil {
                guard joinGeneration == generation,
                      isActive,
                      activeChannel?.channelUUID == uuid,
                      !pendingLeaveUUIDs.contains(uuid) else {
                    // Not sent: let the next reconcile send it again.
                    if latestRemoteParticipantRequest?.id == request.id {
                        latestRemoteParticipantRequest?.failed = true
                    }
                    continue
                }
            }
            guard let manager = channelManager else { continue }
            let participant: PTParticipant? = request.speakerName.map {
                PTParticipant(name: $0, image: Self.speakerAvatarImage())
            }
            let requestID = request.id
            inFlightRemoteParticipantRequestID = requestID
            manager.setActiveRemoteParticipant(participant, channelUUID: uuid) { @Sendable [weak self] error in
                let owner = self
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        owner?.finishRemoteParticipantUpdate(requestID: requestID, error: error)
                    }
                }
            }
        }
    }

    private func finishRemoteParticipantUpdate(requestID: UUID, error: Error?) {
        // A second completion for the same request is ignored.
        guard inFlightRemoteParticipantRequestID == requestID else { return }
        inFlightRemoteParticipantRequestID = nil
        if let error {
            recordRemoteParticipantFailure(error, requestID: requestID)
        }
        sendNextRemoteParticipantUpdateIfIdle()
    }
    #endif
    #endif

    #if os(iOS)
    private func requestSystemLeave(for uuid: UUID) {
        #if canImport(PushToTalk)
        if let leaveSystemChannelHandler {
            leaveSystemChannelHandler(uuid)
        } else if let manager = channelManager {
            manager.leaveChannel(channelUUID: uuid)
        }
        #else
        leaveSystemChannelHandler?(uuid)
        #endif
    }

    nonisolated func restoredChannelDescriptorName(for uuid: UUID) -> String {
        if isStealthModeProvider() {
            return Self.redactedChannelName
        }
        return channelNameCache.name(for: uuid) ?? "bitchat"
    }

    private func cacheChannelName(_ name: String, for uuid: UUID) {
        channelNameCache.set(name, for: uuid)
    }
    #endif

    #if os(iOS) && canImport(PushToTalk)
    /// Uses the Objective-C completion-handler API directly instead of Swift's
    /// compiler-synthesized `async throws` thunk. On iOS 26.5–26.7 background
    /// (`Role: Non UI`) launches, awaiting the bridged `PTChannelManager`
    /// initializer crashed in `libswift_Concurrency` (`swift_task_dealloc`).
    private func ensureChannelManagerStorage(
        completion: @escaping @MainActor (Result<ChannelManagerBox, Error>) -> Void
    ) {
        if let existing = channelManagerStorage {
            completion(.success(ChannelManagerBox(value: existing)))
            return
        }
        pendingManagerCompletions.append(completion)
        guard !isCreatingChannelManager else { return }
        isCreatingChannelManager = true

        let proxy = SystemPTTDelegateProxy(owner: self)
        // Retain the proxy before invoking the system initializer so weak
        // delegate references stay alive during restoration callbacks.
        delegateProxyStorage = proxy

        let finishOnMain: @Sendable (Result<ChannelManagerBox, Error>) -> Void = { [weak self] result in
            let owner = self
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    owner?.finishChannelManagerCreation(proxy: proxy, result: result)
                }
            }
        }

        if let channelManagerLoader {
            channelManagerLoader(finishOnMain)
            return
        }

        #if !targetEnvironment(simulator)
        PTChannelManager.channelManager(
            delegate: proxy,
            restorationDelegate: proxy
        ) { manager, error in
            if let manager {
                finishOnMain(.success(ChannelManagerBox(value: manager)))
            } else {
                finishOnMain(.failure(error ?? ChannelManagerCreationError.unavailable))
            }
        }
        #else
        finishOnMain(.failure(ChannelManagerCreationError.unavailable))
        #endif
    }

    private func finishChannelManagerCreation(
        proxy: SystemPTTDelegateProxy,
        result: Result<ChannelManagerBox, Error>
    ) {
        guard isCreatingChannelManager else { return }
        isCreatingChannelManager = false
        switch result {
        case .success(let box):
            delegateProxyStorage = proxy
            channelManagerStorage = box.value
        case .failure:
            if delegateProxyStorage === proxy {
                delegateProxyStorage = nil
            }
        }
        let completions = pendingManagerCompletions
        pendingManagerCompletions.removeAll()
        for completion in completions {
            completion(result)
        }
    }

    private func ensureChannelManager(
        completion: @escaping @MainActor (Result<PTChannelManager, Error>) -> Void
    ) {
        if let existing = channelManager {
            completion(.success(existing))
            return
        }
        ensureChannelManagerStorage { result in
            switch result {
            case .success(let box):
                if let manager = box.value as? PTChannelManager {
                    completion(.success(manager))
                } else {
                    completion(.failure(ChannelManagerCreationError.unavailable))
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    internal func handleDidJoin(channelUUID: UUID) {
        if pendingLeaveUUIDs.contains(channelUUID) {
            if pendingJoinActivation?.channelUUID == channelUUID {
                pendingJoinActivation = nil
            }
            requestSystemLeave(for: channelUUID)
            return
        }
        if let active = activeChannel, active.channelUUID != channelUUID {
            return
        }
        joinedChannelUUID = channelUUID
        let name = activeChannel?.displayName ?? restoredChannelDescriptorName(for: channelUUID)
        status = .active(channelName: name)
        reconcileActiveRemoteParticipant()
        if pendingJoinActivation?.channelUUID == channelUUID {
            let activation = pendingJoinActivation?.action
            pendingJoinActivation = nil
            activation?()
        }
        SecureLogger.info("PTT: joined iOS system PushToTalk channel (uuid=\(channelUUID))", category: .voice)
    }

    internal func handleDidLeave(channelUUID: UUID) {
        pendingLeaveUUIDs.remove(channelUUID)
        if latestRemoteParticipantRequest?.channelUUID == channelUUID {
            latestRemoteParticipantRequest = nil
        }
        if pendingJoinActivation?.channelUUID == channelUUID {
            pendingJoinActivation = nil
        }
        if (activeChannel?.channelUUID ?? joinedChannelUUID) == channelUUID {
            let wasCapturing = hasStartedSystemCapture
            desiredRemoteSpeakerNickname = nil
            activeChannel = nil
            joinedChannelUUID = nil
            channelNameCache.removeAll()
            isSystemTransmitting = false
            pendingSystemTransmit = false
            hasStartedSystemCapture = false
            status = .idle
            if wasCapturing {
                onSystemTransmitEnded?()
            }
        }
    }

    internal func handleFailedToLeave(channelUUID: UUID, error: Error) {
        SecureLogger.warning("PTT: system PushToTalk failedToLeaveChannel (uuid=\(channelUUID)): \(error.localizedDescription)", category: .voice)
        pendingLeaveUUIDs.insert(channelUUID)
        // iOS still shows this channel. Redact it in every mode: the user asked
        // to leave (for example with Panic Wipe), so a peer or group name must
        // not stay on the Lock Screen until a retried leave succeeds.
        requestSystemRedaction(for: channelUUID)
    }

    private func requestSystemRedaction(for uuid: UUID) {
        if let redactSystemChannelHandler {
            redactSystemChannelHandler(uuid)
            return
        }
        guard let manager = channelManager else { return }
        let redacted = PTChannelDescriptor(
            name: Self.redactedChannelName,
            image: Self.channelAvatarImage()
        )
        manager.setChannelDescriptor(redacted, channelUUID: uuid) { error in
            if let error {
                SecureLogger.debug("PTT: failed redacting channel descriptor: \(error.localizedDescription)", category: .voice)
            }
            manager.setActiveRemoteParticipant(nil, channelUUID: uuid) { participantError in
                if let participantError {
                    SecureLogger.debug("PTT: failed clearing remote speaker during redaction: \(participantError.localizedDescription)", category: .voice)
                }
            }
        }
    }

    internal func handleFailedToJoin(channelUUID: UUID, error: Error) {
        SecureLogger.warning("PTT: failed to join system PushToTalk channel \(channelUUID): \(error.localizedDescription)", category: .voice)
        pendingLeaveUUIDs.remove(channelUUID)
        if latestRemoteParticipantRequest?.channelUUID == channelUUID {
            latestRemoteParticipantRequest = nil
        }
        if pendingJoinActivation?.channelUUID == channelUUID {
            pendingJoinActivation = nil
        }
        if (activeChannel?.channelUUID ?? joinedChannelUUID) == channelUUID || (activeChannel == nil && joinedChannelUUID == nil) {
            desiredRemoteSpeakerNickname = nil
            activeChannel = nil
            joinedChannelUUID = nil
            channelNameCache.removeAll()
            isSystemTransmitting = false
            pendingSystemTransmit = false
            hasStartedSystemCapture = false
            status = .unavailable(reason: error.localizedDescription)
        }
    }

    fileprivate func handleFailedToTransmit(channelUUID: UUID, error: Error) {
        SecureLogger.warning("PTT: failed to transmit on system PushToTalk channel \(channelUUID): \(error.localizedDescription)", category: .voice)
        if activeChannel?.channelUUID == channelUUID {
            let wasCapturing = hasStartedSystemCapture
            isSystemTransmitting = false
            pendingSystemTransmit = false
            hasStartedSystemCapture = false
            if wasCapturing {
                onSystemTransmitEnded?()
            }
        }
    }

    internal func handleTransmitBegan(channelUUID: UUID) {
        // Require activeChannel (not just a restored joinedChannelUUID) so a
        // restored channel without a known VoiceNoteTarget never misroutes audio.
        guard activeChannel?.channelUUID == channelUUID else { return }
        isSystemTransmitting = true
        pendingSystemTransmit = true
        beginSystemCaptureIfReady()
    }

    fileprivate func handleTransmitEnded(channelUUID: UUID) {
        guard activeChannel?.channelUUID == channelUUID else { return }
        isSystemTransmitting = false
        pendingSystemTransmit = false
        if hasStartedSystemCapture {
            hasStartedSystemCapture = false
            onSystemTransmitEnded?()
        }
    }

    internal func handleAudioSessionActivated() {
        isAudioSessionExternallyActive = true
        beginSystemCaptureIfReady()
    }

    fileprivate func handleAudioSessionDeactivated() async {
        isAudioSessionExternallyActive = false
        if hasStartedSystemCapture {
            hasStartedSystemCapture = false
            pendingSystemTransmit = false
            isSystemTransmitting = false
            onSystemTransmitEnded?()
        }
        await AudioSessionCoordinator.shared.handleExternalDeactivation()
    }

    private func beginSystemCaptureIfReady() {
        guard pendingSystemTransmit,
              isAudioSessionExternallyActive,
              !hasStartedSystemCapture else { return }
        hasStartedSystemCapture = true
        onSystemTransmitBegan?(activeChannel?.target)
    }

    private nonisolated static let cachedChannelAvatarImage: UIImage? = renderBadgeImage(
        systemName: "radio.fill",
        backgroundColor: .systemBlue
    )

    private nonisolated static let cachedSpeakerAvatarImage: UIImage? = renderBadgeImage(
        systemName: "waveform",
        backgroundColor: .systemGreen
    )

    nonisolated fileprivate static func channelAvatarImage() -> UIImage? {
        cachedChannelAvatarImage
    }

    nonisolated private static func speakerAvatarImage() -> UIImage? {
        cachedSpeakerAvatarImage
    }

    nonisolated private static func renderBadgeImage(systemName: String, backgroundColor: UIColor) -> UIImage? {
        let size = CGSize(width: 96, height: 96)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            backgroundColor.setFill()
            ctx.cgContext.fillEllipse(in: CGRect(origin: .zero, size: size))
            let config = UIImage.SymbolConfiguration(pointSize: 44, weight: .semibold)
            if let symbol = UIImage(systemName: systemName, withConfiguration: config)?
                .withTintColor(.white, renderingMode: .alwaysOriginal) {
                let symSize = symbol.size
                let origin = CGPoint(
                    x: (size.width - symSize.width) / 2,
                    y: (size.height - symSize.height) / 2
                )
                symbol.draw(at: origin)
            }
        }
    }
    #endif
}

#if os(iOS) && canImport(PushToTalk)
private final class SystemPTTDelegateProxy: NSObject, PTChannelManagerDelegate, PTChannelRestorationDelegate, @unchecked Sendable {
    private weak var owner: SystemPTTChannelManager?

    init(owner: SystemPTTChannelManager) {
        self.owner = owner
        super.init()
    }

    func channelManager(_ channelManager: PTChannelManager, didJoinChannel channelUUID: UUID, reason: PTChannelJoinReason) {
        Task { @MainActor [weak owner] in
            owner?.handleDidJoin(channelUUID: channelUUID)
        }
    }

    func channelManager(_ channelManager: PTChannelManager, didLeaveChannel channelUUID: UUID, reason: PTChannelLeaveReason) {
        SecureLogger.info("PTT: system PushToTalk didLeaveChannel (uuid=\(channelUUID), reason=\(reason.rawValue))", category: .voice)
        Task { @MainActor [weak owner] in
            owner?.handleDidLeave(channelUUID: channelUUID)
        }
    }

    func channelManager(_ channelManager: PTChannelManager, failedToJoinChannel channelUUID: UUID, error: Error) {
        Task { @MainActor [weak owner] in
            owner?.handleFailedToJoin(channelUUID: channelUUID, error: error)
        }
    }

    func channelManager(_ channelManager: PTChannelManager, failedToLeaveChannel channelUUID: UUID, error: Error) {
        Task { @MainActor [weak owner] in
            owner?.handleFailedToLeave(channelUUID: channelUUID, error: error)
        }
    }

    func channelManager(_ channelManager: PTChannelManager, failedToBeginTransmittingInChannel channelUUID: UUID, error: Error) {
        Task { @MainActor [weak owner] in
            owner?.handleFailedToTransmit(channelUUID: channelUUID, error: error)
        }
    }

    func channelManager(_ channelManager: PTChannelManager, failedToStopTransmittingInChannel channelUUID: UUID, error: Error) {
        SecureLogger.warning("PTT: system PushToTalk failedToStopTransmitting (uuid=\(channelUUID)): \(error.localizedDescription)", category: .voice)
    }

    func channelManager(_ channelManager: PTChannelManager, channelUUID: UUID, didBeginTransmittingFrom source: PTChannelTransmitRequestSource) {
        SecureLogger.info("PTT: system PushToTalk didBeginTransmitting (uuid=\(channelUUID), source=\(source.rawValue))", category: .voice)
        // Configure exclusive AVAudioSession category BEFORE iOS PushToTalk activates it
        // (must NOT call setActive(true); wait for didActivateAudioSession).
        AudioSessionCoordinator.shared.prepareForExternalActivation(.capture)
        Task { @MainActor [weak owner] in
            owner?.handleTransmitBegan(channelUUID: channelUUID)
        }
    }

    func channelManager(_ channelManager: PTChannelManager, channelUUID: UUID, didEndTransmittingFrom source: PTChannelTransmitRequestSource) {
        SecureLogger.info("PTT: system PushToTalk didEndTransmitting (uuid=\(channelUUID), source=\(source.rawValue))", category: .voice)
        Task { @MainActor [weak owner] in
            owner?.handleTransmitEnded(channelUUID: channelUUID)
        }
    }

    func channelManager(_ channelManager: PTChannelManager, receivedEphemeralPushToken pushToken: Data) {
        // Mesh-first walkie-talkie streams over local BLE mesh rather than APNs.
    }

    func channelManager(_ channelManager: PTChannelManager, didActivate audioSession: AVAudioSession) {
        SecureLogger.info("PTT: system PushToTalk audio session activated (category=\(audioSession.category.rawValue), mode=\(audioSession.mode.rawValue))", category: .voice)
        AudioSessionCoordinator.shared.handleExternalActivation()
        Task { @MainActor [weak owner] in
            owner?.handleAudioSessionActivated()
        }
    }

    func channelManager(_ channelManager: PTChannelManager, didDeactivate audioSession: AVAudioSession) {
        SecureLogger.info("PTT: system PushToTalk audio session deactivated", category: .voice)
        Task { @MainActor [weak owner] in
            await owner?.handleAudioSessionDeactivated()
        }
    }

    func incomingPushResult(channelManager: PTChannelManager, channelUUID: UUID, pushPayload: [String: Any]) -> PTPushResult {
        .leaveChannel
    }

    func channelDescriptor(restoredChannelUUID channelUUID: UUID) -> PTChannelDescriptor {
        let name = owner?.restoredChannelDescriptorName(for: channelUUID)
            ?? SystemPTTChannelManager.redactedChannelName
        return PTChannelDescriptor(name: name, image: SystemPTTChannelManager.channelAvatarImage())
    }
}
#endif
