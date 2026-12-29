"""Do the facts leave the design itself unchanged? (28 Dec 2026)

A fact may only read the design. The shared fact rule (fact_rule.py) reads
a fact's text for that; this is the net under it, and it asks the tool
instead: yosys builds the design with and without the facts, and the two
must be the same design. It also reports a signal set from two places, with
or without facts: yosys then quietly picks one of the two, so a proof says
nothing about the design as written. Our pipeline ignored that warning
until 28 Dec 2026; one design it had accepted (weak_f9964e31732c, `done`
set in two always blocks) is in our current model's training set.

The warning alone is not enough. A fact that sets a signal nothing else
sets makes no clash, and neither need a write to a memory. So every signal
the plain design names is compared: what drives it, through all the unnamed
logic between, and its starting value. So are the memory writes, and every
statement that is not an assertion (assume, cover, a value the solver
picks). The comparison is made before yosys simplifies anything, because
simplifying can drop one of two clashing drivers before it is reported.

CouldNotCheck means yosys could not read the text or ran out of time. It is
no answer, and a caller must never accept a proof on it.
"""
from __future__ import annotations

import json
import re
import subprocess
import tempfile
from collections import Counter
from functools import lru_cache
from pathlib import Path

from .inject import split_invariants

TIMEOUT_S = 120

_TWICE = re.compile(r"multiple conflicting drivers for \S*?\\(\S+?)(?: \[\d+\])?:")
_NO_SUCH_BIT = re.compile(r"select out of bounds on signal `\\?(\S+?)'")
_SCRIPT = """read -formal design.sv
hierarchy -check -top {top}
proc -noopt
flatten
check
write_json design.json
write_rtlil design.il
"""
# parameters that hold a place in the text or a running number, not logic
_NOT_LOGIC = frozenset({"PORTID", "PRIORITY", "PRIORITY_MASK"})
_WRITES = ("$memwr", "$meminit")
_STATEMENTS = ("$check", "$assert", "$assume", "$cover", "$live", "$fair",
               "$any", "$all", "$initstate", "$print")


class CouldNotCheck(Exception):
    pass


class OutOfTime(CouldNotCheck):
    pass


def twice_in_log(log):
    """The signals a yosys or sby log says are set from two places."""
    return list(dict.fromkeys(_TWICE.findall(log)))


@lru_cache(maxsize=16)
def _build(text, top, timeout_s):
    """(signals set twice, netlist of `top`) as yosys builds the text."""
    with tempfile.TemporaryDirectory() as td:
        folder = Path(td)
        (folder / "design.sv").write_text(text)
        (folder / "build.ys").write_text(_SCRIPT.format(top=top))
        try:
            r = subprocess.run(["yosys", "build.ys"], cwd=folder,
                               capture_output=True, text=True,
                               errors="replace", timeout=timeout_s)
        except subprocess.TimeoutExpired:
            raise OutOfTime(f"yosys ran out of time ({timeout_s} s) "
                            "building the design") from None
        except FileNotFoundError:
            raise CouldNotCheck("yosys is not on PATH (activate hwtools)"
                                ) from None
        out = folder / "design.json"
        if r.returncode or not out.exists():
            said = (r.stderr or r.stdout).strip().splitlines()
            raise CouldNotCheck("yosys could not read the design: "
                                + (said[-1] if said else "no message")[:300])
        netlist = json.loads(out.read_text())["modules"][top]
        clashes = _clashes((folder / "design.il").read_text(),
                           netlist["cells"])
    # read by synthlab/done/checks.py: a fixed place past a signal's end
    netlist["no_such_bits"] = list(dict.fromkeys(
        _NO_SUCH_BIT.findall(r.stdout + r.stderr)))
    twice = twice_in_log(r.stdout + r.stderr)
    if twice:
        read = {b for c in netlist["cells"].values()
                for p, way in c.get("port_directions", {}).items()
                if way != "output" for b in c["connections"][p]}
        read |= {b for p in netlist["ports"].values()
                 if p["direction"] != "input" for b in p["bits"]}
        # a loop counter two blocks share is set twice and read by nothing
        twice = [n for n in twice if n not in netlist["netnames"]
                 or read.intersection(netlist["netnames"][n]["bits"])]
    twice += [n for n in clashes if n not in twice]
    return twice, netlist


# a name in a built design's text (yosys's own names hold the design's:
# `$1\\a[7:0]` is not `\\a`), with the places after it
_PART = re.compile(r"(?<![^\s{])([\\$]\S+)((?: \[[\d:]+\])*)")
_LEFT = r"(\{.*?\}|\S+(?: \[[\d:]+\])*) (.*)"
_JOIN = re.compile("  connect " + _LEFT)
_PORT = re.compile("    connect " + _LEFT)
_CELL = re.compile(r"  cell (\S+) (\S+)")
_WIRE = re.compile(r"  wire .*?\b(input|output|inout) .*?(\\\S+)$")


