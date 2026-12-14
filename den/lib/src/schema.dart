import 'package:sqlite3/sqlite3.dart';

// Kept verbatim for prototype migration tests.
const schemaV1 = '''
        CREATE TABLE users (
          id TEXT PRIMARY KEY,
          username TEXT NOT NULL UNIQUE COLLATE NOCASE,
          password_hash TEXT NOT NULL,
          is_admin INTEGER NOT NULL DEFAULT 0,
          seq INTEGER NOT NULL DEFAULT 0,
          pruned_seq INTEGER NOT NULL DEFAULT 0,
          created_at INTEGER NOT NULL
        ) STRICT;
        CREATE TABLE devices (
          id TEXT PRIMARY KEY,
          user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
          name TEXT NOT NULL,
          token_hash TEXT NOT NULL UNIQUE,
          created_at INTEGER NOT NULL,
          last_seen_at INTEGER NOT NULL
        ) STRICT;
        CREATE TABLE pair_codes (
          code_hash TEXT PRIMARY KEY,
          user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
          expires_at INTEGER NOT NULL
        ) STRICT;
        CREATE TABLE records (
          user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
          collection TEXT NOT NULL,
          id TEXT NOT NULL,
          version INTEGER NOT NULL,
          seq INTEGER NOT NULL,
          deleted INTEGER NOT NULL DEFAULT 0,
          data TEXT,
          updated_at INTEGER NOT NULL,
          device_id TEXT,
          PRIMARY KEY (user_id, collection, id)
        ) STRICT;
        CREATE INDEX records_seq ON records (user_id, seq);
        CREATE TABLE blobs (
          user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
          hash TEXT NOT NULL,
          size INTEGER NOT NULL,
          created_at INTEGER NOT NULL,
          PRIMARY KEY (user_id, hash)
        ) STRICT;
        CREATE TABLE usage (
          user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
          model TEXT NOT NULL,
          day TEXT NOT NULL,
          requests INTEGER NOT NULL DEFAULT 0,
          input_tokens INTEGER NOT NULL DEFAULT 0,
          output_tokens INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY (user_id, model, day)
        ) STRICT;
      ''';

void migrate(Database db) {
  db.execute('PRAGMA journal_mode = WAL');
  db.execute('PRAGMA foreign_keys = ON');
  db.execute('PRAGMA busy_timeout = 5000');
  final version = db.select('PRAGMA user_version').first.values.first as int;
  if (version > 9) throw StateError('Database is newer than this server.');
  if (version == 9) return;
  db.execute('BEGIN IMMEDIATE');
  try {
    if (version == 0) db.execute(schemaV1);
    if (version < 2) db.execute(schemaV2);
    if (version < 3) db.execute(schemaV3);
    if (version < 4) db.execute(schemaV4);
    if (version < 5) db.execute(schemaV5);
    if (version < 6) db.execute(schemaV6);
    if (version < 7) db.execute(schemaV7);
    if (version < 8) _migrateMemory(db);
    db.execute(schemaV9);
    db.execute('PRAGMA user_version = 9');
    db.execute('COMMIT');
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  }
}

