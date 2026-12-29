"""GPT solving rounds on real stuck proofs (21 Dec 2026, step 5 of the
real-blocks plan Rishab approved on 20 Dec).

A stuck proof (real_blocks/stuck_proofs.py) is a real block with the
author's helper facts taken out: our 1-step check fails on it. Here a model
writes facts for it, our checker replies, and the model tries again:

  round 0  the checker runs the stuck version with no facts; its failure
           (the check that breaks, and the signal values) is what round 1
           is shown
  round n  the model sees the block's files, its facts so far and the
           checker's last reply, and answers with its full list of facts;
           the checker runs them; a proof that closes ends the rounds

His rules (20 Dec 2026): answers are held to our 1-step check (the base
case from reset plus one induction step, yices, the clock-edge fix of
training/one_step.py); the author's answer is a side test only and is
never shown; held-out blocks are never solved here; the wording is ours.

My calls (21 Dec 2026):
  - a fact is JSON {module, clock, guard, expr}; we write the Verilog
    ourselves, at the end of that module, so a fact can use the module's
    own signals, the formal-only ones included
  - what a fact may contain is the shared fact rule (oracle/fact_rule.py,
    23 Dec 2026; every checker uses it): one expression on one line that
    only reads the design, with brackets that match, so it cannot reach
    outside its own assertion. It came from here: the review of 21 Dec
    found that a fact built on $initstate "proved" any block (it is 1 in
    the reset state, and the step half of the check sets it to 0, so the
    step assumed a falsehood), and "(o_count = 0) == 0" rewrote the design
    and "proved" it. $past and its kind need a clock, which is one signal
    name, used as posedge
  - beside the 1-step check, a run from reset of FROM_RESET_STEPS steps:
    a fact it breaks is false (with the step), and a fact true only in the
    reset state (a block signal made from $initstate) cannot slip through.
    It never passes an answer the 1-step check fails; it only catches
    false facts sooner, with a real run to show
  - a name the module does not have is reported back, not run: the tool
    would quietly make it a free wire
  - the model gives its full list every round; at most 5 rounds; an answer
    cut off at its length limit is told so
  - with no facts the check must fail one step in (NOT_INDUCTIVE), else no
    model is asked: a block that passes or breaks from reset has nothing
    to solve
  - when the rounds break off (a failed model call, a check that could
    not run), the rounds already paid for are kept and a rerun goes on
    from them
  - a second model (GPT-6.3 Astra) can get a fresh start on the blocks the
    first one finished without solving

Every round is kept: the facts, the checker's reply, tokens, how the answer
ended and the raw answer. The exact prompts are in the call log.

Afterwards, free (his call, 23 Dec 2026): --look-back measures, for each
block the model finished without solving, how many steps back our check
must look before the model's facts prove it, beside the expert's count.

Step 2 of the AFRA plan (24 Dec 2026): the same count runs during the
rounds (seconds a block on the training blocks), first with no facts and
then after each round whose facts were checked without a proof, and the
next round is told it: how many steps back its facts need (the goal is 1)
and which facts were set aside on the way. Each block also gets partial
credit (block_score): 1 when proven; otherwise the best share of the gap
closed between the count with no facts and 1, less 0.1 a false fact.

Run (after hwtools, in his terminal; the paid part needs LLM_PROVIDER=openai):
  venv/bin/python real_blocks/solving_rounds.py --estimate      # free
  venv/bin/python real_blocks/solving_rounds.py --only apbslave --rounds 2
  venv/bin/python real_blocks/solving_rounds.py --then gpt-6.3-astra
  venv/bin/python real_blocks/solving_rounds.py --look-back     # free
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import sys
import threading
import time
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
for _p in (ROOT, ROOT / "initiator", ROOT / "training", HERE):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))
import stuck_proofs as sp                                       # noqa: E402
from one_step import SAME_STEP, TIMEOUT_S as ONE_STEP_TIMEOUT_S   # noqa: E402
from oracle.fact_rule import ALLOWED_FUNCTIONS, description, problem as rule_problem   # noqa: E402,F401

ENGINE = "smtbmc yices"                 # both halves: the base case and the step
RESET_ENGINE = "smtbmc --basecase yices"
FROM_RESET_STEPS = 5                    # about a second on the training blocks
MAX_ROUNDS = 5
TRACE_CAP = 12000                       # characters of signal values shown
FIRST_MODEL = "gpt-6.2-sol"
EFFORT = "high"
MAX_TOKENS = 40000                      # the answer and the model's own thinking
CHECK_LIMIT_S = ONE_STEP_TIMEOUT_S * 1.5 + 10
# 24 Dec 2026: on 23 Dec two calls hung about an hour each on a sleeping
# laptop (the client's own limit is an hour, tried 3 times); the 22 good
# calls took 22 seconds to 3 minutes. A try that waits 15 minutes is given
# up and tried once more; then the block waits for a rerun.
CALL_LIMIT_S = 15 * 60
CALL_RETRIES = 1

ROWS = sp.OUT
OUT = ROOT / "extender" / "logs" / "solving_rounds_on_wb2axip_stuck_proofs_2026-12-21.jsonl"
CALLS = ROOT / "extender" / "logs" / "solving_rounds_on_wb2axip_stuck_proofs_calls_2026-12-21.jsonl"
WORK = ROOT / "runs" / "real_block_solving_rounds_2026-12-21"
# the ladder the expert's facts were measured on, up to 24 steps (his cap,
# 23 Dec 2026: the deepest the expert needed here), each try with the time
# limit the expert's search had
LOOK_BACK_STEPS = tuple(n for n in sp.DEPTHS if n <= 24)
LOOK_BACK_TIMEOUT_S = 600
LOOK_BACK_MOST_RUNS = 60                # per block: the Houdini method checks again after each set-aside
COUNTED_TIERS = ("NOT_INDUCTIVE", "FALSE", "BAD_FACT")     # replies after which the steps back are counted
NOT_WITHIN = LOOK_BACK_STEPS[-1] + 1    # partial credit: "more than 24 steps back" counts as 25
FALSE_FACT_COST = 0.1                   # partial credit lost for each fact found false
# since 24 Dec 2026 a fact that breaks is set aside (the Houdini method); the
# 23 Dec log (steps_back_of_unsolved_gpt_facts_on_wb2axip_stuck_proofs_2026-12-23)
# stopped at the first one
LOOK_BACK_OUT = ROOT / "extender" / "logs" / "steps_back_facts_set_aside_of_unsolved_gpt_facts_on_wb2axip_stuck_proofs_2026-12-24.jsonl"


# ---------------------------------------------------------------- facts

_MODULE = re.compile(r"\b(?:macro)?module\s+(?:automatic\s+|static\s+)?([A-Za-z_][\w$]*)")
_ENDMODULE = re.compile(r"\bendmodule\b")
_IDENT = re.compile(r"[A-Za-z_][\w$]*\Z")
_LOOKS_BACK = re.compile(r"\$(past|stable|rose|fell|changed)\b")


def _module_spans(text):
    """(name, where `module` starts, where its `endmodule` starts) for each
    module in the text; comments and strings are skipped."""
    m, out, pos = sp._mask(text), [], 0
    while True:
        a = _MODULE.search(m, pos)
        if not a:
            return out
        e = _ENDMODULE.search(m, a.end())
        if not e:
            return out
        out.append((a.group(1), a.start(), e.start()))
        pos = e.end()


def modules_in(files):
    """{module name: the file it is in} over the block's files."""
    out = {}
    for name, text in files.items():
        for mod, _, _ in _module_spans(text):
            out.setdefault(mod, name)
    return out


