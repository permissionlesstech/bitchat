import Foundation

/// Transfers main-RunLoop / main-thread teardown work out of a `nonisolated deinit`
/// without capturing `self` or mutating main-thread resources off-main.
enum MainThreadDeinit {
    private struct UncheckedHandle<Value>: @unchecked Sendable {
        let value: Value
    }

    static func invalidate(_ timer: Timer?) {
        perform(with: timer) { $0.invalidate() }
    }

    static func perform<Value>(
        with value: Value?,
        _ action: @escaping @Sendable (Value) -> Void
    ) {
        guard let value else { return }
        if Thread.isMainThread {
            action(value)
        } else {
            let handle = UncheckedHandle(value: value)
            DispatchQueue.main.async {
                action(handle.value)
            }
        }
    }
}