const schemaV2 = '''
  ALTER TABLE users ADD COLUMN display_name TEXT NOT NULL DEFAULT '';
  ALTER TABLE users ADD COLUMN disabled INTEGER NOT NULL DEFAULT 0;
  ALTER TABLE users ADD COLUMN permissions TEXT NOT NULL DEFAULT '{}';
  UPDATE users SET display_name = username;
  ALTER TABLE devices ADD COLUMN revoked INTEGER NOT NULL DEFAULT 0;
  ALTER TABLE usage ADD COLUMN shared INTEGER NOT NULL DEFAULT 1;
  CREATE TABLE settings (id INTEGER PRIMARY KEY CHECK(id = 1), data TEXT NOT NULL) STRICT;
  CREATE TABLE providers (
    id TEXT PRIMARY KEY, owner_id TEXT REFERENCES users(id) ON DELETE CASCADE,
    name TEXT NOT NULL, data TEXT NOT NULL, secret TEXT NOT NULL DEFAULT '',
    created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL
  ) STRICT;
  CREATE UNIQUE INDEX providers_name ON providers(coalesce(owner_id, ''), name);
  CREATE TABLE oauth_providers (id TEXT PRIMARY KEY, data TEXT NOT NULL, secret TEXT NOT NULL DEFAULT '') STRICT;
  CREATE TABLE identities (
    id TEXT PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    provider_id TEXT NOT NULL, subject TEXT NOT NULL, email TEXT, name TEXT, created_at INTEGER NOT NULL,
    UNIQUE(provider_id, subject)
  ) STRICT;
  CREATE TABLE invites (
    code_hash TEXT PRIMARY KEY, code_cipher TEXT NOT NULL, note TEXT NOT NULL,
    max_uses INTEGER NOT NULL, uses INTEGER NOT NULL DEFAULT 0,
    expires_at INTEGER NOT NULL, created_at INTEGER NOT NULL
  ) STRICT;
  CREATE TABLE grants (
    hash TEXT PRIMARY KEY, kind TEXT NOT NULL, user_id TEXT REFERENCES users(id) ON DELETE CASCADE,
    data TEXT NOT NULL, expires_at INTEGER NOT NULL
  ) STRICT;
''';

/// Cloud runs and connectors (MCP servers).
const schemaV3 = '''
  CREATE TABLE runs (
    id TEXT PRIMARY KEY,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    conversation_id TEXT NOT NULL,
    status TEXT NOT NULL,
    data TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
  ) STRICT;
  CREATE INDEX runs_user ON runs (user_id, created_at);
  CREATE INDEX runs_status ON runs (status);
  CREATE TABLE connectors (
    id TEXT PRIMARY KEY, owner_id TEXT REFERENCES users(id) ON DELETE CASCADE,
    name TEXT NOT NULL, data TEXT NOT NULL, secret TEXT NOT NULL DEFAULT '',
    created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL
  ) STRICT;
  CREATE UNIQUE INDEX connectors_name ON connectors(coalesce(owner_id, ''), name);
  CREATE TABLE connector_tokens (
    connector_id TEXT NOT NULL REFERENCES connectors(id) ON DELETE CASCADE,
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    secret TEXT NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (connector_id, user_id)
  ) STRICT;
''';

/// Deliberately separate from account devices, general sync and cloud runs.
/// A projection belongs to exactly the Tako device which minted the grant.
const schemaV4 = '''
  CREATE TABLE codeaw_devices (
    id TEXT PRIMARY KEY,
    viewer_id TEXT NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
    token_hash TEXT NOT NULL UNIQUE, name TEXT NOT NULL,
    share_runs INTEGER NOT NULL CHECK(share_runs IN (0,1)),
    expires_at INTEGER NOT NULL, last_seen_at INTEGER,
    selection INTEGER NOT NULL DEFAULT 0,
    agents TEXT NOT NULL DEFAULT '[]', runs TEXT NOT NULL DEFAULT '{}'
  ) STRICT;
  CREATE INDEX codeaw_viewer ON codeaw_devices(viewer_id);
  CREATE INDEX codeaw_expiry ON codeaw_devices(expires_at);
  -- Dormant delivery journal. No command API is registered in v1.
  CREATE TABLE codeaw_delivery (
    id TEXT PRIMARY KEY,
    viewer_id TEXT NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
    target_id TEXT NOT NULL REFERENCES codeaw_devices(id) ON DELETE CASCADE,
    request_key TEXT NOT NULL, fingerprint TEXT NOT NULL,
    expires_at INTEGER NOT NULL,
    state TEXT NOT NULL DEFAULT 'pending' CHECK(state IN
      ('pending','delivered','accepted','rejected','expired','revoked','withdrawn')),
    revision INTEGER NOT NULL DEFAULT 1,
    run_alias TEXT,
    UNIQUE(viewer_id,target_id,request_key)
  ) STRICT;
  CREATE INDEX codeaw_delivery_target ON codeaw_delivery(target_id,state,expires_at);
  CREATE TRIGGER codeaw_revoke AFTER UPDATE OF revoked ON devices
  WHEN NEW.revoked=1 BEGIN
    DELETE FROM codeaw_devices WHERE viewer_id=NEW.id;
  END;
''';

