# App architecture V2

The migration to feature models and a single conversation store is complete.
Start in [AppRuntime](../bitchat/App/AppRuntime.swift) to trace startup or
[ConversationStore](../bitchat/App/ConversationStore.swift) to trace a message.

## State ownership

| Responsibility | Owner |
| --- | --- |
| Startup, lifecycle, Tor and relay observers | `AppRuntime` with `AppRuntimeDependencies` |
| Deep links, notification handoffs, shared content and selection observers | [AppRouteCoordinator](../bitchat/App/AppRouteCoordinator.swift) with `NotificationResponseRoute` for notification taps |
| In-memory timelines, message indexes, delivery status, unread boundaries and conversation selection | `ConversationStore` on the main actor |
| Direct-message retries, acknowledgements, expiry and cancellation | `MessageRouter` with `PrivateMessageOutbox` for in-memory queues and `MessageRoutes` for transport selection |
| Group membership and changes | `ChatGroupCoordinator` delegates key distribution to `GroupKeyDelivery`, outgoing messages to `GroupMessageDelivery` and incoming messages to `GroupMessageInbox` |
| Private history and saved read receipts when persistence is enabled | `EncryptedHistoryStore` |
| Transport wiring and coordination | `ChatViewModelBootstrapper`, `ChatViewModel` and its feature coordinators |
| Window presentation and navigation | `ContentView` composes `ContentNavigationRail`, `ContentPresentationModifier` and `PublicConversationPane`. `PublicChatSearch` tracks matches per window. |

`BitchatApp` installs the runtime's [environment models](../bitchat/App/AppEnvironmentModels.swift)
in the SwiftUI tree. A view can observe the feature it renders, such as
`PublicChatModel`, `PrivateInboxModel` or `PrivateConversationModel`. Views
that only forward the models into a sheet can pass the non-observing
`appEnvironmentModels` bundle through `installAppEnvironment(_:)`.

### References back to an owner

`ChatViewModel` owns its feature coordinators, and each coordinator points
back to it through a narrow context protocol. For new code:

- Hold the context `weak`. A call after the owner is gone does nothing or
  returns a default.
- In a `Task`, a timer or a stored callback, capture `[weak self]` and read
  `self.context` again after each `await`.
- Check the context once per entry point and pass it to private helpers, as
  `ChatTransportEventCoordinator` does.

Add a new coordinator to `ChatCoordinatorWeakContextTests`. That suite calls
its coordinators after their owner is gone.

## Following a message

1. A transport sends a typed `TransportEvent` to the main-actor
   [delegate](../bitchat/ViewModels/Extensions/ChatViewModel+Delegates.swift).
   `ChatViewModel` dispatches the event to the appropriate coordinator.
   For an incoming public mesh message, start with `ChatTransportEventCoordinator`.
2. The public or private conversation coordinator applies the relevant
   [conversation operation](../bitchat/ViewModels/Extensions/ChatViewModel+ConversationIntents.swift).
   The store updates the affected conversation and emits `ConversationChange`.
3. `PublicChatModel` observes the active public conversation.
   `PrivateInboxModel` tracks unread peers and republishes changes for the
   selected conversation. `PrivateConversationModel` resolves the selected
   peer's header and availability.
4. For outgoing messages, a delivery update changes the row by message ID.
   The router tracks outstanding sends separately from the visible timeline.

## Retrying a private message

[MessageRoutes](../bitchat/Services/MessageRoutes.swift) evaluates live
transport availability. [CourierDirectory](../bitchat/Services/Courier/CourierDirectory.swift)
looks up potential carriers. [PrivateMessageOutbox](../bitchat/Services/Courier/PrivateMessageOutbox.swift)
updates the current queue by peer and ID so a synchronous receipt cannot
be overwritten by a stale batch. Favorite status changes have a separate
[queue](../bitchat/Services/FavoriteNotificationQueue.swift).

[MessageRouter](../bitchat/Services/MessageRouter.swift) retains a private
message before handing it to a transport. A connected BLE peer can still
be waiting for a handshake. The pending copy shares the router's deadline
and is keyed by peer and message ID. A receipt, eviction or expiry retires
that copy. BLE reports a send when it dispatches the packet. A bridge
confirmation also counts as sent and survives restart. Neither confirms
that the recipient read the message.

[PrivateDeliveryAttempt](../bitchat/Services/PrivateDeliveryAttempt.swift)
groups the failover timer, secure session retry flag and pending relay
callbacks for one peer and message ID. Removing this entry cancels the
timer and invalidates outstanding callbacks. A bridge deposit can complete
independently while a direct relay publish is still waiting for a response.

[MessageOutboxStore](../bitchat/Services/Courier/MessageOutboxStore.swift)
reads existing sealed snapshots and keeps queues of up to 12 messages
inline. Larger snapshots migrate on their next write to
[sealed pages](../bitchat/Services/Courier/MessageOutboxPages.swift) in
`outbox.sealed.pages/`. If only one page changes and all references stay
the same, the store atomically replaces just that page. For a layout change
or a multi-page update it writes new pages first, atomically replaces
`outbox.sealed` and then removes superseded pages. A temporary file access
failure defers loading. When a page is missing or corrupt, the store logs
the loss and recovers the others.
The panic wipe removes both the index and its page directory.

**Downgrades.** Older versions cannot read the paged format. Allow pending
messages to finish sending and receive their receipts before switching
back to an older build.

## Choosing a conversation key

Public conversations use `.mesh` or `.geohash` with a lowercased geohash. Use
`ConversationID.directPeer(_:)` for a direct conversation. It constructs a
`PeerHandle` from the routing `PeerID`. When the routing ID changes, the
coordinators explicitly consolidate the timelines using
`migrateConversation(from:to:)`. Selection moves with the conversation.
The old `IdentityResolver` and timeline synchronization bridges were removed.

`ChatViewModel.messages`, `privateChats` and `unreadPrivateMessages` are
derived, read-only views. Use `privateMessages(for:)` to read one peer's
timeline. Reading `privateChats` builds a dictionary for every direct chat.

## Search in Places and chat

The Places feed filters visible posts as the query changes. Use
[`ChatSearchBar.feedFilter`](../bitchat/Views/Components/ChatSearchBar.swift)
in both compact and split layouts. A chat timeline keeps its rows and
provides a match count and jump buttons. The
[compact header test](../bitchatTests/ViewSmokeTests.swift) renders both
headers at 320 points and attaches the comparison screenshot to the iOS test result.

## Further reading

- [Conversation store design and migration history](CONVERSATION-STORE-DESIGN.md)
- [BLE queue ownership and link events](BLE-ARCHITECTURE-V3.md)
- [App architecture tests](../bitchatTests/AppArchitectureTests.swift) and
  [conversation store tests](../bitchatTests/ConversationStoreTests.swift)
- [Delivery checks on three iPhones](DEVICE-DELIVERY-CHECK.md)
