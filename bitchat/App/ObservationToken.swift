//
// ObservationToken.swift
// bitchat
//
// Cancellable main-actor observation loop built on `withObservationTracking`.
// Replaces repetitive recursive `withObservationTracking` boilerplate and
// Combine `.sink` bridges when observing `@Observable` models outside SwiftUI.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Combine
import Foundation
import Observation

/// Cancellable handle for a continuous main-actor `withObservationTracking` loop.
///
/// Mirrors Combine's `AnyCancellable` lifecycle:
/// - Automatically stops tracking when deallocated (weak capture in callbacks).
/// - Can be explicitly stopped with `cancel()`.
/// - Re-arms tracking before invoking `onChange` so consecutive mutations are
///   never missed, delivering changes on the next main-actor turn after `didSet`.
@MainActor
final class ObservationToken: Hashable {
    private var isCancelled = false

    private init() {}

    nonisolated static func == (lhs: ObservationToken, rhs: ObservationToken) -> Bool {
        lhs === rhs
    }

    nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }

    func cancel() {
        isCancelled = true
    }

    func store(in set: inout Set<ObservationToken>) {
        set.insert(self)
    }

    /// Observes the `@Observable` properties accessed by `track` and invokes
    /// `onChange` on the next main-actor turn whenever any tracked property changes.
    /// When `emitInitial` is `true`, also invokes `onChange` once on the next
    /// main-actor turn unless the token is cancelled or deallocated first.
    @discardableResult
    static func observe(
        _ track: @escaping @MainActor () -> Void,
        emitInitial: Bool = false,
        onChange: @escaping @MainActor () -> Void
    ) -> ObservationToken {
        let token = ObservationToken()
        token.arm(track: track, onChange: onChange)
        if emitInitial {
            DispatchQueue.main.async { [weak token] in
                MainActor.assumeIsolated {
                    guard let token, !token.isCancelled else { return }
                    onChange()
                }
            }
        }
        return token
    }

    /// Observes the `Equatable` value produced by `read`, invoking `onChange` on
    /// subsequent main-actor turns only when the value changes from the previous
    /// observation (analogous to Combine's `.dropFirst().removeDuplicates()`).
    /// When `emitInitial` is `true`, also delivers the initial value captured at
    /// registration on the next main-actor turn unless the token is cancelled or
    /// deallocated first (matching `@Published.removeDuplicates().receive(on: DispatchQueue.main)`).
    @discardableResult
    static func observe<Value: Equatable>(
        _ read: @escaping @MainActor () -> Value,
        emitInitial: Bool = false,
        onChange: @escaping @MainActor (Value) -> Void
    ) -> ObservationToken {
        let token = ObservationToken()
        let box = ValueBox<Value>()
        token.armValue(box: box, read: read, onChange: onChange)
        if emitInitial, let initialValue = box.value {
            let initialBox = ValueBox<Value>()
            initialBox.value = initialValue
            DispatchQueue.main.async { [weak token] in
                MainActor.assumeIsolated {
                    guard let token, !token.isCancelled, let value = initialBox.value else { return }
                    onChange(value)
                }
            }
        }
        return token
    }

    /// Bridges an `@Observable` main-actor property read to a Combine publisher
    /// that replays the current value on subscription (matching `@Published`)
    /// and emits subsequent changes until the subscriber cancels.
    static func publisher<Value>(
        _ read: @escaping @MainActor () -> Value
    ) -> AnyPublisher<Value, Never> {
        Deferred {
            MainActor.assumeIsolated {
                let subject = CurrentValueSubject<Value, Never>(read())
                let token = ObservationToken.observe({
                    _ = read()
                }) {
                    subject.send(read())
                }
                return subject.handleEvents(receiveCancel: {
                    Task { @MainActor in
                        token.cancel()
                    }
                })
            }
        }
        .eraseToAnyPublisher()
    }

    private func arm(
        track: @escaping @MainActor () -> Void,
        onChange: @escaping @MainActor () -> Void
    ) {
        guard !isCancelled else { return }
        withObservationTracking {
            track()
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.isCancelled else { return }
                    self.arm(track: track, onChange: onChange)
                    onChange()
                }
            }
        }
    }

    private func armValue<Value: Equatable>(
        box: ValueBox<Value>,
        read: @escaping @MainActor () -> Value,
        onChange: @escaping @MainActor (Value) -> Void
    ) {
        guard !isCancelled else { return }
        var current: Value?
        withObservationTracking {
            current = read()
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.isCancelled else { return }
                    self.armValue(box: box, read: read, onChange: onChange)
                }
            }
        }
        guard let nextValue = current else { return }
        let previousValue = box.value
        box.value = nextValue
        if let previousValue, nextValue != previousValue {
            onChange(nextValue)
        }
    }
}

@MainActor
private final class ValueBox<Value> {
    var value: Value?
}
