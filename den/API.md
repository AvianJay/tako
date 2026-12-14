# Tako Den HTTP API, version 1

This is the contract between the Den server, its web app (`web/`) and the Tako
app. Paths are relative to the server's address.

## Conventions

- Bodies are JSON (UTF-8) unless noted. Timestamps are ISO-8601 UTC strings.
- Errors: HTTP status plus `{"error": {"code": "snake_case", "message": "Human text."}}`.
  Clients branch on `code`, never on `message`.
- Authenticated routes take `Authorization: Bearer <token>`. Tokens start with
  `tako_`. A missing, unknown or revoked token gives 401 `unauthorized`; a
  disabled account gives 403 `account_disabled` (and its tokens are revoked).
- IDs are opaque strings (base-36 time prefix plus random text, like the app).
- Secrets (provider API keys, OAuth client secrets) are write-only: responses
  carry `hasApiKey` / `hasClientSecret` instead. In a PATCH, an omitted secret
  keeps the old one and `""` clears it.
- Secrets of connectors (tokens, header values, OAuth tokens) are write-only
  too: responses carry `hasToken`, `headerNames` and `oauth.connected`.
- Limits: 64 KB bodies for unauthenticated routes, 16 MB for sync, 32 MB for
  chat, 64 MB per blob.

### Shared shapes

**Session** — returned by every sign-in route:

```json
{"token": "tako_…", "device": {"id": "…", "name": "Pixel 9"}, "user": User}
```

**User** (as seen by that user):

```json
{
  "id": "…", "username": "ana", "displayName": "Ana",
  "role": "admin" | "user",
  "hasPassword": true,
  "permissions": Permissions,          // effective values
  "createdAt": "…"
}
```

**Permissions**:

```json
{
  "useSharedProviders": true,   // may use the administrator's providers
  "ownProviders": true,         // may add their own providers
  "ownConnectors": true,        // may add their own connectors (MCP servers)
  "cloudRuns": true,            // may have the server answer chats (cloud runs)
  "dailyTokenLimit": null       // shared-provider input+output tokens per UTC day; null = unlimited
}
```

Administrators always have every permission and no limit. Other users get the
server defaults (`/v1/admin/settings`) overridden field by field by their own
`permissions` (a `null` field inherits). In overrides only, `dailyTokenLimit: -1`
means no limit for that user even when the default has one; effective
permissions show it as `null`.

**Provider** — an OpenAI-compatible model service:

```json
{
  "id": "…",
  "name": "openai",                 // ^[a-z0-9][a-z0-9_-]{0,31}$, not "me"; unique per scope
  "displayName": "OpenAI",
  "baseUrl": "https://api.openai.com/v1",
  "hasApiKey": true,
  "models": ["gpt-5.5"],            // allowlist; empty = whatever the upstream lists
  "enabled": true,
  "source": "admin" | "config" | "user",
  "access": {"allUsers": true, "userIds": []},   // shared providers only
  "createdAt": "…", "updatedAt": "…"
}
```

`config` providers come from `tako-den.yaml` or environment variables
(`OPENAI_API_KEY`, `OPENROUTER_API_KEY`, `OLLAMA_URL`). They are listed for
administrators but cannot be edited through the API (400 `read_only`).

Model ids seen by clients: `<name>/<model>` for shared providers and
`me/<name>/<model>` for the user's own. The first `/` after the prefix
separates provider and model; the model part may contain more slashes
(`openrouter/anthropic/claude-sonnet-5.5`).

## Server information and first start

`GET /healthz` → `ok` (text).

`GET /v1/info` (public):

```json
{
  "name": "Tako Den",               // admin setting serverName
  "version": "0.3.0",
  "setupRequired": false,           // no users exist yet
  "registration": "closed" | "invite" | "open",
  "passwordLogin": true,
  "oauth": [{"id": "google", "type": "google", "name": "Google"}],   // enabled ones only
  "features": ["sync", "gateway", "pairing", "events", "blobs", "device-login", "oauth",
               "runs", "connectors", "web_fetch", "web_search"]
}
```

`runs` is listed while the administrator allows cloud runs; `web_fetch` and
`web_search` while those built-in tools are on and (for search) configured.

**First administrator.** If `TAKO_ADMIN_PASSWORD` is set and there are no
users, the server creates the administrator at start-up (as today). Otherwise
it prints a one-time setup link to stdout:
`Open <url>/setup?token=<setupToken> to create the administrator.`
The token lives in memory (a new one per start) until an administrator exists.

`POST /v1/setup` `{setupToken, username, password, displayName?, deviceName}` →
Session. 403 `setup_done` when a user already exists; 403 `invalid_setup_token`.

## Signing in

### Password

`POST /v1/auth/login` `{username, password, deviceName}` → Session.
- 401 `invalid_login`, 429 `too_many_attempts` (per name+address and per address).
- 403 `password_login_disabled` when the admin turned password sign-in off.
  Administrators can always sign in with a password, so a broken OAuth setup
  cannot lock the server owner out.

`POST /v1/auth/register` `{username, password, displayName?, inviteCode?, deviceName}` → Session.
- 403 `registration_closed`; 400 `invalid_invite` (invite mode without a valid code);
  400 `invalid_username` / `password_too_short` (8+) / `username_taken`.

`POST /v1/auth/logout` (auth) → `{ok: true}`; revokes the calling token.

### Device sign-in (how the app signs in through a browser)

Modelled on the OAuth device authorization grant, so the app needs no deep
links: the browser does password or OAuth sign-in, the user confirms, the app
polls.

