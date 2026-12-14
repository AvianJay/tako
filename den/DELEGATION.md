# Connected: one-turn agent delegation

This service is **off by default** and independent from user-created remote
commands. It is a bounded exchange between one paired Codeaw computer and
the exact Tako device that paired it. A second phone on the same account is
not the viewer. Den is the authorization and receipt coordinator, not a third
agent or a general HTTP relay.

## Set up and operate

1. Back up the database and secrets before the Den schema v9 upgrade. An
   older server needs its matching backup. Use trusted HTTPS and synchronized
   clocks. Enable both `TAKO_CODEAW_READ_ONLY=true` (base pairing) and
   `TAKO_CODEAW_DELEGATION=true` (YAML `codeaw_delegation: true`).
   The advertised feature is `codeaw-delegation-v1`. No command, projection,
   memory, mobile, gateway, artifact or connector grant is needed.
2. Pair with **Codeaw computers** in Tako. Choose the intended computer →
   **助理雙向委派** → authorize. On that computer run
   `codeaw-bridge den authorize agents:delegate` and enter the one-use code.
   Transfer **only the new private delegation key** directly to that phone
   outside Den. Do not paste credentials into a chat. This grant lasts at
   most 24 hours and never outlives the pairing.
3. Enable only the intended directions on Codeaw. In Tako open
   **助理互派與回覆** and enter the new key. Verify it carefully: on a completely
   empty grant there is not yet a peer ciphertext to test the key against.
   The phone does not persist this key. Hiding the screen locks it. If items
   cannot be authenticated, check the original key; revoke and enroll the
   service again if necessary. Doing so removes the old live receipts.
4. **Tako → Codeaw:** choose a text model with tools enabled. Enter a
   standalone question and authorize this turn. The selected Tako provider
   sees that question. Its isolated registry can answer locally, report the
   selected device capability, or send the exact text to the selected PC.
   The PC must explicitly accept each request before its own model runs.
   For an existing outgoing card, enter a question and use its inquiry action
   to check status, retrieve the verified answer for display, or request
   cancellation with separate confirmation. The answer is not automatically
   forwarded to the phone model. The direct cancellation button needs no
   model. Discovery indicates protocol support, not live executor availability.
5. **Codeaw → Tako:** leave the review page unlocked in the foreground. Inspect
   the decrypted request and reject it, reply to a question yourself, or
   approve one call to the displayed text provider. Its answer goes back to
   the computer. Do not supply secrets. Neither ordinary chat nor a previous
   permission decision can answer this request. The page refreshes every
   four seconds while idle, shows status changes, and exposes Run aliases,
   grant, deadline and ownership under **委派詳情**.
6. To stop accepting work, lock the page and disable the corresponding PC
   direction. To remove both directions revoke **助理雙向委派** on the device
   panel. Revocation blocks further relay access, not requests already sent
   to a provider. A model call may still complete and incur charges.

## Limits, authorization and privacy

- The one-turn phone parent has one local model invocation, one optional
  high-level tool and at most one reserved remote call. Its runtime generates
  all IDs and limits the child to the earlier of the parent deadline (115 s
  from start on Tako) and grant expiration. Prompt text is limited to 1,000
  UTF-16 units. Tools have empty schemas with no additional properties.
  A local denial overrides the one-turn consent. The normal tool executor,
  permission gate and an audit entry containing opaque aliases, not the
  question, key or result, enforce that boundary.
- One active task and eight receipts total per grant, both directions combined.
  Each receiver is a leaf: one text model call (or one human answer), no
  tools, chat history, private memory, follow-on delegation or automatic
  retries. Models are asked for at most 512 output tokens. Provider-side
  compute, retention, billing and cancellation cannot be guaranteed. Output
  is limited to 4,096 UTF-16 units and a 16,384-character encoded envelope.
- Only the two holders of this service's independent key can read the payloads,
  assuming trusted clients, secure out-of-band key transfer and uncompromised
  cryptography. Den sees pairing, grant, direction, aliases, ciphertext lengths,
  deadlines, budget, status and revisions. It is trusted for sequencing, live
  revocation, endpoint authentication, quotas and claim exclusivity; a shared
  symmetric key is **not** device non-repudiation or runtime attestation.
  A configured model provider (including Den used separately as a gateway)
  sees its own model inputs and outputs.