def _names(text):
    return {name for name, _ in _PART.findall(text)}


def _set_and_read(rtlil, cells):
    """What a built design's text says: [(what is set, what it is set from,
    is it a check or a memory, is it only a tie between wires)], the input
    ports, the output ports, and what the cells set that yosys found tied
    to a constant."""
    steps, inputs, outputs, tied, cell = [], [], set(), set(), None
    for line in rtlil.splitlines():
        m = _CELL.match(line)
        if m:
            built = cells[m.group(2).lstrip("\\")]
            ways = built.get("port_directions", {})
            cell = ["", "", m.group(1).startswith(_WRITES + _STATEMENTS), False]
        elif line == "  end" and cell:
            steps.append(tuple(cell))
            if any(b in ("0", "1") for p, way in ways.items()
                   if way == "output" for b in built["connections"][p]):
                tied |= _names(cell[0])
            cell = None
        elif cell and _PORT.match(line):
            port, wires = _PORT.match(line).groups()
            cell[ways.get(port.lstrip("\\")) == "input"] += " " + wires
        elif _JOIN.match(line):
            steps.append((*_JOIN.match(line).groups(), False, True))
        elif _WIRE.match(line):
            way, name = _WIRE.match(line).groups()
            if way == "input":      # a two-way pin is driven from outside too
                inputs.append(name)
            if way != "input":
                outputs.add(name)
    return steps, inputs, outputs, tied


def _clashes(rtlil, cells):
    """The named signals the design sets a bit of from two places, read from
    the built design's text. yosys's own warning words a clash with a
    constant without the name, and it gives none for two constants. A
    signal that feeds nothing but itself is left out: a loop counter that
    several blocks share."""
    steps, inputs, outputs, tied = _set_and_read(rtlil, cells)
    seen, twice = {}, []
    for left in [*inputs, *(left for left, *_ in steps)]:
        for name, places in _PART.findall(left):
            if name[0] == "$":
                continue
            ends = re.findall(r"\d+", places.rsplit("[", 1)[-1])
            low, high = (int(ends[-1]), int(ends[0])) if ends else (0, 1 << 30)
            have = seen.setdefault(name, [])
            if any(low <= h and l <= high for l, h in have):
                twice.append(name)
            have.append((low, high))
    grew = bool(tied)
    while grew:                     # every wire tied to those, by any name
        more = {n for left, right, _, tie in steps if tie
                for both in [_names(left) | _names(right)]
                if not tied.isdisjoint(both) for n in both} - tied
        tied |= more
        grew = bool(more)
    twice += sorted(n for n in tied if n[0] == "\\")
    return [n[1:] for n in dict.fromkeys(twice) if _is_read(n, steps, outputs)]


def _is_read(name, steps, outputs):
    """Does `name` reach an output, a check, a memory or another signal the
    design names?"""
    reached, grew = {name}, True
    while grew:
        grew = False
        for left, right, seen, _ in steps:
            if not reached.isdisjoint(_names(right)):
                new = _names(left) - reached
                if seen or any(n[0] == "\\" for n in new):
                    return True
                reached |= new
                grew = grew or bool(new)
    return name in outputs


def _memory(cell):
    """The memory a cell belongs to. yosys makes some itself, out of a big
    case, and their names hold a running number."""
    name = str(cell.get("parameters", {}).get("MEMID", "")).lstrip("\\")
    return "a lookup table" if "$" in name else name


def _named(netlist):
    """The signals the text names (yosys's own names hold a $)."""
    return {n: v for n, v in netlist["netnames"].items() if "$" not in n}