def clean_fact(f):
    """Each field on one line with single spaces; an empty clock or guard
    is no clock or guard."""
    if not isinstance(f, dict):
        return f
    out = {k: f.get(k) for k in ("module", "clock", "guard", "expr")}
    for k, v in out.items():
        if isinstance(v, str):
            out[k] = " ".join(v.split())
    for k in ("clock", "guard"):
        if out[k] == "":
            out[k] = None
    return out


_TEXT_VALUE = re.compile(r'"(?:[^"\\\n]|\\.)*"')
_DOT_NAME = re.compile(r"(?<![\w$.'`])[A-Za-z_][\w$]*(?:\[[^\]]*\])?"
                       r"(?:\s*\.\s*[A-Za-z_][\w$]*(?:\[[^\]]*\])?)+")


_LABEL = re.compile(r"\bbegin\s*:\s*([A-Za-z_][\w$]*)")


def dot_names(facts):
    """The names with a dot in these facts' expressions and guards, a
    bit-select at the end left off."""
    out = set()
    for f in facts or []:
        if not isinstance(f, dict):
            continue
        for text in (f.get("expr"), f.get("guard")):
            if isinstance(text, str):
                for m in _DOT_NAME.finditer(_TEXT_VALUE.sub('""', text)):
                    out.add(re.sub(r"\[[^\]]*\]$", "", re.sub(r"\s+", "", m.group())))
    return sorted(out)


def _module_text(files, module):
    for text in files.values():
        for mod, a, b in _module_spans(text):
            if mod == module:
                return text[a:b]
    return ""


def names_inside_instances(facts, files):
    """The names with a dot in these facts that reach inside an instance:
    a part before the last dot that is no named block (begin : NAME) of the
    fact's own module. sby cannot read them (24 Dec 2026: faxil.f_past_valid
    failed; a proven answer used CHECK_STALL_COUNT.f_axi_awstall, a named
    generate block's signal). The review of 23 Dec 2026 asked how often GPT
    still reaches for one once told."""
    out, labels = set(), {}
    for f in facts or []:
        if not isinstance(f, dict):
            continue
        mod = f.get("module")
        if mod not in labels:
            labels[mod] = set(_LABEL.findall(sp._mask(_module_text(files, mod))))
        for name in dot_names([f]):
            parts = [re.sub(r"\[[^\]]*\]", "", p) for p in name.split(".")[:-1]]
            if any(p not in labels[mod] for p in parts):
                out.add(name)
    return sorted(out)


def _balanced(text):
    """Do the brackets of `text` match (for comparing facts as text)?"""
    depth = []
    for c in text:
        if c in "([{":
            depth.append(c)
        elif c in ")]}":
            if not depth or "([{"[")]}".index(c)] != depth.pop():
                return False
    return not depth


def fact_problem(f, modules, files=None):
    """Why the fact cannot be used, or None. `modules`: modules_in().
    `files`: the block's files ({name: text}), so that the functions and
    named constants the fact uses are read too (27 Dec 2026)."""
    if not isinstance(f, dict):
        return "a fact must be an object with module, clock, guard and expr"
    module, clock, guard, expr = (f.get(k) for k in ("module", "clock", "guard", "expr"))
    if not isinstance(module, str) or module not in modules:
        return f"no module named {module} in the block's files"
    if not isinstance(expr, str) or not expr.strip():
        return "the expression is empty"
    if clock is not None and (not isinstance(clock, str) or not _IDENT.match(clock)):
        return (f"the clock must be one signal name, such as i_clk (it is used "
                f"as posedge), not {clock!r}")
    for part, text in (("expression", expr), ("guard", guard)):
        if text is None or (part == "guard" and isinstance(text, str)
                            and not text.strip()):
            continue
        if not isinstance(text, str):
            return f"the {part} must be text"
        why = rule_problem(text, files and files.values())   # the shared fact rule, 23 Dec 2026
        if why:
            return f"the {part} {why}"
    if clock is None:
        for text in (expr, guard or ""):
            m = _LOOKS_BACK.search(text)
            if m:
                return (f"${m.group(1)} looks at the step before, so the fact "
                        f"needs a clock: give the module's clock")
    return None


def _fact_lines(f):
    head = f"\talways @(posedge {f['clock']})\n" if f["clock"] else "\talways @(*)\n"
    guard = [f"\tif ({f['guard']})\n"] if f["guard"] else []
    return [head] + guard, f"\t\tassert({f['expr']});\n"


def insert_facts(files, facts, round_no=None):
    """The files with each fact written at the end of its module (before
    `endmodule`), and {(file, line of its assert): index of the fact}."""
    by_module = defaultdict(list)
    for k, f in enumerate(facts):
        by_module[f["module"]].append(k)
    out, where = {}, {}
    for name, text in files.items():
        spots = [(mod, at) for mod, _, at in _module_spans(text) if mod in by_module]
        if not spots:
            out[name] = text
            continue
        pieces, prev, line = [], 0, 1

        def emit(s):
            nonlocal line
            pieces.append(s)
            line += s.count("\n")

        for mod, at in spots:
            start = text.rfind("\n", 0, at) + 1
            own_line = not text[start:at].strip()
            cut = start if own_line else at
            emit(text[prev:cut])
            if not own_line:
                emit("\n")
            if round_no is not None:
                emit(f"\t// facts, round {round_no}\n")
            for k in by_module[mod]:
                head, assertion = _fact_lines(facts[k])
                for h in head:
                    emit(h)
                where[(name, line)] = k
                emit(assertion)
            prev = cut
        emit(text[prev:])
        out[name] = "".join(pieces)
    return out, where


# ---------------------------------------------------------------- replies

_ERROR_AT = re.compile(r"(\S+?):(\d+): ERROR: (.*)")
_IMPLICIT = re.compile(r"(\S+?):(\d+): Warning: Identifier `\\?(\S+?)' is implicitly declared")
_IMPLICIT_ERROR = re.compile(r"Identifier `\\?(\S+?)' is implicitly declared")
# the place is the last " at file:line..." on the line: a name inside a
# generate block holds a space, and a run from reset ends with " step 3"
_FAILED_LINE = re.compile(r"summary:\s+failed assertion .* at (\S+:\d+\S*)(?:\s+step\s+(\d+))?")
_ASSERT_FAILED = re.compile(r"Assert failed in .*: (\S+)")
_PLACE = re.compile(r"(.+?):(\d+)(?:\.\d+)?")


def _place(text):
    """("top.v", 14) from "top.v:14.3-14.27" or "rtl/top.v:14"."""
    m = _PLACE.match(text or "")
    return (os.path.basename(m.group(1)), int(m.group(2))) if m else (None, None)


def _blame(where, file, line, reach=2):
    """The fact whose lines hold this one: its assert line, or the guard
    or always line just above it."""
    for d in range(reach + 1):
        if (file, line + d) in where:
            return where[(file, line + d)]
    return None


def _empty():
    return {"tier": None, "fact": None, "at": None, "step": None, "detail": None,
            "broke": []}


def _inside_instance(name):
    """What the model is told about a name with a dot (23 Dec 2026: shown
    yosys's own words, GPT tried another such name five rounds running)."""
    return (f"`{name}` is a signal inside the instance {name.rsplit('.', 1)[0]}, and "
            f"the proof tool cannot reach inside an instance (a name with a dot "
            f"works only for the module's own named generate blocks). Use the "
            f"module's own names (a checker's value the module has on a wire), or "
            f"put the fact in the checker's own module, in its names")


