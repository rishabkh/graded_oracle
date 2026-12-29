"""Rule 5c's second comparison (28 Dec 2026): the logic behind each
property, and nothing else.

The text comparison (initiator/likeness.py) looks at whole designs, so a
copy with a big unused block added looks new. Here yosys builds the design,
and each property is followed back through everything it depends on, however
far. That logic is written as a set of small shapes: a step of logic, what
feeds it, what feeds that, three steps deep, with every name, number and
width left out. Two properties are as alike as the share of shapes they have
in common, out of all the shapes in both.

Measured on the 340 pilot designs: a renamed copy with other sizes scores
1.0, and no two of the 254 starting designs score more than 0.64.

A design is new when at least one of its properties is less than 80% alike
to every property already kept. If it also carries copied ones, its new
properties must not be provable without facts on their own, or an easy
property about an unused block would hide a copy again.
"""
from __future__ import annotations

import hashlib
import json
import re
import sys
from functools import lru_cache
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import checks                                                    # noqa: E402
from checks import BUILD_S, TOO_ALIKE, CouldNotCheck, Result, _build  # noqa: E402

DEEP = 3
_SPAN = re.compile(r"design\.sv:(\d+)\.(\d+)-(\d+)\.(\d+)")
# how a step is clocked is the same in every design, so it tells nothing
_CLOCKING = ("CLK", "TRG")


def _short(value):
    return hashlib.sha256(repr(value).encode()).hexdigest()[:12]


def _feeders(cells, netlist):
    """For each cell, [(input, the cells that feed it, what else does)]."""
    drives, writes = {}, {}
    for k, c in enumerate(cells):
        if c["type"].startswith(("$memwr", "$meminit")):
            writes.setdefault(c["parameters"]["MEMID"], set()).add(k)
        for p, way in c.get("port_directions", {}).items():
            if way != "input":
                for b in c["connections"][p]:
                    drives.setdefault(b, set()).add(k)
    outside = {b for p in netlist["ports"].values()
               if p["direction"] != "output" for b in p["bits"]}
    out = []
    for c in cells:
        mine = []
        for p, way in sorted(c.get("port_directions", {}).items()):
            if way != "input" or p in _CLOCKING:
                continue
            fed, else_ = set(), set()
            for b in c["connections"][p]:
                if isinstance(b, str):
                    else_.add("a number")
                elif b in drives:
                    fed |= drives[b]
                else:
                    else_.add("an input" if b in outside else "nothing")
            mine.append((p, fed, else_))
        if c["type"].startswith("$memrd"):
            mine.append(("the memory",
                         writes.get(c["parameters"]["MEMID"], set()), set()))
        out.append(mine)
    return out


def _is_property(cell):
    return cell["type"] == "$assert" or (
        cell["type"] == "$check"
        and str(cell["parameters"].get("FLAVOR", "")).strip() == "assert")


@lru_cache(maxsize=64)
def _properties(text, top):
    """[((first line, column, last line, column), its shapes)] for each
    assertion in the text, in order. One written in a loop, or in a module
    used twice, is one property."""
    netlist = _build(text, top, BUILD_S)[1]
    cells = list(netlist["cells"].values())
    feeders = _feeders(cells, netlist)
    shape = [c["type"] for c in cells]
    for _ in range(DEEP - 1):
        shape = [_short((c["type"], [
            (p, sorted({shape[j] for j in fed} | else_))
            for p, fed, else_ in feeders[k]])) for k, c in enumerate(cells)]
    found = {}
    for k, c in enumerate(cells):
        if not _is_property(c):
            continue
        spans = [tuple(map(int, m)) for m in
                 _SPAN.findall(c.get("attributes", {}).get("src", ""))]
        behind, todo = set(), [k]
        while todo:
            j = todo.pop()
            if j not in behind:
                behind.add(j)
                todo += [i for _, fed, _ in feeders[j] for i in fed]
        found.setdefault(spans[0] if spans else (0, k, 0, 0), set()).update(
            shape[j] for j in behind)
    return [(span, frozenset(found[span])) for span in sorted(found)]


def shapes(text, top):
    """The shapes behind each property, one set per property."""
    return [s for _, s in _properties(text, top)]


def write(sets):
    return json.dumps([sorted(s) for s in sets])


def read(text):
    return [frozenset(s) for s in json.loads(text)]


def alike(a, b):
    return len(a & b) / len(a | b) if a and b else 0.0


def without(text, spans):
    """The text with the assertions at these places asking nothing, or None
    when one of them is not where yosys says."""
    lines = text.split("\n")
    starts = [0]
    for l in lines:
        starts.append(starts[-1] + len(l) + 1)
    for l1, c1, l2, c2 in sorted(spans, reverse=True):
        if not 0 < l1 <= l2 <= len(lines):
            return None
        a, b = starts[l1 - 1] + c1 - 1, starts[l2 - 1] + c2 - 1
        m = re.fullmatch(r"(?:\w+\s*:\s*)?(assert(?:\s+property)?)\b.*",
                         text[a:b], re.S)
        if not m:
            return None
        text = text[:a] + m.group(1) + " (1'b1)" + text[b:]
    return text


def new_logic(row, pool, work):
    """`pool`: {id: the shapes of its properties} of every design kept so
    far."""
    text = row["verilog"].replace("\t", " ")
    try:
        mine = _properties(text, row["top_module"])
    except CouldNotCheck as exc:
        return Result(None, str(exc))
    if not mine:
        return Result(False, "it has no property to look at")
    best = [max(((alike(s, other), i) for i, sets in pool.items()
                 for other in sets), default=(0.0, None)) for _, s in mine]
    share, closest = max(best, key=lambda b: b[0])
    old = [span for (span, _), (v, _) in zip(mine, best) if v >= TOO_ALIKE]
    numbers = {"properties": len(mine), "new_properties": len(mine) - len(old),
               "closest_logic": closest,
               "closest_logic_share": round(share, 4),
               "closest_for_each_property": [[i, round(v, 4)]
                                             for v, i in best],
               "logic_compared_with": len(pool)}
    if len(old) == len(mine):
        return Result(False, "every property rests on logic already kept: "
                      f"{share:.0%} alike to {closest}", numbers)
    if not old:
        return Result(True, numbers=numbers)
    rest = without(text, old)
    if rest is None:
        return Result(None, "its copied properties could not be set aside",
                      numbers)
    alone = checks.needs_facts(dict(row, verilog=rest), work)
    logs = {"new_properties_without_facts": log
            for log in alone.logs.values()}
    if alone.ok is not True:
        return Result(alone.ok, "its other properties are copies "
                      f"({share:.0%} alike to {closest}), and its new ones: "
                      + alone.why, numbers, logs)
    return Result(True, numbers=numbers, logs=logs)
