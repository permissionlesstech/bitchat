# Bluetooth delivery check on three iPhones

Use this procedure to exercise physical Bluetooth links, screen lock and
recovery after a disconnect. The time windows below are repeatable test
conditions. Record actual times and retain any failed attempt.

## Set up

1. Install the same signed [iOS build](../README.md#setup) on three test
   phones with separate identities. Record the commit, build number, iOS
   versions and phone models. Debug and Release use different Bluetooth
   service identifiers, so use one configuration throughout.
2. Name the phones `Alpha`, `Bravo` and `Charlie` in bitchat. Choose Everyday
   mode, allow Bluetooth, and turn off push and mesh bridging. Disconnect
   the debugger. In Settings, disable Wi-Fi and cellular data on each
   phone and leave Bluetooth on. Use only synthetic messages and media.
3. Start with all three phones together, unlocked, in **Nearby**.
   Pick a fresh run ID and prefix each test message with it. From Alpha, run
   `/ping @Charlie` and confirm a one-hop reply. Open a private chat
   between Alpha and Charlie. Exchange a short message in each direction.

## Run the checks

| Case | Action | Pass criteria |
| --- | --- | --- |
| Direct delivery | Send five numbered private messages from Alpha to Charlie, one per second. | Charlie shows all five once each in order within 30 seconds. Alpha shows a delivery or read receipt for each. |
| Lock and resume | Lock Charlie for 60 seconds. At 15 and 30 seconds, send separate private messages from Alpha. Unlock Charlie and foreground bitchat. | Both messages appear exactly once within 60 seconds of resuming. Alpha receives both receipts. Record whether either arrived while locked if observable. |
| Offline outbox | Disable Bluetooth on Charlie in **Settings** for 60 seconds. With the private chat open, send two more numbered messages from Alpha. Restore Bluetooth and return to bitchat. | No delivery receipt appears while Charlie is offline. Both messages arrive once, in order, and receive receipts within 120 seconds of restoring Bluetooth without a manual resend. |
| Media and text | Send a 640 × 480 test photo with a legible run ID from Alpha to Charlie. Send a text while the transfer is in progress. Reply with a five-second voice note from Charlie. | Within 120 seconds, the photo opens with the correct ID, the text appears once, and the note plays through. Each attachment appears once and progress clears. |

## Verify a two-hop route

Place Bravo between Alpha and Charlie. Move the endpoints far enough apart
that, with Bravo's Bluetooth off, neither endpoint receives a reply from
the other in two successive `/ping` attempts. Turn Bravo's Bluetooth back
on. Confirm that Bravo can ping each endpoint directly, and that
`/ping @Charlie` from Alpha and `/ping @Alpha` from Charlie both report
two hops. Allow up to two minutes for discovery. A one-hop reply or an
unconfirmed route makes this case **inconclusive**. Adjust placement and
repeat the setup. The path shown by `/trace` is an estimate.

Send one public Nearby message from Alpha and one private reply from
Charlie to Alpha. Within 60 seconds, Bravo and Charlie should each show the
public message once, Alpha should show the private reply once, and Charlie
should receive a receipt. Recheck the two-hop route in both directions.

## Record the result

Wait another 60 seconds for late duplicates. Fail any case with missing
or repeated messages, a stalled transfer, a crash or a private message
visible on Bravo. Report a pass only when every case passed with confirmed
routes. Record per-case outcomes, elapsed times, hop counts before and
after relay testing, and the first unexpected behavior. Attach redacted
screenshots or logs when available. Restore the phones' network settings.
