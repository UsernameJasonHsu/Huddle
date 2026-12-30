"""SQLite store: events, runs, progress checkpoints, incidents, actions and health.

One writer at a time (the scan); WAL so `report` can read while a scan writes. Every insert of an
event is keyed by its event_id, so reading the same log twice counts nothing twice.
"""

from __future__ import annotations

import json
import sqlite3
from pathlib import Path

SCHEMA_VERSION = 1

SCHEMA = """
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE IF NOT EXISTS cursors (path TEXT PRIMARY KEY, offset INTEGER NOT NULL, size INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS events (
  event_id TEXT PRIMARY KEY,
  item TEXT NOT NULL,
  run_id TEXT NOT NULL,
  agent_id TEXT,
  role TEXT NOT NULL,
  kind TEXT NOT NULL,
  action TEXT,
  tool TEXT,
  ok INTEGER,
  ms INTEGER,
  occurred_at TEXT NOT NULL,
  received_at TEXT NOT NULL,
  call_id TEXT,
  fpv INTEGER,
  in_hash TEXT,
  out_hash TEXT,
  err_hash TEXT,
  err_class TEXT
);
CREATE INDEX IF NOT EXISTS ix_events_run ON events (run_id, occurred_at);
CREATE TABLE IF NOT EXISTS runs (
  run_id TEXT PRIMARY KEY,
  item TEXT NOT NULL,
  agent_id TEXT,
  role TEXT NOT NULL,
  started_at TEXT NOT NULL,
  last_activity_at TEXT NOT NULL,
  ended_at TEXT,
  status TEXT NOT NULL,
  outcome TEXT
);
CREATE TABLE IF NOT EXISTS progress (
  run_id TEXT NOT NULL,
  at TEXT NOT NULL,
  kind TEXT NOT NULL,
  ref TEXT NOT NULL,
  PRIMARY KEY (run_id, kind, ref)
);
CREATE TABLE IF NOT EXISTS incidents (
  incident_id TEXT PRIMARY KEY,
  run_id TEXT NOT NULL,
  item TEXT NOT NULL,
  role TEXT NOT NULL,
  rule_id TEXT NOT NULL,
  status TEXT NOT NULL,
  score INTEGER NOT NULL,
  run_score INTEGER NOT NULL,
  level TEXT NOT NULL,
  detected_at TEXT NOT NULL,
  last_seen_at TEXT NOT NULL,
  resolved_at TEXT,
  facts TEXT NOT NULL,
  evidence_refs TEXT NOT NULL,
  recommended TEXT NOT NULL,
  policy_version INTEGER NOT NULL,
  policy_hash TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS ix_incidents_open ON incidents (status, run_id, rule_id);
CREATE TABLE IF NOT EXISTS actions (
  action_id INTEGER PRIMARY KEY AUTOINCREMENT,
  incident_id TEXT,
  actor TEXT NOT NULL,
  action_type TEXT NOT NULL,
  result TEXT NOT NULL,
  note TEXT,
  created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS policy_versions (
  config_hash TEXT PRIMARY KEY,
  version INTEGER NOT NULL,
  activated_at TEXT NOT NULL
);
"""


