# Connected 3E-B — selective shared memory and user identity

Review baseline: Tako `424cf4f` and Codeaw `32ecd5d`. Upgrade Den first;
back up the SQLite database and its matching secret key before migration. This is not account synchronization, a generic profile API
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
version; a new edit resets acceptance. At most one active nickname per collection.
A mutually confirmed nickname appears in the shared page's greeting. No
assistant is renamed; portraits, pets, persona instructions, local histories
and voice are untouched. This release does not automatically inject any shared
content into agents, models or tools or mirror subsequent native edits.
Local copies are independent. A deleted shared item does not delete its source.

## Retention and access

Schema v8 moves legacy encrypted records, tombstones and provenance **before
any grant expiry sweep**, even if the feature is disabled. The previous grant
ID becomes a stable encryption domain only. Previously deleted records cannot
be reconstructed. New collections get an independent random-suffixed ID.
The original signed-in Tako viewer owns the collection; the short-lived
`memory:sync` credential grants access to the attached pairing only. Removal,
expiration or replacement of credentials does not erase data. Grant renewal on
the same pair retains the approved versions. Removing or expiring the computer
pair detaches the collection; a replacement pair never auto-inherits it.

On the original Tako viewer, authorize memory for an active pair, then open
**共享記憶與偏好 → 管理長期共享集合**. Explicitly detach (**解除連結**)
before permanent erase (**永久刪除**); individual item deletion instead creates a
tombstone. To transfer an entire detached collection to a trusted, empty pair,
check the source and destination IDs and choose **重新連結**. Both link changes
invalidate that pair's current grant and require fresh bilateral authorization.
On transfer all item acceptances reset. No other viewer of the same account
has this authority. Manage before signing out or replacing your phone.

## Optional one-turn context

In either shared page, select **用這版問助理** on a mutually confirmed preference
or memory (not a nickname). Inspect the exact item, selected model and provider,
enter a question, then confirm **僅這一次送出**. This is a single isolated text
request using Tako's selected provider adapter or Codeaw's Companion client.
The preview itself sends nothing to the model. Dispatch and return revalidate
the live grant, item, revision, value and consent. No persistent preference,
history, automatic tools, saved model context, persona or local memory is used.
The chosen provider may charge for and retain the supplied question and item;
revocation cannot recall already transmitted data. Network providers require
HTTPS or numeric loopback. Shared text is untrusted JSON data, not policy.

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
this collection. GET `/{id}/history` returns `{v,grantId,id,history}` with reverse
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

The original viewer alone may use `/memory/collections` under the device
prefix above. GET returns only metadata for this pairing and detached
collections: `{v,deviceId,grantId,collections:[{collectionId,attached,lastDeviceId,generation,count,updatedAt}]}`.
POST requires exactly `{v:1,grantId,collectionId,expected,action}`, where
`expected` is the displayed collection generation and `action` is `unlink`,
`link` or `erase`. Non-matching generations fail closed (409), as do attempts
to overwrite an attached collection or erase a live one. A successful reply
includes `v,deviceId,grantId,collectionId,action`. A lost receipt requires a
fresh services/collections lookup, not a replay. These controls expose no
read or recovery authority to sibling phones.

## Original phone permanently lost

Revoke/remove the lost Tako account device first. **No self-service recovery**
is provided on a replacement phone; encrypted copies remain on Den. An
authorized Den operator can purge a confirmed orphan **offline** without
decrypting it or reassigning it. After validating account ownership, stop Den,
open its `tako-den.db` with foreign keys enabled and identify the exact
owner/viewer/collection/generation from `codeaw_memory_collections` (metadata
only). Use bound parameters in the transaction below. Do not guess identifiers,
reassign a viewer or delete the account as a substitute. Commit only on one
matching row and an empty foreign-key check; otherwise roll back. Separate
backup retention rules still apply.

```sql
PRAGMA foreign_keys = ON;
BEGIN IMMEDIATE;
DELETE FROM codeaw_memory_collections
WHERE owner_id = :owner AND viewer_id = :viewer AND id = :collection
  AND generation = :generation AND device_id IS NULL
  AND NOT EXISTS (SELECT 1 FROM devices WHERE id = :viewer AND revoked = 0)
RETURNING id;
PRAGMA foreign_key_check;
-- COMMIT only after verification; otherwise ROLLBACK.
```

## Privacy, retention and limits

Values use Den's existing AES-256-GCM secret store, bound to the collection, item,
kind, author and revision. **Not end-to-end encrypted:** an administrator
with the key can read and manipulate shared data. IDs, kinds and approval
metadata are visible in storage. Do not use for secrets or sensitive data.
The permission screen and individual editor disclose Den visibility.
A grant lasts at most a day and cannot outlive its pairing. Revoke from
Tako or via `codeaw-bridge den deauthorize memory:sync`. Grant deletion
removes access, not records or provenance. Account deletion cascades to collections. Expiry blocks access synchronously;
expired rows are collected opportunistically. Neither operation erases
existing backups, recipient copies or local originals.

Each viewer supports 64 collections. Each collection supports 64 total IDs including tombstones, up to 32 versions
per item plus a final deletion. One line of plain text, at most 480 UTF-16
units for `memory` and `preference`, or 40 for `identity`. 4 KiB request
limit and 192 KiB client response limit. No paths, sources, session IDs,
raw memory files or conversation fields on the wire. Local profile/persona
data are not automatically selected. Tako's existing unrelated account sync
keeps its prior behavior.

## Isolated verification

```sh
cd tako/den
dart test -j1 test/codeaw_memory_test.dart test/codeaw_commands_test.dart test/migration_secrets_web_test.dart
cd ..
flutter test --no-pub --concurrency=1 test/den/shared_memory_test.dart test/den/shared_question_test.dart
cd ../codeaw/bridge
node --import tsx scripts/den-memory-smoke.ts ../../tako/den
```

Linux: 20 Den tests passed, including v7 migration, encrypted retention,
credential renewal, replay rejection, unlink/relink/erase, device revocation
and legacy migrations. 14 Tako and five Codeaw Flutter tests used mock
transports; the negative cases include stale, expired, deleted and revoked
versions. The actual loopback Den, SQLite, Bridge, ACP and production
DenClient smoke verified restart, rotation, linked nickname and tombstone
retention plus a synthetic provider call; no real provider, phone or production
account was used.