def _bad_fact(log, where):
    """A BAD_FACT reply when the tool could not read one of the facts."""
    for m in _ERROR_AT.finditer(log):
        file, line = os.path.basename(m.group(1)), int(m.group(2))
        k = _blame(where, file, line)
        if k is not None:
            name = _IMPLICIT_ERROR.search(m.group(3))
            return dict(_empty(), tier="BAD_FACT", fact=k, at=f"{file}:{line}",
                        detail=_inside_instance(name.group(1))
                        if name and "." in name.group(1)
                        else m.group(3).strip().replace("`\\", "`"))
    for m in _IMPLICIT.finditer(log):
        file, line = os.path.basename(m.group(1)), int(m.group(2))
        k = _blame(where, file, line)
        if k is not None:
            return dict(_empty(), tier="BAD_FACT", fact=k, at=f"{file}:{line}",
                        detail=_inside_instance(m.group(3)) if "." in m.group(3)
                        else f"unknown name `{m.group(3)}`: the module has no "
                             f"signal by that name")
    return None


def _failure(log, where):
    """{fact, at, step} of the first check that broke, and broke: every
    fact among the checks that broke (one failing run can break several)."""
    found = _FAILED_LINE.findall(log) or [(p, "") for p in _ASSERT_FAILED.findall(log)]
    places = [_place(p) for p, _ in found]
    file, line = places[0] if places else (None, None)
    step = found[0][1] if found else ""
    return {"fact": where.get((file, line)), "at": f"{file}:{line}" if file else None,
            "step": int(step) if step else None,
            "broke": sorted({where[p] for p in places if p in where})}


def _error_lines(log, most=8):
    """What the tool said went wrong: its error lines, else its last lines."""
    lines = [ln.strip() for ln in log.splitlines() if "ERROR" in ln or "Error" in ln]
    return "\n".join((lines or log.strip().splitlines())[-most:])


def read_reply(log, where):
    """The 1-step check's verdict from its printout: {tier, fact, at, step,
    detail}. tier: PROVEN, FALSE (the reset state breaks it), NOT_INDUCTIVE
    (one step from a state where everything holds breaks it), BAD_FACT (a
    fact the tool cannot read), TIMEOUT or ERROR (the tool could not
    judge). fact: the index of the fact to blame, or None (one of the
    block's own checks). at: "file:line" of the check that broke."""
    bad = _bad_fact(log, where)
    if bad:
        return bad
    halves = sp.parse_log(log)
    if halves["basecase"] == "FAIL":
        return dict(_empty(), tier="FALSE", **_failure(log, where))
    if halves["induction"] == "FAIL":
        return dict(_empty(), tier="NOT_INDUCTIVE", **_failure(log, where))
    if "DONE (PASS" in log:
        return dict(_empty(), tier="PROVEN")
    if "DONE (TIMEOUT" in log:
        return dict(_empty(), tier="TIMEOUT")
    return dict(_empty(), tier="ERROR", detail=_error_lines(log))


def read_from_reset(log, where):
    """The run from reset: PASS, FALSE (with the step), BAD_FACT, TIMEOUT
    or ERROR."""
    bad = _bad_fact(log, where)
    if bad:
        return bad
    halves = sp.parse_log(log)
    if halves["basecase"] == "FAIL":
        return dict(_empty(), tier="FALSE", **_failure(log, where))
    if halves["basecase"] == "PASS":
        return dict(_empty(), tier="PASS")
    if "DONE (TIMEOUT" in log:
        return dict(_empty(), tier="TIMEOUT")
    return dict(_empty(), tier="ERROR", detail=_error_lines(log))


def _check_text(files, at, most=6):
    """The source of the check at "file:line", up to its ';'."""
    file, line = _place(at) if at else (None, None)
    if file not in files:
        return None
    lines = files[file].splitlines()[line - 1:line - 1 + most]
    text = ""
    for ln in lines:
        text += ln.strip() + " "
        if ";" in ln:
            break
    return " ".join(text.split()) or None


# ---------------------------------------------------------------- traces

_VAR = re.compile(r"\$var\s+\S+\s+(\d+)\s+(\S+)\s+(\S+)")


def _value(width, bits):
    if set(bits) == {"x"}:
        return "x"                      # left unset by the tool: any value
    if width == 1:
        return bits
    if set(bits) <= {"0", "1"}:
        return f"{width}'h{int(bits, 2):0{(width + 3) // 4}x}"
    return f"{width}'b{bits}"


def trace_text(vcd, cap=TRACE_CAP):
    """A failing run as text: each signal's value at the first step and at
    the step where the check breaks. Names inside an instance carry its
    path (fapb.f_count). Left out: the tool's own signals, and a signal
    that only repeats its parent's signal of the same name and values (a
    checker's copy of the block's ports)."""
    seen, path, step_id = [], [], None
    first, values, stamps = None, {}, 0
    for raw in Path(vcd).read_text().splitlines():
        s = raw.strip()
        if s.startswith("$scope"):
            path.append(s.split()[2])
            continue
        if s.startswith("$upscope"):
            path.pop()
            continue
        m = _VAR.match(s)
        if m:
            width, vid, name = int(m.group(1)), m.group(2), m.group(3).lstrip("\\")
            if not path:
                step_id = vid if name == "smt_step" else step_id
            elif "_witness_" not in path and not name.startswith("$"):
                seen.append((tuple(path[1:]), name, width, vid))
            continue
        if s.startswith("#"):
            stamps += 1
            if first is None and stamps > 1 and values:
                first = dict(values)
            continue
        if s.startswith("b"):
            bits, _, vid = s[1:].partition(" ")
            values[vid] = bits
        elif s and s[0] in "01xz" and len(s) > 1:
            values[s[1:]] = s[0]
    first = first if first is not None else dict(values)
    pairs = {}
    for scope, name, width, vid in seen:
        if vid in values:
            pairs[(scope, name)] = (_value(width, first.get(vid, values[vid])),
                                    _value(width, values[vid]))
    lines = []
    for (scope, name), pair in pairs.items():
        if scope and pairs.get((scope[:-1], name)) == pair:
            continue
        lines.append(f"{'.'.join(scope + (name,))}: {pair[0]} -> {pair[1]}")
    text, shown = "", 0
    for ln in lines:
        if len(text) + len(ln) + 1 > cap:
            return text + f"... ({len(lines) - shown} more signals not shown)\n"
        text += ln + "\n"
        shown += 1
    return text


# ---------------------------------------------------------------- checker

def _all_files(row):
    return {**row["stuck_files"], **row.get("checker_texts", {})}


def _run(row, files, folder, depth, engine, timeout_s=ONE_STEP_TIMEOUT_S,
         limit_s=CHECK_LIMIT_S):
    """One sby run of the block with these files: (verdict, its printout,
    the yosys log first so the printout's own last lines come last)."""
    folder.mkdir(parents=True)
    for n, t in files.items():
        (folder / n).write_text(t)
    cfg = sp.variant_config(row["config_local"], folder, depth=depth, engines=[engine],
                            timeout=timeout_s,
                            after_prep=SAME_STEP.strip().splitlines(), local=True)
    missing = [n for n, p in sp.file_entries(cfg, folder) if not p.exists()]
    if missing:
        raise ValueError(f"{row['block']}: files the setup reads are not in the row: {missing}")
    run = sp.run_config(cfg, folder, limit_s, keep=True)
    design_log = folder / "job" / "model" / "design.log"
    log = ((design_log.read_text() + "\n") if design_log.exists() else "") + \
        (folder / "sby_output.txt").read_text()
    return run, log


