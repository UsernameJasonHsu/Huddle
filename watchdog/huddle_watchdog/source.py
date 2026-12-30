"""Reads what Huddle already writes under office/work/<id>/: the mod's events.jsonl and live.json,
and the test runner's test-runs/*.json records. Read only; every value is data, never a command.
"""

from __future__ import annotations

import hashlib
import json
import re
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

ITEM_RE = re.compile(r"^[A-Za-z0-9_.-]+$")
KINDS = {"spawn", "tool", "pause", "done"}
ROLES = {"intake", "builder", "tester", "security", "reviewer", "office"}
HASH_RE = re.compile(r"^[0-9a-f]{64}$")
RECORD_RE = re.compile(r"^[0-9a-f]{8}-(fast|full)(-uncached)?\.json$")


def parse_time(value) -> datetime | None:
    if not isinstance(value, str) or not value:
        return None
    try:
        dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    if dt.tzinfo is None:
        return None
    return dt.astimezone(timezone.utc)


def iso(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


def items(office: Path) -> list[Path]:
    work = office / "work"
    if not work.is_dir():
        return []
    out = []
    for d in sorted(work.iterdir()):
        if d.is_dir() and not d.is_symlink() and ITEM_RE.match(d.name):
            out.append(d)
    return out


def _hash_or_none(v):
    return v if isinstance(v, str) and HASH_RE.match(v) else None


def normalize_line(item: str, line: str, received_at: str) -> dict | None:
    """One events.jsonl line as a store row, or None when it is not a usable event."""
    try:
        raw = json.loads(line)
    except (ValueError, RecursionError):
        return None
    if not isinstance(raw, dict):
        return None
    kind, role = raw.get("kind"), raw.get("role")
    at = parse_time(raw.get("ts"))
    if kind not in KINDS or role not in ROLES or at is None:
        return None
    if raw.get("item") not in (None, item):
        return None
    agent_id = raw.get("agentId") if isinstance(raw.get("agentId"), str) and raw.get("agentId") else None
    ok = raw.get("ok")
    ms = raw.get("ms")
    fpv = raw.get("fpv")
    return {
        "event_id": hashlib.sha256(f"{item}\n{line}".encode("utf-8")).hexdigest(),
        "item": item,
        "run_id": agent_id or f"{role}:{item}",
        "agent_id": agent_id,
        "role": role,
        "kind": kind,
        "action": raw.get("action")[:40] if isinstance(raw.get("action"), str) else None,
        "tool": raw.get("tool")[:60] if isinstance(raw.get("tool"), str) else None,
        "ok": None if not isinstance(ok, bool) else int(ok),
        "ms": int(ms) if isinstance(ms, (int, float)) and ms >= 0 else None,
        "occurred_at": iso(at),
        "received_at": received_at,
        "call_id": raw.get("callId")[:80] if isinstance(raw.get("callId"), str) else None,
        "fpv": int(fpv) if isinstance(fpv, int) else None,
        "in_hash": _hash_or_none(raw.get("inHash")),
        "out_hash": _hash_or_none(raw.get("outHash")),
        "err_hash": _hash_or_none(raw.get("errHash")),
        "err_class": raw.get("errClass")[:20] if isinstance(raw.get("errClass"), str) else None,
    }


@dataclass
class NewLines:
    lines: list[str]
    offset: int
    size: int
    skipped: str | None = None


def read_new_lines(path: Path, offset: int, last_size: int, max_bytes: int) -> NewLines:
    """The complete lines after `offset`. A file now shorter than what was read was rewritten
    (or purged and started again): read it from the top; event ids keep that from double counting."""
    if not path.is_file() or path.is_symlink():
        return NewLines([], 0, 0)
    size = path.stat().st_size
    if size > max_bytes:
        return NewLines([], offset, last_size, skipped=f"{path.name} is {size} bytes, over the {max_bytes} byte limit")
    if size < offset or size < last_size:
        offset = 0
    with path.open("rb") as f:
        f.seek(offset)
        data = f.read()
    end = data.rfind(b"\n")
    if end < 0:
        return NewLines([], offset, size)
    chunk = data[: end + 1]
    lines = [ln for ln in chunk.decode("utf-8", errors="replace").splitlines() if ln.strip()]
    return NewLines(lines, offset + len(chunk), size)


def read_live(item_dir: Path) -> dict | None:
    path = item_dir / "live.json"
    if not path.is_file() or path.is_symlink():
        return None
    try:
        raw = json.loads(path.read_text(encoding="utf-8-sig"))
    except (ValueError, OSError):
        return None
    if not isinstance(raw, dict):
        return None
    bg = raw.get("background")
    return {
        "role": raw.get("role") if raw.get("role") in ROLES else None,
        "status": raw.get("status") if isinstance(raw.get("status"), str) else None,
        "action": raw.get("action") if isinstance(raw.get("action"), str) else "",
        "since": parse_time(raw.get("since")),
        "beat": parse_time(raw.get("beat")),
        "background": isinstance(bg, dict),
    }


@dataclass
class TestRecord:
    name: str
    tier: str
    head: str
    finished_at: datetime
    status: str
    tests: int
    skipped: int
    new_failures: int


def _new_failures(rec: dict) -> int:
    if rec.get("status") == "passed":
        return 0
    vs = rec.get("vsBaseline")
    if isinstance(vs, dict) and isinstance(vs.get("failedParts"), list):
        n = 0
        for p in vs["failedParts"]:
            if isinstance(p, dict) and isinstance(p.get("newFailures"), list):
                n += len(p["newFailures"])
            elif isinstance(p, dict):
                n += 1  # a failed part that cannot be compared counts as one unknown failure
        return n
    n = 0
    for p in rec.get("parts") or []:
        if isinstance(p, dict) and p.get("status") != "passed":
            j = p.get("junit")
            n += int(j.get("failed", 1)) if isinstance(j, dict) else 1
    return n


def read_test_records(item_dir: Path) -> list[TestRecord]:
    folder = item_dir / "test-runs"
    if not folder.is_dir() or folder.is_symlink():
        return []
    out = []
    for f in sorted(folder.iterdir()):
        if not RECORD_RE.match(f.name) or not f.is_file() or f.is_symlink():
            continue
        try:
            rec = json.loads(f.read_text(encoding="utf-8-sig"))
        except (ValueError, OSError):
            continue
        at = parse_time(rec.get("finishedAt"))
        if not isinstance(rec, dict) or at is None or rec.get("cached") is True:
            continue
        tests = skipped = 0
        for p in rec.get("parts") or []:
            j = p.get("junit") if isinstance(p, dict) else None
            if isinstance(j, dict):
                tests += int(j.get("tests", 0) or 0)
                skipped += int(j.get("skipped", 0) or 0)
        out.append(TestRecord(f.name, str(rec.get("tier", "")), str(rec.get("head", ""))[:40], at,
                              str(rec.get("status", "")), tests, skipped, _new_failures(rec)))
    out.sort(key=lambda r: r.finished_at)
    return out
