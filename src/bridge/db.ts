// SQLite storage for persistent rooms. node:sqlite (built into Node >= 22.13,
// unflagged there) so there is no native dependency to compile on the VM.
//
// The server stores ciphertext and metadata only. Every secret it is handed
// (invite token, member secret, admin auth) is stored as a SHA-256 digest.
import { DatabaseSync } from "node:sqlite";
import { mkdirSync } from "node:fs";
import { join } from "node:path";

export type DB = DatabaseSync;

const MIGRATIONS: string[] = [
  // v1
  `
  CREATE TABLE rooms (
    id TEXT PRIMARY KEY,
    created_at INTEGER NOT NULL,
    current_epoch INTEGER NOT NULL DEFAULT 0,
    invite_hash TEXT NOT NULL,
    admin_hash TEXT NOT NULL,
    admin_pub TEXT NOT NULL,
    title_ct TEXT,
    title_epoch INTEGER NOT NULL DEFAULT 0,
    admin_keyring_ct TEXT NOT NULL,
    last_seq INTEGER NOT NULL DEFAULT 0,
    bytes_used INTEGER NOT NULL DEFAULT 0,
    member_rev INTEGER NOT NULL DEFAULT 0,
    creator_ip_hash TEXT
  );
  CREATE TABLE epochs (
    room_id TEXT NOT NULL,
    epoch INTEGER NOT NULL,
    key_fp TEXT NOT NULL,
    commit_mac TEXT,
    prev_wrap TEXT,
    admin_sig TEXT,
    invite_ct TEXT,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (room_id, epoch)
  );
  CREATE TABLE members (
    id TEXT NOT NULL,
    room_id TEXT NOT NULL,
    name TEXT NOT NULL,
    name_norm TEXT NOT NULL,
    secret_hash TEXT NOT NULL,
    kind TEXT NOT NULL,
    pubkey TEXT NOT NULL,
    pubkey_att TEXT NOT NULL,
    att_epoch INTEGER NOT NULL,
    joined_at INTEGER NOT NULL,
    last_seen_at INTEGER NOT NULL,
    status TEXT NOT NULL DEFAULT 'active',
    removed_at INTEGER,
    PRIMARY KEY (room_id, id)
  );
  CREATE UNIQUE INDEX members_name ON members(room_id, name_norm) WHERE status = 'active';
  CREATE TABLE key_bundles (
    room_id TEXT NOT NULL,
    epoch INTEGER NOT NULL,
    member_id TEXT NOT NULL,
    eph_pub TEXT NOT NULL,
    ct TEXT NOT NULL,
    PRIMARY KEY (room_id, epoch, member_id)
  );
  CREATE TABLE messages (
    room_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    type TEXT NOT NULL,
    from_member TEXT,
    to_member TEXT,
    epoch INTEGER,
    body TEXT,
    bytes INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (room_id, seq)
  ) WITHOUT ROWID;
  CREATE TABLE files (
    room_id TEXT NOT NULL,
    id TEXT NOT NULL,
    uploader TEXT NOT NULL,
    size INTEGER NOT NULL,
    created_at INTEGER NOT NULL,
    message_seq INTEGER,
    PRIMARY KEY (room_id, id)
  );
  CREATE TABLE deleted_rooms (
    id TEXT PRIMARY KEY,
    deleted_at INTEGER NOT NULL
  );
  `,
];

export function openDb(dataDir: string): DB {
  mkdirSync(dataDir, { recursive: true, mode: 0o700 });
  mkdirSync(join(dataDir, "files"), { recursive: true, mode: 0o700 });
  const db = new DatabaseSync(join(dataDir, "agentalk.db"));
  db.exec("PRAGMA journal_mode = WAL");
  db.exec("PRAGMA synchronous = NORMAL");
  db.exec("PRAGMA foreign_keys = ON");
  db.exec("PRAGMA busy_timeout = 5000");
  const row = db.prepare("PRAGMA user_version").get() as { user_version: number };
  let v = row.user_version;
  while (v < MIGRATIONS.length) {
    db.exec("BEGIN");
    try {
      db.exec(MIGRATIONS[v]);
      v += 1;
      db.exec(`PRAGMA user_version = ${v}`);
      db.exec("COMMIT");
    } catch (e) {
      db.exec("ROLLBACK");
      throw e;
    }
  }
  return db;
}

// Run fn inside one transaction. node:sqlite is synchronous, so as long as fn
// does not await, nothing else on the event loop can interleave.
export function tx<T>(db: DB, fn: () => T): T {
  db.exec("BEGIN IMMEDIATE");
  try {
    const out = fn();
    db.exec("COMMIT");
    return out;
  } catch (e) {
    db.exec("ROLLBACK");
    throw e;
  }
}
