# huddle_watchdog

Agent runtime watchdog for the Huddle office, shadow mode (SPEC.md §3.16). Python 3.11+, standard
library only.

It reads what the `huddle-board` mod writes under `office/work/<id>/` (`events.jsonl`, `live.json`)
and the test runner's `test-runs/*.json`. It flags runs that look stuck: R01 tool timeout, R02
repeated call, R04 repeated error, R05 no progress, R06 unexpected quiet, R08 over the expected
time, R11 mod heartbeat lost. It writes only its own data folder (`%LOCALAPPDATA%\huddle-watchdog`,
or `HUDDLE_WATCHDOG_HOME`). It never blocks, stops or changes anything.

```powershell
pwsh -NoProfile -File scripts/watchdog.ps1 scan      # one pass
pwsh -NoProfile -File scripts/watchdog.ps1 watch     # a pass every 60 s
pwsh -NoProfile -File scripts/watchdog.ps1 report    # open incidents
pwsh -NoProfile -File scripts/watchdog.ps1 health
```

Thresholds: `config/default-rules.json`, overlaid by `rules.json` in the data folder.

Tests (from this folder): `py -3 -m unittest discover -s tests -v`