def check_answer(row, facts, work, round_no=None):
    """Our 1-step check on the stuck version with these facts added, and a
    run from reset beside it: the reply the model gets. A fact that cannot
    be used is reported without running anything."""
    work = Path(work)
    files = _all_files(row)
    reply = dict(_empty(), check=None, trace=None, seconds=0.0)
    modules = modules_in(files)
    for k, f in enumerate(facts):
        why = fact_problem(f, modules, files)
        if why:
            return dict(reply, tier="BAD_FACT", fact=k, detail=why)
    files, where = insert_facts(files, facts, round_no)
    shutil.rmtree(work, ignore_errors=True)
    with ThreadPoolExecutor(2) as ex:
        f_step = ex.submit(_run, row, files, work / "one_step", 1, ENGINE)
        f_reset = ex.submit(_run, row, files, work / "from_reset", FROM_RESET_STEPS,
                            RESET_ENGINE)
        (step_run, step_log), (reset_run, reset_log) = f_step.result(), f_reset.result()
    step = read_reply(step_log, where)
    if step_run["verdict"] == "OUR_TIME_LIMIT":
        step = dict(_empty(), tier="TIMEOUT")
    reset = read_from_reset(reset_log, where)
    if reset_run["verdict"] == "OUR_TIME_LIMIT":
        reset = dict(_empty(), tier="TIMEOUT")
    if step["tier"] != "BAD_FACT" and reset["tier"] in ("BAD_FACT", "FALSE"):
        got, folder = reset, "from_reset"           # a false fact, with a real run
    elif step["tier"] == "PROVEN" and reset["tier"] != "PASS":
        got, folder = reset, "from_reset"           # not confirmed from reset
    else:
        got, folder = step, "one_step"
    reply.update(got, seconds=max(step_run["seconds"], reset_run["seconds"]))
    if got["at"]:
        reply["check"] = _check_text(files, got["at"])
    vcd_name = {"FALSE": "trace.vcd", "NOT_INDUCTIVE": "trace_induct.vcd"}.get(got["tier"])
    vcds = sorted((work / folder / "job").rglob(vcd_name)) if vcd_name else []
    if vcds:
        shutil.copy(vcds[0], work / vcd_name)
        reply["trace"] = trace_text(vcds[0])
    for sub in ("one_step", "from_reset"):
        shutil.rmtree(work / sub / "job", ignore_errors=True)
    return reply


# ---------------------------------------------------------------- steps back
# His call (23 Dec 2026): for each block a model leaves unsolved, how many
# steps back our check must look before its facts prove the block, beside
# the same count for the expert's facts (the row's closing_depth). If the
# model needs no more than the expert, it found expert-level facts and the
# gap is only what the expert left to the tool's longer look-back.
#
# The review of 23 Dec 2026: stopping at the first fact that breaks
# punished an answer for adding one. So the count uses the Houdini method:
# a fact that breaks is set aside and the rest are checked again at the
# same number of steps, so adding a fact can never make the count worse.

def facts_to_measure(rec):
    """(round, facts) of the latest round whose facts the tool could judge
    (NOT_INDUCTIVE, or FALSE: the measure sets a false fact aside), or None."""
    for r in reversed(rec.get("rounds") or []):
        if r.get("facts") and (r.get("reply") or {}).get("tier") in ("NOT_INDUCTIVE", "FALSE"):
            return r["round"], r["facts"]
    return None


def _check_at(row, files, facts, folder, steps, timeout_s):
    """Our check with these facts, `steps` back: read_reply's verdict."""
    files, where = insert_facts(files, facts)
    run, log = _run(row, files, folder, steps, ENGINE, timeout_s=timeout_s,
                    limit_s=timeout_s * 1.5 + 10)
    got = read_reply(log, where)
    if run["verdict"] == "OUR_TIME_LIMIT":
        got = dict(_empty(), tier="TIMEOUT")
    shutil.rmtree(folder / "job", ignore_errors=True)
    return got


def look_back(row, facts, work, steps=LOOK_BACK_STEPS, timeout_s=LOOK_BACK_TIMEOUT_S,
              most_runs=LOOK_BACK_MOST_RUNS):
    """The fewest steps on the expert's ladder at which our check (the base
    case from reset and the step, yices, the clock-edge fix) proves the
    block with these facts, a fact that breaks set aside. At each number
    of steps: any fact that breaks is set aside and the rest are checked
    again, until the block closes or one of its own checks breaks (then the
    next number of steps, every fact not shown false back in). A fact
    false in the run from reset, or one the tool cannot read, is out for
    good. Returns {"steps": n or None, "kept": [facts in the proof] or
    None, "set_aside": [{"fact", "why"}], "tries": [{"steps", "facts",
    "tier", "broke"}], "stopped": why it stopped short, or None}."""
    work = Path(work)
    files = _all_files(row)
    modules = modules_in(files)
    out_for_good = {}                   # fact -> why, at every number of steps
    for k, f in enumerate(facts):
        why = fact_problem(f, modules, files)
        if why:
            out_for_good[k] = f"cannot be used: {why}"
    shutil.rmtree(work, ignore_errors=True)
    tries = []

    def result(n, kept, aside, stopped=None):
        gone = {**out_for_good, **aside}
        return {"steps": n, "kept": kept,
                "set_aside": [{"fact": k, "why": gone[k]} for k in sorted(gone)],
                "tries": tries, "stopped": stopped}

    for n in steps:
        aside = {}                      # fact -> why, at this number of steps
        while True:
            if len(tries) >= most_runs:
                return result(None, None, {}, f"stopped after {most_runs} runs")
            kept = [k for k in range(len(facts)) if k not in out_for_good and k not in aside]
            folder = work / f"steps_{n:02d}_try_{sum(x['steps'] == n for x in tries) + 1:02d}"
            got = _check_at(row, files, [facts[k] for k in kept], folder, n, timeout_s)
            broke = [kept[i] for i in got.get("broke") or []]
            tries.append({"steps": n, "facts": kept, "tier": got["tier"], "broke": broke})
            if got["tier"] == "PROVEN":
                return result(n, kept, aside)
            if got["tier"] == "BAD_FACT" and got["fact"] is not None:
                out_for_good[kept[got["fact"]]] = f"cannot be used: {got['detail']}"
                continue
            if got["tier"] == "FALSE" and broke:
                when = f"at step {got['step']}" if got["step"] is not None else "from reset"
                for k in broke:
                    out_for_good[k] = f"false {when}"
                continue
            if got["tier"] == "NOT_INDUCTIVE" and broke:
                for k in broke:
                    aside[k] = (f"breaks one step after a state where the rest hold, "
                                f"at {n} steps back")
                continue
            if got["tier"] == "NOT_INDUCTIVE":
                break                   # one of the block's own checks: more steps
            if got["tier"] == "FALSE":
                return result(None, None, {}, f"a check of the block is false at step "
                                              f"{got['step']}")
            return result(None, None, {}, f"at {n} steps the check gave {got['tier']}")
    return result(None, None, {}, f"not proven within {steps[-1]} steps")


def steps_of(sb):
    """The steps back a count found: NOT_WITHIN when the proof did not close
    within the ladder, None when the count stopped short or never ran."""
    if not sb:
        return None
    if sb.get("steps"):
        return sb["steps"]
    if (sb.get("stopped") or "").startswith("not proven within"):
        return NOT_WITHIN
    return None


