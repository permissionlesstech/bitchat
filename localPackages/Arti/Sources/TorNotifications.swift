import Foundation

public extension Notification.Name {
    static let TorDidBecomeReady = Notification.Name("TorDidBecomeReady")
    static let TorWillRestart = Notification.Name("TorWillRestart")
    static let TorWillStart = Notification.Name("TorWillStart")
    /// Posted when Tor shuts down completely (for example, when network
    /// reachability drops or the activation gate closes).
    static let TorDidStop = Notification.Name("TorDidStop")
    static let TorUserPreferenceChanged = Notification.Name("TorUserPreferenceChanged")
    /// A bootstrap attempt ran out its deadline without completing — the
    /// signature of a network that blocks Tor.
    static let TorBootstrapDidStall = Notification.Name("TorBootstrapDidStall")
}
