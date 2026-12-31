# BLE Transport Architecture V3

The [app layer](ARCHITECTURE_V2.md) uses `Transport` and optional
[mesh capabilities](../bitchat/Services/MeshTransportCapabilities.swift).
Inside [BLEService](../bitchat/Services/BLE/BLEService.swift), the transport
is split into two compile-time-isolated types behind a thin `Transport` and
app-lifecycle facade:

- [BLELinkLayer](../bitchat/Services/BLE/BLELinkLayer.swift) (`bleQueue`):
  owns CoreBluetooth managers and delegates, [BLERadioController](../bitchat/Services/BLE/BLERadioController.swift),
  `BLELinkStateStore`, and physical write/notification buffers.
- [BLEMeshEngine](../bitchat/Services/BLE/BLEMeshEngine.swift) (`mesh.message`):
  owns all mesh protocol state (`BLELinkAuthState`, `BLELinkBindings`,
  routing, announce/rebind, fragmentation, Noise session queues, courier/board
  handlers), consumes [BLELinkEvent](../bitchat/Services/BLE/BLELinkEvent.swift)
  through `handleLinkEvent(_:) -> [BLELinkEffect]`, and issues downward
  physical commands as typed [BLELinkEffect](../bitchat/Services/BLE/BLELinkEffect.swift)
  values.

The original service shared mutable state across several queues. Extracting
handlers left each handler with dozens of callbacks into the service. The
current design assigns each piece of state an owner and limits the
directions in which queues can block one another.

## Concurrency contract

Each piece of state belongs to one of three groups.

- **Engine-confined** — mutated only on the serial engine queue
  (`mesh.message`). This includes `BLELinkAuthState` and `BLELinkBindings`.
  Use `onEngine` for synchronous access and `engineScheduler` for deferred work.
- **bleQueue-confined** — link-layer state next to CoreBluetooth objects
  (link store, radio scheduler, write and notification buffers).
- **Lock-backed store** — state with legitimate cross-domain readers
  (peer registry, local identity and capabilities, traffic monitor).
  Each store serializes updates under its own lock.

Synchronous calls follow the order documented in `onEngine`.

```
main / test threads / mesh.sync ──▶ engine ──▶ bleQueue
                                       └────▶ noise / identity queues
```

The radio and crypto queues dispatch back to the engine asynchronously.
The transport also dispatches to the main queue asynchronously.

- A closure running on a Noise queue while the engine waits for it must
  never call back into the engine synchronously. Each queue would wait for
  the other.
- Pass engine-derived values into bleQueue operations such as physical
  writes. A call to `onEngine` from bleQueue triggers a debug precondition.

## Where to make changes

| Concern | Implementation |
| --- | --- |
| Peer snapshots and local capabilities | `BLEPeerRegistryStore` and `BLELocalIdentityStateStore` |
| Pending peripheral writes, notifications and inbound chunks | `pendingPeripheralWrites`, `pendingNotifications` and `pendingWriteBuffers` on bleQueue |
| Discovery and connection scheduling | `BLERadioController` |
| Ping requests and reply budgets | `BLEMeshPingTracker` |
| Private media sessions and durable receipt decisions | `BLEPrivateMediaSessionStore` and `BLEPrivateMediaReceiptStore` |
| App calls into mesh features | Optional capability protocols such as `MeshFileTransferring` and `MeshDiagnosing` |

## Link events and delivery

[BLERadioController](../bitchat/Services/BLE/BLERadioController.swift)
manages discovery, connection scheduling and scan duty on bleQueue.
In foreground, the 6-slot central budget (`bleMaxCentralLinks`) uses a **5+1**
split: `bleReservedFringeLinks` (1 slot) is kept open for fringe peers whose
discovery RSSI lies in `bleFringeLinkRSSIFloor...bleFringeLinkRSSICeiling`
(`-95...-85 dBm`), preventing dense nearby clusters from consuming all 6 central
slots and starving distant bridge links. A link's fringe class is latched at
connect admission so momentary RSSI dips on a held close link cannot leak the
reserved slot, `AllowDuplicates` stays enabled while slot 6 is open, and
background discovery/queue drains bypass the foreground reservation so
single coalesced wakes are never dropped.
The central and peripheral delegate extensions on `BLELinkLayer` maintain
physical state and report [BLELinkEvent](../bitchat/Services/BLE/BLELinkEvent.swift)
through `BLELinkLayerDelegate` into [BLEMeshEngine.emitLinkEvent](../bitchat/Services/BLE/BLEMeshEngine+LinkEventsAndReception.swift).