/// Separate authority for each service. Revoking a pair removes child grants.
const schemaV5 = '''
  CREATE TABLE codeaw_services (
    id TEXT PRIMARY KEY,
    device_id TEXT NOT NULL REFERENCES codeaw_devices(id) ON DELETE CASCADE,
    scope TEXT NOT NULL,
    token_hash TEXT NOT NULL UNIQUE,
    expires_at INTEGER NOT NULL,
    UNIQUE(device_id, scope)
  ) STRICT;
  CREATE INDEX codeaw_service_expiry ON codeaw_services(expires_at);
''';

const schemaV6 = '''
  CREATE TABLE codeaw_commands (
    delivery_id TEXT PRIMARY KEY REFERENCES codeaw_delivery(id) ON DELETE CASCADE,
    grant_id TEXT NOT NULL REFERENCES codeaw_services(id) ON DELETE CASCADE,
    kind TEXT NOT NULL, resource TEXT NOT NULL, expected INTEGER NOT NULL,
    box TEXT NOT NULL,
    result TEXT, run_alias TEXT, run_revision INTEGER NOT NULL DEFAULT 0,
    run_state TEXT, updated_at INTEGER NOT NULL
  ) STRICT;
  CREATE INDEX codeaw_commands_grant ON codeaw_commands(grant_id,run_alias);
  CREATE TRIGGER codeaw_remove_delivery AFTER DELETE ON codeaw_commands
  BEGIN DELETE FROM codeaw_delivery WHERE id=OLD.delivery_id; END;
  CREATE TABLE codeaw_capabilities (
    grant_id TEXT PRIMARY KEY REFERENCES codeaw_services(id) ON DELETE CASCADE,
    personal INTEGER NOT NULL, seen_at INTEGER NOT NULL, proof TEXT NOT NULL
  ) STRICT;
''';

const schemaV7 = '''
  CREATE TABLE codeaw_requests (
    grant_id TEXT NOT NULL REFERENCES codeaw_services(id) ON DELETE CASCADE,
    request_key TEXT NOT NULL, expires_at INTEGER NOT NULL,
    fingerprint TEXT NOT NULL, payload TEXT NOT NULL, state TEXT NOT NULL,
    revision INTEGER NOT NULL, result TEXT,
    PRIMARY KEY(grant_id,request_key)
  ) STRICT;
  CREATE TABLE codeaw_mobile_presence (
    grant_id TEXT PRIMARY KEY REFERENCES codeaw_services(id) ON DELETE CASCADE,
    expires_at INTEGER NOT NULL, box TEXT NOT NULL
  ) STRICT;
''';

