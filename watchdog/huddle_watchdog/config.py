"""Where the watchdog keeps its data, and the rules it runs with.

The rules come from config/default-rules.json in this package, overlaid with rules.json in the
data folder when that file exists. The data folder is outside the repository and outside every
worktree an agent writes in: %LOCALAPPDATA%\\huddle-watchdog, or HUDDLE_WATCHDOG_HOME.
"""

from __future__ import annotations

import copy
import hashlib
import json
import os
from pathlib import Path

PACKAGE_DIR = Path(__file__).resolve().parent
DEFAULT_RULES = PACKAGE_DIR.parent / "config" / "default-rules.json"
REPO_ROOT = PACKAGE_DIR.parent.parent


def data_home() -> Path:
    env = os.environ.get("HUDDLE_WATCHDOG_HOME")
    if env:
        return Path(env)
    base = os.environ.get("LOCALAPPDATA") or str(Path.home() / ".local" / "share")
    return Path(base) / "huddle-watchdog"


def default_office() -> Path:
    return REPO_ROOT / "office"


def _merge(base: dict, over: dict) -> dict:
    out = copy.deepcopy(base)
    for k, v in over.items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = _merge(out[k], v)
        else:
            out[k] = copy.deepcopy(v)
    return out


class Config:
    def __init__(self, data: dict):
        self.data = data
        text = json.dumps(data, sort_keys=True, ensure_ascii=False, separators=(",", ":"))
        self.hash = hashlib.sha256(text.encode("utf-8")).hexdigest()[:16]

    def __getitem__(self, key):
        return self.data[key]

    @property
    def policy_version(self) -> int:
        return int(self.data.get("policy_version", 1))

    @property
    def mode(self) -> str:
        return str(self.data.get("mode", "shadow"))

    def expected_seconds(self, role: str) -> int:
        table = self.data["time_limits"]["agent_expected_seconds"]
        return int(table.get(role, table.get("default", 3600)))

    def score(self, key: str) -> int:
        return int(self.data["scores"].get(key, 0))

    def level(self, score: int) -> str:
        for lv in sorted(self.data["levels"], key=lambda x: -x["min"]):
            if score >= lv["min"]:
                return lv["name"]
        return "NORMAL"


def load_config(home: Path | None = None, override: dict | None = None) -> Config:
    data = json.loads(DEFAULT_RULES.read_text(encoding="utf-8"))
    path = (home or data_home()) / "rules.json"
    if path.is_file():
        data = _merge(data, json.loads(path.read_text(encoding="utf-8-sig")))
    if override:
        data = _merge(data, override)
    if data.get("mode") != "shadow":
        # P1 has no enforcement: any other mode would claim control the watchdog does not have.
        raise ValueError(f"mode {data.get('mode')!r} is not supported yet; only 'shadow' (SPEC §3.16)")
    return Config(data)