class Store:
    def __init__(self, path: Path):
        path.parent.mkdir(parents=True, exist_ok=True)
        self.path = path
        self.db = sqlite3.connect(str(path), timeout=10, isolation_level=None)
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA busy_timeout=10000")
        self.db.executescript(SCHEMA)
        self.set_meta("schema_version", str(SCHEMA_VERSION))

    def close(self) -> None:
        self.db.close()

    # --- transactions ----------------------------------------------------------------------------

    def begin(self) -> None:
        self.db.execute("BEGIN IMMEDIATE")

    def commit(self) -> None:
        self.db.execute("COMMIT")

    def rollback(self) -> None:
        if self.db.in_transaction:
            self.db.execute("ROLLBACK")

    # --- meta and cursors ------------------------------------------------------------------------

    def get_meta(self, key: str) -> str | None:
        row = self.db.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
        return row["value"] if row else None

    def set_meta(self, key: str, value: str) -> None:
        self.db.execute("INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", (key, value))

    def cursor_of(self, path: str) -> tuple[int, int]:
        row = self.db.execute("SELECT offset,size FROM cursors WHERE path=?", (path,)).fetchone()
        return (row["offset"], row["size"]) if row else (0, 0)

    def set_cursor(self, path: str, offset: int, size: int) -> None:
        self.db.execute(
            "INSERT INTO cursors(path,offset,size) VALUES(?,?,?) ON CONFLICT(path) DO UPDATE SET offset=excluded.offset,size=excluded.size",
            (path, offset, size),
        )

    def record_policy(self, version: int, config_hash: str, now: str) -> None:
        self.db.execute("INSERT OR IGNORE INTO policy_versions(config_hash,version,activated_at) VALUES(?,?,?)", (config_hash, version, now))

    # --- events and runs -------------------------------------------------------------------------

    def add_event(self, ev: dict) -> bool:
        cols = ",".join(ev)
        marks = ",".join("?" for _ in ev)
        cur = self.db.execute(f"INSERT OR IGNORE INTO events({cols}) VALUES({marks})", tuple(ev.values()))
        return cur.rowcount == 1

    def run(self, run_id: str):
        return self.db.execute("SELECT * FROM runs WHERE run_id=?", (run_id,)).fetchone()

    def upsert_run(self, run_id: str, item: str, agent_id: str | None, role: str, at: str) -> None:
        self.db.execute(
            "INSERT INTO runs(run_id,item,agent_id,role,started_at,last_activity_at,status) VALUES(?,?,?,?,?,?,'RUNNING') "
            "ON CONFLICT(run_id) DO UPDATE SET "
            "started_at=MIN(started_at, excluded.started_at), last_activity_at=MAX(last_activity_at, excluded.last_activity_at)",
            (run_id, item, agent_id, role, at, at),
        )

    def set_run_status(self, run_id: str, status: str, ended_at: str | None = None, outcome: str | None = None) -> None:
        self.db.execute(
            "UPDATE runs SET status=?, ended_at=COALESCE(?, ended_at), outcome=COALESCE(?, outcome) WHERE run_id=?",
            (status, ended_at, outcome, run_id),
        )

    def open_runs(self):
        return self.db.execute("SELECT * FROM runs WHERE ended_at IS NULL ORDER BY started_at").fetchall()

    def runs(self, item: str | None = None, limit: int = 50):
        if item:
            return self.db.execute("SELECT * FROM runs WHERE item=? ORDER BY started_at DESC LIMIT ?", (item, limit)).fetchall()
        return self.db.execute("SELECT * FROM runs ORDER BY started_at DESC LIMIT ?", (limit,)).fetchall()

    def events_of(self, run_id: str, since: str | None = None):
        if since:
            return self.db.execute("SELECT * FROM events WHERE run_id=? AND occurred_at>=? ORDER BY occurred_at, event_id", (run_id, since)).fetchall()
        return self.db.execute("SELECT * FROM events WHERE run_id=? ORDER BY occurred_at, event_id", (run_id,)).fetchall()

    def add_progress(self, run_id: str, at: str, kind: str, ref: str) -> None:
        self.db.execute("INSERT OR IGNORE INTO progress(run_id,at,kind,ref) VALUES(?,?,?,?)", (run_id, at, kind, ref))

    def last_progress(self, run_id: str) -> str | None:
        row = self.db.execute("SELECT MAX(at) AS at FROM progress WHERE run_id=?", (run_id,)).fetchone()
        return row["at"] if row else None

    # --- incidents and actions -------------------------------------------------------------------

    def open_incident(self, run_id: str, rule_id: str):
        return self.db.execute(
            "SELECT * FROM incidents WHERE run_id=? AND rule_id=? AND status IN ('open','acknowledged') ORDER BY detected_at DESC LIMIT 1",
            (run_id, rule_id),
        ).fetchone()

    def active_incidents(self):
        return self.db.execute("SELECT * FROM incidents WHERE status IN ('open','acknowledged')").fetchall()

    def incidents(self, item: str | None = None, include_closed: bool = False, limit: int = 100):
        where, args = [], []
        if not include_closed:
            where.append("status IN ('open','acknowledged')")
        if item:
            where.append("item=?")
            args.append(item)
        sql = "SELECT * FROM incidents" + (" WHERE " + " AND ".join(where) if where else "") + " ORDER BY detected_at DESC LIMIT ?"
        return self.db.execute(sql, (*args, limit)).fetchall()

    def incident(self, incident_id: str):
        return self.db.execute("SELECT * FROM incidents WHERE incident_id=?", (incident_id,)).fetchone()

    def next_incident_id(self) -> str:
        row = self.db.execute("SELECT COUNT(*) AS n FROM incidents").fetchone()
        return f"INC-{int(row['n']) + 1:05d}"

    def insert_incident(self, rec: dict) -> None:
        rec = {k: (json.dumps(v, ensure_ascii=False) if isinstance(v, (list, dict)) else v) for k, v in rec.items()}
        cols = ",".join(rec)
        self.db.execute(f"INSERT INTO incidents({cols}) VALUES({','.join('?' for _ in rec)})", tuple(rec.values()))

    def update_incident(self, incident_id: str, **fields) -> None:
        fields = {k: (json.dumps(v, ensure_ascii=False) if isinstance(v, (list, dict)) else v) for k, v in fields.items()}
        sets = ",".join(f"{k}=?" for k in fields)
        self.db.execute(f"UPDATE incidents SET {sets} WHERE incident_id=?", (*fields.values(), incident_id))

    def add_action(self, incident_id: str | None, actor: str, action_type: str, result: str, now: str, note: str | None = None) -> None:
        self.db.execute(
            "INSERT INTO actions(incident_id,actor,action_type,result,note,created_at) VALUES(?,?,?,?,?,?)",
            (incident_id, actor, action_type, result, note, now),
        )

    def actions_of(self, incident_id: str):
        return self.db.execute("SELECT * FROM actions WHERE incident_id=? ORDER BY action_id", (incident_id,)).fetchall()

    # --- retention -------------------------------------------------------------------------------

    def purge_before(self, cutoff: str) -> int:
        """Deletes events older than cutoff, except those of a run that is still open or has an
        active incident: evidence a running item may still need stays."""
        cur = self.db.execute(
            "DELETE FROM events WHERE occurred_at < ? AND run_id NOT IN (SELECT run_id FROM runs WHERE ended_at IS NULL) "
            "AND run_id NOT IN (SELECT run_id FROM incidents WHERE status IN ('open','acknowledged'))",
            (cutoff,),
        )
        return cur.rowcount
