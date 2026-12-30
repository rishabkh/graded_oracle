"""The checks behind DEFINITION.md, one function per rule (28 Dec 2026).

Each gives a Result. ok is True (the rule holds), False (it does not, and
the tool showed it) or None (no answer: a crash, a time-out, a text the
tool cannot read). Only True ever counts towards HARD, so a check that
broke can never make a design look hard. `logs` holds the full log of
every tool run behind the answer, with its command and job file, and
`numbers` what goes into summary.json.

score.py runs them in order, cheapest first, and pdr last.
"""
from __future__ import annotations

import hashlib
import json
import math
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
for _p in (ROOT, ROOT / "training", ROOT / "initiator", ROOT / "extender"):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))
from build_corpus import extract_asserts                          # noqa: E402
from catalog_kinds import _names, held_out_lists                 # noqa: E402
from likeness import jaccard, windows                            # noqa: E402
from one_step import prove, prove_true                           # noqa: E402
from oracle.fact_rule import _code_tokens, writers                # noqa: E402
from oracle.inject import (InjectionError, _mask_comments,        # noqa: E402
                           inject_invariants, strip_assertions)
from oracle.same_design import (CouldNotCheck, _build, _named,   # noqa: E402
                                problem, set_twice)
from oracle.sby import PDR_ENGINE, make_sby_text                    # noqa: E402
from prover_readings import SETUNDEF, XZ_TEXT                    # noqa: E402
from trim_answers import trim                                    # noqa: E402

MAX_LINES = 1500
TOO_ALIKE = 0.8
MIN_FACTS = 3
STEPS_BACK = 24
RUN_CYCLES = 30
SLOW_CYCLES = 300       # a full buffer of 64 places, a wait of 256 cycles
REGISTER_SHARE = 0.8
BUILD_S = 600           # yosys needs up to 4 minutes for our slowest designs
BUSY_S = 300
PDR_SEEDS = (1, 2, 3)   # pdr is asked again with each of these...
PDR_AGAIN = 3           # ...for a third of the main try's time
STEADY_S = 100
NAMES_S = 60            # only to say which registers never change
# the proof that the property and the facts keep an output still: from any
# state in which they held for 3 cycles. It takes a second or two.
HELD_CYCLES, HELD_S = 3, 60
OUT_OF_TIME = 8         # what sby ends with when its time is up


@dataclass
class Result:
    ok: bool | None
    why: str = ""
    numbers: dict = field(default_factory=dict)
    logs: dict = field(default_factory=dict)


def _folder(work, name):
    Path(work).mkdir(parents=True, exist_ok=True)
    return Path(tempfile.mkdtemp(dir=work, prefix=f"{name}_"))


def _read(path):
    return path.read_text(errors="replace") if path.exists() else ""


def _run_log(folder, facts=None, trace=None):
    """One sby run in full: the command, its job file, the facts it was
    given, what sby said, and the counterexample if there was one."""
    parts = ["$ sby -f job.sby", "--- job.sby", _read(folder / "job.sby")]
    if facts is not None:
        parts += [f"--- facts given ({len(facts)})", *facts]
    design = folder / "design.sv"
    if design.exists():
        parts.append("--- design.sv as checked, sha256 "
                     + hashlib.sha256(design.read_bytes()).hexdigest())
    parts += ["--- sby's log", _read(folder / "job" / "logfile.txt")
              or _read(folder / "sby_stdout.txt"),
              _read(folder / "sby_stderr.txt")]
    if trace:
        parts += ["--- counterexample", trace]
    return "\n".join(parts)


# --- rules 1, 2 and 4: the proof -------------------------------------------

def proven(row, work):
    """Rule 1, and the spare facts: every fact and the property pass the
    1-step check, then the facts it does not need go, longest first, and
    what is left passes it again."""
    facts = list(row["invariants"])
    if not facts:
        return Result(False, "it has no facts")
    whole = prove_true(row, facts, work, name="all_facts")
    logs = {"proven_with_every_fact_given": _run_log(
        Path(work) / whole["proof_dir"], facts, whole["trace"])}
    if whole["tier"] != "PROVEN":
        no_answer = whole["tier"] in ("TIMEOUT", "ERROR")
        return Result(None if no_answer else False,
                      f"with all its facts the 1-step check says "
                      f"{whole['tier']}" + (f" ({whole['detail']})"[:400]
                                            if whole["detail"] else ""),
                      logs=logs)
    got = trim(row, facts, work)
    if got["status"] != "passes":
        return Result(None, "the spare facts could not be taken out: the "
                            f"1-step check said {got['full']}", logs=logs)
    kept = got["kept"]
    again = prove_true(row, kept, work, name="its_facts")
    logs["proven_with_its_facts"] = _run_log(
        Path(work) / again["proof_dir"], kept, again["trace"])
    numbers = {"facts": kept, "removed": got["dropped"],
               "drops_with_no_answer": got["undecided_drops"]}
    if again["tier"] != "PROVEN":
        return Result(None, "without its spare facts the 1-step check says "
                            f"{again['tier']}", numbers, logs)
    return Result(True, numbers=numbers, logs=logs)


def _must_fail(row, facts, work, name, depth, what):
    """These facts must not be enough, shown by a real counterexample."""
    got = prove(row, facts, work, depth=depth, name=name)
    log = _run_log(Path(work) / got["proof_dir"], facts, got["trace"])
    if got["tier"] == "INDUCTIVE":
        return False, f"{what} it is still proven", log
    if got["tier"] == "NOT_INDUCTIVE" and got["trace"]:
        return True, "", log
    return None, f"{what} the check gave no answer ({got['tier']})", log


