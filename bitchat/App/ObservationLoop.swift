import Foundation
import Observation

/// Calls `onChange` on the main actor after each change to a property that
/// `tracking` reads, until `owner` is released.
///
/// `withObservationTracking` reports one change and then stops. An observer
/// that does not register again goes stale without an error, so this function
/// registers again before it calls `onChange`.
///
/// `onChange` runs on a later main-queue turn, when the new value is stored.
/// Changes made before that turn arrive as one call. Use the closure argument
/// instead of capturing `owner`, or the observation keeps it alive.
@MainActor
func observeChanges<Owner: AnyObject & Sendable>(
    for owner: Owner,
    tracking: @escaping @MainActor @Sendable (Owner) -> Void,
    onChange: @escaping @MainActor @Sendable (Owner) -> Void
) {
    withObservationTracking {
        tracking(owner)
    } onChange: { [weak owner] in
        guard owner != nil else { return }
        DispatchQueue.main.async { [weak owner] in
            MainActor.assumeIsolated {
                guard let owner else { return }
                observeChanges(for: owner, tracking: tracking, onChange: onChange)
                onChange(owner)
            }
        }
    }
}
