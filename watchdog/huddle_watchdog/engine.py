"""One watchdog pass: read new events, keep run state and progress, run the rules, keep incidents.

Shadow mode only (SPEC §3.16): what a rule would do is recorded as a recommendation and an action
row with result `not_enforced`; nothing is blocked, stopped or changed in the office.
"""

from __future__ import annotations

from collections import defaultdict
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from pathlib import Path

from . import source
from .config import Config
from .source import iso, parse_time
from .store import Store

RECENT_SLOW_TOOL = timedelta(minutes=30)
WAIT_ACTION = "等待"
TEST_ACTION = "測試中"

RETRY_ADVICE = {
    "rate_limit": "BACKOFF_WITH_JITTER",
    "network": "BACKOFF_WITH_JITTER",
    "timeout": "BACKOFF_WITH_JITTER",
    "auth": "REQUEST_HUMAN_REVIEW",
    "permission": "REQUEST_HUMAN_REVIEW",
    "denied": "REQUEST_HUMAN_REVIEW",
    "syntax": "LIMIT_SAME_RETRY",
    "assertion": "LIMIT_SAME_RETRY",
    "not_found": "LIMIT_SAME_RETRY",
    "oom": "PRESERVE_EVIDENCE",
}
LEVEL_ADVICE = {
    "NORMAL": [],
    "WARNING": ["NOTIFY"],
    "HIGH_RISK": ["LIMIT_SAME_RETRY", "REQUEST_ATTENTION"],
    "CRITICAL": ["PRESERVE_WORKSPACE", "REQUEST_HUMAN_REVIEW"],
}
LEVEL_ORDER = {"NORMAL": 0, "WARNING": 1, "HIGH_RISK": 2, "CRITICAL": 3}


@dataclass
class Signal:
    rule_id: str
    run_id: str
    item: str
    role: str
    score: int
    facts: dict = field(default_factory=dict)
    evidence: list = field(default_factory=list)
    advice: list = field(default_factory=list)


@dataclass
class ScanResult:
    ingested: int = 0
    runs_touched: int = 0
    opened: list = field(default_factory=list)
    resolved: list = field(default_factory=list)
    active: int = 0
    warnings: list = field(default_factory=list)


def _age(now: datetime, at: str | None) -> float:
    dt = parse_time(at)
    return (now - dt).total_seconds() if dt else 0.0


# --- ingest --------------------------------------------------------------------------------------

def _recompute_run(store: Store, run_id: str, now_s: str) -> None:
    """Run state from its own events, so duplicates and out-of-order lines settle the same way."""
    evs = store.events_of(run_id)
    if not evs:
        return
    first, last = evs[0], evs[-1]
    run = store.run(run_id)
    store.db.execute(
        "UPDATE runs SET started_at=?, last_activity_at=? WHERE run_id=?",
        (first["occurred_at"], last["occurred_at"], run_id),
    )
    if run and run["status"] in ("LOST", "SUPERSEDED") and last["kind"] != "done":
        # Activity after it was given up on: it is running again.
        if last["occurred_at"] > (run["ended_at"] or ""):
            store.db.execute("UPDATE runs SET status='RUNNING', ended_at=NULL WHERE run_id=?", (run_id,))
        return
    if last["role"] == "office":
        store.db.execute("UPDATE runs SET status='OBSERVED' WHERE run_id=?", (run_id,))
        return
    if last["kind"] == "done":
        store.set_run_status(run_id, "COMPLETED", last["occurred_at"], "done" if last["ok"] != 0 else "blocked")
    elif last["kind"] == "pause":
        store.db.execute("UPDATE runs SET status='WAITING', ended_at=NULL, outcome=NULL WHERE run_id=?", (run_id,))
    else:
        store.db.execute("UPDATE runs SET status='RUNNING', ended_at=NULL, outcome=NULL WHERE run_id=?", (run_id,))