def needs_facts(row, work):
    """Rule 2: with no facts, k-induction fails at 24 steps back."""
    ok, why, log = _must_fail(row, [], work, "no_facts", STEPS_BACK,
                              f"with no facts, at {STEPS_BACK} steps back,")
    return Result(ok, why, {"steps_back": STEPS_BACK},
                  {"without_facts": log})


def different_facts(facts):
    """How many facts are left when those that differ only in their numbers
    count once: `a[7:0] == e[7:0]` and `a[15:8] == e[15:8]` are one fact in
    two pieces. Reported, not a rule of DEFINITION.md."""
    return len({re.sub(r"\d+", "0", re.sub(r"\s+", "", re.sub(
        r"\d+\s*'[sS]?[bodhBODH]\s*[0-9a-fA-F_]+", "0", f)))
        for f in facts})


def each_fact_needed(row, facts, work):
    """Rule 4: at least 3 facts, and each one needed."""
    if len(facts) < MIN_FACTS:
        return Result(False, f"it needs {len(facts)} fact"
                             f"{'' if len(facts) == 1 else 's'}, and at "
                             f"least {MIN_FACTS} are asked for",
                      {"facts_needed": len(facts),
                       "different_facts": different_facts(facts)})
    logs, spare, unknown = {}, [], []
    for i, fact in enumerate(facts):
        ok, why, log = _must_fail(row, facts[:i] + facts[i + 1:], work,
                                  f"without_{i}", 1,
                                  f"without fact {i + 1} (`{fact}`)")
        logs[f"without_fact_{i + 1:02d}"] = log
        if ok is not True:
            (spare if ok is False else unknown).append(why)
    bad = spare or unknown
    return Result(False if spare else None if unknown else True,
                  "; ".join(bad[:3]),
                  {"facts_needed": len(facts),
                   "different_facts": different_facts(facts)}, logs)


def needs_a_new_fact(row, parents_facts, work):
    """Rule 4 for a grown design: its parents' facts are not enough. A
    parent's fact may no longer fit the grown design (a signal is gone) or
    no longer hold; such a fact is taken out and the rest are tried again,
    until the rest prove the property or the property itself breaks. Every
    set left over is the largest that can still work, so when the property
    breaks, no choice among the parents' facts would have been enough."""
    left, gone, broken = list(dict.fromkeys(parents_facts)), [], []
    while True:
        got = prove_true(row, left, work, name="parents_facts")
        log = _run_log(Path(work) / got["proof_dir"], left, got["trace"])
        numbers = {"parent_facts": len(set(parents_facts)),
                   "parent_facts_that_do_not_fit": gone,
                   "parent_facts_that_no_longer_hold": broken}
        logs = {"with_only_the_parents_facts": log}
        fact = got["fact"]
        if got["tier"] == "PROVEN":
            return Result(False, "its parents' facts alone prove it",
                          numbers, logs)
        if fact is not None and fact in left and got["tier"] in (
                "BAD_FACT", "FALSE", "NOT_INDUCTIVE"):
            left.remove(fact)
            (gone if got["tier"] == "BAD_FACT" else broken).append(fact)
            continue
        if got["tier"] == "NOT_INDUCTIVE" and got["trace"]:
            if gone:
                # a renamed register makes its parent's fact unreadable, not
                # untrue, so this shows nothing about needing a new one
                return Result(None, "its parents' facts could not all be "
                              "tried: it has no signal for "
                              + ", ".join(f"`{f}`" for f in gone[:3]),
                              numbers, logs)
            return Result(True, numbers=numbers, logs=logs)
        return Result(None, "with only its parents' facts the check gave no "
                            f"answer ({got['tier']})", numbers, logs)


# --- rule 3: pdr -----------------------------------------------------------

_CRASH = re.compile(r"bad_alloc|out of memory|cannot allocate|segmentation "
                    r"fault|core dumped|returncode=-?[1-9]|\bERROR\b", re.I)
_PROVED = re.compile(r"engine_0: .*Property proved")
_BROKEN = re.compile(r"engine_0: .*(?:was asserted in frame|"
                     r"Status returned by engine: FAIL)")


def seconds_of(text):
    """A processor time as ps writes it: 3:26.82, 00:01:05, 1-02:00:00."""
    days, _, rest = text.rpartition("-")
    total = 0.0
    for part in rest.split(":"):
        total = total * 60 + float(part)
    return total + 86400 * int(days or 0)


def _pdr_worked_s(sby_pid):
    """Processor seconds used so far by the pdr this sby started, or None
    when it is not running."""
    # one -o each: Linux reads "pid=,ppid=" as one column with a long name
    r = subprocess.run(["ps", "-Aww", "-o", "pid=", "-o", "ppid=", "-o",
                        "time=", "-o", "command="],
                       capture_output=True, text=True, errors="replace")
    rows = [l.split(None, 3) for l in r.stdout.splitlines()]
    rows = [(int(p), int(pp), t, c) for p, pp, t, c in
            (x for x in rows if len(x) == 4)]
    ours, grew = {sby_pid}, True
    while grew:
        more = {p for p, pp, *_ in rows if pp in ours} - ours
        ours |= more
        grew = bool(more)
    # any word: the Linux bundle starts a tool through its own loader
    used = [seconds_of(t) for p, _, t, c in rows if p in ours
            and "yosys-abc" in [w.rsplit("/", 1)[-1] for w in c.split()]]
    return max(used) if used else None


