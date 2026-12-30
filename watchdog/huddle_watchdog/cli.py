"""Command line: scan, watch, report, runs, ack, health, purge.

    py -3 -m huddle_watchdog scan            one pass
    py -3 -m huddle_watchdog watch           a pass every --interval seconds until Ctrl+C
    py -3 -m huddle_watchdog report          open incidents (--all for closed ones too, --json)
    py -3 -m huddle_watchdog runs            recent agent runs
    py -3 -m huddle_watchdog ack INC-00001   I have looked at it (it stays listed until it clears)
    py -3 -m huddle_watchdog health          is the watchdog itself working
    py -3 -m huddle_watchdog purge           drop events past privacy.retention_days

Run from the watchdog/ folder, or with PYTHONPATH pointing at it.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

from . import engine, source
from .config import data_home, default_office, load_config
from .source import iso, parse_time
from .store import Store


def _tz(cfg) -> timezone:
    off = str(cfg.data.get("display_timezone_offset", "+08:00"))
    sign = -1 if off.startswith("-") else 1
    h, m = off.lstrip("+-").split(":")
    return timezone(sign * timedelta(hours=int(h), minutes=int(m)))


def _local(cfg, at: str | None) -> str:
    dt = parse_time(at)
    return dt.astimezone(_tz(cfg)).strftime("%Y-%m-%d %H:%M:%S%z") if dt else ""


def _yaml_scalar(v) -> str:
    if v is None:
        return "null"
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return str(v)
    return json.dumps(str(v), ensure_ascii=False)


def _yaml(obj, indent: int = 0) -> list[str]:
    pad = "  " * indent
    out = []
    for k, v in obj.items():
        if isinstance(v, dict):
            out.append(f"{pad}{k}:")
            out += _yaml(v, indent + 1)
        elif isinstance(v, list):
            out.append(f"{pad}{k}:" + ("" if v else " []"))
            out += [f"{pad}  - {_yaml_scalar(x)}" for x in v]
        else:
            out.append(f"{pad}{k}: {_yaml_scalar(v)}")
    return out


def incident_view(cfg, store: Store, inc, now: datetime) -> dict:
    run = store.run(inc["run_id"])
    facts = json.loads(inc["facts"])
    return {
        "incident_id": inc["incident_id"],
        "item": inc["item"],
        "agent": inc["role"],
        "run_id": inc["run_id"],
        "run_status": run["status"] if run else None,
        "rule": inc["rule_id"],
        "status": inc["status"],
        "level": inc["level"],
        "risk_score": inc["run_score"],
        "rule_score": inc["score"],
        "policy_version": inc["policy_version"],
        "detected_at": _local(cfg, inc["detected_at"]),
        "last_seen_at": _local(cfg, inc["last_seen_at"]),
        "resolved_at": _local(cfg, inc["resolved_at"]) or None,
        "facts": facts,
        "evidence_refs": [e[:16] for e in json.loads(inc["evidence_refs"])],
        "recommended_action": json.loads(inc["recommended"]),
        "enforced": False,
    }


def _open(args):
    cfg = load_config(Path(args.home) if args.home else None)
    home = Path(args.home) if args.home else data_home()
    store = Store(home / "watchdog.db")
    office = Path(args.office) if args.office else default_office()
    return cfg, store, office


def _now(args) -> datetime:
    if getattr(args, "now", None):
        dt = parse_time(args.now)
        if dt is None:
            raise SystemExit(f"--now {args.now!r} is not an ISO time with an offset")
        return dt
    return datetime.now(timezone.utc)


def cmd_scan(args) -> int:
    cfg, store, office = _open(args)
    try:
        if not (office / "work").is_dir():
            print(json.dumps({"ok": False, "error": f"no office/work under {office}"}, ensure_ascii=False))
            return 1
        r = engine.scan(store, office, cfg, _now(args))
        print(json.dumps({"ok": True, "mode": cfg.mode, "ingested": r.ingested, "runsTouched": r.runs_touched,
                          "opened": r.opened, "resolved": r.resolved, "active": r.active, "warnings": r.warnings}, ensure_ascii=False))
        return 0
    finally:
        store.close()


def cmd_watch(args) -> int:
    cfg, store, office = _open(args)
    store.set_meta("watch_interval", str(args.interval))
    print(f"watchdog: shadow mode, a pass every {args.interval}s over {office} (Ctrl+C stops)", flush=True)
    try:
        while True:
            try:
                r = engine.scan(store, office, cfg, datetime.now(timezone.utc))
                if r.opened or r.resolved or r.warnings:
                    print(json.dumps({"at": iso(datetime.now(timezone.utc)), "opened": r.opened, "resolved": r.resolved,
                                      "active": r.active, "warnings": r.warnings}, ensure_ascii=False), flush=True)
            except Exception as exc:  # keep watching; the error is in health
                print(f"watchdog: pass failed: {type(exc).__name__}: {exc}", file=sys.stderr, flush=True)
            time.sleep(args.interval)
    except KeyboardInterrupt:
        return 0
    finally:
        store.close()


def cmd_report(args) -> int:
    cfg, store, _ = _open(args)
    try:
        now = _now(args)
        rows = store.incidents(item=args.item, include_closed=args.all)
        views = [incident_view(cfg, store, r, now) for r in rows]
        if args.json:
            print(json.dumps(views, ensure_ascii=False, indent=2))
            return 0
        if not views:
            print("No open watchdog incidents." if not args.all else "No watchdog incidents.")
            return 0
        for v in views:
            print("\n".join(_yaml(v)))
            print("---")
        return 0
    finally:
        store.close()


def cmd_runs(args) -> int:
    cfg, store, _ = _open(args)
    try:
        now = _now(args)
        out = []
        for r in store.runs(item=args.item, limit=args.limit):
            out.append({
                "run_id": r["run_id"], "item": r["item"], "role": r["role"], "status": r["status"], "outcome": r["outcome"],
                "started_at": _local(cfg, r["started_at"]), "last_activity_at": _local(cfg, r["last_activity_at"]),
                "ended_at": _local(cfg, r["ended_at"]) or None,
                "last_progress_at": _local(cfg, store.last_progress(r["run_id"])) or None,
                "tool_calls": store.db.execute("SELECT COUNT(*) FROM events WHERE run_id=? AND kind='tool'", (r["run_id"],)).fetchone()[0],
            })
        if args.json:
            print(json.dumps(out, ensure_ascii=False, indent=2))
        else:
            for o in out:
                print(f"{o['started_at'][:19]}  {o['item']:<32} {o['role']:<9} {o['status']:<11} calls={o['tool_calls']:<5} last={o['last_activity_at'][11:19]}  {o['run_id']}")
        return 0
    finally:
        store.close()


def cmd_ack(args) -> int:
    cfg, store, _ = _open(args)
    try:
        inc = store.incident(args.incident_id)
        if inc is None:
            print(json.dumps({"ok": False, "error": f"no incident {args.incident_id}"}))
            return 1
        if inc["status"] != "open":
            print(json.dumps({"ok": False, "error": f"{args.incident_id} is {inc['status']}, not open"}))
            return 1
        now_s = iso(_now(args))
        store.update_incident(args.incident_id, status="acknowledged")
        store.add_action(args.incident_id, "user", "acknowledge", "acknowledged", now_s, args.note)
        print(json.dumps({"ok": True, "incident_id": args.incident_id, "status": "acknowledged"}))
        return 0
    finally:
        store.close()


def health(cfg, store: Store, office: Path, now: datetime) -> dict:
    last = store.get_meta("last_scan_at")
    interval = int(store.get_meta("watch_interval") or 60)
    age = (now - parse_time(last)).total_seconds() if parse_time(last) else None
    stale_after = max(600, 3 * interval)
    beats = []
    for d in source.items(office):
        live = source.read_live(d)
        if live and live["beat"] and live["status"] in ("working", "waiting"):
            beats.append({"item": d.name, "role": live["role"], "status": live["status"], "beat_age_seconds": int((now - live["beat"]).total_seconds())})
    err = store.get_meta("last_scan_error") or None
    status = "ok"
    if age is None:
        status = "never-scanned"
    elif age > stale_after:
        status = "stale"
    if err:
        status = "error"
    return {"status": status, "mode": cfg.mode, "policyVersion": cfg.policy_version, "policyHash": cfg.hash,
            "db": str(store.path), "lastScanAt": _local(cfg, last) or None, "lastScanAgeSeconds": int(age) if age is not None else None,
            "staleAfterSeconds": stale_after, "lastError": err, "activeIncidents": len(store.active_incidents()), "modHeartbeats": beats}


def cmd_health(args) -> int:
    cfg, store, office = _open(args)
    try:
        h = health(cfg, store, office, _now(args))
        print(json.dumps(h, ensure_ascii=False, indent=None if args.json else 2))
        return 0 if h["status"] in ("ok", "never-scanned") else 1
    finally:
        store.close()


def cmd_purge(args) -> int:
    cfg, store, _ = _open(args)
    try:
        days = int(cfg["privacy"]["retention_days"])
        cutoff = iso(_now(args) - timedelta(days=days))
        n = store.purge_before(cutoff)
        print(json.dumps({"ok": True, "deletedEvents": n, "before": cutoff}))
        return 0
    finally:
        store.close()


def main(argv=None) -> int:
    p = argparse.ArgumentParser(prog="huddle_watchdog", description="Huddle agent runtime watchdog (shadow mode)")
    p.add_argument("--office", help="the office folder (default: <repo>/office)")
    p.add_argument("--home", help="the data folder (default: %%LOCALAPPDATA%%\\huddle-watchdog)")
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("scan")
    s.add_argument("--now", help=argparse.SUPPRESS)
    s.set_defaults(fn=cmd_scan)
    s = sub.add_parser("watch")
    s.add_argument("--interval", type=int, default=60)
    s.set_defaults(fn=cmd_watch)
    s = sub.add_parser("report")
    s.add_argument("--item")
    s.add_argument("--all", action="store_true")
    s.add_argument("--json", action="store_true")
    s.add_argument("--now", help=argparse.SUPPRESS)
    s.set_defaults(fn=cmd_report)
    s = sub.add_parser("runs")
    s.add_argument("--item")
    s.add_argument("--limit", type=int, default=30)
    s.add_argument("--json", action="store_true")
    s.add_argument("--now", help=argparse.SUPPRESS)
    s.set_defaults(fn=cmd_runs)
    s = sub.add_parser("ack")
    s.add_argument("incident_id")
    s.add_argument("--note")
    s.add_argument("--now", help=argparse.SUPPRESS)
    s.set_defaults(fn=cmd_ack)
    s = sub.add_parser("health")
    s.add_argument("--json", action="store_true")
    s.add_argument("--now", help=argparse.SUPPRESS)
    s.set_defaults(fn=cmd_health)
    s = sub.add_parser("purge")
    s.add_argument("--now", help=argparse.SUPPRESS)
    s.set_defaults(fn=cmd_purge)
    args = p.parse_args(argv)
    return args.fn(args)
