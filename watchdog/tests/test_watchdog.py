"""Watchdog rules on fixture offices with a fixed clock (SPEC §3.16; spec T01–T22 where P1 covers them).

Run from watchdog/:  py -3 -m unittest discover -s tests -v
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import sqlite3
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

from huddle_watchdog import engine, source
from huddle_watchdog.cli import health, main
from huddle_watchdog.config import load_config
from huddle_watchdog.store import Store

T0 = datetime(2026, 12, 21, 6, 0, 0, tzinfo=timezone.utc)


def h(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()


def at(seconds: float) -> str:
    return source.iso(T0 + timedelta(seconds=seconds))


class Office:
    """A throwaway office/work tree the way the huddle-board mod writes it."""

    def __init__(self, root: Path):
        self.root = root
        (root / "work").mkdir(parents=True)

    def item(self, item: str) -> Path:
        d = self.root / "work" / item
        d.mkdir(exist_ok=True)
        return d

    def log(self, item: str, *events: dict) -> None:
        with (self.item(item) / "events.jsonl").open("a", encoding="utf-8") as f:
            for e in events:
                f.write(json.dumps({"item": item, **e}, ensure_ascii=False) + "\n")

    def live(self, item: str, **kw) -> None:
        (self.item(item) / "live.json").write_text(json.dumps(kw), encoding="utf-8")

    def test_record(self, item: str, name: str, finished: float, status: str, tests: int, new_failures: int, skipped: int = 0, tier="fast"):
        d = self.item(item) / "test-runs"
        d.mkdir(exist_ok=True)
        rec = {"tier": tier, "head": name[:8], "finishedAt": at(finished), "status": status, "cached": False,
               "parts": [{"name": "p", "status": status, "junit": {"tests": tests, "failed": new_failures, "skipped": skipped}}],
               "vsBaseline": {"failedParts": [] if status == "passed" else [{"name": "p", "newFailures": [f"t{i}" for i in range(new_failures)]}]}}
        (d / f"{name}-{tier}.json").write_text(json.dumps(rec), encoding="utf-8")


def spawn(t, agent="ag1", role="builder"):
    return {"ts": at(t), "role": role, "agentId": agent, "kind": "spawn", "summary": "x"}


def tool(t, agent="ag1", role="builder", tool="Read", action="閱讀", ok=True, ms=100, inp="a", out="r", err=None, cls=None):
    e = {"ts": at(t), "role": role, "agentId": agent, "kind": "tool", "tool": tool, "action": action, "target": "t", "ok": ok, "ms": ms,
         "fpv": 1, "inHash": h(tool + inp)}
    if err is None:
        e["outHash"] = h(out)
    else:
        e["errHash"] = h(err)
        e["errClass"] = cls or "unknown"
        e["ok"] = False
    return e


def done(t, agent="ag1", role="builder", ok=True):
    return {"ts": at(t), "role": role, "agentId": agent, "kind": "done", "ok": ok, "ms": 1, "summary": "s"}


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="wd-test-"))
        self.office = Office(self.tmp / "office")
        self.cfg = load_config(self.tmp / "home")
        self.store = Store(self.tmp / "home" / "watchdog.db")

    def tearDown(self):
        self.store.close()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def scan(self, seconds: float):
        return engine.scan(self.store, self.office.root, self.cfg, T0 + timedelta(seconds=seconds))

    def rules(self) -> set[str]:
        return {r["rule_id"] for r in self.store.active_incidents()}


class RepeatedTool(Base):
    def test_t01_same_call_same_result_is_flagged(self):
        self.office.log("a-1", spawn(0), *[tool(10 + i * 20) for i in range(5)])
        self.scan(120)
        self.assertIn("R02", self.rules())
        inc = [r for r in self.store.active_incidents() if r["rule_id"] == "R02"][0]
        self.assertEqual(len(json.loads(inc["evidence_refs"])), 5)
        self.assertEqual(json.loads(inc["facts"])["occurrences"], 5)

    def test_t02_changing_result_is_not_a_loop(self):
        self.office.log("a-1", spawn(0), *[tool(10 + i * 20, out=f"r{i}") for i in range(6)])
        self.scan(150)
        self.assertNotIn("R02", self.rules())

    def test_t02_progress_in_the_window_suppresses_it(self):
        self.office.log("a-1", spawn(0), *[tool(10 + i * 20) for i in range(5)],
                        tool(110, tool="Bash", action="commit", inp="git commit"))
        self.scan(120)
        self.assertNotIn("R02", self.rules())

    def test_waiting_polls_are_not_counted(self):
        self.office.log("a-1", spawn(0), *[tool(10 + i * 20, tool="Bash", action="等待", inp="sleep") for i in range(8)])
        self.scan(170)
        self.assertNotIn("R02", self.rules())

    def test_it_clears_once_the_window_passes(self):
        self.office.log("a-1", spawn(0), *[tool(10 + i * 20) for i in range(5)])
        self.scan(120)
        self.assertIn("R02", self.rules())
        self.office.log("a-1", tool(500, inp="other"))
        self.scan(520)
        self.assertNotIn("R02", self.rules())
        closed = self.store.incidents(include_closed=True)
        self.assertTrue(any(r["rule_id"] == "R02" and r["status"] == "resolved" for r in closed))


class RepeatedError(Base):
    def test_t05_same_error_escalates(self):
        self.office.log("a-1", spawn(0), *[tool(10 + i * 30, tool="Bash", action="執行", inp=f"c{i}", err="E1", cls="assertion") for i in range(3)])
        self.scan(100)
        inc = [r for r in self.store.active_incidents() if r["rule_id"] == "R04"][0]
        self.assertEqual(inc["score"], self.cfg.score("R04"))
        self.assertIn("LIMIT_SAME_RETRY", json.loads(inc["recommended"]))
        self.office.log("a-1", *[tool(200 + i * 30, tool="Bash", action="執行", inp=f"d{i}", err="E1", cls="assertion") for i in range(2)])
        self.scan(300)
        inc = [r for r in self.store.active_incidents() if r["rule_id"] == "R04"][0]
        self.assertEqual(inc["score"], self.cfg.score("R04_high"))
        self.assertEqual(json.loads(inc["facts"])["occurrences"], 5)

    def test_t06_different_errors_are_not_merged(self):
        self.office.log("a-1", spawn(0), tool(10, err="E1"), tool(20, err="E2"), tool(30, err="E3"), tool(40, err="E1"))
        self.scan(60)
        self.assertNotIn("R04", self.rules())

    def test_progress_starts_the_count_again(self):
        self.office.log("a-1", spawn(0), tool(10, err="E1"), tool(20, err="E1"),
                        tool(30, tool="Bash", action="commit", inp="git commit"), tool(40, err="E1"), tool(50, err="E1"))
        self.scan(60)
        self.assertNotIn("R04", self.rules())

    def test_auth_errors_ask_for_a_person_not_a_retry(self):
        self.office.log("a-1", spawn(0), *[tool(10 + i, err="401", cls="auth", inp=f"x{i}") for i in range(3)])
        self.scan(30)
        inc = [r for r in self.store.active_incidents() if r["rule_id"] == "R04"][0]
        self.assertIn("REQUEST_HUMAN_REVIEW", json.loads(inc["recommended"]))


class TimeAndProgress(Base):
    def test_r01_slow_tool_and_tool_still_running(self):
        self.office.log("a-1", spawn(0), tool(400, tool="Bash", action="執行", ms=350_000))
        self.scan(410)
        self.assertIn("R01", self.rules())
        # A test run gets the longer limit.
        self.office.log("b-2", spawn(0, agent="ag2"), tool(400, agent="ag2", tool="Bash", action="測試中", ms=350_000))
        self.scan(420)
        self.assertEqual({r["item"] for r in self.store.active_incidents() if r["rule_id"] == "R01"}, {"a-1"})
        # Still running now, as live.json says.
        self.office.live("b-2", role="builder", status="working", action="執行", since=at(500), beat=at(1000))
        self.scan(1000)
        r01 = [r for r in self.store.active_incidents() if r["rule_id"] == "R01" and r["item"] == "b-2"][0]
        self.assertEqual(json.loads(r01["facts"])["running_now_seconds"], 500)

    def test_t07_long_test_run_with_progress_is_not_flagged_as_stuck(self):
        evs = [spawn(0)] + [tool(60 * i, inp=f"f{i}", out=f"o{i}") for i in range(1, 50)]
        self.office.log("a-1", *evs)
        self.office.test_record("a-1", "aaaa0001", 1000, "failed", 100, 3)
        self.office.test_record("a-1", "aaaa0002", 2500, "failed", 100, 1)
        self.office.live("a-1", role="builder", status="working", action="測試中", since=at(2940), beat=at(3000))
        self.scan(3000)
        self.assertNotIn("R05", self.rules())
        self.assertNotIn("R06", self.rules())
        self.assertNotIn("R01", self.rules())

    def test_r05_busy_without_progress(self):
        evs = [spawn(0)] + [tool(60 * i, inp=f"f{i}", out=f"o{i}") for i in range(1, 50)]
        self.office.log("a-1", *evs)
        self.office.live("a-1", role="builder", status="working", action="閱讀", since=at(2940), beat=at(3000))
        self.scan(3000)
        self.assertIn("R05", self.rules())

    def test_t20_fewer_tests_is_not_progress(self):
        evs = [spawn(0)] + [tool(60 * i, inp=f"f{i}", out=f"o{i}") for i in range(1, 50)]
        self.office.log("a-1", *evs)
        self.office.test_record("a-1", "aaaa0001", 1000, "failed", 100, 3)
        self.office.test_record("a-1", "aaaa0002", 2500, "passed", 60, 0)
        self.office.test_record("a-1", "aaaa0003", 2600, "failed", 100, 1, skipped=20)
        self.office.live("a-1", role="builder", status="working", action="閱讀", since=at(2940), beat=at(3000))
        self.scan(3000)
        self.assertIn("R05", self.rules())
        self.assertIsNone(self.store.last_progress("ag1"))

    def test_t09_unexpected_inactivity_and_t08_waiting(self):
        self.office.log("a-1", spawn(0), tool(10))
        self.office.live("a-1", role="builder", status="idle", action="", since=at(10), beat=at(1000))
        self.scan(1000)
        r06 = [r for r in self.store.active_incidents() if r["rule_id"] == "R06"][0]
        self.assertEqual(json.loads(r06["facts"])["reason"], "unknown")
        # A turn that ended to wait for its own background work is WAITING, not inactive.
        self.office.log("b-2", spawn(0, agent="ag2"), tool(10, agent="ag2"), {"ts": at(20), "role": "builder", "agentId": "ag2", "kind": "pause", "ms": 1})
        self.office.live("b-2", role="builder", status="waiting", action="等背景工作", since=at(20), beat=at(1000))
        self.scan(1000)
        self.assertEqual(self.store.run("ag2")["status"], "WAITING")
        self.assertFalse([r for r in self.store.active_incidents() if r["run_id"] == "ag2"])
        self.scan(20 + 7300)
        self.assertEqual(json.loads([r for r in self.store.active_incidents() if r["run_id"] == "ag2" and r["rule_id"] == "R06"][0]["facts"])["reason"],
                         "waiting for its own background work")

    def test_r11_mod_stopped_reporting(self):
        self.office.log("a-1", spawn(0), tool(10))
        self.office.live("a-1", role="builder", status="working", action="閱讀", since=at(5), beat=at(20))
        self.scan(400)
        self.assertIn("R11", self.rules())
        self.assertNotIn("R06", self.rules())

    def test_r08_over_expected_time(self):
        self.office.log("a-1", spawn(0, role="security", agent="s1"), tool(1700, role="security", agent="s1"))
        self.office.live("a-1", role="security", status="working", action="閱讀", since=at(1790), beat=at(1900))
        self.scan(1900)
        self.assertIn("R08", self.rules())


class Lifecycle(Base):
    def test_done_ends_the_run_and_resolves_its_incidents(self):
        self.office.log("a-1", spawn(0), *[tool(10 + i * 20) for i in range(5)])
        self.scan(120)
        self.assertIn("R02", self.rules())
        self.office.log("a-1", done(130))
        self.scan(140)
        self.assertEqual(self.store.run("ag1")["status"], "COMPLETED")
        self.assertEqual(self.rules(), set())

    def test_t11_parallel_agents_keep_their_own_runs(self):
        self.office.log("a-1", spawn(0), *[tool(10 + i * 20) for i in range(5)])
        self.office.log("b-2", spawn(0, agent="ag2"), *[tool(10 + i * 20, agent="ag2", out=f"x{i}") for i in range(5)])
        self.scan(120)
        self.assertEqual({(r["item"], r["rule_id"]) for r in self.store.active_incidents()}, {("a-1", "R02")})
        self.assertEqual(self.store.db.execute("SELECT COUNT(*) FROM events WHERE run_id='ag2'").fetchone()[0], 6)

    def test_t12_duplicate_and_out_of_order_lines(self):
        a, b, c = spawn(0), tool(10), done(20)
        self.office.log("a-1", c, a, b, b)
        self.scan(30)
        run = self.store.run("ag1")
        self.assertEqual(run["status"], "COMPLETED")
        self.assertEqual(self.store.db.execute("SELECT COUNT(*) FROM events").fetchone()[0], 3)
        # The file is rewritten shorter (purged and started again): read from the top, nothing counted twice.
        (self.office.item("a-1") / "events.jsonl").write_text(json.dumps({"item": "a-1", **a}) + "\n", encoding="utf-8")
        r = self.scan(40)
        self.assertEqual(r.ingested, 0)

    def test_a_second_scan_reads_only_new_lines(self):
        self.office.log("a-1", spawn(0), tool(10))
        self.assertEqual(self.scan(20).ingested, 2)
        self.assertEqual(self.scan(25).ingested, 0)
        self.office.log("a-1", tool(30, inp="b"))
        self.assertEqual(self.scan(35).ingested, 1)

    def test_a_partial_last_line_waits_for_its_newline(self):
        self.office.log("a-1", spawn(0))
        with (self.office.item("a-1") / "events.jsonl").open("a", encoding="utf-8") as f:
            f.write(json.dumps({"item": "a-1", **tool(10)})[:30])
        self.assertEqual(self.scan(20).ingested, 1)

    def test_superseded_and_lost_runs(self):
        self.office.log("a-1", spawn(0), tool(10), spawn(100, agent="ag2"), tool(110, agent="ag2"))
        self.scan(120)
        self.assertEqual(self.store.run("ag1")["status"], "SUPERSEDED")
        self.scan(110 + 14401)
        self.assertEqual(self.store.run("ag2")["status"], "LOST")

    def test_t15_shadow_mode_records_what_it_would_do(self):
        self.office.log("a-1", spawn(0), *[tool(10 + i * 20) for i in range(5)])
        self.scan(120)
        inc = [r for r in self.store.active_incidents() if r["rule_id"] == "R02"][0]
        acts = self.store.actions_of(inc["incident_id"])
        self.assertEqual(len(acts), 1)
        self.assertTrue(acts[0]["action_type"].startswith("would:"))
        self.assertIn("not_enforced", acts[0]["result"])
        with self.assertRaises(ValueError):
            load_config(self.tmp / "home", {"mode": "enforce"})

    def test_t13_a_failed_scan_keeps_what_was_committed(self):
        self.office.log("a-1", spawn(0), tool(10))
        self.scan(20)
        orig = engine.detect
        engine.detect = lambda *a, **k: (_ for _ in ()).throw(RuntimeError("boom"))
        try:
            self.office.log("a-1", tool(30, inp="b"))
            with self.assertRaises(RuntimeError):
                self.scan(40)
        finally:
            engine.detect = orig
        self.assertEqual(self.store.db.execute("SELECT COUNT(*) FROM events").fetchone()[0], 2)
        self.assertIn("boom", self.store.get_meta("last_scan_error"))
        self.assertEqual(health(self.cfg, self.store, self.office.root, T0 + timedelta(seconds=41))["status"], "error")
        self.assertEqual(self.scan(50).ingested, 1)
        self.assertEqual(health(self.cfg, self.store, self.office.root, T0 + timedelta(seconds=51))["status"], "ok")


class Safety(Base):
    def test_t16_no_raw_text_reaches_the_store(self):
        secret = "ghp_supersecrettoken123"
        e = tool(10, tool="Bash", action="執行", inp="x")
        e["target"] = f"curl -H 'Authorization: Bearer {secret}'"
        e["command"] = secret
        self.office.log("a-1", spawn(0), e)
        self.scan(20)
        self.store.close()
        raw = (self.tmp / "home" / "watchdog.db").read_bytes()
        self.store = Store(self.tmp / "home" / "watchdog.db")
        self.assertNotIn(secret.encode(), raw)
        self.assertNotIn(b"Authorization", raw)

    def test_t19_odd_paths_and_bad_lines_are_skipped(self):
        bad = self.office.root / "work" / "bad name!"
        bad.mkdir()
        (bad / "events.jsonl").write_text(json.dumps({"item": "bad name!", **spawn(0)}) + "\n", encoding="utf-8")
        self.office.log("a-1", spawn(0))
        with (self.office.item("a-1") / "events.jsonl").open("a", encoding="utf-8") as f:
            f.write("not json\n")
            f.write(json.dumps({"ts": "yesterday", "role": "builder", "kind": "tool"}) + "\n")
            f.write(json.dumps({"ts": at(1), "role": "hacker", "kind": "tool"}) + "\n")
            f.write(json.dumps({"item": "other", **tool(2)}) + "\n")
        r = self.scan(10)
        self.assertEqual(r.ingested, 1)
        cfg = load_config(self.tmp / "home", {"limits": {"max_events_file_bytes": 10}})
        self.office.log("a-1", tool(20))
        r = engine.scan(self.store, self.office.root, cfg, T0 + timedelta(seconds=30))
        self.assertTrue(r.warnings)

    def test_t22_purge_keeps_evidence_of_open_work(self):
        self.office.log("a-1", spawn(0), tool(10), done(20))
        self.office.log("b-2", spawn(0, agent="ag2"), tool(10, agent="ag2"))
        self.scan(30)
        n = self.store.purge_before(at(10 ** 6))
        self.assertEqual(n, 3)
        self.assertEqual(self.store.db.execute("SELECT COUNT(*) FROM events WHERE run_id='ag2'").fetchone()[0], 2)


class Summary(Base):
    def test_summary_names_every_rule_in_words(self):
        self.office.log("a-1", spawn(0), *[tool(5800 + i * 20) for i in range(5)],
                        *[tool(5800 + i, tool="Bash", action="執行", inp=f"c{i}", err="E", cls="syntax") for i in range(3)],
                        tool(5900, tool="Bash", action="執行", ms=400_000, inp="slow"))
        self.office.log("b-2", spawn(0, agent="ag2"), *[tool(60 * i, agent="ag2", inp=f"f{i}", out=f"o{i}") for i in range(1, 50)])
        self.office.live("b-2", role="builder", status="working", action="執行", since=at(3000), beat=at(3000))
        self.office.log("c-3", spawn(0, agent="ag3"), tool(10, agent="ag3"))
        self.office.live("c-3", role="builder", status="working", action="閱讀", since=at(5), beat=at(20))
        self.office.log("d-4", spawn(0, agent="ag4"), tool(10, agent="ag4"))
        self.scan(6000)
        data = json.loads((self.tmp / "home" / "summary.json").read_text(encoding="utf-8"))
        rules = {i["rule"] for i in data["incidents"]}
        self.assertTrue({"R01", "R02", "R04", "R05", "R06", "R08", "R11"} <= rules, rules)
        for i in data["incidents"]:
            self.assertNotEqual(i["text"], i["rule"], i)
        self.assertEqual(data["incidents"][0]["riskScore"], max(i["riskScore"] for i in data["incidents"]))


class Cli(Base):
    def test_scan_report_ack_health(self):
        self.office.log("a-1", spawn(0), *[tool(10 + i * 20) for i in range(5)])
        base = ["--office", str(self.office.root), "--home", str(self.tmp / "home")]
        self.store.close()
        self.assertEqual(main(base + ["scan", "--now", at(120)]), 0)
        self.assertEqual(main(base + ["report", "--now", at(121)]), 0)
        self.assertEqual(main(base + ["ack", "INC-00001", "--note", "seen", "--now", at(122)]), 0)
        self.assertEqual(main(base + ["ack", "INC-00001", "--now", at(123)]), 1)
        self.assertEqual(main(base + ["health", "--json", "--now", at(124)]), 0)
        self.assertEqual(main(base + ["runs", "--json", "--now", at(125)]), 0)
        self.store = Store(self.tmp / "home" / "watchdog.db")
        self.assertEqual(self.store.incident("INC-00001")["status"], "acknowledged")


if __name__ == "__main__":
    unittest.main()