def patience_s(limit_s):
    """How long one pdr check may take in all: reading a big design takes
    minutes, and that time is not pdr's."""
    return 900 + 3 * limit_s


def _stop(proc):
    """sby ends the programs it started when it is told to stop."""
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(proc.pid, sig)
            proc.wait(20)
            return
        except ProcessLookupError:
            return
        except subprocess.TimeoutExpired:
            continue


def _run_pdr(folder, top, limit_s, extra, seed=None):
    """(sby's exit code or None, pdr's own seconds, why the run was ended by
    us or None). pdr is stopped once it has worked for `limit_s` seconds of
    processor time: sby's own time limit also runs while yosys reads the
    design and while other programs hold the machine, and that made big
    designs look hard."""
    total = patience_s(limit_s)
    (folder / "job.sby").write_text(make_sby_text(
        "design.sv", top, "prove", 20, total + 60,
        PDR_ENGINE + (f" -S {seed}" if seed else ""), script_extra=extra))
    worked, begun = 0.0, time.monotonic()
    with open(folder / "sby_stdout.txt", "w") as out, \
            open(folder / "sby_stderr.txt", "w") as err:
        proc = subprocess.Popen(["sby", "-f", "job.sby"], cwd=folder,
                                stdout=out, stderr=err, start_new_session=True)
        try:
            while True:
                try:
                    return proc.wait(0.5), worked, None
                except subprocess.TimeoutExpired:
                    pass
                worked = max(worked, _pdr_worked_s(proc.pid) or 0.0)
                if worked >= limit_s:
                    return None, worked, (f"after {worked:.1f} s of its own "
                                          "processor time pdr had no answer")
                if time.monotonic() - begun > total:
                    return None, worked, (f"after {total} s in all, pdr had "
                                          f"worked only {worked:.1f} s")
        finally:
            if proc.poll() is None:
                _stop(proc)


