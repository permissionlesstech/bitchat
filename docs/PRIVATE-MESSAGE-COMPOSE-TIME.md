# Compose time on a mesh DM retry

Keep the outer `noiseEncrypted` packet timestamp fresh: BLE ingress checks it
against the receiver's clock (120 s), even if the outbox retained the message for
hours. For a live mesh DM, the original compose time may instead travel **inside
the Noise ciphertext**. The private-message field is optional TLV `0x03`,
length 8, unsigned big-endian milliseconds since the Unix epoch. An invalid
length or repeated time field is malformed. IDs, receipts, and Nostr/courier
encodings are unchanged.

Older peers reject unknown DM fields. Send the extension only when the exact
Noise generation used for encryption proved capability **bit 13** in its
`authenticatedPeerState` (`0x21`). Do not advertise this bit in public
announces or trust a public announcement as proof. With an unknown or legacy
peer, including the first queue drain before capability exchange, send the
original two-field format immediately. No extra handshake or waiting is needed.

Recipients use the earlier of the inner time and envelope time for the message;
legacy messages use the envelope time. As with other dated DMs, UI ordering,
catch-up notifications and the existing deleted-chat cutoff use that message
time. An authenticated sender can backdate its own messages; compose time is
not a freshness or identity signal.
