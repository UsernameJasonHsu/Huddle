"""Agent Runtime Watchdog for the Huddle office (SPEC §3.16).

Reads what the huddle-board mod logs under office/work/ and flags runs that look stuck: tools that
run too long, the same call or error over and over, no progress, no activity. Shadow mode only: it
records and reports, it never blocks, stops or changes anything in the office.
"""

__version__ = "0.1.0"