def too_hard_for_pdr(row, work, limit_s):
    """Rule 3: pdr, on the design with no facts, has no answer after
    working on it for `limit_s` seconds. Luck plays a part: on one design of
    ours it needed 2 seconds in most runs and more than 60 in others, on the
    very same file. So it is asked 3 more times, a third of the time each,
    with other starting numbers, and an answer in any of them counts."""
    got = _ask_pdr(row, work, limit_s)
    again = []
    for seed in PDR_SEEDS if got.ok else ():
        more = _ask_pdr(row, work, limit_s // PDR_AGAIN or 1, seed)
        got.logs[f"pdr_again_{seed}"] = more.logs["pdr"]
        again.append(more.numbers["pdr_seconds"])
        got = Result(more.ok, more.why and f"{more.why}, asked again with "
                     f"starting number {seed}", got.numbers, got.logs)
        if got.ok is not True:
            break
    got.numbers["pdr_again_seconds"] = again
    return got


def _ask_pdr(row, work, limit_s, seed=None):
    extra = ()
    while True:
        folder = _folder(work, "pdr")
        (folder / "design.sv").write_text(row["verilog"])
        begun = time.monotonic()
        rc, worked, ended = _run_pdr(folder, row["top_module"], limit_s, extra,
                                     seed)
        log = _read(folder / "job" / "logfile.txt")
        said = "\n".join([log, _read(folder / "sby_stdout.txt"),
                          _read(folder / "sby_stderr.txt")])
        numbers = {"pdr_limit_s": limit_s, "pdr_seconds": round(worked, 1),
                   "pdr_wall_s": round(time.monotonic() - begun, 1),
                   "pdr_rc": rc, "undefined_bits_set_free": bool(extra),
                   "cores": os.cpu_count(),
                   "machine_load": round(os.getloadavg()[0], 1)}
        logs = {"pdr": _run_log(folder) + (
            f"\n--- stopped by the checker: {ended}\n" if ended else "")}
        if rc == 0 or _PROVED.search(said):
            return Result(False, "pdr proves it", numbers, logs)
        if rc == 2 or _BROKEN.search(said):
            return Result(False, "pdr finds a run that breaks the property",
                          numbers, logs)
        if not extra and XZ_TEXT in said:
            extra = SETUNDEF
            continue
        if ended is None or _CRASH.search(said):
            return Result(None, f"pdr did not run to its limit (sby ended "
                                f"with {rc})", numbers, logs)
        if worked < limit_s:
            return Result(None, f"pdr never got its {limit_s} s: {ended}",
                          numbers, logs)
        return Result(True, numbers=numbers, logs=logs)


# --- rule 5a: a 30-cycle run changes things --------------------------------

_BUSY_SCRIPT = """read_json design.json
chformal -assert -cover -live -fair -remove
read -formal watch.sv
prep -flatten -top watch
setundef -undriven -init -zero
select -set clocked t:$check r:TRG_ENABLE=1 %i
async2sync
chformal -assume -early @clocked %ci2
"""
# the same, but what the design asserts now holds instead of being dropped
_HOLDS_SCRIPT = _BUSY_SCRIPT.replace(
    "chformal -assert -cover -live -fair -remove",
    "chformal -cover -live -fair -remove\nchformal -assert2assume")
# abc's own run cannot be read back when an array is read past its end (the
# value there has no name), so for abc that value is 0
_NO_LOOSE_ENDS = """memory_map
setundef -undriven -zero
setundef -zero
"""
_FLOPS = re.compile(r"\$(?:dff|adff|sdff|aldff|dffsr|dlatch|ff|sr)\w*$")


_LOOKS = ("$check", "$assert", "$assume", "$cover", "$live", "$fair")


def _used(netlist):
    """The wires some output or some check depends on, however far back: a
    loop counter, or a register added only to look busy, is not there."""
    cells = list(netlist["cells"].values())
    sets, writes = {}, {}
    for k, cell in enumerate(cells):
        mem = cell.get("parameters", {}).get("MEMID")
        if cell["type"].startswith("$memwr"):
            writes.setdefault(mem, []).append(k)
        for p, way in cell.get("port_directions", {}).items():
            if way != "input":
                for b in cell["connections"][p]:
                    sets.setdefault(b, []).append(k)
    used, seen = set(), set()
    todo = [b for p in netlist["ports"].values() if p["direction"] != "input"
            for b in p["bits"]]
    cells_to_read = [k for k, c in enumerate(cells)
                     if c["type"].startswith(_LOOKS)]
    while todo or cells_to_read:
        while cells_to_read:
            k = cells_to_read.pop()
            if k in seen:
                continue
            seen.add(k)
            cell = cells[k]
            if cell["type"].startswith("$memrd"):
                cells_to_read += writes.get(cell["parameters"]["MEMID"], ())
            todo += [b for p, way in cell.get("port_directions", {}).items()
                     if way == "input" for b in cell["connections"][p]]
        while todo:
            b = todo.pop()
            if b not in used:
                used.add(b)
                cells_to_read += sets.get(b, ())
    return used


def _registers(netlist):
    """{name: its bits} for every register the design's text names and
    something uses. An array is one register, as it is in the text, also
    when yosys splits it into one per place (`m[0]`, `m[1]`, ...)."""
    named = {n: [b for b in v["bits"] if isinstance(b, int)]
             for n, v in _named(netlist).items()}
    holds = {}
    for n in sorted(named):
        for b in named[n]:
            holds.setdefault(b, []).append(n)
    used, out = _used(netlist), {}
    for cell in netlist["cells"].values():
        if not _FLOPS.match(cell["type"]):
            continue
        q = [b for b in cell["connections"]["Q"] if isinstance(b, int)]
        # several names can hold these bits (a wire made of two registers):
        # the register's own is the smallest that holds them all
        names = [n for n in holds.get(q[0], ()) if set(q) <= set(named[n])
                 ] if q else []
        if not names:
            continue
        name = min(names, key=lambda n: (len(named[n]), n))
        if used.intersection(named[name]):
            whole = re.sub(r"(\[\d+\])+$", "", name)
            have = out.setdefault(whole, [])
            have += [b for b in named[name] if b not in set(have)]
    return out


def _writes(netlist):
    """{memory: [(enable bits, data bits)]} for memories something writes,
    and the memories that start with values."""
    writes, filled = {}, set()
    for cell in netlist["cells"].values():
        name = str(cell.get("parameters", {}).get("MEMID", "")).lstrip("\\")
        if cell["type"].startswith("$meminit"):
            filled.add(name)
        elif cell["type"].startswith("$memwr"):
            c = cell["connections"]
            writes.setdefault(name, []).append((c["EN"], c["DATA"]))
    return writes, filled


def _steady_inputs(ports, clock, clocks):
    """The wrapper's lines that drive the inputs from inside: each one-bit
    input stays low, stays high, follows a made-up bit, or is high now and
    then, whichever the solver picks for the whole run; wider ones carry
    made-up values. A buffer fills when its sender keeps sending and its
    receiver keeps still, and with so little left to choose the solver
    finds that quickly."""
    out = ["    reg [31:0] made_up = 32'h1;",
           f"    always @(posedge \\{clock} ) made_up <= {{made_up[30:0], "
           "made_up[31] ^ made_up[21] ^ made_up[1] ^ made_up[0]};"]
    for k, (p, v) in enumerate(ports.items()):
        n = len(v["bits"])
        if v["direction"] != "input" or v["bits"][0] in clocks:
            continue
        if n > 1:
            out.append(f"    wire [{n - 1}:0] \\{p} = {{{n // 32 + 1}"
                       f"{{made_up}}}} >> {k % 32};")
            continue
        out.append(f"    wire [1:0] way__{k} = $anyconst;\n"
                   f"    wire [0:0] \\{p} = way__{k} == 2'd0 ? 1'b0 : "
                   f"way__{k} == 2'd1 ? 1'b1 : way__{k} == 2'd2 ? "
                   f"made_up[{k % 32}] : made_up[4:0] == 5'd{k % 32};")
    return out


# what a wrapper asks the solver for
ALL_AT_ONCE, REGISTERS, ONE_BY_ONE = "all", "registers", "one by one"


def _watch(netlist, goal, steady=False):
    """(design.json, watch.sv, what is watched, how many are outputs, how
    many registers must change). The design gets one more output for each
    thing watched, and the wrapper remembers which of them have changed.
    `goal`: one run that changes everything asked for, one that changes
    enough registers, each thing in a run of its own, or, given a number,
    only that thing."""
    netlist = json.loads(json.dumps(netlist))
    del netlist["no_such_bits"]
    ports, wires, moved, items = netlist["ports"], [], [], []
    args = [f".\\{p} (\\{p} )" for p, v in ports.items()
            if v["direction"] == "input"]
    clocks = {c["connections"].get("CLK", [None])[0]
              for c in netlist["cells"].values()} - {None}
    clock = next((p for p, v in ports.items() if v["direction"] == "input"
                  and v["bits"][0] in clocks), None)
    inputs = [f"input wire [{len(v['bits']) - 1}:0] \\{p} "
              for p, v in ports.items() if v["direction"] == "input"
              and (v["bits"][0] in clocks or not steady)]
    driven = _steady_inputs(ports, clock, clocks) if steady else []
    outputs = {p: v["bits"] for p, v in ports.items()
               if v["direction"] != "input"}
    count = 0

    def tap(bits):
        nonlocal count
        name = f"watch__{count}"
        count += 1
        ports[name] = {"direction": "output", "bits": bits}
        netlist["netnames"][name] = {"hide_name": 0, "bits": bits,
                                     "attributes": {}}
        wires.append(f"    wire [{len(bits) - 1}:0] {name};")
        args.append(f".{name}({name})")
        return name

    def step(bits):
        w = tap(bits)
        wires.append(f"    reg [{len(bits) - 1}:0] {w}_was = 0;\n"
                     f"    always @(posedge \\{clock} ) {w}_was <= {w};")
        return f"later && {w} != {w}_was"

    registers = _registers(netlist)
    writes, filled = _writes(netlist)
    for name, bits in outputs.items():
        items.append(f"output `{name}`")
        moved.append(step(bits))
    for name, bits in sorted(registers.items()):
        items.append(f"register `{name}`")
        moved.append(step(bits))
    for name, ways in sorted(writes.items()):
        # everything starts at 0, so writing 0 changes nothing
        items.append(f"memory `{name}`")
        moved.append(" || ".join(
            f"|{tap(en)}" if name in filled else f"|({tap(en)} & {tap(data)})"
            for en, data in ways))
    n, first = len(items), len(outputs)
    need = math.ceil(REGISTER_SHARE * (n - first))
    enough = f"registers >= {need}"
    fixed = set(_set_to_a_number(netlist))
    must = [f"moved[{i}]" for i, p in enumerate(outputs) if p not in fixed]
    if goal == ONE_BY_ONE:
        asks = [f"cover (moved[{i}])" for i in range(n)]
    elif goal in (ALL_AT_ONCE, REGISTERS):
        asks = [f"cover ({' && '.join([*must, enough])})"
                if goal == ALL_AT_ONCE else f"cover ({enough})"]
    else:
        asks = [f"assert (!moved[{goal}])"]
    sv = "\n".join([
        "module watch (" + ", ".join(inputs) + ");",
        *driven, *wires,
        "    reg later = 1'b0;",
        f"    reg [{n - 1}:0] seen = 0;",
        f"    wire [{n - 1}:0] now, moved = seen | now;",
        f"    always @(posedge \\{clock} ) begin later <= 1'b1; "
        "seen <= moved; end",
        *(f"    assign now[{i}] = {m};  // {items[i]}"
          for i, m in enumerate(moved)),
        "    integer k; reg [31:0] registers;",
        "    always @(*) begin registers = 0;",
        f"        for (k = {first}; k < {n}; k = k + 1) "
        "registers = registers + moved[k]; end",
        *(f"    always @(*) {a};" for a in asks),
        f"    TOP_MODULE dut ({', '.join(args)});",
        "endmodule", ""])
    return netlist, sv, items, first, need, clock


def _set_to_a_number(netlist):
    """The outputs the design's text sets to a plain number. Nothing is
    simplified before this is read, so an output that logic holds still
    (`go && 1'b0`), or a register nothing changes, is not one."""
    return [p for p, v in netlist["ports"].items()
            if v["direction"] != "input"
            and all(b in ("0", "1") for b in v["bits"])]


def _ask_solver(row, netlist, work, goal, options, engine, limit_s,
                steady=False, script=_BUSY_SCRIPT):
    top = row["top_module"]
    netlist, sv, items, first, need, clock = _watch(netlist, goal, steady)
    td = _folder(work, "busy")
    (td / "design.json").write_text(json.dumps({"modules": {top: netlist}}))
    (td / "watch.sv").write_text(sv.replace("TOP_MODULE", f"\\{top} "))
    (td / "job.sby").write_text(
        f"[options]\n{options}\ntimeout {limit_s}\n\n"
        f"[engines]\n{engine}\n\n[script]\n{script}"
        f"{_NO_LOOSE_ENDS if engine.startswith('abc') else ''}\n"
        "[files]\ndesign.json\nwatch.sv\n")
    try:
        r = subprocess.run(["sby", "-f", "job.sby"], cwd=td, text=True,
                           capture_output=True, errors="replace",
                           timeout=limit_s * 1.5 + 10)
        rc, out, err = r.returncode, r.stdout, r.stderr
    except subprocess.TimeoutExpired:
        rc, out, err = None, "", "sby hung and was stopped"
    (td / "sby_stdout.txt").write_text(out)
    (td / "sby_stderr.txt").write_text(err)
    log = _run_log(td) + "\n--- watch.sv\n" + _read(td / "watch.sv")
    return rc, _read(td / "job" / "logfile.txt"), log, td, items, first, need


def _cover(row, netlist, work, goal, limit_s=BUSY_S):
    """A run of at most 30 cycles, looked for among all the allowed ones."""
    return _ask_solver(row, netlist, work, goal,
                       f"mode cover\ndepth {RUN_CYCLES + 1}",
                       "smtbmc yices", limit_s)


_AT = re.compile(r"asserted in frame (\d+)")
# what abc says when nothing with a memory of the past is left to look at:
# the output is one value whatever the inputs do
_ONE_VALUE = "Does not work for combinational networks"


def _slow_output(row, netlist, work, i):
    """(the cycle in which output `i` changes in the run that was found, or
    False when no run of 300 cycles changes it, or None for no answer; the
    log). First with steady inputs, which is quick; a no is only taken from
    the search over every allowed input."""
    logs = []
    for steady, limit_s in ((True, STEADY_S), (False, BUSY_S)):
        rc, said, log, *_ = _ask_solver(
            row, netlist, work, i, f"mode bmc\ndepth {SLOW_CYCLES + 1}",
            "abc bmc3", limit_s, steady)
        logs.append(log)
        at = _AT.search(said)
        if rc == 2 and at:
            return int(at.group(1)), "\n\n".join(logs)
        if _ONE_VALUE in said:
            return False, "\n\n".join(logs)
    return (False if rc == 0 else None), "\n\n".join(logs)


def _held_still(row, work, i):
    """(does output `i` never change whenever the property and the design's
    facts hold; the log). A proof, not a search: only a finished one says
    yes. Rule 1 has shown that they do hold."""
    facts = list(row.get("invariants", ()))
    try:
        text = inject_invariants(row["verilog"], row["top_module"], facts
                                 ).text
        netlist = _build(text, row["top_module"], BUILD_S)[1]
    except (InjectionError, CouldNotCheck) as exc:
        return False, f"the design with its facts could not be read: {exc}"
    rc, _, log, *_ = _ask_solver(row, netlist, work, i,
                                 f"mode prove\ndepth {HELD_CYCLES}",
                                 "smtbmc yices", HELD_S, script=_HOLDS_SCRIPT)
    return rc == 0, "\n".join([f"--- facts given ({len(facts)})", *facts, log])


def _last_moved(td, n):
    """Which things had changed by the end of the run sby found."""
    vcds = sorted((td / "job").rglob("trace*.vcd"))
    if not vcds:
        return None
    text = _read(vcds[0])
    m = re.search(r"\$var \w+ \d+ (\S+) moved\b", text)
    if not m:
        return None
    values = re.findall(rf"^b([01xz]+) {re.escape(m.group(1))}$", text, re.M)
    if not values and n == 1:
        values = re.findall(rf"^([01]){re.escape(m.group(1))}$", text, re.M)
    if not values:
        return None
    last = values[-1].rjust(n, "0")[::-1]
    return [i for i in range(n) if last[i] == "1"]


def _never_change(rc, said, td):
    """The numbers of the things no 30-cycle run changes, each looked at
    alone, or None when the solver did not answer for all of them."""
    if rc not in (0, 2):
        return None
    sv = _read(td / "watch.sv").splitlines()
    return sorted({int(re.search(r"moved\[(\d+)\]", sv[int(l) - 1]).group(1))
                   for l in re.findall(r"Unreached cover statement at .*?"
                                       r"watch\.sv:(\d+)\.", said)})


def busy(row, work):
    """Rule 5a: some 30-cycle run from reset, with inputs that obey the
    design's own assumes, changes 80% of the registers, and every output
    changes in that run or in another of at most 300 cycles. The solver
    looks among all the allowed runs, so a no means there is none. Two kinds
    of output are left out: those the text sets to a plain number, and (30
    Dec 2026) those the property names and, with the facts, proves to never
    change, such as an alarm. More than half must be left."""
    try:
        netlist = _build(row["verilog"], row["top_module"], BUILD_S)[1]
    except CouldNotCheck as exc:
        return Result(None, str(exc))
    if not any(_FLOPS.match(c["type"]) for c in netlist["cells"].values()):
        return Result(False, "it has no registers")
    fixed = _set_to_a_number(netlist)
    rc, said, log, td, items, first, need = _cover(row, netlist, work,
                                                   ALL_AT_ONCE)
    numbers = {"cycles": RUN_CYCLES, "outputs": first,
               "outputs_set_to_a_number": fixed,
               "outputs_the_property_holds_still": [],
               "outputs_in_a_run_of_their_own": {},
               "registers": len(items) - first, "registers_to_change": need}
    logs = {"busy_run": log}
    if 2 * len(fixed) >= first > 0:
        return Result(False, f"{len(fixed)} of its {first} outputs are set "
                      "to a plain number: " + ", ".join(
                          f"`{p}`" for p in fixed[:8]), numbers, logs)
    if rc in (2, OUT_OF_TIME):
        # the registers without the outputs, which may take longer. Also when
        # one run for all of it took too long to look for (30 Dec 2026: two
        # designs got no answer that way, and this answers in half a second)
        rc, said, logs["busy_registers"], td, *_ = _cover(
            row, netlist, work, REGISTERS)
        if rc == 2:
            rc, said, logs["busy_run_one_by_one"], td, *_ = _cover(
                row, netlist, work, ONE_BY_ONE, NAMES_S)
            still = _never_change(rc, said, td) or []
            numbers["did_not_change"] = [items[i] for i in still
                                         if i >= first]
            names = ", ".join(numbers["did_not_change"])
            return Result(False, f"no {RUN_CYCLES}-cycle run changes "
                          f"{need} of its {len(items) - first} registers"
                          + (f"; these never change: {names}"
                             if names else ""), numbers, logs)
    if rc != 0:
        return Result(None, "the 30-cycle run gave no answer ("
                      + ("it ran out of time" if rc == OUT_OF_TIME else
                         f"sby ended with {rc}") + ")", numbers, logs)
    moved = _last_moved(td, len(items))
    if moved is None:
        return Result(None, "the run sby found could not be read", numbers,
                      logs)
    numbers["registers_changed"] = sum(i >= first for i in moved)
    numbers["did_not_change"] = [x for i, x in enumerate(items)
                                 if i not in moved]
    left = [i for i in range(first) if i not in moved
            and items[i] not in [f"output `{p}`" for p in fixed]]
    named = " ".join(extract_asserts(row["verilog"]))
    held = numbers["outputs_the_property_holds_still"]
    for i in list(left):
        name = items[i].split("`")[1]
        if re.search(rf"(?<![\w$]){re.escape(name)}(?![\w$])", named):
            still, log = _held_still(row, work, i)
            if still:
                held.append(name)
                left.remove(i)
                logs[f"output_held_still_{len(held):02d}"] = log
    if held and 2 * len(fixed + held) >= first:
        return Result(False, f"{len(fixed + held)} of its {first} outputs "
                      "are set to a plain number or kept still by its "
                      "property: " + ", ".join(
                          f"`{p}`" for p in (fixed + held)[:8]), numbers, logs)
    for k, i in enumerate(left):
        at, logs[f"output_run_{k + 1:02d}"] = _slow_output(
            row, netlist, work, i)
        if at is False:
            return Result(False, f"in {SLOW_CYCLES} cycles this never "
                          f"changes: {items[i]}", numbers, logs)
        if at is None:
            return Result(None, f"the search for a run of {SLOW_CYCLES} "
                          f"cycles that changes {items[i]} gave no answer",
                          numbers, logs)
        numbers["outputs_in_a_run_of_their_own"][items[i].split("`")[1]] = at
    return Result(True, numbers=numbers, logs=logs)


# --- rules 5b, 5c, 5d ------------------------------------------------------

def short_enough(row):
    n = len(row["verilog"].splitlines())
    return Result(n <= MAX_LINES, "" if n <= MAX_LINES
                  else f"it has {n} lines",
                  {"lines": n, "code_lines": sum(
                      bool(l.strip()) for l in
                      _mask_comments(row["verilog"]).splitlines())})


def not_a_copy(row, pool):
    """Rule 5c. `pool`: {id: text, or its 5-word runs} of every design to
    compare with."""
    mine = windows(row["verilog"])
    best, share = None, 0.0
    for pid, other in pool.items():
        v = jaccard(mine, other if isinstance(other, frozenset)
                    else windows(other))
        if best is None or v > share:
            best, share = pid, v
    numbers = {"closest": best, "closest_share": round(share, 4),
               "compared_with": len(pool)}
    if share >= TOO_ALIKE:
        return Result(False, f"it is {share:.0%} alike to {best}", numbers)
    return Result(True, numbers=numbers)


def labeled(label):
    """Rule 5d: the labeler's record for this design, or None."""
    said = (label or {}).get("label")
    if said in ("good", "weak"):
        return Result(True, numbers={"label": said})
    if said == "wrong":
        return Result(False, "the labeler says it is wrong",
                      {"label": said})
    return Result(None, "it has no label", {"label": said})


def kind_code(name):
    """A held-out kind's name, scrambled, so a list of these can travel
    without showing what the kinds are."""
    return hashlib.sha256(" ".join(name.split()).casefold().encode()
                          ).hexdigest()


def held_out_codes(where):
    """The held-out kinds as codes, or None when there is no list. `where`
    is the folder with the lists, which the pipeline's own filter finds and
    reads, or a file that holds nothing but the codes (the cloud's)."""
    if Path(where).is_file():
        codes = {l.strip() for l in Path(where).read_text().splitlines()
                 if l.strip() and not l.startswith("#")}
        if any(not re.fullmatch(r"[0-9a-f]{64}", c) for c in codes):
            raise CouldNotCheck(f"some lines of {where} are not codes")
        return codes or None
    lists = held_out_lists(where)
    if not lists:
        return None
    return {kind_code(n) for path in lists
            for n in _names(Path(path).read_text().splitlines())}


def kind_allowed(construct, codes):
    """Rule 5d: the kind the design was asked for is not held out."""
    if codes is None:
        return Result(None, "there is no held-out kinds list to check with")
    if not construct or ":" not in construct:
        return Result(None, "the kind it was asked for is not known")
    if kind_code(construct.split(":", 1)[0]) in codes:
        return Result(False, "its kind is held out for a test")
    return Result(True)


# --- rule 6: the design's own text -----------------------------------------

_PICKED = re.compile(r"\$(?:any|all)(?:const|seq)\b|\$u?random\w*|\brand\b")


_UNDEFINED = re.compile(r"'[sS]?[bodhBODH]\s*[0-9a-fA-F_?]*[xXzZ]|'[xXzZ]\b")
_CHECK = re.compile(r"\b(assert|assume|cover|restrict)\b[^(;]*\(")


def _check_that_sets(code):
    """The first assertion, assume or cover whose own text sets a signal."""
    for m in _CHECK.finditer(code):
        depth, end = 1, m.end()
        while end < len(code) and depth:
            depth += (code[end] == "(") - (code[end] == ")")
            end += 1
        # `|=>` and `[=2]` are ways to say when, not assignments
        text = re.sub(r"\|[-=]>|\[\s*(?:=|->)", " ", code[m.end():end])
        if any(kind == "assignment" for kind, _ in _code_tokens(text)):
            return m.group(1)
    return None


def no_tricks(row):
    """Rule 6, except its last line (input_rules)."""
    v, top = row["verilog"], row["top_module"]
    code = _mask_comments(v)
    if "$initstate" in code:
        return Result(False, "it uses $initstate")
    m = _PICKED.search(code)
    if m:
        return Result(False, f"it holds a value the solver picks "
                             f"({m.group()})")
    m = _UNDEFINED.search(code)
    if m:
        return Result(False, f"it writes an undefined value ({m.group()}), "
                             "which the solver may pick")
    found = writers(v)
    if found:
        return Result(False, "it " + "; it ".join(found[:3]))
    kind = _check_that_sets(code)
    if kind:
        return Result(False, f"its own {kind} sets a signal")
    try:
        netlist = _build(v, top, BUILD_S)[1]
        for cell in netlist["cells"].values():
            if re.match(r"\$(any|all)(const|seq)|\$initstate", cell["type"]):
                return Result(False, "it holds a value the solver picks "
                                     f"({cell['type']})")
        twice = set_twice(v, top, BUILD_S)
        if twice:
            return Result(False, f"it {twice}")
        why = problem(strip_assertions(v), v, top, BUILD_S)
        if why:
            return Result(False, "its own assertions are more than checks: "
                          + why.replace("the facts", "they"))
    except CouldNotCheck as exc:
        return Result(None, str(exc))
    if netlist["no_such_bits"]:
        return Result(False, "it reads bits that `" + "`, `".join(
            netlist["no_such_bits"][:3]) + "` does not have, so the solver "
            "picks them")
    free = _read_but_never_set(netlist)
    if free:
        return Result(False, "it reads " + ", ".join(
            f"`{n}`" for n in free[:3]) + ", which nothing sets, so the "
            "solver picks its value", {"never_set": free})
    return Result(True)


def _read_but_never_set(netlist):
    driven, read = set(), set()
    for cell in netlist["cells"].values():
        for p, way in cell.get("port_directions", {}).items():
            (read if way == "input" else driven).update(cell["connections"][p])
    for p in netlist["ports"].values():
        (driven if p["direction"] != "output" else read).update(p["bits"])
    loose = {b for b in read - driven if isinstance(b, int)}
    return sorted(n for n, v in _named(netlist).items()
                  if loose.intersection(v["bits"]))


# Is there a state in which the assumes allow no input at all? The design's
# registers become values to look for, and its inputs "for every value".
_STUCK = """read -formal design.sv
prep -flatten -top {top}
chformal -assert -cover -live -fair -remove
select -set clocked t:$check r:TRG_ENABLE=1 %i
async2sync
chformal -assume -early @clocked %ci2
chformal -assume2assert
cutpoint -undef t:$*dff* t:$ff
setattr -unset init w:*
setundef -undriven -anyconst
opt_clean
miter -assert -flatten {top} stuck__m
hierarchy -top stuck__m
opt_clean
"""
_LOOK = {"every_state": "qbfsat -show-smtbmc -assume-outputs -solver z3 "
                        "stuck__m\n",
         "no_state": "sat -set trigger 0 stuck__m\n"}


def input_rules(row, work):
    """Rule 6's last line: an assume limits only the inputs, so in every
    state some input is still allowed."""
    try:
        netlist = _build(row["verilog"], row["top_module"], BUILD_S)[1]
    except CouldNotCheck as exc:
        return Result(None, str(exc))
    n = sum(c["type"] == "$assume" or str(c.get("parameters", {}).get(
        "FLAVOR", "")).strip() == "assume" for c in netlist["cells"].values())
    if not n:
        return Result(True, numbers={"assumes": 0})
    td = _folder(work, "input_rules")
    (td / "design.sv").write_text(row["verilog"])
    said = {}
    for look, last in _LOOK.items():
        (td / f"{look}.ys").write_text(
            _STUCK.format(top=row["top_module"]) + last)
        try:
            r = subprocess.run(["yosys", f"{look}.ys"], cwd=td, text=True,
                               capture_output=True, errors="replace",
                               timeout=BUSY_S)
            said[look] = r.stdout + r.stderr
        except subprocess.TimeoutExpired:
            said[look] = "yosys ran out of time"
        # with no register in any assume there is no state to look for, and
        # the question is only whether any input is allowed at all
        if "Did not find any existentially" not in said[look]:
            break
    logs = {"input_rules": "\n".join(
        f"$ yosys {k}.ys\n--- {k}.ys\n{_read(td / f'{k}.ys')}\n--- log\n{t}"
        for k, t in said.items())}
    text = said[look]
    fine = ("No solution found! (unsat)" if look == "every_state"
            else "SAT solving finished - model found")
    stuck = (r"Status: (PASSED|passed)" if look == "every_state"
             else "no model found")
    if fine in text:
        return Result(True, numbers={"assumes": n}, logs=logs)
    if re.search(stuck, text):
        return Result(False, "its assumes limit more than its inputs: there "
                             "is a state in which no input is allowed",
                      {"assumes": n}, logs)
    return Result(None, "the check of its assumes gave no answer",
                  {"assumes": n}, logs)