def ingest(store: Store, office: Path, cfg: Config, now: datetime, result: ScanResult) -> set[str]:
    now_s = iso(now)
    touched: set[str] = set()
    max_bytes = int(cfg["limits"]["max_events_file_bytes"])
    for item_dir in source.items(office):
        path = item_dir / "events.jsonl"
        key = str(path)
        offset, size = store.cursor_of(key)
        new = source.read_new_lines(path, offset, size, max_bytes)
        if new.skipped:
            result.warnings.append(new.skipped)
            continue
        for line in new.lines:
            ev = source.normalize_line(item_dir.name, line, now_s)
            if ev is None:
                continue
            if not store.add_event(ev):
                continue
            result.ingested += 1
            store.upsert_run(ev["run_id"], ev["item"], ev["agent_id"], ev["role"], ev["occurred_at"])
            touched.add(ev["run_id"])
            if ev["kind"] == "done":
                store.add_progress(ev["run_id"], ev["occurred_at"], "handed_back", ev["event_id"])
            elif ev["kind"] == "tool" and ev["action"] == "commit" and ev["ok"] == 1:
                store.add_progress(ev["run_id"], ev["occurred_at"], "commit", ev["event_id"])
        store.set_cursor(key, new.offset, new.size)
    for run_id in touched:
        _recompute_run(store, run_id, now_s)
    result.runs_touched = len(touched)
    return touched


def _supersede(store: Store) -> None:
    """An older run of the same item and role that never handed back ends where the next began."""
    rows = store.db.execute(
        "SELECT run_id,item,role,started_at FROM runs WHERE role<>'office' ORDER BY item, role, started_at"
    ).fetchall()
    groups = defaultdict(list)
    for r in rows:
        groups[(r["item"], r["role"])].append(r)
    for runs in groups.values():
        for older, newer in zip(runs, runs[1:]):
            row = store.run(older["run_id"])
            if row["ended_at"] is None:
                store.set_run_status(older["run_id"], "SUPERSEDED", newer["started_at"])


def _lose_stale(store: Store, cfg: Config, now: datetime) -> None:
    limit = int(cfg["time_limits"]["run_lost_after_seconds"])
    for r in store.open_runs():
        if r["role"] != "office" and _age(now, r["last_activity_at"]) > limit:
            # Not "cancelled": nothing says how it ended, only that it went quiet.
            store.set_run_status(r["run_id"], "LOST", iso(now))


def progress_from_tests(store: Store, office: Path, now: datetime) -> None:
    """A test record counts as progress when it has fewer new failures than the one before it of the
    same tier (or passes) without fewer tests run or more skipped: dropping tests is no progress."""
    for item_dir in source.items(office):
        recs = source.read_test_records(item_dir)
        prev_by_tier: dict[str, source.TestRecord] = {}
        for rec in recs:
            prev = prev_by_tier.get(rec.tier)
            prev_by_tier[rec.tier] = rec
            if prev is not None and (rec.tests < prev.tests or rec.skipped > prev.skipped):
                continue
            improved = rec.status == "passed" or (prev is not None and rec.new_failures < prev.new_failures)
            if not improved:
                continue
            at = iso(rec.finished_at)
            runs = store.db.execute(
                "SELECT run_id FROM runs WHERE item=? AND role IN ('builder','tester') AND started_at<=? "
                "AND (ended_at IS NULL OR ended_at>=?)",
                (item_dir.name, at, at),
            ).fetchall()
            for r in runs:
                store.add_progress(r["run_id"], at, "tests_improved", rec.name)


# --- rules ---------------------------------------------------------------------------------------

def _tool_limit(cfg: Config, action: str | None) -> int:
    tl = cfg["time_limits"]
    return int(tl["tool_test_seconds"] if action == TEST_ACTION else tl["tool_default_seconds"])