class _Shape:
    """What drives each named signal, written so that two builds of one
    design compare equal whatever numbers yosys gave its unnamed wires."""

    def __init__(self, netlist, names):
        self.cells = list(netlist["cells"].values())
        named = _named(netlist)
        self.called = {}                         # wire number -> its name
        for n in sorted(names):
            for i, bit in enumerate(named.get(n, {}).get("bits", ())):
                self.called.setdefault(bit, (n, i))
        self.drivers = {}                        # wire number -> its drivers
        for k, cell in enumerate(self.cells):
            for port, way in cell.get("port_directions", {}).items():
                if way != "input":
                    for i, bit in enumerate(cell["connections"][port]):
                        self.drivers.setdefault(bit, []).append((k, port, i))
        for port, p in netlist["ports"].items():
            if p["direction"] != "output":
                for i, bit in enumerate(p["bits"]):
                    self.drivers.setdefault(bit, []).append((None, port, i))
        self._cell, self._ids = {}, {}
        self.signals = {
            n: (named[n].get("attributes", {}).get("init"),
                tuple((self._short(b), self._driven_by(b))
                      for b in named[n]["bits"]))
            for n in sorted(names) if n in named}

    def _short(self, bit):
        return bit if isinstance(bit, str) else self.called.get(bit)

    def _driven_by(self, bit):
        return tuple(sorted(
            ((-1 if k is None else self._logic(k)), port, i)
            for k, port, i in self.drivers.get(bit, ())))

    def _inputs(self, k):
        cell = self.cells[k]
        ways = cell.get("port_directions", {})
        return [b for p in sorted(cell["connections"]) if ways.get(p) == "input"
                for b in cell["connections"][p]]

    def _logic(self, k):
        """A number for cell k: the same for two cells with the same type,
        settings and inputs, unnamed inputs followed back to named ones.
        Worked through with a list, since a chain can be thousands long."""
        todo = [k]
        while todo:
            c = todo[-1]
            if c in self._cell:
                todo.pop()
                continue
            self._cell.setdefault(("open", c), True)
            need = [d for b in self._inputs(c) if self._short(b) is None
                    for d, _, _ in self.drivers.get(b, ())
                    if d is not None and d not in self._cell
                    and ("open", d) not in self._cell]
            if need:
                todo += need
                continue
            self._cell[c] = self._sign(c)
            todo.pop()
        return self._cell[k]

    def _sign(self, c):
        cell = self.cells[c]
        params = tuple(sorted((p, _memory(cell) if p == "MEMID" else str(v))
                              for p, v in cell.get("parameters", {}).items()
                              if p not in _NOT_LOGIC))
        seen = tuple(
            self._short(b) or tuple(sorted(
                ((-1 if d is None else self._cell.get(d, "loop")), p, i)
                for d, p, i in self.drivers.get(b, ())) or ("free",))
            for b in self._inputs(c))
        # hash(), not the tuple itself, so a long chain stays small
        return hash((cell["type"], params, repr(seen)))

    def statements(self):
        """Memory writes by memory, and every statement but assertions."""
        writes, others = Counter(), Counter()
        for k, cell in enumerate(self.cells):
            kind, params = cell["type"], cell.get("parameters", {})
            if kind.startswith(_WRITES):
                writes[(_memory(cell), self._logic(k))] += 1
            elif kind.startswith(_STATEMENTS):
                flavor = str(params.get("FLAVOR", kind)).strip()
                if flavor not in ("assert", "$assert"):
                    others[(flavor, self._logic(k))] += 1
        return writes, others


def set_twice(source, top, timeout_s=TIMEOUT_S):
    """Which signals the design sets from two places, in words, or None."""
    twice = _build(source, top, timeout_s)[0]
    return _twice_words(twice) if twice else None


def _twice_words(names):
    more = f" and {len(names) - 3} more" if len(names) > 3 else ""
    return ("sets " + ", ".join(f"`{n}`" for n in names[:3]) + more
            + " from two places")


def problem(source, with_facts, top, timeout_s=TIMEOUT_S):
    """Why the text with the facts is not the same design as the text
    without them, or None when it is and no signal is set from two places.
    Raises CouldNotCheck when yosys cannot say."""
    twice, plain = _build(source, top, timeout_s)
    if twice:
        return f"the design itself {_twice_words(twice)}"
    twice, full = _build(with_facts, top, timeout_s)
    names = frozenset(_named(plain))
    a, b = _Shape(plain, names), _Shape(full, names)
    changed = sorted(n for n in names if a.signals[n] != b.signals.get(n))
    # the comparison first: once two signals are joined, yosys may name
    # either of them in its warning
    if changed:
        return ("the facts change what sets "
                + ", ".join(f"`{n}`" for n in changed[:3])
                + (f" and {len(changed) - 3} more" if len(changed) > 3
                   else ""))
    if twice:
        return f"with the facts, the design {_twice_words(twice)}"
    (writes, others), (writes2, others2) = a.statements(), b.statements()
    if writes != writes2:
        mems = {m for m, _ in (writes2 - writes) + (writes - writes2)}
        return ("the facts write to memory "
                + ", ".join(f"`{m}`" for m in sorted(mems)))
    if others != others2:
        kinds = {k for k, _ in (others2 - others) + (others - others2)}
        return ("the facts add a statement that is not an assertion: "
                + ", ".join(sorted(kinds)))
    return None


# (design, top) -> sets of facts found to change nothing. Each fact is an
# assertion of its own, so part of such a set changes nothing either;
# trimming an answer asks about dozens of parts of one set.
_clean = {}


def design_problem(text, top, timeout_s=TIMEOUT_S):
    """What is wrong with the text a checker is about to rule on, or None:
    with facts put in by inject_invariants, the comparison with the design
    as it was before them; without, only whether it sets a signal twice."""
    split = split_invariants(text)
    if split is None:
        words = set_twice(text, top, timeout_s)
        return f"the design itself {words}" if words else None
    plain, facts = split[0], frozenset(split[1])
    if any(facts <= seen for seen in _clean.get((plain, top), ())):
        return None
    why = problem(plain, text, top, timeout_s)
    if why is None:
        if len(_clean) > 512:
            _clean.clear()
        _clean[(plain, top)] = [*_clean.get((plain, top), ()), facts]
    return why
