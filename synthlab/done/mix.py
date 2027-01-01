"""The mix of kinds in what was made, and how the keep rule watches it (31
Dec 2026, Rishab).

Memory designs are to be 30 to 40% of the HARD designs and of the kept ones,
not more and not fewer, and the others spread over many different kinds. A
design is a memory design only when its property rests most directly on stored
entries or a queue's pointers and counts (leans_on.py asks GPT), not whenever
it holds a memory. The range is to be reached by making other kinds come out
HARD more often, not by making fewer HARD memory designs.

A change is judged by it once, on its two batches together: one batch has only
about ten HARD designs, too few to go by. It is dropped when it lands further
over 40%, or further under 30%, than the starting setup does, by more than 5
points of the kept designs or 10 of the HARD ones. The two sides are watched
apart: that the starting setup is far over is no reason to let a change go far
under. The starting setup is outside the range itself, so a plain limit would
drop every change.

The mix can also keep a change that does not get HARD up by 5 points: when HARD
on its two batches together is not lower than before, and the memory share of
the HARD designs is at least 15 points closer to the range (sprint.py). Its
second batch is paid for only when that share is at least 10 points closer in
the first (1 Jan 2027, Rishab), or about 80 in 100 changes that do nothing would
get one.
"""
import json
from collections import Counter
from functools import lru_cache
from pathlib import Path

import leans_on
import memory

LOW, HIGH = 0.30, 0.40
FURTHER = {"kept": 0.05, "hard": 0.10}
CLOSER = 0.15                   # what keeps a change that HARD alone does not
FIRST_CLOSER = 0.10             # and what its first batch must show for a second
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


SIDES = {"over 40%": lambda share: max(0.0, share - HIGH),
         "under 30%": lambda share: max(0.0, LOW - share)}


def outside(share):
    """How far a share is from the range, on whichever side."""
    return max(by(share) for by in SIDES.values())


def known(m):
    return all(m[w]["share"] is not None for w in FURTHER)


def too_far(now, start):
    """Why a mix is too far on either side, in words. [] when it is not."""
    return [f"memory designs are {now[w]['share']:.0%} of the {SAID[w]} ones, "
            f"further {side} (30 to 40% is wanted) than the starting setup's "
            f"{start[w]['share']:.0%} by more than {most * 100:.0f} points"
            for w, most in FURTHER.items() for side, by in SIDES.items()
            if by(now[w]["share"]) > by(start[w]["share"]) + most + 1e-9]


def verdict(now, start):
    """(why the mix of a change's two batches drops it, what else to say).
    `start`: the mix of the starting setup."""
    if not (known(now) and known(start)):
        return [], "not known: too few designs have an answer"
    return too_far(now, start), words(now)