def detect(store: Store, office: Path, cfg: Config, now: datetime) -> list[Signal]:
    signals: list[Signal] = []
    lives = {d.name: source.read_live(d) for d in source.items(office)}
    rules = cfg["rules"]
    tl = cfg["time_limits"]
    max_refs = int(cfg["limits"]["evidence_refs_per_incident"])

    for run in store.open_runs():
        run_id, item, role = run["run_id"], run["item"], run["role"]
        evs = store.events_of(run_id)
        tools = [e for e in evs if e["kind"] == "tool"]
        last_prog = store.last_progress(run_id)
        live = lives.get(item)
        live_mine = live if live and live["role"] == role else None
        mk = lambda rid, score, facts, ev, advice=(): Signal(rid, run_id, item, role, score, facts, [e["event_id"] for e in ev][-max_refs:], list(advice))

        # R01: a tool that ran, or still runs, past its limit.
        slow = [e for e in tools if e["action"] != WAIT_ACTION and e["ms"] is not None
                and e["ms"] / 1000 > _tool_limit(cfg, e["action"]) and _age(now, e["occurred_at"]) <= RECENT_SLOW_TOOL.total_seconds()]
        in_flight = None
        if live_mine and live_mine["status"] == "working" and live_mine["since"] and live_mine["action"] != WAIT_ACTION:
            running_for = (now - live_mine["since"]).total_seconds()
            if running_for > _tool_limit(cfg, live_mine["action"]) and live_mine["since"] >= (parse_time(run["last_activity_at"]) or live_mine["since"]):
                in_flight = int(running_for)
        if slow or in_flight:
            facts = {"slow_calls": len(slow), "slowest_seconds": max([int(e["ms"] / 1000) for e in slow] or [0])}
            if in_flight:
                facts.update({"running_now_seconds": in_flight, "running_action": live_mine["action"]})
            signals.append(mk("R01", cfg.score("R01"), facts, slow, ["NOTIFY"]))

        # R02: the same call, the same result, again and again, with no progress in between.
        rt = rules["repeated_tool"]
        window_start = now - timedelta(seconds=int(rt["window_seconds"]))
        recent = [e for e in tools if e["in_hash"] and e["action"] not in rt["ignore_actions"]
                  and (parse_time(e["occurred_at"]) or now) >= window_start]
        by_input = defaultdict(list)
        for e in recent:
            by_input[e["in_hash"]].append(e)
        progressed = last_prog is not None and parse_time(last_prog) >= window_start
        for in_hash, group in by_input.items():
            if len(group) < int(rt["min_occurrences"]):
                continue
            results = {e["out_hash"] or ("err:" + (e["err_hash"] or "")) for e in group}
            if rt.get("require_unchanged_result", True) and len(results) != 1:
                continue
            if rt.get("require_no_progress", True) and progressed:
                continue
            signals.append(mk("R02", cfg.score("R02"), {"occurrences": len(group), "tool": group[0]["tool"],
                                                         "window_seconds": int(rt["window_seconds"]), "input": in_hash[:12]},
                              group, ["NOTIFY", "LIMIT_SAME_RETRY"]))
            break

        # R04: the same error since the last progress.
        re_cfg = rules["repeated_error"]
        errs = [e for e in tools if e["err_hash"] and (last_prog is None or e["occurred_at"] > last_prog)]
        by_err = defaultdict(list)
        for e in errs:
            by_err[(e["fpv"], e["err_hash"])].append(e)
        worst = max(by_err.values(), key=len, default=[])
        if len(worst) >= int(re_cfg["warning_count"]):
            high = len(worst) >= int(re_cfg["high_risk_count"])
            cls = worst[-1]["err_class"] or "unknown"
            signals.append(mk("R04", cfg.score("R04_high" if high else "R04"),
                              {"occurrences": len(worst), "error_class": cls, "tool": worst[-1]["tool"], "error": worst[-1]["err_hash"][:12]},
                              worst, [RETRY_ADVICE.get(cls, "REQUEST_HUMAN_REVIEW")]))

        if role == "office":
            continue

        # R05: busy but no checkpoint for a whole window (roles whose progress can be measured).
        np = rules["no_progress"]
        if role in np["roles"]:
            ref = max(filter(None, [run["started_at"], last_prog]))
            since_ref = [e for e in tools if e["occurred_at"] > ref]
            idle_for = _age(now, ref)
            if idle_for > int(np["window_seconds"]) and len(since_ref) >= int(np["min_tool_events"]):
                signals.append(mk("R05", cfg.score("R05"), {"last_progress_seconds_ago": int(idle_for),
                                                             "tool_calls_since": len(since_ref)}, since_ref, ["REQUEST_ATTENTION"]))

        # R11 / R06: nothing new from the run.
        quiet_for = _age(now, run["last_activity_at"])
        beat_age = (now - live_mine["beat"]).total_seconds() if live_mine and live_mine["beat"] else None
        stale_beat = beat_age is not None and beat_age > int(tl["monitor_heartbeat_stale_seconds"])
        if run["status"] == "RUNNING" and stale_beat and quiet_for > int(tl["monitor_heartbeat_stale_seconds"]):
            signals.append(mk("R11", cfg.score("R11"), {"heartbeat_age_seconds": int(beat_age), "quiet_seconds": int(quiet_for),
                                                         "meaning": "the huddle-board mod stopped reporting (session closed or mod not loaded)"},
                              evs[-1:], ["CHECK_SESSION"]))
        elif run["status"] == "RUNNING" and quiet_for > int(tl["unexpected_inactivity_seconds"]) and not in_flight:
            busy = live_mine is not None and live_mine["status"] == "working"
            if not busy:
                signals.append(mk("R06", cfg.score("R06"), {"quiet_seconds": int(quiet_for), "reason": "unknown"},
                                  evs[-1:], ["CHECK_AGENT"]))
        elif run["status"] == "WAITING" and quiet_for > int(tl["waiting_max_seconds"]):
            signals.append(mk("R06", cfg.score("R06_waiting"), {"waiting_seconds": int(quiet_for), "reason": "waiting for its own background work"},
                              evs[-1:], ["CHECK_BACKGROUND_TASK"]))

        # R08 (time budget): past what this role is expected to take.
        elapsed = _age(now, run["started_at"])
        if elapsed > cfg.expected_seconds(role):
            signals.append(mk("R08", cfg.score("R08_over_expected"), {"elapsed_seconds": int(elapsed),
                                                                       "expected_seconds": cfg.expected_seconds(role)}, [], ["NOTIFY"]))
    return signals