`POST /v1/auth/device` `{deviceName, platform?}` →

```json
{"deviceCode": "…", "userCode": "ABCD-EFGH",
 "verificationUrl": "https://den.example/link?code=ABCD-EFGH",
 "expiresIn": 600, "interval": 3}
```

`POST /v1/auth/device/poll` `{deviceCode}` →
- 200 Session once approved (works once; later polls give 410),
- 202 `{"status": "pending"}`,
- 403 `access_denied`, 410 `expired` (also for unknown codes).

The confirmation page (web, signed in) uses:
- `GET /v1/auth/device/<userCode>` (auth) → `{userCode, deviceName, platform, createdAt, expiresAt}`; 404 `not_found`.
- `POST /v1/auth/device/<userCode>/approve` (auth) → `{ok: true}`: the new token belongs to the approving user.
- `POST /v1/auth/device/<userCode>/deny` (auth) → `{ok: true}`.

User codes are case-insensitive and ignore `-` and spaces.

### Pairing code (QR shown on the web, claimed by another device)

- `POST /v1/pair/codes` (auth) → `{code, expiresAt, server, uri: "tako://den/pair?server=…&code=…", qrSvg}`.
- `POST /v1/pair/claim` `{code, deviceName}` → Session. 400 `invalid_code`.

### OAuth

Provider types: `google`, `discord`, `github` and `oidc` (any OpenID Connect
issuer: Authentik, Keycloak, Authelia, Zitadel…). Every flow uses `state`;
`google`, `discord` and `oidc` also use PKCE (S256) and `oidc`/`google` a nonce.
Redirect URI: `<publicUrl>/v1/auth/oauth/<id>/callback`. OAuth needs a public URL
(admin setting or `TAKO_PUBLIC_URL`); without one, start gives 400 `public_url_required`.

`GET /v1/auth/oauth/<id>/start?return=<path>&device=<userCode>&invite=<code>` —
a browser navigation, answered with a 302 to the provider. `return` must be a
local path (starts with a single `/`), default `/`. `device` continues to the
device confirmation page after sign-in. `invite` lets a new account register in
invite mode.

`GET /v1/auth/oauth/<id>/callback?code=…&state=…` (from the provider):
1. Validates the state (single use, 10 minutes), exchanges the code, reads the
   identity (stable subject id, email, name, username hint).
2. Linking flow (state created by `/v1/me/identities/<id>/link`): attaches the
   identity to that user, then redirects to `/settings?linked=<id>`. If the
   identity belongs to another user: `/settings?error=identity_in_use`.
3. Sign-in: a known identity signs its user in. An unknown one creates a user
   only if registration is `open`, or `invite` with a valid invite; the
   username comes from the provider's username, else the email's local part,
   sanitized and made unique. Accounts are **never** merged by email.
   Disabled users and closed registration redirect to `/login?error=<code>`.
4. On success: redirects to `/oauth?ticket=<ticket>&return=<return>`, or
   `/link?code=<userCode>&ticket=<ticket>` when `device` was given. Tickets are
   single use and live 2 minutes.