- **Frames.** `emitLinkEvent(.frameDecoded(...))` captures the current
  lifecycle generation and dispatches onto `mesh.message`, where
  `handleLinkEvent(_:) -> [BLELinkEffect]` runs `attributeAndHandlePacket`,
  resolves the sender, records ingress, runs the packet handlers, and returns
  the turn's synchronous downward effects for `BLELinkLayer.apply(_:)`.
  The two serial queues preserve per-link order.
- **Identity changes.** `rebindLinkAfterVerifiedDirectAnnounce` runs the
  binding change, proof retirement and reconnect decision together on
  `BLEMeshEngine`. Debug builds check `messageQueue` on every `linkAuth` and
  `linkBindings` access.
- **Sends.** The engine checks eligibility in
  `notifyOrEnqueueIfAccepted` and `writeOrEnqueueIfAccepted`, or emits
  `BLELinkEffect.writePeripheral` / `BLELinkEffect.notifyCentrals` for
  physical execution on `BLELinkLayer`'s `bleQueue`.
- **Disconnects.** `BLELinkLayer` retires the physical link first and emits
  a lifecycle `BLELinkEvent`. `BLEMeshEngine.handleLinkEvent(_:)` retires its
  identity on the engine and checks for surviving links. A binding can briefly
  outlive its physical link. Code that needs a live link reads the physical
  store via `readLinkState`.

### Authenticated-link ownership

An announce's Ed25519 signature proves identity, not directness (`TTL` is
unsigned so relays can decrement it). Only a Noise `XX` handshake completed on a
specific `BLEIngressLinkID` (`BLELinkAuthState`) proves physical link ownership:

- **Unbound peripheral binds and rotated BLE addresses.** Once `peerID` holds a
  physically connected Noise-authenticated peripheral link,
  `bindUnboundLinkAfterVerifiedDirectAnnounce` refuses to bind another unbound
  peripheral link to `peerID` and emits `BLELinkEffect.retireRedundantPeripheral`.
  `BLELinkLayer` checks again for a live survivor on `bleQueue`, then cancels
  that connection with the redundant-link discovery cooldown
  (`recordRedundantLinkRetirement`). Disconnecting the rejected duplicate frees
  the central slot and prevents `BLEFanoutSelector` from spraying uncollapsed
  broadcasts over a second connection after BLE privacy-address rotation or an
  announce replay, while `clearRetiredDuplicatePeripheralCooldownsIfNoPeripheralRemains`
  lifts that per-peer cooldown early if the kept peripheral later drops.
  Unbound central subscriptions still bind so broadcast fanout collapses and
  gossip `RSR` attributes neighbor responses.
- **Preferred outbound peripheral.** Recording a link proof
  (`markNoiseAuthenticatedIngressLink`, `markLinkNoiseAuthenticated`) or
  retiring a peripheral binding (`retirePeripheralLinkIdentity`) repairs
  `preferredPeripheral` onto a connected Noise-authenticated peripheral link
  (preferring writable and more recently connected links) so post-handshake
  `0x21` peer state and queued encrypted messages do not route down an
  unauthenticated pre-handshake duplicate.
- **Consolidation and rotation.** `BLERedundantLinkPolicy` normally prefers
  physical connect recency (`lastConnectedAt`) so privacy-rotated addresses
  converge on the currently advertised address, while authenticated links take
  priority over unauthenticated duplicates and block unauthenticated sibling
  links from retiring a live identity during rotation.

The feature handlers live in `BLEMeshEngine` extensions including
`+Courier`, `+NoiseSession`, `+AnnounceAndRebind`, and `+Fragmentation`,
keeping protocol state compile-time isolated from both `BLELinkLayer`
(`bleQueue`) and the `BLEService` `Transport` facade.

## Verification

[BLEQueueContractTests](../bitchatTests/Services/BLEQueueContractTests.swift)
checks synchronous queue entry and deferred work.
[SimulatedMesh](../bitchatTests/Simulation/SimulatedMesh.swift) connects
real engines using synthetic links and a manual scheduler. The
[simulation tests](../bitchatTests/Simulation/SimulatedMeshTests.swift)
exercise relay, deduplication, identity changes and reconnects. The
outbound tap captures packets before physical link selection. Use the
[three-iPhone delivery check](DEVICE-DELIVERY-CHECK.md) to exercise
CoreBluetooth, write buffering and recovery after a lock or disconnect.