def steps_words(sb):
    """A count for the progress line: "6 steps back", "more than 24 steps
    back", or "" when nothing was counted."""
    n = steps_of(sb)
    if n is None:
        return ""
    return f"more than {LOOK_BACK_STEPS[-1]} steps back" if n == NOT_WITHIN else f"{n} steps back"


def block_score(rounds):
    """Partial credit for one block (plan step 2, 24 Dec 2026): 1 when a
    round proved it; otherwise the best, over the counted rounds, of the
    share of the gap closed between the steps back with no facts and 1
    step ("more than 24" counts as 25), less FALSE_FACT_COST for each fact
    found false, never below 0. Returns {score, round, steps,
    no_facts_steps, false_facts}, or None without the count with no facts."""
    if not rounds:
        return None
    s0 = steps_of((rounds[0].get("shown") or {}).get("steps_back"))
    for r in rounds:
        if (r.get("reply") or {}).get("tier") == "PROVEN":
            return {"score": 1.0, "round": r["round"], "steps": 1, "no_facts_steps": s0,
                    "false_facts": 0}
    if s0 is None:
        return None
    best = {"score": 0.0, "round": None, "steps": s0, "no_facts_steps": s0, "false_facts": 0}
    for r in rounds:
        sb = (r.get("reply") or {}).get("steps_back")
        s = steps_of(sb)
        if s is None:
            continue
        false = sum(1 for a in sb.get("set_aside") or [] if a["why"].startswith("false"))
        gap = (s0 - s) / (s0 - 1) if s0 > 1 else 0.0
        score = max(0.0, gap - FALSE_FACT_COST * false)
        if best["round"] is None or score > best["score"]:
            best = {"score": score, "round": r["round"], "steps": s, "no_facts_steps": s0,
                    "false_facts": false}
    return best


def measure_look_back(todo, work, out, say=print, workers=2):
    """look_back for each (row, record) and one line each in `out`."""
    def one(item):
        row, rec = item
        model = rec["model"]
        got = facts_to_measure(rec)
        if got is None:
            k, facts = None, None
            res = {"steps": None, "kept": None, "set_aside": [], "tries": [],
                   "stopped": "no round whose facts the tool could judge"}
        else:
            k, facts = got
            res = look_back(row, facts, Path(work) / f"{row['block']}__{row['task'] or 'default'}"
                            / f"steps_back_{model.split(':')[-1]}")
        line = {"block": row["block"], "task": row["task"], "model": model,
                "facts_round": k, "facts": facts, **res,
                "expert_steps": row.get("closing_depth"),
                "measured": datetime.now(timezone.utc).isoformat()}
        with lock:
            with open(out, "a") as fh:
                fh.write(json.dumps(line) + "\n")
        aside = res.get("set_aside") or []
        say(f"{row['block']}: "
            + (f"the model's facts need {res['steps']} steps back"
               + (f" with {len(aside)} of {len(facts)} set aside" if aside else "")
               if res["steps"] else res["stopped"])
            + f"; the expert's need {line['expert_steps']}")
        return line
    lock = threading.Lock()
    Path(out).parent.mkdir(parents=True, exist_ok=True)
    with ThreadPoolExecutor(max(1, workers)) as ex:
        return list(ex.map(one, todo))


# ---------------------------------------------------------------- prompts

SYSTEM = """\
You help finish formal proofs of real hardware blocks written in Verilog.

Each block comes with its own checks: the assertions in its files, those of \
the bus checker modules it is proven against included. Its assumptions \
(mostly the bus rules its inputs follow) hold at every step. The checks are \
true of the block, but a one-step proof cannot show it yet: some state where \
every check holds can break one of them a clock step later. Your job is to \
write facts about the block's state that close this gap.

The facts you need:
- hold in every state the block can reach from reset, and
- together with the block's own checks, carry themselves forward: from any \
state where all of them hold, one clock step later they all hold again.

The checker tests both. It runs the block from reset for a few steps (a fact \
broken there is false), then takes one step from any state where every check \
and every fact holds. The proof is done when nothing breaks.

After a round that does not prove, the checker also counts how close your \
facts are: the fewest steps back at which the proof closes with them. \
Looking N steps back, the check assumes every check and fact held for N \
steps in a row before the step it tests; it tries """ + (
    ", ".join(map(str, LOOK_BACK_STEPS[:-1])) + f" and {LOOK_BACK_STEPS[-1]}") + """ \
steps back. Fewer is better, and the goal is 1: the one-step proof. A fact \
that breaks while counting is set aside and named, with the reason.

How a fact is written:
- module: the module it belongs to. It is added at the end of that module, \
so it can use that module's signals, registers and parameters, the \
formal-only ones included.
- names: only names of that module. The proof tool cannot reach inside an \
instance: a name such as chk.f_count, where chk is an instance, cannot be \
read (a name with a dot works only for a signal inside one of the module's \
own named generate blocks). A checker's values that the module already has \
on wires (the checker's outputs, connected in its instance, such as \
.f_count(chk_count)) are the module's own names: use those. A fact about a \
checker's inside signals goes in the checker's own module, in its own names, \
and must then hold for every instance of that checker.
- clock: null for a fact that holds at every moment. Give the module's \
clock name (used as posedge) only for a fact that uses $past, $stable, \
$rose, $fell or $changed.
- guard: null, or a condition under which the fact must hold (for example, \
out of reset, or a past-valid flag the module already has).
- expr: """ + description(inside_instances=False) + """. The guard follows \
the same rule.

Answer with JSON only: {"facts": [...]}. Give your full list every time: \
the facts you keep and any new ones."""

FORMAT = ('{"facts": [{"module": "...", "clock": null, "guard": null, '
          '"expr": "..."}]}')

SCHEMA = {
    "type": "object", "additionalProperties": False, "required": ["facts"],
    "properties": {"facts": {"type": "array", "items": {
        "type": "object", "additionalProperties": False,
        "required": ["module", "clock", "guard", "expr"],
        "properties": {"module": {"type": "string"},
                       "clock": {"type": ["string", "null"]},
                       "guard": {"type": ["string", "null"]},
                       "expr": {"type": "string"}}}}}}


def _script(row):
    for h, lines in sp.parse_cfg(row["config_local"]):
        if h == "script":
            return "".join(ln + "\n" for ln in sp._plain(lines))
    return ""


def _fact_json(f):
    return json.dumps({k: f.get(k) for k in ("module", "clock", "guard", "expr")})


def _steps_back_text(sb, facts):
    """The steps-back count for the model (24 Dec 2026), or "" when the
    count stopped short (a failure, or the run cap): nothing sure to tell."""
    n = steps_of(sb)
    if n is None:
        return ""
    goal = " (the goal is 1: the one-step proof)."
    aside = [f"fact {a['fact'] + 1} ({a['why']})" for a in sb.get("set_aside") or []
             if a["fact"] < len(facts)]
    who = "How close you are: with your facts, the proof" if facts else "With no facts, the proof"
    if n == 1 and aside:
        text = ("How close you are: with the facts below set aside, the rest prove the "
                "block in one step. Drop those and keep the rest.")
    elif n == NOT_WITHIN:
        text = f"{who} does not close even when the check looks back {LOOK_BACK_STEPS[-1]} steps{goal}"
    else:
        text = f"{who} closes when the check looks back {n} step{'s' if n != 1 else ''}{goal}"
    if aside:
        text += "\nSet aside while counting: " + "; ".join(aside) + "."
    return text


