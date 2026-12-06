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

@MainActor
final class SystemPTTChannelManager: ObservableObject {
    static let shared = SystemPTTChannelManager()

    #if os(iOS)
    enum Status: Equatable {
        case idle
        case connecting
        case active(channelName: String)
        case unavailable(reason: String)
    }

    @Published private(set) var status: Status = .idle
    @Published private(set) var activeChannel: SystemPTTChannelInfo?
    @Published private(set) var isSystemTransmitting = false

    /// Callbacks wired by the app root (`ContentView`) so Lock Screen / Dynamic
    /// Island / headset PTT presses drive the exact same capture pipeline.
    var onSystemTransmitBegan: (@MainActor (VoiceNoteTarget?) -> Void)?
    var onSystemTransmitEnded: (@MainActor () -> Void)?
    /// Test hook capturing `(redactedOrVisibleSpeakerName, channelUUID)` updates
    /// that would be sent to `PTChannelManager.setActiveRemoteParticipant`.
    var setRemoteParticipantHandler: ((String?, UUID) -> Void)?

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
    private let isRuntimeAvailable: () -> Bool
    private nonisolated let isStealthModeProvider: @Sendable () -> Bool
    private let leaveSystemChannelHandler: ((UUID) -> Void)?
    private let redactSystemChannelHandler: ((UUID) -> Void)?
    private var joinedChannelUUID: UUID?
    private var pendingLeaveUUIDs: Set<UUID> = []
    private var joinGeneration: UInt64 = 0
    private var desiredRemoteSpeakerNickname: String?
    private var appliedRemoteParticipant: (channelUUID: UUID, speakerName: String?)?
    private var remoteParticipantTask: Task<Void, Never>?