/// Older builds installed grant-bound tables lazily on first use. Migrate
/// before ANY expiry sweep, even if the memory feature is currently disabled.
/// The previous grant ID stays only as the collection's immutable encryption
/// domain, so this transaction never has to decrypt or re-seal private text.
void _migrateMemory(Database db) {
  final legacy = db
      .select(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='codeaw_memory'",
      )
      .isNotEmpty;
  if (legacy) {
    db.execute('''
      ALTER TABLE codeaw_memory_versions RENAME TO legacy_memory_versions;
      ALTER TABLE codeaw_memory RENAME TO legacy_memory;
      DROP INDEX IF EXISTS codeaw_memory_identity;
    ''');
  }
  db.execute(schemaV8);
  if (!legacy) return;
  db.execute('''
    INSERT INTO codeaw_memory_collections
      (id,owner_id,viewer_id,device_id,last_device_id,generation)
      SELECT DISTINCT s.id,d.user_id,d.id,c.id,c.id,1
      FROM legacy_memory m JOIN codeaw_services s ON s.id=m.grant_id
      JOIN codeaw_devices c ON c.id=s.device_id JOIN devices d ON d.id=c.viewer_id
      WHERE s.scope='memory:sync';
    INSERT INTO codeaw_memory
      SELECT grant_id,id,kind,value,revision,origin,author,linked,updated_at
      FROM legacy_memory;
    INSERT INTO codeaw_memory_versions
      SELECT grant_id,record_id,revision,operation,author,action,updated_at
      FROM legacy_memory_versions;
    DROP TABLE legacy_memory_versions;
    DROP TABLE legacy_memory;
  ''');
}

const schemaV8 = '''
  CREATE TABLE codeaw_memory_collections (
    id TEXT PRIMARY KEY,
    owner_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    viewer_id TEXT NOT NULL,
    device_id TEXT UNIQUE REFERENCES codeaw_devices(id) ON DELETE SET NULL,
    last_device_id TEXT NOT NULL,
    generation INTEGER NOT NULL
  ) STRICT;
  CREATE INDEX codeaw_memory_viewer ON codeaw_memory_collections(viewer_id);
  CREATE TRIGGER codeaw_memory_detach AFTER UPDATE OF device_id ON codeaw_memory_collections
  WHEN OLD.device_id IS NOT NEW.device_id BEGIN
    UPDATE codeaw_memory_collections SET generation=generation+1 WHERE id=NEW.id;
  END;
  CREATE TABLE codeaw_memory (
    collection_id TEXT NOT NULL REFERENCES codeaw_memory_collections(id) ON DELETE CASCADE,
    id TEXT NOT NULL,
    kind TEXT NOT NULL,
    value TEXT,
    revision INTEGER NOT NULL,
    origin TEXT NOT NULL,
    author TEXT NOT NULL,
    linked INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY(collection_id,id)
  ) WITHOUT ROWID;
  CREATE UNIQUE INDEX codeaw_memory_identity
    ON codeaw_memory(collection_id) WHERE kind='identity' AND value IS NOT NULL;
  CREATE TABLE codeaw_memory_versions (
    collection_id TEXT NOT NULL,
    record_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    operation TEXT NOT NULL,
    author TEXT NOT NULL,
    action TEXT NOT NULL,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY(collection_id,record_id,revision),
    UNIQUE(collection_id,operation),
    FOREIGN KEY(collection_id,record_id) REFERENCES codeaw_memory(collection_id,id) ON DELETE CASCADE
  ) WITHOUT ROWID;
''';

/// One immutable, single-hop request per parent. Den keeps encrypted results
/// only for the lifetime of this independent delegation service grant.
const schemaV9 = '''
  CREATE TABLE codeaw_delegations (
    grant_id TEXT NOT NULL REFERENCES codeaw_services(id) ON DELETE CASCADE,
    request_key TEXT NOT NULL UNIQUE,
    parent TEXT NOT NULL UNIQUE,
    child TEXT NOT NULL UNIQUE,
    direction TEXT NOT NULL CHECK(direction IN ('toTako','toCodeaw')),
    expires_at INTEGER NOT NULL,
    box TEXT NOT NULL,
    state TEXT NOT NULL,
    revision INTEGER NOT NULL,
    result TEXT
  ) STRICT;
  CREATE INDEX codeaw_delegations_grant ON codeaw_delegations(grant_id);
  CREATE UNIQUE INDEX codeaw_delegations_active ON codeaw_delegations(grant_id)
    WHERE state IN ('pending','running','cancelling');
''';