`POST /v1/auth/ticket` `{ticket, deviceName}` → Session (the browser's own token).
400 `invalid_ticket`.

## The signed-in user

- `GET /v1/me` → `{user: User, device: {id, name}, seq}` (`seq`: latest sync sequence).
- `PATCH /v1/me` `{displayName}` → User.
- `POST /v1/me/password` `{currentPassword?, newPassword}` → `{ok: true}`.
  `currentPassword` is required when the user has one (403 `invalid_login`).
- `GET /v1/me/identities` → `{identities: [{id, providerId, providerName, email, name, createdAt}]}`.
- `POST /v1/me/identities/<providerId>/link` → `{url}`; the browser navigates there.
- `DELETE /v1/me/identities/<id>` → `{ok: true}`; 400 `last_sign_in_method` when
  the user would have neither a password nor an identity left.
- `GET /v1/devices` → `{devices: [{id, name, createdAt, lastSeenAt}], current}`.
- `POST /v1/devices` `{name}` → Session: an API key for another app, shown once.
- `DELETE /v1/devices/<id>` → `{ok: true}`.
- `GET /v1/usage` → `{usage: [{model, day, requests, inputTokens, outputTokens}], today: {sharedTokens, limit}}`.

### The user's own providers

Need permission `ownProviders` (else 403 `forbidden`).

- `GET /v1/me/providers` → `{providers: [Provider]}` (`source: "user"`).
- `POST /v1/me/providers` `{name, displayName?, baseUrl, apiKey?, models?, enabled?}` → Provider.
  409 `name_taken`.
- `PATCH /v1/me/providers/<id>` (partial) → Provider. `DELETE /v1/me/providers/<id>`.
- `POST /v1/me/providers/<id>/test` → `{ok: true, models: ["…"]}` or `{ok: false, error: "…"}`.

Unless the admin allows it (`userProvidersAllowPrivateNetworks`), a user's
provider may not reach loopback, private, link-local or unique-local addresses:
the host is resolved at request time and such requests fail with 400
`private_address` (create/patch reject literal private hosts up front).

## Model gateway (OpenAI-compatible)

- `GET /v1/models` (auth) → `{object: "list", data: [{id, object: "model", owned_by}]}`:
  enabled shared providers the user may use (permission `useSharedProviders`
  and provider `access`), then the user's own enabled providers. Unreachable
  upstreams are skipped; upstream lists are cached for 5 minutes.
- `POST /v1/chat/completions` (auth): forwards to the provider in the model id
  with the model part only, the provider's key, never the caller's token.
  Streams pass through unchanged. 404 `model_not_found` for unknown models and
  for models the user may not use (same answer, so it reveals nothing). With an
  allowlist, only its models are forwarded; without one, any model is forwarded
  and the upstream decides (no extra `/models` request first).
  429 `quota_exceeded` when a shared-provider request starts after today's
  shared tokens reached `dailyTokenLimit`. Usage is recorded per user, model
  and UTC day, marked shared or own.
  Upstream failures (bodies are never relayed whole; error messages are cut to
  500 characters with the provider's key masked):
  - 400, 404, 413, 422 → 400 `upstream_rejected`, message from the upstream's
    `error.message` (for example a context-length error).
  - 401, 403 → 502 `upstream_auth` (the provider refused the server's key).
  - 429 → 429 `upstream_rate_limited`, passing `Retry-After` through.
  - other statuses → 502 `upstream_error` naming the upstream status;
    connection failures → 502 `upstream_unreachable`.

## Cloud runs

A run is the server answering a message of a synced conversation: it calls
the model through the gateway, runs tools (built-in web tools and the user's
connectors), and writes each finished message back as sync records. It keeps
going when the client disconnects, so a task started on a phone finishes with
the phone locked, and several conversations can run at the same time. Needs
permission `cloudRuns` and the admin setting `runs.enabled` (else 403
`forbidden` / `runs_disabled`).

**Run**:

```json
{
  "id": "…",
  "conversationId": "…",
  "parentId": "…",                 // the message being answered
  "model": "openai/gpt-5.5",       // a gateway model id
  "status": "queued" | "running" | "done" | "error" | "stopped",
  "error": {"code": "…", "message": "…"} | null,
  "title": "…",                    // the conversation's title when it started
  "tools": ["web_fetch", "github__search_issues"],   // offered to the model
  "connectors": ["…"],             // connector ids whose tools were offered
  "messageIds": ["…"],             // messages written so far, oldest first
  "leafId": "…" | null,            // the last of them
  "steps": 2,                      // model rounds so far
  "toolCalls": 3,
  "usage": {"inputTokens": 1200, "outputTokens": 340},
  "activity": "thinking" | "writing" | "tool" | null,   // while running
  "activeTool": "web_fetch" | null,
  "createdAt": "…", "startedAt": "…" | null, "finishedAt": "…" | null, "updatedAt": "…"
}
```

Error codes in `error.code`: `interrupted` (the server restarted), the
gateway's codes (`model_not_found`, `quota_exceeded`, `upstream_rejected`,
`upstream_auth`, `upstream_rate_limited`, `upstream_error`,
`upstream_unreachable`), `conversation_deleted`, `empty_response`,
`internal_error`.

- `POST /v1/runs` `{conversationId, parentId?, model?, tools?, connectors?, generateTitle?}` → 202 Run.
  - The conversation and `parentId` (default: the conversation's
    `activeLeafId`) must already be on the server: push them through sync
    first. 404 `not_found` otherwise.
  - `model` defaults to the conversation's `model`; 404 `model_not_found`
    when it is not a model the user may use.
  - `tools: false` offers no tools. `connectors`: ids of connectors to offer
    (default: every enabled connector the user may use and has connected);
    `[]` offers only the built-in tools.
  - `generateTitle: true` asks the model for a short title after the first
    answer and writes it to the conversation.
  - 409 `run_active` while that conversation already has a queued or running
    run. Runs over `runs.maxPerUser` / `runs.maxTotal` wait as `queued` and
    start in order.
- `GET /v1/runs?active=1&conversationId=…&limit=50` → `{runs: [Run]}`, newest
  first (`active=1`: only queued and running ones). Finished runs are kept for
  30 days.
- `GET /v1/runs/<id>` → Run.
- `POST /v1/runs/<id>/stop` → Run. A running run stops after writing what it
  has as a message with status `stopped`; a queued one ends at once.
  Idempotent.
- `GET /v1/runs/<id>/events` → server-sent events (a comment line every 25 s):
  - `snapshot` `{run, partial}` first, where `partial` is the message being
    written (`{id, role: "assistant", content: [blocks]}`) or null;
  - `delta` `{messageId, text?, reasoning?}`: text to append;
  - `tool_call` `{messageId, id, name, arguments}`: the model asked for a tool;
  - `tool_result` `{messageId, toolCallId, name, isError, preview}`: it
    finished (`preview`: its first 2000 characters);
  - `message` `{message}`: a finished message, exactly as written to sync;
  - `run` `{run}`: status, counters or activity changed;
  - `end` `{run}` when the run has finished; then the stream closes.
  A client that connects late gets the current state in `snapshot`.

Messages written by a run are the app's own JSON: `providerId: "tako-den"`,
`model` the gateway id, `status` `done`, `error` or `stopped`; assistant
messages hold `reasoning`, `text` and `toolCall` blocks, and each tool round
is a `tool` message with `toolResult` blocks whose parent is the assistant
message. After each message the run moves the conversation's
`activeLeafId` to it. Records carry `deviceId: "den"`, so every device pulls
them, including the one that started the run.

The model sees the conversation's `systemPrompt`, then a note that it runs on
the server (no phone tools), the current time in the user's time zone and
the connectors' instructions. History is the path from the parent to the
root: user text (with the app's `contextEnvelope`), file text that the app
extracted, assistant text and paired tool calls and results; images are
replaced by a placeholder. When the path is longer than about 400,000
characters, the oldest turns are left out. After `runs.maxSteps` rounds the
model answers once more without tools.

### Built-in tools

- `web_fetch` `{url, offset?}`: an http(s) page as readable text (at most
  20,000 characters from `offset`; HTML is reduced to its text, links kept as
  URLs). Private addresses are refused unless `webTools.allowPrivateNetworks`.
- `web_search` `{query}`: results from the search service the administrator
  set (`title`, `url`, `snippet`).

`GET /v1/tools` → `{tools: [{name, description, available}]}`: the built-in
tools and whether they are available on this server.

## Connectors (MCP)

A connector is a remote [Model Context Protocol](https://modelcontextprotocol.io)
server whose tools runs may use: the Streamable HTTP transport, protocol
versions `2026-07-28` (stateless) and `2025-11-25`, `2025-06-18`,
`2025-03-26` (with an `initialize` handshake and `Mcp-Session-Id`).

**Connector**:

```json
{
  "id": "…",
  "name": "github",              // ^[a-z0-9][a-z0-9_-]{0,31}$; prefixes tool names
  "displayName": "GitHub",
  "url": "https://api.githubcopilot.com/mcp/",
  "auth": "none" | "bearer" | "headers" | "oauth",
  "hasToken": false,             // bearer: a token is stored
  "headerNames": [],             // headers: the names of the stored headers
  "oauth": {                     // auth "oauth" only
    "connected": true,           // this user has a token
    "hasClientId": false,        // a client id was entered (else discovered or registered)
    "scopes": "repo read:org" | null,
    "expiresAt": "…" | null
  } | null,
  "enabled": true,
  "disabledTools": ["delete_file"],   // never offered to the model
  "source": "admin" | "user",
  "access": {"allUsers": true, "userIds": []},   // shared connectors, admins only
  "ready": true,                 // enabled, and connected if it needs OAuth
  "status": {                    // the last check (test, tool list or call)
    "ok": true, "checkedAt": "…", "error": null,
    "serverName": "github-mcp", "protocol": "2025-11-25", "toolCount": 41
  } | null,
  "createdAt": "…", "updatedAt": "…"
}
```

**ConnectorInput** (create and partial update):
`{name, displayName?, url, auth?, token?, headers?: {Name: "value"}, oauthClientId?, oauthClientSecret?, oauthScopes?, enabled?, disabledTools?}`.
`url` is http(s) without credentials or fragment. `headers` replaces the whole
set (`{}` clears it); header names are letters, digits and `-`, and may not be
`Host`, `Content-Length`, `Content-Type`, `Accept` or any `Mcp-*` header.

Model tool names are `<connector name>__<tool name>`, with characters other
than letters, digits, `_` and `-` replaced by `_` and cut to 64 characters
(with a short hash when cut or when two names collide).

- `GET /v1/connectors` → `{connectors: [Connector]}`: the shared connectors the
  user may use (their `access`), then their own (permission `ownConnectors`).
- `GET /v1/connectors/<id>/tools?refresh=1` →
  `{tools: [{name, title, description, inputSchema, readOnly, enabled, modelName}]}`
  (cached for 5 minutes; `refresh=1` asks the server again). 409
  `oauth_required` when the user must connect first; 502 `connector_failed`
  with the reason as message when the server cannot be reached.
- `POST /v1/connectors/<id>/call` `{name, arguments}` →
  `{content: [MCP content], structuredContent?, isError, text}`: calls a tool
  for a client that runs its own agent (the app); `text` is the result as the
  model sees it. 404 for disabled tools.
- `POST /v1/connectors/<id>/oauth/start` `{return?}` → `{url}` and a cookie
  binding the flow to this browser; the browser navigates to `url`. The
  server discovers the authorization server (RFC 9728 protected resource
  metadata, then RFC 8414 or OpenID Connect discovery), requires PKCE S256 and
  sends the `resource` parameter. Client identity, in order: the
  connector's `oauthClientId`; a client ID metadata document at
  `<publicUrl>/v1/connectors/oauth/client.json` when the authorization server
  supports them and the public URL is https; dynamic client registration.
  400 `oauth_unsupported` when none works or the server does not use OAuth.
- `GET /v1/connectors/oauth/callback?code=…&state=…` (from the authorization
  server) → 302 to the `return` path (default `/settings`) with
  `?connector=<id>&connected=1`, or `&connectorError=<code>`.
- `GET /v1/connectors/oauth/client.json` (public): the client ID metadata
  document.
- `DELETE /v1/connectors/<id>/oauth` → `{ok: true}`: forgets this user's
  token.

The user's own connectors (permission `ownConnectors`, else 403 `forbidden`):

- `GET /v1/me/connectors` → `{connectors: [Connector]}`.
- `POST /v1/me/connectors` ConnectorInput → Connector. 409 `name_taken`.
- `PATCH /v1/me/connectors/<id>`, `DELETE /v1/me/connectors/<id>`.
- `POST /v1/me/connectors/<id>/test` → `{ok: true, serverName, protocol, tools: n}`
  or `{ok: false, error, oauthRequired?}`.

Like their providers, users' own connectors may not reach private addresses
unless `userProvidersAllowPrivateNetworks` is on.

## Synchronisation

Records are opaque JSON objects in collections `conversations`, `messages`,
`memories`, `automations`, `settings`, `providers` and `files`; the bodies are
the app's own JSON. Every change gets the user's next sequence number.

- `POST /v1/sync/push` `{changes: [{collection, id, baseVersion, data | deleted: true}]}` (1–500) →
  `{seq, results: [{status: "ok", collection, id, version, seq} | {status: "conflict", collection, id, current: Record|null} | {status: "rejected", collection, id, reason}]}`.
  `baseVersion` is the version the client last saw (0 for new). Each record ≤ 1 MB.
- `GET /v1/sync/pull?since=<seq>&limit=<1..1000>&collections=a,b` →
  `{changes: [Record], seq, more, reset?}` oldest first; repeat while `more`.
  `reset: true`: tombstones the device never saw were pruned (after 90 days);
  pull again from 0 and drop synced records the server no longer has.
- Record: `{collection, id, version, seq, data | deleted: true, updatedAt, deviceId}`.
- `PUT /v1/blobs/<sha256>` (raw body), `GET|HEAD /v1/blobs/<sha256>`: files by
  lowercase SHA-256, idempotent.

## Live events

`GET /v1/events` (auth): server-sent events; a comment line every 25 s.
- `sync` `{seq, deviceId}`: pull.
- `models` `{}`: the model list changed for this user (providers or permissions); refetch `/v1/models`.
- `account` `{}`: the user's role, permissions or profile changed; refetch `/v1/me`.
- `run` `{run: Run}`: a run was created, started, wrote a message or ended.
  Clients keep a list of active runs from these and `GET /v1/runs?active=1`.
- `connectors` `{}`: the connectors this user may use changed; refetch `/v1/connectors`.

## Administration (role `admin`; others get 403 `forbidden`)

**Settings**

`GET /v1/admin/settings` →

```json
{
  "serverName": "Tako Den",
  "publicUrl": "https://den.example" | null,
  "publicUrlLocked": false,            // true when TAKO_PUBLIC_URL sets it
  "registration": "closed" | "invite" | "open",
  "passwordLogin": true,
  "defaultPermissions": Permissions,
  "userProvidersAllowPrivateNetworks": false,   // also users' own connectors
  "runs": {
    "enabled": true,        // cloud runs on this server
    "maxPerUser": 3,        // runs of one user at the same time (1–20); more wait in a queue
    "maxTotal": 10,         // runs of everyone at the same time (1–100)
    "maxSteps": 24          // model rounds per run (1–100)
  },
  "webTools": {
    "fetch": true,                  // the web_fetch tool
    "allowPrivateNetworks": false   // web_fetch may reach private addresses
  },
  "search": {                       // the web_search tool
    "kind": "none" | "searxng" | "tavily" | "brave" | "serper" | "ddgs",
    "baseUrl": "",                  // required for searxng and ddgs
    "resultCount": 5,               // 1–10
    "hasApiKey": false              // PATCH with "apiKey" (write-only; "" clears)
  }
}
```

`PATCH /v1/admin/settings` (partial) → the same shape. `runs`, `webTools` and
`search` merge field by field. A change that affects models or permissions
sends `models` / `account` events to the users concerned.

**Users**

- `GET /v1/admin/users` → `{users: [AdminUser]}` where AdminUser =
  User fields plus `disabled`, `permissions` (overrides, fields may be null),
  `effectivePermissions`, `identities: [{providerId, email}]`, `lastSeenAt`,
  `usageToday` (shared tokens).
- `POST /v1/admin/users` `{username, password, displayName?, role?}` → AdminUser.
- `PATCH /v1/admin/users/<id>` `{displayName?, role?, disabled?, password?, permissions?}` → AdminUser.
  Disabling revokes the user's tokens. 400 `last_admin` when no enabled
  administrator would remain.
- `DELETE /v1/admin/users/<id>` → `{ok: true}`: removes the user with their
  devices, records, blobs and providers. 400 `last_admin`.

**Shared providers**

- `GET /v1/admin/providers` → `{providers: [Provider]}` (admin and config ones).
- `POST /v1/admin/providers` `{name, displayName?, baseUrl, apiKey?, models?, enabled?, access?}` → Provider. 409 `name_taken`.
- `PATCH /v1/admin/providers/<id>`, `DELETE /v1/admin/providers/<id>`; 400 `read_only` for config providers.
- `POST /v1/admin/providers/<id>/test` → like the user version.

**Shared connectors**

- `GET /v1/admin/connectors` → `{connectors: [Connector]}` (every shared one, with `access`).
- `POST /v1/admin/connectors` (ConnectorInput plus `access`) → Connector. 409 `name_taken`.
- `PATCH /v1/admin/connectors/<id>`, `DELETE /v1/admin/connectors/<id>`.
- `POST /v1/admin/connectors/<id>/test` → like the user version.

Shared connectors may reach private addresses (the administrator chose them).
With `auth: "oauth"` every user connects their own account; with `bearer` or
`headers` everyone uses the administrator's credentials.

**OAuth providers**

OAuthProvider:

```json
{"id": "google", "type": "google", "name": "Google", "clientId": "…",
 "hasClientSecret": true, "issuer": null, "scopes": ["openid", "email", "profile"],
 "enabled": true, "source": "admin" | "config",
 "redirectUri": "https://den.example/v1/auth/oauth/google/callback" | null}
```

- `GET /v1/admin/oauth` → `{providers: [OAuthProvider]}`.
- `POST /v1/admin/oauth` `{type, id?, name?, clientId, clientSecret, issuer?, scopes?, enabled?}` → OAuthProvider.
  `id` defaults to the type, `^[a-z0-9-]{1,32}$`, unique (409 `id_taken`). `oidc` needs `issuer`.
- `PATCH /v1/admin/oauth/<id>`, `DELETE /v1/admin/oauth/<id>` (linked identities
  stay; they work again if the id is re-added).
- Environment variables `TAKO_OAUTH_<TYPE>_CLIENT_ID` / `_CLIENT_SECRET`
  (`GOOGLE`, `DISCORD`, `GITHUB`) and `TAKO_OAUTH_OIDC_ISSUER` / `_CLIENT_ID` /
  `_CLIENT_SECRET` / `_NAME` add `config` entries.

**Invites**

- `GET /v1/admin/invites` → `{invites: [{code, note, maxUses, uses, expiresAt, createdAt}]}`.
- `POST /v1/admin/invites` `{maxUses?: 1, expiresInDays?: 7, note?}` → invite.
- `DELETE /v1/admin/invites/<code>`.

**Usage**: `GET /v1/admin/usage?days=30` → `{usage: [{userId, username, model, day, requests, inputTokens, outputTokens, shared}]}`.

## Web app

The server serves the files in `web/` (embedded in the executable at build
time; `TAKO_WEB_DIR` serves a folder instead, for development). A GET for an
existing file returns it; any other GET outside `/v1/` and `/healthz` returns
`index.html`, so `/login`, `/link`, `/setup`, `/oauth`, `/settings` and
`/admin` are client-side routes. Pages are sent with:

```
Content-Security-Policy: default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; script-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'
Referrer-Policy: no-referrer
X-Content-Type-Options: nosniff
```

## Codeaw read-only v1

Optional capability `codeaw-readonly-v1` in `GET /v1/info`. With
`codeaw_read_only` off (default) all `/v1/codeaw/*` routes return 404.
This protocol is **not** a variant of `/v1/runs` or the sync engine. All
timestamps below are integer Unix **milliseconds**, not ISO strings. Bodies
are strict JSON objects. Unknown keys are rejected. Success replies carry
`"v":1`. Use HTTPS, no redirects; numeric loopback only for local testing.

### Pair and view (one signed-in Tako device)

Use that device's normal `tako_` bearer. A sibling session, even for the same
account, gets neither this device's list, detail, event nor revoke authority.

| Method and path | Contract |
|---|---|
| `POST /v1/codeaw/codes` | `{"v":1,"name":"Studio","shareRuns":false}`. Returns `code`, `scopes` and `expiresAt`. Enter the single-use code on a trusted computer within 5 minutes. Name: up to 48 characters. |
| `GET /v1/codeaw/devices` | `devices` contains at most 12 active grants with `deviceId,type:"codeaw",name,online,lastSeenAt,expiresAt,agents,scopes,runs`. The first heartbeat may not have arrived (null lastSeenAt). Last known status is not proof of execution or connectivity. |
| `GET /v1/codeaw/devices/{id}/runs/{alias}` | Returns `deviceId` and the detailed `run` below. A missing, withdrawn, expired or inaccessible resource returns 404. |
| `GET /v1/codeaw/events` | SSE, event `codeaw` with data `{"v":1}` only. Check access on each delivery and keepalive. Pull on open, wake and reconnect; no durable event replay. |
| `DELETE /v1/codeaw/devices/{id}` | Revoke and remove this grant and its projection. Returns `ok:true`. Does **not** stop an execution. |

The list contains only `id,kind,state,revision` and optional `attention`
per run. An in-app `tako://codeaw/{id}/runs/{alias}` reference is resolved
against the viewer’s existing server, never used as a credential or followed
as a URL. No session IDs, prompts, transcripts, raw notifications or files.

### Publish (one Codeaw Bridge)

1. `POST /v1/codeaw/claim`, no bearer: `{"v":1,"code":"XXXX-XXXX-XXXX"}`.
   A one-time exchange returns `deviceId,token,expiresAt,scopes`. Claim and
   code creation are rate-limited and accept at most 512 bytes.
2. Use **only** that `codeaw_` token on the three `self` endpoints below.
   It expires after 30 days, has no account authority, has a separate hashed
   credential store and cannot read even its own projection. Scopes:
   `presence:publish` and optionally `runs:publish`. No implicit renewal.
3. `PUT /v1/codeaw/self` replaces the entire metadata snapshot and refreshes
   presence. Max 16 KiB, 32 runs, 3 unique agent categories
   (`personal`, `claude`, `codex`). Send `runs:[]` with presence only.
   Example with a per-share v4 UUID alias, **not** an internal Run ID:

```json
{
  "v": 1, "selection": 1, "agents": ["personal", "codex"],
  "runs": [{
    "id": "2f317335-be90-4169-9dfb-e0f7cb7c4c26",
    "kind": "interactive", "state": "waiting", "attention": "approval",
    "revision": 3, "attempt": 1, "createdAt": 1000, "updatedAt": 2000
  }]
}
```

   Kinds: `interactive,scheduled,background,delegated,observed`. States:
   `queued,running,waiting,paused,cancelling,completed,failed,cancelled,interrupted`.
   Optional attention: `approval` or `input` while waiting, `quota` while paused.
   Revision ≥ 1. Duplicates are safe; a conflicting revision or a transition
   out of a terminal state is rejected. Heartbeat every 30 seconds. After 90
   seconds without one, show offline and preserve the last known execution.
4. `POST /v1/codeaw/self/withdraw` with `{"v":1,"selection":2,"keep":[]}`
   retains only specified aliases. Increment `selection` on every edit. Older
   generations are rejected (409), including delayed in-flight heartbeats.
   Re-sharing uses a new alias. Only use with `runs:publish`.
5. `DELETE /v1/codeaw/self` revokes this pairing. These three calls acknowledge
   with `{"v":1,"ok":true}`. Invalid or revoked publication credentials give
   401. Revoking or deleting the originating Tako device also removes the
   pairings. Events are hints only. An expired grant is inaccessible immediately;
   physical expiry cleanup is opportunistic on Codeaw requests.

No remote execution, approval, artifact, memory, gateway or connector access
is granted by read-only pairing. A separate scope is required for each service.

## Connected service grants and commands

Optional, separate from read-only projections. All timestamps are Unix
milliseconds; envelopes use integer `v:1`. Den schema v5 grants, v6 commands, v7 reviewed requests.
The current viewer must be the exact active session which paired the PC.
The PC uses an opaque `deviceId`. Grant and device IDs are 21 lowercase
alphanumerics; command keys and Run aliases are distinct UUIDv4 identifiers.
Never pass tokens in query strings. A Den admin can inspect metadata (IDs,
actions, destination aliases, states, revisions, timestamps, byte lengths)
and ciphertext, delay or drop delivery and misreport transport status. Do
not send message contents, tool arguments, local paths, key material or
provider diagnostics as metadata.

### Independent service grant

Require read-only integration plus the service's own switch. With
`TAKO_CODEAW_COMMANDS=true` the server advertises `codeaw-commands-v1`.
Under `/v1/codeaw`:

- Viewer: `GET devices/{deviceId}/services` → `available` scope names and
  `services` entries `{grantId,scope,expiresAt}`. `POST` there with `{v,scope}`
  returns a single-use `code`, valid up to 5 minutes. Use `commands:execute`
  for bounded text tasks; `artifacts:share` is a separate scope for selected
  files, only with Run sharing. Revoke with `DELETE devices/{deviceId}/services/{grantId}`.
- PC: `POST self/services/claim` with the paired PC credential and
  `{v,scope,code}` returns `{v,scope,grantId,deviceId,expiresAt,token}`. The
  new `codsvc_` credential cannot publish v1 projections or use general
  Den account routes. `DELETE self/services/{grantId}` uses this token.
  A grant lasts up to 24 hours, bounded by pairing expiry. Revoking the
  parent or viewer cascades; old backups are not erased. No silent upgrade.

### Gateway, connectors and mobile

Independent default-off flags (also available as lower-case configuration
names without `TAKO_`) and corresponding `/v1/info` features:

| Flag | Scope | Feature |
| --- | --- | --- |
| `TAKO_CODEAW_GATEWAY` | `gateway:models` | `codeaw-gateway-v1` |
| `TAKO_CODEAW_CONNECTORS` | `connectors:invoke` | `codeaw-connectors-v1` |
| `TAKO_CODEAW_MOBILE` | `mobile:request` | `codeaw-mobile-v1` |

A grant never implies another. Pair revocation, viewer revocation, disabled
accounts, scope mismatches or grant expiry invalidate requests. The service
tokens are not provider credentials, session tokens, or valid as ordinary
Den account keys. Do not send a command service or read-only credential on
a gateway or connector request.

**Gateway.** Only `GET /v1/models` and `POST /v1/chat/completions` without a
query accept a `gateway:models` bearer. Reuse existing model visibility,
provider routing, shared-user limits and usage accounting; recheck the grant
before upstream dispatch and when forwarding content. Den and the provider
can see model inputs. In-flight work and billing cannot be recalled.
Legacy `tako_` credentials remain account-scoped and are not interchangeable
with this grant.

**Connector and phone protocol.** `S=/v1/codeaw/self/{service}` for the
PC with its separate bearer; `V=/v1/codeaw/devices/{deviceId}/{service}` for
the exact viewer with its original logged-in device token. `service` is
`connectors` or `mobile`. All payload envelopes have `v:1` and `grantId`.
Deadlines are absolute Unix milliseconds; reject extra fields or queries.
No local Run or chat identifiers are needed. The PC binds its receipt to
the initiating session and grant locally.

- Connector `GET S` returns up to 32 enabled visible `{id,name,origin}`
  entries in `connectors`. `GET S/catalog/{connectorId}` returns connector
  name, ID, origin and up to 24 `tools:[{tool,signature,schema}]`. Only
  small named tools marked read-only and not marked destructive qualify.
  Hints and schemas are untrusted; metadata discovery may contact MCP.
- Mobile `PUT V` advertises `{box,expiresAt}` (≤60 s; Tako uses ≤45 s).
  `GET S` contains that pair only while fresh; no box means unavailable.
  Cleartext menu `{actions,shortcuts}` is sealed. This is not a lease.
- `POST S` adds `{key,expiresAt,payload}`, with a fresh UUIDv4 key, ≤120 s,
  ≤32 requests per grant. Repeat only an identical envelope for the same
  key; changes conflict. Connector payload: `{connectorId,tool,signature,
  arguments}`, arguments object ≤4096 UTF-8 bytes. Den adds trusted name and
  origin to the pending review. Mobile payload: `{box}`, requires fresh
  presence; sealed request `{kind,text}`. No raw paths, tool proxy or
  executable input. Same-key insertion and decision transitions use SQLite
  uniqueness and state/revision compare-and-swap.
- `GET V` lists up to eight pending `requests` with `payload` and status
  fields `{key,revision,state,expiresAt,digest}`. Confirm origin, destination
  and arguments, or review the locally decrypted request. `POST V/{key}/decide`
  adds `{allow,revision:1,digest,expiresAt}` for exactly one pending item.
  Decline is terminal. A mobile approval returns `dispatching` exactly once.
  Connector approval refreshes the tool signature, rechecks the grant and
  endpoint, leases one dispatch and uses the existing MCP client with
  protocol retries disabled. Tool errors can still be returned results.
- Mobile only: `POST V/{key}/complete` adds `{revision:2,digest,expiresAt,box}`
  after successful lease and execution. A declined or expired lease cannot
  complete. `GET S/{key}` returns status and, when available, `result`:
  `{text,isError,truncated}` (≤4000 text units) or mobile `{box}`. States:
  `pending`, `declined`, `dispatching`, `returned`, `expired`, `unknown`.
  Expired pending requests become expired and interrupted dispatches become
  unknown when next reconciled. Never replay an uncertain external operation.

Mobile uses a fresh independent 32-byte secret per grant, transferred
directly by the user, never through Den. AES-256-GCM boxes are canonical
base64 of 12 random nonce bytes + ciphertext + 16-byte tag. UTF-8 compact
JSON AAD is `["connected:mobile:v1",deviceId,grantId,purpose,key,expiresAt]`;
purpose `presence` uses the empty key, `request` and `result` the request UUID.
The phone advertises only actions available in its foreground UI and requires
fresh local consent even under full permissions. Supported forms:

- `notify`: OS submission, not delivery assurance (possible lock-screen text).
- `question`: one user response `{answer}`, up to 1024 characters.
- `attachment`: one manually selected and previewed UTF-8 .txt/.md ≤4 KiB;
  only `{text}` returned. No local paths or arbitrary files.
- `shortcut`: exact locally allowed name, no inputs or forwarded outputs.
  Existing audit and OS permission controls apply. Arbitrary or unattended
  automation is not enabled.

Den sees identities, routing metadata, sizes, decision state and deadlines
for both services. Den also sees connector arguments and results in clear.
Sealed content may still reach Den via the chat model if configured as its
provider. Den can suppress or misreport status; no trusted device attestation
is claimed. Pending payloads are cleared on decision or expiry reconciliation.
Results may remain until grant cleanup; revocation cascades by foreign key,
not retroactive erasure of backups or copies. Verify with `dart test -j 1`,
Tako `flutter test test/den/codeaw_requests_test.dart` and the paired Codeaw
`bridge/scripts/den-capabilities-smoke.mjs`. The latter uses the real clients
and local HTTP, synthetic accounts and fake MCP/model upstreams, not a
production provider or physical device.

### Delivery

`C=/v1/codeaw/devices/{deviceId}/commands` (viewer), `S=/v1/codeaw/self/commands`
(PC with command-service token). Bodies include `v` and `grantId`; reject
unexpected fields. All controls require the exact Run alias in the same
grant and the current revision. No arbitrary endpoint, tool or cloud Run.

- `POST C` adds `{key,kind,resource,expectedRevision,expiresAt,box}`. For
  `create` use `personal` and revision 0; `followup` needs a completed Run,
  `approve`/`answer` a waiting Run and `cancel` a live Run. Maximum TTL 10
  minutes (decisions: 2 minutes), maximum 64 commands per grant. Repeat
  the identical sealed envelope only; differing payloads conflict.
- `GET C` returns capability `proof` after PC contact, `executors`,
  command headers, `delivery`, `deliveryRevision` and optional `runId` and
  `result:{revision,state,box,updatedAt}`. `POST C/{key}/withdraw` only
  succeeds before lease. Control delivery is not confirmation of execution.
  Viewer GET also returns additive `observedAt` (Den time before reading);
  older servers omit it. The Tako task screen saves a minimal intent to
  an atomic, flushed app-private file before POST. AES-GCM uses a fresh nonce
  and HKDF-SHA256 subkey of the OS-vault-backed 256-bit Den device token, bound
  to the server. No plaintext, device token, or task key is in that file.
  The intent is scoped to the original login, PC and grant. Tako rechecks
  by GET on startup, resume and reconnect. No command payload is saved or
  automatically resubmitted. A missing row, including after expiry, does not
  prove non-delivery. Only after a server-observed deadline or grant rotation
  can a user explicitly release the local lock after verifying on the PC.
  This neither cancels nor retries work. Older servers require a new grant
  for this manual release if the original row never appears.
- `PUT S/capabilities` adds `{personal,box}`. `GET S` returns up to four
  pending/delivered envelopes FIFO plus `known:[{key,runId,revision}]`.
  `POST S/{key}/receive` obtains a current lease. `PUT S/{key}/ack` adds
  `{revision:2,runId}` or null Run ID on rejection. `PUT S/{key}/progress`
  adds `{runId,revision,state,box}` to a task. A delivered but expired
  transport can accept late reconciliation of an existing Run; an expired
  request must never create new work. Pending expiry, withdrawal and
  revocation do not grant a lease. SSE is only a viewer refresh hint.
- Cipher: AES-256-GCM. PC generates a random 32-byte task key per grant,
  transferred out of band as unpadded base64url. `box` is standard base64
  of random 12-byte nonce + UTF-8 JSON ciphertext + 16-byte tag. AAD is
  compact UTF-8 JSON `["connected:v1",deviceId,grantId,...fields]`.
  Fields: `["capabilities"]`, `["command",key,kind,resource,expectedRevision,expiresAt]`
  or `["result",key,runId,revision,state]`. Proof encrypts `{personal:bool}`.
  Command plaintext is `{prompt}` for tasks, `{}` for cancellation or
  `{requestId,operationId,digest,expiresAt,revision:1,choice,answer?}` for
  decisions. Echo the authenticated question's binding; choices are
  `allow`, `reject` or `answer`. Never infer consent from ordinary chat.
  Result plaintext contains only text/truncation, question or reason.
  The PC controls its model and tool budget; model requests can be billed
  despite a timeout or cancellation. Trust the endpoints and approved
  provider. This is not protection against compromised devices, rollback,
  stale views, metadata analysis or provider retention.
