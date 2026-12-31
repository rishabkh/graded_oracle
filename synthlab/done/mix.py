"""The mix of kinds in what was made, and how the keep rule watches it (31
Dec 2026, Rishab).

Memory designs are to be 30 to 40% of the HARD designs and of the kept ones,
never more, and the others spread over many different kinds. A design is a
memory design when its proof mainly leans on stored entries or on a queue's
pointers and counts (leans_on.py asks GPT), not whenever it holds a memory.
The range is to be reached by making other kinds come out HARD more often, not
by making fewer HARD memory designs.

A change is judged by it once, on its two batches together: one batch has only
about ten HARD designs, too few to go by. It is dropped when it lands further
outside the range than the starting setup does, by more than 5 points of the
kept designs or 10 of the HARD ones. The starting setup is outside the range
itself, so a plain limit would drop every change.
"""
import json
from collections import Counter
from functools import lru_cache
from pathlib import Path

import leans_on
import memory

LOW, HIGH = 0.30, 0.40
FURTHER = {"kept": 0.05, "hard": 0.10}
ANSWERED = 0.9                  # of the designs, for a share to be known
SAID = {"kept": "kept", "hard": "HARD"}
SHOWN = {"memory": "storage blocks"}    # the family, not what a proof leans on


@lru_cache(maxsize=1)
def _groups():
    c = json.loads(memory.CATALOG.read_text())
    of_area = {a["id"]: a["group"] for a in c["areas"]}
    return {k["name"].strip(): of_area.get(k["category"]) for k in c["kinds"]}


def family(construct):
    """The family of hardware a kind belongs to, by our own catalog."""
    if memory.kind_is_memory(construct):
        return "memory"
    text = (construct or "").strip()
    return _groups().get(text.split(":", 1)[0].strip()) \
        or _groups().get(text) or "other"


def _designs(root, runs, scores):
    """Every kept design of these runs: {hard, leans_on, kind, start}, the
    kind being that of the start it grew from."""
    answers, out = leans_on.known(root), []
    for run in runs:
        rows = {r["id"]: r for r in leans_on._rows(
            Path(root) / "synthlab/batches" / run / "designs.jsonl")}
        for i, s in scores[run].get("designs", {}).items():
            start = i
            while (rows.get(start) or {}).get("parent") in rows:
                start = rows[start]["parent"]
            out.append({"hard": s["hard"], "leans_on": answers.get(i),
                        "start": start, "kind": (rows.get(start) or {}).get(
                            "construct")})
    return out


def _count(rows):
    said = [r["leans_on"] for r in rows if r["leans_on"]]
    known = rows and len(said) >= ANSWERED * len(rows)
    families = Counter(family(r["kind"]) for r in rows)
    return {"designs": len(rows), "answered": len(said),
            "memory": said.count("memory"),
            "share": round(said.count("memory") / len(said), 4)
            if known else None,
            "kinds": len({r["kind"] for r in rows}),
            "biggest": list(max(families.items(), key=lambda f: (f[1], f[0]))
                            ) if rows else None,
            "most_from_one_start": max(Counter(
                r["start"] for r in rows).values(), default=0)}


def of(root, runs, scores):
    """The mix of all designs of these runs together."""
    rows = _designs(root, runs, scores)
    return {"kept": _count(rows),
            "hard": _count([r for r in rows if r["hard"]])}


def words(m):
    def share(which):
        x = m[which]
        if x["share"] is None:
            return f"{SAID[which]} not known yet" if x["designs"] else \
                f"none {SAID[which]}"
        return f"{x['memory']} of {x['answered']} {SAID[which]} " \
               f"({x['share']:.0%})"

    def spread(which):
        x = m[which]
        if not x["designs"]:
            return ""
        name, n = x["biggest"]
        return (f"; the {SAID[which]} ones began as {x['kinds']} kinds, "
                f"{n / x['designs']:.0%} of them {SHOWN.get(name, name)}, and "
                f"at most {x['most_from_one_start']} grew from one start")
    return f"memory {share('hard')}, {share('kept')}" + spread("hard") \
        + spread("kept")


def outside(share):
    """How far a share is from the range, 0 inside it."""
    return max(0.0, LOW - share, share - HIGH)


def verdict(now, start):
    """(why the mix of a change's two batches drops it, what else to say).
    `start`: the mix of the starting setup."""
    if any(m[w]["share"] is None for m in (now, start) for w in FURTHER):
        return [], "not known: too few designs have an answer"
    why = []
    for w, most in FURTHER.items():
        is_, was = now[w]["share"], start[w]["share"]
        if outside(is_) > outside(was) + most + 1e-9:
            why.append(f"memory designs are {is_:.0%} of the {SAID[w]} ones, "
                       f"further from 30 to 40% than the starting setup's "
                       f"{was:.0%} by more than {most * 100:.0f} points")
    return why, words(now)