# --- incidents -----------------------------------------------------------------------------------

def apply_incidents(store: Store, cfg: Config, signals: list[Signal], now: datetime, result: ScanResult) -> None:
    now_s = iso(now)
    run_score = defaultdict(int)
    for s in signals:
        run_score[s.run_id] += s.score
    seen = set()
    for s in signals:
        total = min(100, run_score[s.run_id])
        level = cfg.level(total)
        advice = list(dict.fromkeys(s.advice + LEVEL_ADVICE[level]))
        seen.add((s.run_id, s.rule_id))
        cur = store.open_incident(s.run_id, s.rule_id)
        if cur is None:
            iid = store.next_incident_id()
            store.insert_incident({
                "incident_id": iid, "run_id": s.run_id, "item": s.item, "role": s.role, "rule_id": s.rule_id,
                "status": "open", "score": s.score, "run_score": total, "level": level,
                "detected_at": now_s, "last_seen_at": now_s, "resolved_at": None,
                "facts": s.facts, "evidence_refs": s.evidence, "recommended": advice,
                "policy_version": cfg.policy_version, "policy_hash": cfg.hash,
            })
            store.add_action(iid, "watchdog", "would:" + ",".join(advice), "not_enforced (shadow mode)", now_s)
            result.opened.append(iid)
        else:
            if LEVEL_ORDER[level] > LEVEL_ORDER.get(cur["level"], 0):
                store.add_action(cur["incident_id"], "watchdog", "would:" + ",".join(advice),
                                 f"not_enforced (shadow mode); level {cur['level']} -> {level}", now_s)
            store.update_incident(cur["incident_id"], score=s.score, run_score=total, level=level, last_seen_at=now_s,
                                  facts=s.facts, evidence_refs=s.evidence, recommended=advice)
    for inc in store.active_incidents():
        if (inc["run_id"], inc["rule_id"]) not in seen:
            store.update_incident(inc["incident_id"], status="resolved", resolved_at=now_s)
            store.add_action(inc["incident_id"], "watchdog", "resolve", "condition no longer holds", now_s)
            result.resolved.append(inc["incident_id"])
    result.active = len(store.active_incidents())