def _reply_text(reply, facts):
    """The checker's reply as the model reads it, with the steps-back count
    when there is one."""
    extra = _steps_back_text(reply.get("steps_back"), facts)
    return _checker_reply(reply, facts) + ("\n" + extra if extra else "")


def _checker_reply(reply, facts):
    tier, k = reply["tier"], reply.get("fact")
    named = (f"your fact {k + 1}: {_fact_json(facts[k])}"
             if k is not None and k < len(facts) else
             f"{reply.get('at')}: {reply.get('check') or '(the check at that line)'}")
    trace = reply.get("trace")
    if tier == "NOT_INDUCTIVE":
        lines = ["The checker's reply: the proof does not close in one step yet. "
                 "It found a state where every check of the block"
                 + (" and every one of your facts" if facts else "")
                 + " holds, and one clock step later this breaks:", f"  {named}"]
        if trace:
            lines += ["Signal values in that state -> one step later (a name "
                      "with a dot is inside an instance):", trace.rstrip()]
        lines.append(
            "That state can never happen in the real block (the author's proof "
            "shows the block's checks always hold), so a fact that rules it out "
            "is missing." if k is None else
            f"Either that state can never happen (then add a fact that rules it "
            f"out) or fact {k + 1} is not always true (then fix or drop it).")
        return "\n".join(lines)
    if tier == "FALSE":
        when = (f" at step {reply['step']} (step 0 is the reset state)"
                if reply.get("step") is not None else " in the reset state")
        lines = [f"The checker's reply: a run from reset breaks this{when}:", f"  {named}"]
        if trace:
            lines += ["Signal values at the first step -> the step where it "
                      "breaks:", trace.rstrip()]
        lines.append("Fix that fact or drop it.")
        return "\n".join(lines)
    if tier == "BAD_FACT":
        return (f"The checker's reply: your fact {k + 1} cannot be used: "
                f"{reply.get('detail')}. Fix it or drop it.")
    if tier == "TIMEOUT":
        return (f"The checker's reply: it ran out of time (over "
                f"{ONE_STEP_TIMEOUT_S} s) on these facts. Fewer or simpler "
                f"facts may help.")
    if tier == "ERROR":
        return ("The checker's reply: it could not run with these facts. The "
                "tool said:\n" + (reply.get("detail") or "(nothing)"))
    return f"The checker's reply: {tier}."


def build_prompt(row, facts, reply, ruled_out=(), note=None):
    """(system, user) for one round: the block's files, the facts so far,
    the checker's last reply. The author's answer is never in it."""
    parts = [f'The block "{row["block"]}", proof setup "{row.get("task") or "default"}".',
             "", "How the proof reads the block (SymbiYosys script):", _script(row),
             "The files:"]
    for name, text in _all_files(row).items():
        parts += [f"=== {name} ===", text.rstrip("\n"), ""]
    if facts:
        parts.append("Your facts so far:")
        parts += [f"  {k + 1}. {_fact_json(f)}" for k, f in enumerate(facts)]
    else:
        parts.append("You have no facts yet.")
    if ruled_out:
        parts.append("Facts already shown false (do not use them again):")
        parts += [f"  - {_fact_json(f)}" for f in ruled_out]
    if reply is not None:
        parts += ["", _reply_text(reply, facts)]
    if note:
        parts += ["", note]
    parts += ["", f"Answer with JSON only, in this form: {FORMAT}"]
    return SYSTEM, "\n".join(parts) + "\n"


# ---------------------------------------------------------------- rounds

UNREADABLE = ("Your last answer could not be read as JSON with a \"facts\" "
              "list of objects. Answer again in the form below.")
CUT_OFF = ("Your last answer was cut off at its length limit before the JSON "
           "was complete. Give a shorter answer: fewer facts, and less "
           "thinking before you answer.")


class Stopped(Exception):
    """The rounds broke off: why, the rounds done so far (paid for, so
    kept), and whether a rerun should try the block again."""

    def __init__(self, why, rounds=(), retry=True):
        super().__init__(why)
        self.why, self.rounds, self.retry = why, list(rounds), retry


def _state_after(rounds, start):
    """What the next round is shown, from the rounds so far: (facts so
    far, the checker's last reply, facts shown false, a note). A fact the
    steps-back count found false is shown false too (24 Dec 2026)."""
    facts, shown, ruled_out, note = [], start, [], None
    for r in rounds:
        if r["facts"] is None:              # no readable answer
            note = CUT_OFF if r.get("stop") == "length" else UNREADABLE
            continue
        facts, shown, note = r["facts"], r["reply"], None
        false = []
        if shown["tier"] == "FALSE" and shown["fact"] is not None:
            false.append(facts[shown["fact"]])
        for a in (shown.get("steps_back") or {}).get("set_aside") or []:
            if a["why"].startswith("false") and a["fact"] < len(facts):
                false.append(facts[a["fact"]])
        ruled_out += [f for k, f in enumerate(false) if f not in ruled_out + false[:k]]
    return facts, shown, ruled_out, note


def _count(steps_back, row, facts, work):
    """steps_back(row, facts, work), or a count that says why it failed:
    a broken count never stops the paid rounds."""
    try:
        return steps_back(row, facts, work)
    except Exception as exc:
        return {"steps": None, "kept": None, "set_aside": [], "tries": [],
                "stopped": f"the count failed: {type(exc).__name__}: {exc}"}


