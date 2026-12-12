# Bluetooth delivery check on three iPhones

This run measures delivery over physical Bluetooth links, recovery after
suspension or disconnect, and battery use. The deadlines below are test
conditions. Keep failed runs and record actual timings.

## Prepare a worksheet

From the repository root, create a local JSON file for each run. Keep
device identifiers, private payloads, and real contacts out of the report.

```sh
run="$HOME/bitchat-$(date +%Y%m%d-%H%M%S).json"
swift scripts/DeviceDeliveryCheck.swift --template > "$run"
```

Enter a unique `runID`, the configuration, build number and commit in
`buildAndCommit`, and each phone's model and iOS version in `modelAndOS`.
For each entry in `trials`, prefix the private texts with the run ID,
case and direction. Restart numbering at 1 for each direction.

- Enter message numbers in `received` in the order shown at the destination,
  including any duplicates. Leave missing numbers out.
- In `receipts`, enter the number once when its sender sees **delivered**
  or **read**. A later change from delivered to read counts only once.
  A local sent indicator is insufficient.
- For `completionSeconds`, round up to whole seconds until both the last
  message and the last receipt appear. Start at the last send for a live
  link, or at unlock, foregrounding or Bluetooth restoration for recovery.
  Enter 0 if complete by that time. Keep −1 for an incomplete trial.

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

## Direct link

Keep the same private chat open. Use Settings for Bluetooth changes.
Leave the sending app in the foreground.

| Trial | Action | Expected result |
| --- | --- | --- |
| `direct` | Alpha sends five messages to Charlie, one per second. | Once each in order with receipts within 30 seconds. |
| `locked` | Lock Charlie for 60 seconds. Alpha sends at 15 and 30 seconds. Unlock and foreground bitchat. | Both once with receipts within 60 seconds of unlock. |
| `background` | Return Charlie to the Home Screen, unlocked, for 60 seconds. Leave bitchat running. Alpha sends at 15 and 30 seconds. Reopen bitchat. | Both once with receipts within 60 seconds of reopening. |
| `reconnect` | Disable Bluetooth on Charlie for 60 seconds. Alpha sends at 15 and 30 seconds. Restore Bluetooth. | No early receipts. Both once in order with receipts within 120 seconds of restoration. |

In `notes`, distinguish any delivery observed while locked or in the
background from catch-up after returning. Record unknown timing as unknown.
For `mediaAndTextCompleteWithin120s`, send a 640 × 480 photo marked with
the run ID from Alpha to Charlie, send a text during transfer, then reply
with a five-second voice note. Within 120 seconds of the first send each
item should appear once, the photo should open with the correct ID, the
note should play through, and progress should clear.

## Verify a two-hop route

Place Bravo between Alpha and Charlie. Move the endpoints far enough apart
that, with Bravo's Bluetooth off, neither endpoint receives a reply from
the other in two successive `/ping` attempts. Turn Bravo's Bluetooth back
on. Confirm that Bravo can ping each endpoint directly, and that
`/ping @Charlie` from Alpha and `/ping @Alpha` from Charlie both report
two hops. Allow up to two minutes for discovery. A one-hop reply or an
unconfirmed route makes this case **inconclusive**. Adjust placement and
repeat the setup. The path shown by `/trace` is an estimate.

Record both hop counts before and after each trial. Keep the phones
stationary and Bravo in the foreground. Repeat the two-hop check after
recovery. Leave `confirmedTwoHopsBeforeAndAfter` false for any uncertain
path.

| Trial | Action | Expected result |
| --- | --- | --- |
| `twoHop` | Alpha sends one public Nearby message. Charlie replies privately to Alpha. | Within 60 seconds Bravo and Charlie each show the public message once. Alpha shows the reply once and Charlie receives its receipt. Only the private reply goes in the numbered lists. |
| `burstToAlpha` and `burstToCharlie` | Alpha sends another marked test photo to Charlie. Both endpoints simultaneously send eight numbered private texts to each other at two-second intervals. | Each endpoint gets eight distinct texts and the sender gets all eight receipts within 120 seconds. Confirm the photo appears once and opens correctly. |
| `relayRecovery` | Turn off Bluetooth on Bravo for 60 seconds. Starting at 15 seconds, Alpha sends eight numbered private texts to Charlie two seconds apart. Restore Bluetooth on Bravo and return to bitchat. | No text or receipt crosses during the outage. Without resending, all eight texts and receipts arrive once within 120 seconds of restoration. |

Observe for another 60 seconds for late duplicates. Check Bravo for any
private rows. Mark each item in `confirmations` true only if observed.
The offline receipt check covers both outages. A manual resend, crash,
stalled transfer, private row on Bravo or duplicate fails the run. Record
the first unexpected behavior in `notes` and retain redacted evidence.

## Compare battery use

Use the verified two-hop placement. Keep all phones unplugged, screens on,
and brightness, auto-lock, Low Power Mode, temperature and network settings
as consistent as possible. Note any changes or thermal warnings. Record
each phone's displayed percentage at the start and end of both windows,
as a pair such as `[85, 82]`.

1. For `idlePercent`, leave the same chats open for 30 minutes with no sends.
2. For `loadPercent`, run for 30 minutes. At minutes 0, 5, 10, 15, 20 and 25,
   repeat the bidirectional burst with one photo, using fresh prefixes.
   Keep these messages separate from the numbered delivery trials.

Restore the original phone settings after testing. Run the checker on
the completed worksheet.

```sh
swift scripts/DeviceDeliveryCheck.swift "$run"
```

The checker exits with 0 for complete passing observations, 1 for missing
or failed checks and 2 for unreadable input or usage errors. It reports
each phone's idle and loaded loss in percentage points per hour (twice the
30-minute loss) and their difference. Battery percentages are coarse.
Repeat three times, alternate window order, and compare the median
difference per phone against the previous build under the same conditions.
Review battery changes separately. There is no automatic battery threshold.

CI runs `swift scripts/DeviceDeliveryCheck.swift --self-test` on synthetic
observations. The [mesh simulation](../bitchatTests/Simulation/BLEReceiptRoutingTests.swift)
restores a link and explicitly triggers a router flush. Only a physical
run measures automatic radio recovery, background delivery and battery use.
