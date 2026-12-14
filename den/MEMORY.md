# Connected 3E-B — selective shared memory and user identity

Baseline: Tako `a5605de` and Codeaw `590652c`. Shared service additions:
`b19fd80` and `1b457d6`. This is not account synchronization, a generic profile API
or an agent instruction source.

## Enabling a pair

Enable both `TAKO_CODEAW_READ_ONLY=true` and `TAKO_CODEAW_MEMORY=true` on a
trusted HTTPS Den (only numeric loopback permits HTTP for local tests). Otherwise
the routes return 404. The opt-in feature is `codeaw-memory-v1`. Pair one
Codeaw computer with one Tako viewer; Run publication is not required.
In Tako's Codeaw device panel request **選擇性記憶與偏好** and enter the
one-time code on the paired computer after running
`codeaw-bridge den authorize memory:sync`. Check authorization in Tako.
Both sides now show **共享記憶與偏好** (Codeaw: Companion → Memory).

Create a single summary, preference or personal nickname. Optionally open
the local-only picker and edit a copy of one selected item. Inspect the
destination and precise text before sharing. The recipient can review that
revision, accept it or remove it for both. Acceptance links only the current
version; a new edit resets acceptance. At most one active nickname per grant.
A mutually confirmed nickname appears in the shared page's greeting. No
assistant is renamed; portraits, pets, persona instructions, local histories
and voice are untouched. This release does not automatically inject any shared
content into agents, models or tools or mirror subsequent native edits.
Local copies are independent. A deleted shared item does not delete its source.

## Contract

Both authenticated prefixes use the following routes:

* `/v1/codeaw/self/memory` — only the scoped Bridge `codsvc_` bearer.
* `/v1/codeaw/devices/{deviceId}/memory` — only the original active Tako
  viewer token on the paired computer's `memory:sync` grant. Another client
  on the same account has no access. No agent, command, artifact or Run
  identifiers grant access; writes bind the current grant ID explicitly.

All responses use no-store. Version is integer 1; times are Unix milliseconds.
Item and operation IDs are lower-case UUIDv4. GET returns
`{v,deviceId,grantId,expiresAt,records}`. Each record is
`{id,kind,value,revision,origin,author,linked,updatedAt}`; origin/author are
server-assigned `codeaw` or `tako`. Null value is a permanent tombstone within
this grant. GET `/{id}/history` returns `{v,grantId,id,history}` with reverse
ordered `{revision,author,action,updatedAt}`. No previous plaintext is retained
in the version table.

POST to the base route uses **exactly** `{v,grantId,id,action,expected}` plus:

| action | extra fields | condition |
| --- | --- | --- |
| put | operation, kind, value | expected = 0 and fresh ID for creation, otherwise exact current revision and unchanged kind. A peer must first accept before editing. |
| accept | none | Current, non-deleted revision, only the party opposite the latest author. |
| delete | operation | Current, non-deleted revision. Removes the shared value and increments revision. |

Success: `{v,grantId,id,revision}`. An exact retry of the latest operation
is an idempotent receipt. Mismatched revisions/operations or attempts to
re-use a tombstone produce 409. A lost write response is reconciled with GET,
never by guessing success or silently submitting a second write. SQLite
serializes compare-and-write with BEGIN IMMEDIATE and revalidates authority
after awaiting the request body and encryption; reads also recheck the
principal and snapshot after decryption. The UI discards late/stale snapshots,
refreshes while open (20 seconds), and clears content on hide, expiry or
loss of access. The shared SSE event is only an invalidation hint.

## Privacy, retention and limits

Values use Den's existing AES-256-GCM secret store, bound to the grant, item,
kind, author and revision. **Not end-to-end encrypted:** an administrator
with the key can read and manipulate shared data. IDs, kinds and approval
metadata are visible in storage. Do not use for secrets or sensitive data.
The permission screen and individual editor disclose Den visibility.
A grant lasts at most a day and cannot outlive its pairing. Revoke from
Tako or via `codeaw-bridge den deauthorize memory:sync`. Grant deletion
cascades to records and provenance. Expiry blocks access synchronously;
expired rows are collected opportunistically. Neither operation erases
existing backups, recipient copies or local originals.

Each grant supports 64 total IDs including tombstones, up to 32 versions
per item plus a final deletion. One line of plain text, at most 480 UTF-16
units for `memory` and `preference`, or 40 for `identity`. 4 KiB request
limit and 192 KiB client response limit. No paths, sources, session IDs,
raw memory files or conversation fields on the wire. Local profile/persona
data are not automatically selected. Tako's existing unrelated account sync
keeps its prior behavior.

## Isolated verification

```sh
cd tako/den
dart test test/codeaw_memory_test.dart test/codeaw_test.dart test/codeaw_artifacts_test.dart
cd ..
flutter test --no-pub --concurrency=1 test/den/shared_memory_test.dart test/den/codeaw_test.dart test/den/codeaw_artifacts_test.dart
cd ../codeaw/bridge
node --import tsx scripts/den-memory-smoke.ts ../../tako/den
```

Linux: 28 targeted Den tests passed, including eight new tests for unavailable
scopes, cross-device rejection, encrypted storage, races, replay, stale
acceptance, deletion, revocation during upload, expiry and grants replaced.
The production DenClient loopback test in `tool/codeaw_memory_smoke.dart`
uses a disposable account and the actual Codeaw Bridge after both restart.
It checks peer acknowledgment, edits, stale revisions, linked nickname,
provenance, tombstone delivery, service revocation and isolation from ordinary
sync. Bridge smoke also checks synthetic native private and session memories
and their revision histories. The Flutter fixtures simulate transport.
No personal records, physical devices, live deployment or real provider used.

Serial Flutter verification: 15 Tako tests (three shared memory, eight prior Codeaw and four artifact tests) and five Codeaw app tests passed. Static analysis of the touched Dart surfaces passed.