def solve(row, ask, work, max_rounds=MAX_ROUNDS, say=print, earlier=(), save=None,
          steps_back=None):
    """The rounds for one stuck proof. ask(system, user) -> (facts or
    None, usage, raw answer, how it ended: "ok", "length", ...). Each
    round: {round, shown, facts, names_inside_instances, reply, usage, raw,
    stop};
    `shown` is the reply the model was shown. `earlier`: rounds of a run
    that broke off, to go on from. save(round), if given, is called as soon
    as a round's answer is in and again once it is checked, so a run that
    stops never loses a paid answer (24 Dec 2026). steps_back(row, facts,
    work), if given, counts the steps back with no facts and after each
    round in COUNTED_TIERS, into the reply's "steps_back" (plan step 2, 24
    Dec 2026). Ends when the proof closes or after max_rounds; raises
    Stopped when it cannot go on (the rounds so far go with it)."""
    if row.get("use") == "test":
        raise ValueError(f"{row.get('block')} is held out for the test: never solved here")
    work = Path(work)
    save = save or (lambda entry: None)
    rounds = [dict(r) for r in earlier]
    if rounds:
        start = rounds[0]["shown"]
        last = rounds[-1]
        if last["facts"] is not None and last["reply"] is None:     # never checked
            try:
                last["reply"] = check_answer(row, last["facts"], work / f"round_{last['round']}",
                                             round_no=last["round"])
            except Exception as exc:
                raise Stopped(f"the check failed: {type(exc).__name__}: {exc}", rounds) from exc
            save(last)
        if last["reply"]["tier"] == "PROVEN":
            return rounds
        if (steps_back and last["facts"] and last["reply"]["tier"] in COUNTED_TIERS
                and "steps_back" not in last["reply"]):     # stopped before its count
            last["reply"]["steps_back"] = _count(steps_back, row, last["facts"],
                                                 work / f"round_{last['round']}_steps_back")
            save(last)
    else:
        start = check_answer(row, [], work / "round_0")
        if start["tier"] == "NOT_INDUCTIVE" and steps_back:
            start["steps_back"] = _count(steps_back, row, [], work / "round_0_steps_back")
        counted = steps_words(start.get("steps_back"))
        say(f"{row['block']}: round 0 (no facts): {start['tier']}"
            + (f", {counted}" if counted else ""))
        if start["tier"] == "PROVEN":
            raise Stopped("not stuck: with no facts the check says PROVEN", retry=False)
        if start["tier"] == "FALSE":
            raise Stopped(f"with no facts the check says FALSE at {start['at']}: a check "
                          f"of the block breaks from reset, which facts cannot fix",
                          retry=False)
        if start["tier"] != "NOT_INDUCTIVE":
            raise Stopped(f"with no facts the check gave {start['tier']}: "
                          f"{start.get('detail')}")
    for n in range(len(rounds) + 1, max_rounds + 1):
        facts, shown, ruled_out, note = _state_after(rounds, start)
        system, user = build_prompt(row, facts, shown, ruled_out, note)
        try:
            got, usage, raw, stop = ask(system, user)
        except Exception as exc:
            raise Stopped(f"the model call in round {n} failed: "
                          f"{type(exc).__name__}: {exc}", rounds) from exc
        entry = {"round": n, "shown": shown, "facts": None, "names_inside_instances": [],
                 "reply": None, "usage": usage, "raw": raw, "stop": stop}
        rounds.append(entry)
        if not isinstance(got, list):
            entry["reply"] = dict(_empty(), tier="NO_ANSWER", check=None, trace=None,
                                  seconds=0.0, detail=f"no facts list (the answer "
                                                      f"ended: {stop})")
            save(entry)
            say(f"{row['block']}: round {n}: no readable answer ({stop})")
            continue
        entry["facts"] = [clean_fact(f) for f in got]
        entry["names_inside_instances"] = names_inside_instances(entry["facts"], _all_files(row))
        save(entry)                     # paid for: kept before its check runs
        try:
            entry["reply"] = check_answer(row, entry["facts"], work / f"round_{n}", round_no=n)
        except Exception as exc:
            raise Stopped(f"the check in round {n} failed: {type(exc).__name__}: {exc}",
                          rounds) from exc
        save(entry)
        reply, k = entry["reply"], entry["reply"]["fact"]
        if steps_back and entry["facts"] and reply["tier"] in COUNTED_TIERS:
            reply["steps_back"] = _count(steps_back, row, entry["facts"],
                                         work / f"round_{n}_steps_back")
            save(entry)
        counted = steps_words(reply.get("steps_back"))
        say(f"{row['block']}: round {n}: {len(entry['facts'])} facts, {reply['tier']}"
            + (f" (fact {k + 1})" if k is not None else "")
            + (f", {counted}" if counted else ""))
        if reply["tier"] == "PROVEN":
            break
    return rounds


def same_as_author(facts, helpers):
    """How many facts match one of the author's helpers word for word
    (spaces ignored): GPT may have read wb2axip, so this is measured, and
    shown nowhere."""
    def norm(s):
        s = re.sub(r"\s+", "", s or "")
        while s.startswith("(") and s.endswith(")") and _balanced(s[1:-1]):
            s = s[1:-1]
        return s
    author = set()
    for h in helpers:
        t = h.get("text", "")
        a, b = t.find("("), t.rfind(")")
        if 0 <= a < b:
            author.add(norm(t[a + 1:b]))
    return sum(1 for f in facts or [] if norm(f.get("expr")) in author)


# ---------------------------------------------------------------- runs

def chosen_rows(rows_path, only=None):
    """The training stuck proofs: kept, and marked for training."""
    out = []
    for line in open(rows_path):
        r = json.loads(line)
        if r.get("use") == "train" and r.get("keep") and r.get("stuck_files"):
            if not only or r["block"] in only:
                out.append(r)
    return out


def read_facts(text):
    """The facts list from a JSON answer, or None."""
    try:
        obj = json.loads(text) if text else None
    except (TypeError, json.JSONDecodeError):
        return None
    facts = obj.get("facts") if isinstance(obj, dict) else None
    return facts if isinstance(facts, list) and all(isinstance(f, dict) for f in facts) else None


def make_ask(effort, max_tokens):
    import llm_client

    def ask(system, user):
        text, usage, stop = llm_client.call_claude(
            model="claude-opus-5-5", max_tokens=max_tokens, user=user,
            system=system, schema=SCHEMA, effort=effort,
            limit_s=CALL_LIMIT_S, retries=CALL_RETRIES)
        entry = llm_client.last_call() or {}
        return read_facts(text), usage, entry.get("raw") or text, stop
    return ask


def estimate(rows, models, rounds, max_tokens, typical_out=12000, typical_rounds=3):
    """Dollars before anything is paid: (lines, worst, likely). Tokens are
    counted as 3.2 characters each (code runs dense), and the discount
    OpenAI gives a repeated prompt start is left out, so both lean high."""
    import llm_client
    typical_rounds = min(typical_rounds, rounds)
    lines, worst, typical = [], 0.0, 0.0
    for r in rows:
        system, user = build_prompt(r, [], {"tier": "NOT_INDUCTIVE", "fact": None,
                                           "at": "x.v:1", "check": "", "trace": "x" * 4000})
        tokens_in = (len(system) + len(user)) / 3.2
        w = sum(llm_client.dollars(m, tokens_in * rounds, max_tokens * rounds) for m in models)
        t = llm_client.dollars(models[0], tokens_in * typical_rounds,
                               typical_out * typical_rounds)
        if len(models) > 1:         # say half the blocks need the second model
            t += 0.5 * llm_client.dollars(models[1], tokens_in * typical_rounds,
                                          typical_out * typical_rounds)
        worst, typical = worst + w, typical + t
        lines.append(f"  {r['block']:<16} {int(tokens_in):>7,} tokens a prompt   "
                     f"worst ${w:6.2f}   likely ${t:5.2f}")
    return lines, worst, typical


def _done(out):
    """The latest record of each (block, task, model) in `out`."""
    if not Path(out).exists():
        return {}
    got = {}
    for line in open(out):
        r = json.loads(line)
        got[(r["block"], r["task"], r["model"])] = r
    return got


def each_round_path(out):
    """Beside the records: one line per round as it happens (24 Dec 2026)."""
    out = Path(out)
    return out.with_name(out.stem + "_each_round" + out.suffix)


def _rounds_saved(path):
    """{(block, task, model): rounds} from the each-round file, the latest
    copy of each round (an answer is saved before its check and again
    after). A line cut off by a run that died mid-write is skipped."""
    got = defaultdict(dict)
    if Path(path).exists():
        for line in open(path):
            try:
                x = json.loads(line)
            except json.JSONDecodeError:
                continue
            got[(x["block"], x["task"], x["model"])][x["round"]["round"]] = x["round"]
    return {k: [v[n] for n in sorted(v)] for k, v in got.items()}


def _same_model(label, model):
    """Is a record's label ("openai:gpt-6.2-sol") this model, named with or
    without its route (23 Dec 2026: the free look-back found no records
    unless the terminal had LLM_PROVIDER=openai)?"""
    return label == model or label.split(":", 1)[-1] == model.split(":", 1)[-1]


def finished_unsolved(rows, out, model):
    """(row, record) for each block `model` finished without solving."""
    done = _done(out)
    got = []
    for r in rows:
        for (block, task, label), rec in done.items():
            if (block, task) == (r["block"], r["task"]) and _same_model(label, model) \
                    and not rec["solved"] and not rec.get("stopped"):
                got.append((r, rec))
                break
    return got


