//
// ChatViewModel+Tor.swift
// bitchat
//
// Tor lifecycle handling for ChatViewModel
//

import BitLogger
import Foundation
import Tor

extension ChatViewModel {

    // MARK: - Tor notifications

    func handleTorWillStart(torEnabled: Bool? = nil) {
        // A fresh attempt clears any stale blocked banner from a prior stall.
        torBlocked = false
        let isTorEnabled = torEnabled ?? NetworkActivationService.persistedTorPreference(in: userDefaults)
        guard TorManager.shared.torEnforced, isTorEnabled else {
            return
        }
        // `TorManager.restartArti()` stops Arti and immediately calls
        // `startIfNeeded()`, which posts `.TorWillStart` mid-restart. Keep
        // `.restarting` rather than downgrading or resetting the debounce.
        if torPendingActivity == .restarting || torTransientStatus == .restarting {
            return
        }
        beginTorTransientActivity(.starting)
    }

    func handleTorWillRestart() {
        torBlocked = false
        guard TorManager.shared.torEnforced,
              NetworkActivationService.persistedTorPreference(in: userDefaults) else {
            return
        }
        beginTorTransientActivity(.restarting)
    }

    func handleTorDidBecomeReady() {
        torBlocked = false
        clearTorTransientActivity()
    }

    /// Bootstrap spent its whole deadline without connecting: promote the
    /// subtle connecting banner to the persistent red blocked banner with a
    /// Retry action (no inline chat message).
    func handleTorBootstrapDidStall() {
        guard TorManager.shared.torEnforced else { return }
        // torEnforced is a compile-time constant in release builds; the
        // runtime preference is what says whether anyone is waiting on
        // Tor. Turning Tor off mid-bootstrap must not read as blocking.
        guard NetworkActivationService.persistedTorPreference(in: userDefaults) else { return }
        let summary = TorManager.shared.bootstrapSummary
        if !summary.isEmpty {
            SecureLogger.warning("ChatViewModel: Tor bootstrap stalled (\(summary))", category: .tor)
        }
        clearTorTransientActivity()
        torBlocked = true
    }

    func handleTorPreferenceChanged() {
        // Turning tor off means nobody is waiting on it; turning it on
        // starts a fresh attempt. Either way reset both banners cleanly.
        clearTorTransientActivity()
        torBlocked = false
    }

    func handleTorDidStop() {
        // Background dormancy, lost reachability, or closing the activation
        // gate stops Arti without posting `.TorDidBecomeReady`; drop any
        // pending, transient, or stale blocked banner so the UI never pins a
        // dead Retry button while Tor is stopped.
        torBlocked = false
        clearTorTransientActivity()
    }

    // MARK: - Transient Banner Helpers

    private func beginTorTransientActivity(_ status: TorTransientStatus) {
        torPendingActivity = status

        // If the banner is already visible, update its copy in place without
        // hiding or re-debouncing.
        if torTransientStatus != nil {
            torTransientStatus = status
            return
        }

        // If a debounce timer is already counting down (e.g. `.starting`
        // upgraded to `.restarting`), keep the original deadline so we don't
        // stretch the delay; it reads `torPendingActivity` when it fires.
        if torTransientDebounceTask != nil {
            return
        }

        let delay = torTransientBannerDebounce
        if delay <= 0 {
            torTransientStatus = status
            return
        }

        torTransientGeneration &+= 1
        let generation = torTransientGeneration
        let nanoseconds = UInt64(delay * 1_000_000_000)
        torTransientDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard let self, !Task.isCancelled else { return }
            guard self.torTransientGeneration == generation else { return }
            self.torTransientDebounceTask = nil
            if let pending = self.torPendingActivity, !self.torBlocked {
                self.torTransientStatus = pending
            }
        }
    }

    func clearTorTransientActivity() {
        torTransientGeneration &+= 1
        torTransientDebounceTask?.cancel()
        torTransientDebounceTask = nil
        torPendingActivity = nil
        torTransientStatus = nil
    }
}