    /// Returns `true` when Apple's iOS `PushToTalk` runtime classes are present.
    /// When the iOS binary runs on Apple Silicon macOS, macOS ships an empty
    /// stub `PushToTalk.framework` with no `PT*` classes; weak-linking prevents
    /// a launch-time `dyld` abort, and this check prevents touching weak-imported
    /// `PT*` symbols at runtime.
    nonisolated static func defaultRuntimeAvailability() -> Bool {
        #if canImport(PushToTalk)
        return !ProcessInfo.processInfo.isiOSAppOnMac
            && NSClassFromString("PTChannelManager") != nil
            && NSClassFromString("PTChannelDescriptor") != nil
            && NSClassFromString("PTParticipant") != nil
        #else
        return false
        #endif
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

    private static var iosOnlyUnavailableReason: String {
        String(
            localized: "walkie.system_ptt.ios_only",
            defaultValue: "Lock-Screen PTT is available on iPhone.",
            comment: "Status shown on platforms without iOS PushToTalk framework"
        )
    }
    #endif

    #if os(iOS) && canImport(PushToTalk)
    // Type-erased storage keeps SystemPTTChannelManager's Swift class metadata
    // free of direct references to weak-linked PushToTalk Objective-C classes.
    private var channelManagerStorage: AnyObject?
    private var delegateProxyStorage: AnyObject?
    private var pendingSystemTransmit = false
    private var isAudioSessionExternallyActive = false
    private var hasStartedSystemCapture = false

    private var channelManager: PTChannelManager? {
        guard isRuntimeAvailable() else { return nil }
        return channelManagerStorage as? PTChannelManager
    }
    #endif

    #if os(iOS)
    init(
        isRuntimeAvailable: @escaping () -> Bool = SystemPTTChannelManager.defaultRuntimeAvailability,
        isStealthModeProvider: @escaping @Sendable () -> Bool = { PrivacyModeSettings.currentMode() == .stealth },
        leaveSystemChannelHandler: ((UUID) -> Void)? = nil,
        redactSystemChannelHandler: ((UUID) -> Void)? = nil
    ) {
        self.isRuntimeAvailable = isRuntimeAvailable
        self.isStealthModeProvider = isStealthModeProvider
        self.leaveSystemChannelHandler = leaveSystemChannelHandler
        self.redactSystemChannelHandler = redactSystemChannelHandler
    }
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
        #if canImport(PushToTalk) && !targetEnvironment(simulator)
        guard !TestEnvironment.isRunningTests,
              isRuntimeAvailable(),
              channelManagerStorage == nil else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.ensureChannelManager()
            } catch {
                SecureLogger.debug("PTT: launch PTChannelManager warmup skipped: \(error.localizedDescription)", category: .voice)
            }
        }
        #endif
    }

    /// Joins or switches the iOS system Push-to-Talk channel (Lock Screen /
    /// Dynamic Island Talk button).
    func joinChannel(_ info: SystemPTTChannelInfo) {
        guard isRuntimeAvailable() else {
            clearAppliedRemoteParticipantIfNeeded()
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

        guard !TestEnvironment.isRunningTests else {
            if let currentUUID = activeChannel?.channelUUID, currentUUID != info.channelUUID {
                clearAppliedRemoteParticipantIfNeeded(for: currentUUID)
                desiredRemoteSpeakerNickname = nil
            }
            cacheChannelName(descriptorName, for: info.channelUUID)
            activeChannel = info
            joinedChannelUUID = info.channelUUID
            status = .active(channelName: info.displayName)
            reconcileActiveRemoteParticipant()
            return
        }

        #if canImport(PushToTalk)
        if let currentUUID = activeChannel?.channelUUID, currentUUID != info.channelUUID {
            clearAppliedRemoteParticipantIfNeeded(for: currentUUID)
            desiredRemoteSpeakerNickname = nil
        }
        joinGeneration &+= 1
        let generation = joinGeneration
        let previousUUID = activeChannel?.channelUUID ?? joinedChannelUUID
        cacheChannelName(descriptorName, for: info.channelUUID)
        // Pre-configure exclusive `.playAndRecord` while still in the foreground
        // (without activating) so iOS PushToTalk can activate the session cleanly
        // when Talk is pressed from the Lock Screen.
        AudioSessionCoordinator.shared.prepareForExternalActivation(.capture)
        status = .connecting
        Task { @MainActor [weak self] in
            guard let self, self.joinGeneration == generation else { return }
            do {
                let manager = try await self.ensureChannelManager()
                guard self.joinGeneration == generation else { return }
                if let previousUUID, previousUUID != info.channelUUID {
                    self.clearAppliedRemoteParticipantIfNeeded(for: previousUUID)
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
            } catch {
                guard self.joinGeneration == generation else { return }
                SecureLogger.warning("PTT: system PushToTalk unavailable: \(error.localizedDescription)", category: .voice)
                self.appliedRemoteParticipant = nil
                self.desiredRemoteSpeakerNickname = nil
                self.activeChannel = nil
                self.joinedChannelUUID = nil
                self.channelNameCache.removeAll()
                self.status = .unavailable(
                    reason: String(
                        localized: "walkie.system_ptt.capability_required",
                        defaultValue: "Lock-Screen PTT requires the Push to Talk capability on a physical iPhone.",
                        comment: "Status shown when iOS PushToTalk framework cannot activate due to simulator or missing entitlement"
                    )
                )
            }
        }
        #else
        status = .unavailable(reason: Self.iosOnlyUnavailableReason)
        #endif
    }
    #endif

    /// Leaves the active iOS system Push-to-Talk channel (also called on panic wipe
    /// and when switching into Stealth Mode).
    func leaveCurrentChannel() {
        #if os(iOS) && canImport(PushToTalk)
        clearAppliedRemoteParticipantIfNeeded()
        desiredRemoteSpeakerNickname = nil
        joinGeneration &+= 1
        var uuidsToLeave = pendingLeaveUUIDs
        if let currentUUID = activeChannel?.channelUUID ?? joinedChannelUUID {
            uuidsToLeave.insert(currentUUID)
            pendingLeaveUUIDs.insert(currentUUID)
        }
        let wasCapturing = hasStartedSystemCapture
        channelNameCache.removeAll()
        activeChannel = nil
        joinedChannelUUID = nil
        isSystemTransmitting = false
        pendingSystemTransmit = false
        isAudioSessionExternallyActive = false
        hasStartedSystemCapture = false
        status = .idle
        if wasCapturing {
            onSystemTransmitEnded?()
        }
        for uuid in uuidsToLeave {
            requestSystemLeave(for: uuid)
        }
        #elseif os(iOS)
        clearAppliedRemoteParticipantIfNeeded()
        desiredRemoteSpeakerNickname = nil
        joinGeneration &+= 1
        var uuidsToLeave = pendingLeaveUUIDs
        if let currentUUID = activeChannel?.channelUUID ?? joinedChannelUUID {
            uuidsToLeave.insert(currentUUID)
            pendingLeaveUUIDs.insert(currentUUID)
        }
        channelNameCache.removeAll()
        activeChannel = nil
        joinedChannelUUID = nil
        isSystemTransmitting = false
        status = .idle
        for uuid in uuidsToLeave {
            requestSystemLeave(for: uuid)
        }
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
        if let applied = appliedRemoteParticipant,
           applied.channelUUID == uuid,
           applied.speakerName == speakerName {
            return
        }
        // Skip sending an initial `nil` clear to a freshly joined channel that never showed a speaker.
        if speakerName == nil,
           appliedRemoteParticipant?.channelUUID != uuid || appliedRemoteParticipant?.speakerName == nil {
            appliedRemoteParticipant = (channelUUID: uuid, speakerName: nil)
            return
        }
        appliedRemoteParticipant = (channelUUID: uuid, speakerName: speakerName)
        sendRemoteParticipantUpdate(speakerName, channelUUID: uuid, generation: joinGeneration)
    }

    private func clearAppliedRemoteParticipantIfNeeded(for specificUUID: UUID? = nil) {
        guard let applied = appliedRemoteParticipant else { return }
        if let specificUUID, applied.channelUUID != specificUUID {
            return
        }
        appliedRemoteParticipant = nil
        guard applied.speakerName != nil else { return }
        sendRemoteParticipantUpdate(nil, channelUUID: applied.channelUUID, generation: joinGeneration)
    }

    private func sendRemoteParticipantUpdate(_ speakerName: String?, channelUUID uuid: UUID, generation: UInt64) {
        if let setRemoteParticipantHandler {
            setRemoteParticipantHandler(speakerName, uuid)
            return
        }
        #if canImport(PushToTalk)
        guard !TestEnvironment.isRunningTests,
              let manager = channelManager else { return }
        let participant: PTParticipant? = speakerName.map {
            PTParticipant(name: $0, image: Self.speakerAvatarImage())
        }
        let previousTask = remoteParticipantTask
        remoteParticipantTask = Task { @MainActor [weak self] in
            _ = await previousTask?.result
            if speakerName != nil {
                guard let self,
                      self.joinGeneration == generation,
                      self.isActive,
                      self.activeChannel?.channelUUID == uuid,
                      !self.pendingLeaveUUIDs.contains(uuid) else { return }
            }
            do {
                try await manager.setActiveRemoteParticipant(participant, channelUUID: uuid)
            } catch {
                SecureLogger.debug("PTT: failed updating remote speaker on system banner: \(error.localizedDescription)", category: .voice)
            }
        }
        #endif
    }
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
    private func ensureChannelManager() async throws -> PTChannelManager {
        if let existing = channelManager {
            return existing
        }
        let proxy = SystemPTTDelegateProxy(owner: self)
        let manager = try await PTChannelManager.channelManager(
            delegate: proxy,
            restorationDelegate: proxy
        )
        self.delegateProxyStorage = proxy
        self.channelManagerStorage = manager
        return manager
    }

    internal func handleDidJoin(channelUUID: UUID) {
        if pendingLeaveUUIDs.contains(channelUUID) {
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
        SecureLogger.info("PTT: joined iOS system PushToTalk channel (uuid=\(channelUUID))", category: .voice)
    }

    internal func handleDidLeave(channelUUID: UUID) {
        pendingLeaveUUIDs.remove(channelUUID)
        if appliedRemoteParticipant?.channelUUID == channelUUID {
            appliedRemoteParticipant = nil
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
        Task {
            try? await manager.setChannelDescriptor(redacted, channelUUID: uuid)
            try? await manager.setActiveRemoteParticipant(nil, channelUUID: uuid)
        }
    }

    fileprivate func handleFailedToJoin(channelUUID: UUID, error: Error) {
        SecureLogger.warning("PTT: failed to join system PushToTalk channel \(channelUUID): \(error.localizedDescription)", category: .voice)
        pendingLeaveUUIDs.remove(channelUUID)
        if appliedRemoteParticipant?.channelUUID == channelUUID {
            appliedRemoteParticipant = nil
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

    fileprivate func handleTransmitBegan(channelUUID: UUID) {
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

    fileprivate func handleAudioSessionActivated() {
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