- Server receipts reference the short-lived service grant. Revocation or
  removal cascades to them; expired grants fail authentication immediately
  and are pruned on service cleanup. This is not erasure of backups. Tako
  keeps a separate sealed, login-scoped write-ahead marker for unconfirmed
  outgoing submissions. It contains aliases, grant, device and deadline,
  never text, ciphertext, bearer or relay key. Without native receipt storage
  starting new dispatches is disabled.
- The agent surface does **not** expose arbitrary saved sessions, coding/ACP
  workers, a shell, mobile actions, external links, connector calls or file
  reads. Use existing separately authorized manual commands and artifact
  screens for those supported operations. Neither linked auto-continuation
  nor model-facing artifact retrieval is enabled: they need distinct,
  revision-bound child grants; an old command or artifact permission is not
  enough. Den cloud execution and unattended mobile workers are not involved:
  current cloud runs cannot inherit this exact foreground approval, sealed
  payload and no-tools one-call boundary.

## Wire and recovery

Both routes use the v1 service framework. The viewer authenticates at
`/v1/codeaw/devices/:deviceId/delegations`; only the independent PC bearer
is accepted at `/v1/codeaw/self/delegations`. The server revalidates after
reading each body and again inside the synchronous SQLite write transaction.
All POSTs carry `{v:1,grantId,...}`; replies are `{v:1,grantId,item}`.
GET returns `{v:1,grantId,items}`. Existing Connected notices are wake hints,
not execution receipts.

- POST the base with `key,parent,root,child,direction,depth,expiresAt,budget,box`.
  The sender supplies three distinct opaque UUIDv4 aliases; root equals parent.
  The viewer can submit only `toCodeaw` and the PC only `toTako`. Depth and
  budget must both equal 1. Deadline is UTC epoch milliseconds, at most 120 s
  and not beyond grant expiry. An exact retry returns the prior row; changed
  content, alias reuse, including use of any retained child as a parent, or
  parallel submission fails. Each item adds `state,revision,result` to those
  fields (not to the outer protocol header).
- Receiver POST `/:key/claim` with `revision:1`: pending → running (2).
  Only the first successful response is a lease. Do not claim an observed
  running item or infer permission from a transport error.
- Sender POST `/:key/cancel` with current revision: pending → cancelled (2)
  or running → cancelling (3). A request to cancel is not confirmation.
- Receiver POST `/:key/finish` with `revision,state,result`: pending → declined
  (2), running → completed/unknown (3), cancelling → cancelled/unknown (4).
  Exact duplicate finishes return the existing receipt. Timeout advances
  pending to expired, running/cancelling to unknown. Unknown outcomes do
  not grant an additional lease.
- AES-256-GCM, standard canonical base64 of nonce (12 bytes), ciphertext
  and tag (16 bytes). AAD is UTF-8 compact JSON array
  `["connected:v1",deviceId,grantId,"delegate",key,parent,root,child,direction,1,expiresAt,1]`.
  Request plaintext: `{kind:"text"|"question",text}`; only a phone can
  receive a human question. For a result replace `delegate` by
  `delegate-result`, append the terminal state and seal `{text}`.
  Only completed results have nonempty text. Relay-only expiration, unknown
  timeout or pre-claim cancellation has null result.
- On timeout, restart or lost acknowledgement, unlock the same grant, let
  GET reconcile the exact aliases, and inspect the receipt. Do not recreate
  the task. A missing row is not evidence of failure. Only after the original
  deadline can an explicit acknowledgement clear an unresolved local marker;
  that operation neither resends nor establishes whether execution occurred.

## Reproduce verification

From Tako run `flutter test test/den/codeaw_delegations_test.dart`; from
`den/` run `dart test test/codeaw_delegations_test.dart`. The first uses
mock HTTP and provider events with real cryptography, audit/runtime and a
foreground widget. The second exercises real Den handlers and SQLite with
isolated principals and synthetic opaque envelopes. For both applications,
build Codeaw Bridge, resolve Dart dependencies in Tako and Den, then run
`node --import tsx scripts/den-delegations-smoke.ts /path/to/tako/den`
from the Bridge directory. Its loopback Den, Bridge and Dart transport are
real; the provider, local user decisions and phone replies are fixtures.
It does not verify physical device behavior or provider billing.