RULE_TEXT = {
    "R01": lambda f: (f"a tool still running after {f['running_now_seconds']}s ({f.get('running_action', '')})"
                      if f.get("running_now_seconds") else f"{f['slow_calls']} slow tool call(s), slowest {f['slowest_seconds']}s"),
    "R02": lambda f: f"the same {f['tool']} call {f['occurrences']}x in {f['window_seconds']}s with the same result",
    "R04": lambda f: f"the same error {f['occurrences']}x since the last progress ({f['error_class']})",
    "R05": lambda f: f"no progress for {f['last_progress_seconds_ago'] // 60} min over {f['tool_calls_since']} tool calls",
    "R06": lambda f: (f"waiting {f['waiting_seconds'] // 60} min for its own background work" if "waiting_seconds" in f
                      else f"no activity for {f['quiet_seconds'] // 60} min, reason unknown"),
    "R08": lambda f: f"running {f['elapsed_seconds'] // 60} min, expected {f['expected_seconds'] // 60} min",
    "R11": lambda f: f"no heartbeat from the huddle-board mod for {f['heartbeat_age_seconds']}s",
}


def describe(rule_id: str, facts: dict) -> str:
    try:
        return RULE_TEXT[rule_id](facts)
    except (KeyError, TypeError):
        return rule_id


def write_summary(store: Store, path: Path, now: datetime) -> None:
    """A small JSON the office brief reads (scripts/Office.psm1), so /huddle shows open incidents
    without starting Python. Written whole and then moved into place."""
    import json

    incidents = []
    for inc in sorted(store.active_incidents(), key=lambda r: (-r["run_score"], r["detected_at"])):
        incidents.append({
            "id": inc["incident_id"], "item": inc["item"], "role": inc["role"], "rule": inc["rule_id"],
            "level": inc["level"], "riskScore": inc["run_score"], "status": inc["status"],
            "text": describe(inc["rule_id"], json.loads(inc["facts"])),
        })
    data = {"mode": "shadow", "lastScanAt": iso(now), "incidents": incidents}
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=1), encoding="utf-8")
    tmp.replace(path)


def scan(store: Store, office: Path, cfg: Config, now: datetime) -> ScanResult:
    result = ScanResult()
    store.begin()
    try:
        store.record_policy(cfg.policy_version, cfg.hash, iso(now))
        ingest(store, office, cfg, now, result)
        _supersede(store)
        _lose_stale(store, cfg, now)
        progress_from_tests(store, office, now)
        signals = detect(store, office, cfg, now)
        apply_incidents(store, cfg, signals, now, result)
        store.set_meta("last_scan_at", iso(now))
        store.set_meta("last_scan_error", "")
        store.commit()
    except Exception as exc:
        store.rollback()
        store.set_meta("last_scan_error", f"{iso(now)} {type(exc).__name__}: {exc}"[:500])
        raise
    write_summary(store, store.path.parent / "summary.json", now)
    return result
