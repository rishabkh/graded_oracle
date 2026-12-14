"""Logs written one JSON line at a time and read back when a run starts
again (extender/prover_readings.py, initiator/model_tries.py; 14 Dec 2026).

A run killed while writing can leave half a line at the end of its log. A
rerun skips that line and says so - the design or try it was about is
simply run again - and never rewrites it: before adding to the log, the
rerun ends the half line, so the next line written is a line of its own.
"""
import json
from pathlib import Path


def read_log(path):
    """(rows, unreadable): every line of the log that reads, in order, and
    how many lines did not. A missing log is an empty one."""
    path = Path(path)
    if not path.exists():
        return [], 0
    rows, unreadable = [], 0
    for line in path.read_text().splitlines():
        if not line.strip():
            continue
        try:
            rows.append(json.loads(line))
        except json.JSONDecodeError:
            unreadable += 1
    return rows, unreadable


def unreadable_note(path, unreadable):
    return (f"{path}: {unreadable} line(s) could not be read (cut short "
            "when a run stopped?); skipped, so what they were about is run "
            "again")


def start_on_a_fresh_line(path):
    """Before adding to a log: if its last line was cut short, end it with a
    newline, so the next line written stands on its own."""
    path = Path(path)
    if not path.exists() or path.stat().st_size == 0:
        return
    with open(path, "rb") as fh:
        fh.seek(-1, 2)
        last = fh.read(1)
    if last != b"\n":
        with open(path, "a") as fh:
            fh.write("\n")
