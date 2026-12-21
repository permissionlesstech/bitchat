# Test Harness Guide

This test suite uses deterministic in-memory harnesses so protocol, BLE mesh, Nostr, and UI-architecture tests run fast and race-free without requiring physical Bluetooth hardware or live internet relays.

## Harnesses

### 1. Deterministic Real-Engine Mesh Simulation (`SimulatedMesh`)
- **Files:** `bitchatTests/Simulation/SimulatedMesh.swift`, `bitchatTests/Mocks/BLEEngineManualScheduler.swift`
- **Purpose:** Drives real `BLEService` engines edge-to-edge without CoreBluetooth using a manual clock scheduler and engine fences to test announces, link binding, Noise handshakes, duplicate links, replay protection, courier handovers, and peer-ID rotation storms deterministically.

### 2. Instance-Scoped Mock BLE Bus (`MockBLEBus` / `MockBLEService`)
- **File:** `bitchatTests/Mocks/MockBLEService.swift`
- **Isolation:** Each test creates its own `MockBLEBus` instance (no shared global static bus), allowing tests to run cleanly in parallel without cross-test contamination.
- **Topology:** Connect peers with `simulateConnectedPeer(_:)` / `simulateDisconnectedPeer(_:)` and observe deliveries via `messageDeliveryHandler` and `packetDeliveryHandler`.

### 3. Narrow Protocol Mocks
- `bitchatTests/Mocks/MockTransport.swift`: Lightweight `Transport` double for ViewModel, router, and coordinator tests.
- `bitchatTests/Mocks/MockKeychain.swift`: Lock-synchronized in-memory `KeychainManagerProtocol` double (`MockKeychain`, `TrackingMockKeychain`) with configurable fault injection.

### 4. iOS UI Tests (`bitchatUITests`)
- **Files:** `bitchatUITests/BitchatCriticalFlowsUITests.swift`, `bitchat/Services/TestEnvironment.swift`, `AppRuntime.makeForUITesting()`
- **Purpose:** Drives the real iOS app through its critical flows. The `--ui-testing` launch argument (Debug builds only) starts the app offline, without Bluetooth, and with a temporary keychain and settings store. Add `--ui-testing-show-onboarding` or `--ui-testing-skip-onboarding` to choose the first screen.
- **Running:** `just test-ios-ui`. These tests have their own scheme, `bitchat (iOS UI Tests)`, so `swift test` and `just test-ios` do not include them. CI compiles them on every pull request and runs them on pushes to `main` and in the merge queue.

## Writing New Tests

- Prefer **Swift Testing** (`import Testing`, `@Test`, `#expect`) for new tests; XCTest remains supported for legacy suites.
- Always use `TestConstants.settleTimeout` (≥ 10s) for positive async waits and never assert upper bounds on elapsed wall-clock time (`TestTimingHygieneTests` statically enforces both rules).
- Keep all security, crypto, and extension-processor changes covered by focused regression tests (`swift test` and `swift test --package-path push-gateway`).
