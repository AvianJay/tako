# Connected 3E-A: on-demand Run artifacts

This slice builds on the shared service grants (Tako `560b599`, Codeaw `e51f637`).
Enable both `TAKO_CODEAW_READ_ONLY=true` and `TAKO_CODEAW_ARTIFACTS=true`
on a trusted Den. Both default off. Feature: `codeaw-artifacts-v1`.
It neither enables remote execution nor changes account sync, gateway or cloud runs.

## User flow

Pair from Tako's Codeaw screen with selected Run publishing enabled. Issue a
separate **指定檔案分享** authorization and enter the code on the paired computer
with `codeaw-bridge den authorize artifacts:share`. Check the recipient grant
ID on both devices. In Codeaw, explicitly project one completed Run with
`codeaw-bridge den share <local-run-uuid>`, then confirm a single output version
in Run details. On the originating Tako device, open **已分享的檔案** and tap
an item to retrieve it. Text/Markdown/CSV preview is literal and limited to
8 KiB. Images preview in the app. Saving uses a system picker, never automatic
workspace, conversation or sync ingestion. Other files do not open automatically.

## Wire contract

All paths below start with `/v1/codeaw/`. Strict JSON, integer version 1,
UTC epoch milliseconds. `deviceId` is the existing paired computer; `runId`
is its already projected UUIDv4 alias, never the local Run ID. Artifact IDs
are random UUIDv4, stable for the lifetime of one immutable publication.
Every access checks the original active viewer, computer, grant scope, expiry
and current Run projection. Neither the v1 publisher nor command-service token
authorizes a file operation. Responses use no-store.

| Caller | Method & path | Body / behavior |
| --- | --- | --- |
| Bridge, scoped `codsvc_` | PUT `self/artifacts/{id}` | `{v,artifactId,runId,name,size,sha256,expiresAt}`, basename only. Identical replay is idempotent. |
| Bridge | DELETE `self/artifacts/{id}` | Tombstone, clear pending transfer and prevent late PUT. |
| Original viewer | GET `devices/{deviceId}/artifacts` | `{v,deviceId,grantId,artifacts:[…]}`. Never uploads bytes. |
| Original viewer | POST `devices/{deviceId}/artifacts/{id}/download` | `{v,grantId,runId,sha256}`. Holds one request up to 25 seconds. Returns verified octets as an attachment. |
| Bridge | GET `self/artifacts/pending` | `{v,requests:[{artifactId,requestId}]}`. The one-use transfer nonce is 18 random bytes encoded base64url. |
| Bridge | PUT `self/artifacts/{id}/content/{requestId}` | `application/octet-stream` plus exact content length. The still-waiting viewer is the sole recipient. |

The grant is valid for at most 24 hours. Codeaw proposes one hour per share,
capped by grant expiry. Den rejects deadlines more than two hours ahead and
files outside 1 B–8 MiB. Up to 16 active shares, 128 IDs including tombstones
and one waiting download per grant; 16 waiting downloads and 4 simultaneous
uploads per Den process. Transfer bodies never become database records. SQLite
stores the manifest and tombstones, cascading on grant deletion. Removing the
Run projection tombstones its shares. On restart the recipient explicitly
requests again; there is no blind upload retry. A single Den process must handle
both endpoints. A load-balanced relay would need shared demand coordination.

This is **not end-to-end encrypted**. Den administrators can inspect metadata,
request the approved content version and read relayed bytes. SHA-256 detects
corruption, not a dishonest server replacing both digest and content. Use only
trusted HTTPS Den installations (numeric HTTP loopback is for tests). Revocation
cannot erase copies already sent. Persistent Den blob caching is deliberately
disabled: the existing account-wide blob path cannot enforce recipient isolation,
expiry and grant-scoped deletion. A live Bridge is needed. Do not enable storage
until a scoped implementation exists.

## Verification

Linux, isolated data, no real provider or physical device:

```sh
cd tako/den
dart test test/codeaw_artifacts_test.dart test/codeaw_test.dart
cd ..
flutter test --no-pub test/den/codeaw_artifacts_test.dart test/den/codeaw_test.dart test/den/cloud_run_test.dart
cd ../codeaw/bridge
node --import tsx scripts/den-artifacts-smoke.ts ../../tako/den
```

Den: 20 tests passed, including wrong viewer, wrong scope, replay, limits,
in-flight grant revocation, withdrawal, expiry and corrupted bytes. The real
loopback smoke used a synthetic file card from a simulated ACP agent, restarted
Bridge and Den, downloaded the exact report with the production DenClient, then
verified revocation and no sync. The OS save picker is simulated for widgets.
Native Android/iOS save, background behavior, multi-process routing and real
provider runs have not been verified.

Flutter: four focused client/widget tests passed, including a denied stale export
and rejected corrupted payload. Nine existing Codeaw and cloud Run tests passed.