def _count_steps_back(row, facts, work):
    """The steps-back count during the rounds: look_back on the expert's
    ladder (seconds a block on the training blocks, 24 Dec 2026)."""
    return look_back(row, facts, work)


def run_blocks(rows, model, args, out, work, spin):
    """One model over the blocks. A block finished for this model is
    skipped; one whose rounds broke off goes on from them. Returns the
    records written."""
    import llm_client
    os.environ["OPENAI_MODEL"] = model
    label = llm_client.model_label(model)
    done, each = _done(out), each_round_path(out)
    saved = _rounds_saved(each)
    todo = []
    for r in rows:
        key = (r["block"], r["task"], label)
        rec = done.get(key)
        if rec is None:                 # never finished: go on from any saved rounds
            todo.append((r, saved.get(key, [])))
        elif rec.get("stopped") and rec.get("retry"):
            todo.append((r, max(saved.get(key, []), rec["rounds"], key=len)))
    state = {"done": 0, "proven": 0, "total": len(todo)}
    spin.label = lambda: (f"{model}: {state['done']}/{state['total']} blocks, "
                          f"{state['proven']} proven, "
                          f"${llm_client.spending()['spent']:.2f} spent")
    lock, ask = threading.Lock(), make_ask(args.effort, args.max_tokens)

    def one(item):
        r, earlier = item
        t0 = time.monotonic()
        folder = Path(work) / f"{r['block']}__{r['task'] or 'default'}" / model
        stopped = None

        def save(entry):
            line = json.dumps({"block": r["block"], "task": r["task"], "model": label,
                               "saved": datetime.now(timezone.utc).isoformat(),
                               "round": entry})
            with lock:
                with open(each, "a") as fh:
                    fh.write(line + "\n")
        try:
            rounds = solve(r, ask, folder, args.rounds, say=spin.say, earlier=earlier,
                           save=save, steps_back=_count_steps_back)
        except Stopped as e:
            rounds, stopped = e.rounds, e
        except Exception as e:                  # a bug here: keep nothing, try again later
            rounds, stopped = list(earlier), Stopped(f"{type(e).__name__}: {e}", earlier)
        last = rounds[-1] if rounds else None
        solved = bool(last and last["reply"] and last["reply"]["tier"] == "PROVEN")
        rec = {"block": r["block"], "task": r["task"], "model": label,
               "effort": args.effort, "max_rounds": args.rounds,
               "finished": datetime.now(timezone.utc).isoformat(),
               "solved": solved, "rounds_used": len(rounds),
               "final_facts": last["facts"] if solved else None,
               "same_as_author": same_as_author(last["facts"] if solved else None,
                                                r.get("author_helpers_side_test_only", [])),
               "spent": round(sum(llm_client.dollars(label, (x["usage"] or {}).get("input", 0),
                                                     (x["usage"] or {}).get("output", 0))
                                  for x in rounds), 4),
               "rounds_reaching_inside_instances": sum(
                   1 for x in rounds if x.get("names_inside_instances")),
               "score": block_score(rounds),
               "seconds": round(time.monotonic() - t0, 1), "rounds": rounds}
        if stopped:
            rec.update(stopped=stopped.why, retry=stopped.retry)
        with lock:
            with open(out, "a") as fh:
                fh.write(json.dumps(rec) + "\n")
            state["done"] += 1
            state["proven"] += solved
        score = rec["score"]
        spin.say(f"{r['block']}: " + (f"stopped ({stopped.why})" if stopped else
                                      "PROVEN" if solved else "not solved")
                 + f" after {len(rounds)} rounds, ${rec['spent']:.2f}"
                 + (f"; partial credit {score['score']:.2f}" if score and not solved else ""))
        return rec

    with ThreadPoolExecutor(max(1, args.workers)) as ex:
        return list(ex.map(one, todo))


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--rows", default=str(ROWS))
    ap.add_argument("--only", nargs="*")
    ap.add_argument("--model", default=FIRST_MODEL)
    ap.add_argument("--then", help="a second model, fresh, on the blocks the first "
                                   "finished without solving")
    ap.add_argument("--rounds", type=int, default=MAX_ROUNDS)
    ap.add_argument("--effort", default=EFFORT)
    ap.add_argument("--max-tokens", type=int, default=MAX_TOKENS)
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--out", default=str(OUT))
    ap.add_argument("--calls", default=str(CALLS))
    ap.add_argument("--work", default=str(WORK))
    ap.add_argument("--estimate", action="store_true", help="the cost estimate only; nothing paid")
    ap.add_argument("--look-back", action="store_true",
                    help="free: for each block --model finished without solving, how many "
                         "steps back its facts need, beside the expert's")
    ap.add_argument("--look-back-out", default=str(LOOK_BACK_OUT))
    args = ap.parse_args(argv)

    rows = chosen_rows(args.rows, args.only)
    models = [args.model] + ([args.then] if args.then else [])
    if not rows:
        sys.exit(f"no training stuck proofs in {args.rows}"
                 + (f" named {args.only}" if args.only else ""))
    if args.look_back:
        from run import Spinner                                  # noqa: E402
        todo = finished_unsolved(rows, args.out, args.model)
        print(f"{len(todo)} blocks {args.model} finished without solving; steps tried: "
              f"{', '.join(map(str, LOOK_BACK_STEPS))}")
        with Spinner("measuring steps back") as spin:
            measure_look_back(todo, args.work, args.look_back_out, say=spin.say,
                              workers=args.workers)
        print(f"results in {args.look_back_out}")
        return
    lines, worst, typical = estimate(rows, models, args.rounds, args.max_tokens)
    print(f"{len(rows)} training stuck proofs; models: {', '.join(models)}; "
          f"up to {args.rounds} rounds each")
    print("\n".join(lines))
    print(f"estimate: likely about ${typical:.2f}; at most ${worst:.2f} "
          f"(every round used, every answer at its {args.max_tokens:,}-token limit)")
    if args.estimate:
        return
    if os.environ.get("LLM_PROVIDER") != "openai":
        sys.exit("set LLM_PROVIDER=openai first (and OPENAI_API_KEY); nothing was called")

    import llm_client
    from run import Spinner                                      # noqa: E402
    Path(args.out).parent.mkdir(parents=True, exist_ok=True)
    with llm_client.call_log(args.calls), Spinner("starting") as spin:
        run_blocks(rows, args.model, args, args.out, args.work, spin)
        if args.then:
            left = [r for r, _ in finished_unsolved(rows, args.out, args.model)]
            run_blocks(left, args.then, args, args.out, args.work, spin)
    keys = {(r["block"], r["task"]) for r in rows}
    recs = [rec for rec in _done(args.out).values() if (rec["block"], rec["task"]) in keys]
    solved = {(rec["block"], rec["task"]) for rec in recs if rec["solved"]}
    waiting = {(rec["block"], rec["task"]) for rec in recs
               if rec.get("stopped") and rec.get("retry")} - solved
    print(f"\n{len(solved)} of {len(keys)} blocks proven"
          + (f"; {len(waiting)} stopped part-way (a rerun goes on with them)" if waiting else "")
          + f"; results in {args.out}")
    partial = sorted((rec["block"], rec["score"]) for rec in recs
                     if rec.get("score") and not rec["solved"])
    if partial:
        print("partial credit of the unsolved blocks: " + ", ".join(
            f"{b} {s['score']:.2f} ({steps_words({'steps': s['steps']})}; "
            f"{steps_words({'steps': s['no_facts_steps']})} with no facts)"
            for b, s in partial))


if __name__ == "__main__":
    main()
