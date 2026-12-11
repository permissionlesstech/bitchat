# Cashu swap recovery

## Overview

Every online wallet operation ends in one `POST /v1/swap` (NUT-03): old proofs go in, new proofs come out. If the response is lost, or the process dies while the request is in flight, the wallet cannot tell whether the mint ran the swap. The old proofs may be spent and the new ones exist only at the mint.

`CashuWalletStore` therefore writes a journal entry, a `PendingSwapIntent`, before it sends the swap, and repairs unfinished entries on the next sync. This document records what the entry holds and how recovery reads it. The code is in `bitchat/Services/Cashu/CashuWalletStore.swift` and `CashuWalletStore+SwapAndPersistence.swift`.

## The journal entry

`swapProofsWithMint` builds the blinded outputs, appends the intent to `pendingSwaps`, and saves the wallet file. If the save fails, the swap is not sent.

An intent holds everything needed to finish or undo the swap without the response:

- the mint URL, unit and keyset ID;
- the input proofs;
- one draft per output: amount, secret, blinding factor and blinded message. With these, a blind signature fetched later can be unblinded into a spendable proof;
- `createdAt`;
- `origin` and the transaction links described below.

The intent is removed when the swap returns and every signature unblinds. It is also removed when the request is rejected:

- at once for a rejection with a Cashu error body (HTTP 400 or 422 with a JSON `detail`, reported as `mintRejected`) or an invalid mint URL;
- for a bare HTTP 400 or 422, only after `/v1/checkstate` confirms that every input is still unspent. Such a status can come from a proxy after the mint has run the swap. Without that confirmation the intent stays.

On any other error the intent stays, because the mint may have run the swap.

## Origin and transaction links

`SwapOrigin` says why the swap was made. Recovery needs it to update the right history entry.

| Origin | Made by | Link |
|--------|---------|------|
| `claim` | An online claim of a received token, or the sync that swaps offline `.pendingClaim` proofs | `claimTransactionID`: the `.received` history entry |
| `onlineSplit` | A send that needs change from the mint | None. The send is recorded only after the swap succeeds |
| `reclaim` | Reclaiming an unclaimed send, or pasting back a token whose proofs are all still `.pendingSend` | `reclaimTransactionID`: the `.sent` history entry |

For an online claim, the history entry is written when the swap returns or throws. The intent carries the entry's ID from the start. When a sync batch swaps pending claims from several tokens at once, the intent has no `claimTransactionID`; each stored proof carries its own.

Intents written before these fields existed decode with `origin == nil`. Recovery then treats an intent as a claim when one of its inputs is tracked as `.pendingClaim`, or is unknown to the wallet and was never recorded in `claimedInputProofIDs`.

## Recovery

`recoverPendingSwaps` runs first in every `syncPendingWithMints`. It skips an intent that a live swap still owns: its ID is in `activeSwapIntentIDs`, or one of its inputs is in `reservedProofIDs` or `inFlightClaimProofIDs`.

For each remaining intent:

1. **Ask `/v1/restore` (NUT-09) for the blinded outputs.**
   - Signatures come back: the mint ran the swap. The wallet takes the keyset keys from its cache, or fetches them if a needed denomination is missing, unblinds each signature and checks its DLEQ proof when the mint sent one. If any output cannot be recovered, nothing changes and the next sync tries again. Otherwise the inputs become `.spent` and are recorded in `claimedInputProofIDs`, the outputs are stored as `.unspent`, and the intent is removed.
   - An empty list (HTTP 200) means the mint never signed these outputs.
   - Any error means the answer is unknown.
2. **Without signatures, ask `/v1/checkstate` (NUT-07) about the inputs.**
   - An input is pending or missing from the answer: keep the intent.
   - All inputs are unspent: the swap never ran. Inputs the wallet tracks return to their earlier status. Inputs of a claim that were not stored yet are stored as `.pendingClaim`. The intent is removed.
   - An input is spent and restore returned an empty list: the swap did not run and someone else spent that proof. It becomes `.spent` and is not recorded in `claimedInputProofIDs`. Unspent inputs are unlocked and the intent is removed.
   - An input is spent and restore gave no answer: the wallet cannot tell who spent it. The intent is kept, because it holds the only copy of the output secrets. Unspent inputs are unlocked and the intent is narrowed to the spent ones.

Keys are fetched only after restore returns signatures. They are needed for unblinding and nothing else, so a retired or unreachable keyset cannot keep an intent from reaching the checkstate step.

An intent has no age limit. On a mint that never serves `/v1/restore`, an intent with a spent input stays until the mint answers.

After an attempt, an intent that is still pending waits 1, 2, 4… minutes, up to a day, before the next automatic attempt (app activation). A sync started from the wallet sheet ignores the wait. The wait is kept in memory only.

## History updates

- **Recovered claim:** the linked `.pendingOffline` entry becomes `.confirmed` once no `.pendingClaim` proof and no claim intent still points at it.
- **Failed claim:** the linked entry becomes `.failed`. If part of the token settled first, the entry still fails for the full amount and a new `.received` entry records the settled part (`settledClaimAmount`).
- **Recovered reclaim:** the `.sent` entry becomes `.failed` when none of its proofs is `.pendingSend` any more, and a `.reclaimed` entry records the recovered amount.
- **Send whose proofs were spent elsewhere:** the `.sent` entry becomes `.confirmed` when all of its proofs are spent and no reclaim for it is unresolved.

Without an explicit link, recovery falls back to the `claimTransactionID` and `sentTokenID` stored on the input proofs. Only for old claims with no link at all does it update every untagged `.pendingOffline` entry of the same mint and unit.

## Concurrency

The store is `@MainActor`. Sync, claim, send and reclaim can interleave at every `await`, so code that continues after one must check again before it writes:

- `wipeGeneration` still equals the value captured at the start; if not, stop without writing.
- The intent is still in `pendingSwaps` and no live swap owns it.
- The proof or transaction still has the status that the write assumes.
- The proof is not locked. The lock set is `pendingSwapInputIDs` (the inputs of all pending intents plus `reservedProofIDs`) together with `inFlightClaimProofIDs`.

## Panic wipe

The journal is part of the wallet snapshot in `cashu/wallet.sealed`, sealed with ChaChaPoly under a key in the Keychain. It contains proof secrets and blinding factors. `wipe()` raises `wipeGeneration`, clears the intents with the rest of the wallet state, and deletes the file and the key. A recovery that is suspended on a mint request sees the new generation when it resumes and returns without writing state or an error message.
