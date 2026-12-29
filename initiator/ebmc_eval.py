"""EBMC adapter for the large_lemma_miners benchmarks.

Injects OUR invariants into THEIR benchmark files exactly the way their
evaluator does (src/evaluation.py in the large_lemma_miners repo), and
judges with THEIR commands and verdict rules - so a number produced here
is comparable to their tables, not a private redefinition of the task.

Their conventions, ported:
- a lemma is a named block:  property lemmaN; <expr>; endproperty
- lemmas are inserted after the LAST endproperty of the file
- modes: correctness (assert lemma conjunction, unbounded engine),
  k_induction (lemma set inductive, --k-induction --bound 5),
  one_inductive_with_prop (lemmas AND prop 1-inductive),
  timing_with_lemmas (assume lemmas, assert prop, BMC bound 30)
- --reset rst appended when the file has an rst input; --trace always
- timeout 120s; "PROVED up to bound" counts as TIMEOUT, not PROVEN

  venv/bin/python initiator/ebmc_eval.py --file <bench.sv> --mode k_induction \\
      --lemmas "x <= 4'd8" "y == x"           # needs EBMC_PATH
  ... --dry      # print instrumented file + command, run nothing
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from oracle.fact_rule import problem                         # noqa: E402

EBMC = os.getenv("EBMC_PATH", "ebmc")
# their EBMC_TIMEOUT. Raising it is a deviation from their protocol, so
# it is a setting rather than an edit: both sides of a before/after
# comparison must use the same value and the runs record which.
TIMEOUT_S = int(os.getenv("EBMC_TIMEOUT_S", "120"))
K_INDUCTION_BOUND = 5  # their EBMC_K_FOR_INDUCTION
BMC_BOUND = 30         # their EBMC_BMC_BOUND

_ENDPROPERTY = re.compile(r"^.*endproperty\s*(//.*)?$")
_MODULE = re.compile(r"^\s*module\s+([A-Za-z_]\w*)", re.M)
_RST = re.compile(r"\binput(?:\s+(?:reg|logic|wire))?\s+rst\b", re.M)


def wrap_lemmas(exprs, prefix=""):
    """Their canonical few-shot form: the lemma carries the same clocking
    prefix as the file's own property."""
    p = (prefix + " ") if prefix else ""
    return [f"property lemma{i}; {p}({e}); endproperty"
            for i, e in enumerate(exprs)]


def clocking_prefix(source):
    """The @(posedge ...) disable iff (...) prefix of the file's own
    prop, so injected lemmas are clocked identically. Empty if bare."""
    m = re.search(r"property\s+prop\s*;\s*(.*?)\s*endproperty", source, re.S)
    if not m:
        return ""
    body = m.group(1).strip()
    pm = re.match(r"(@\([^)]*\)(?:\s*disable\s+iff\s*\([^)]*\))?)", body)
    return pm.group(1).strip() if pm else ""


def insert_index(lines):
    """Line index just after the file's last endproperty - their
    _find_insert_at_index."""
    hits = [i for i, l in enumerate(lines) if _ENDPROPERTY.match(l)]
    if not hits:
        raise ValueError("no endproperty in benchmark file")
    return hits[-1] + 1


def directives(names, mode):
    ands = " and ".join(names)
    if mode in ("correctness", "correctness_bounded"):
        return [f"assert property({ands}); \n"]
    if mode in ("one_induction", "k_induction"):
        return [f"assert property({ands}); \n"]
    if mode == "one_inductive_with_prop":
        return [f"assert property({' and '.join(names + ['prop'])}); \n"]
    if mode == "timing_with_lemmas":
        return [f"assume property ({n}); \n" for n in names] + \
               ["assert property (prop); \n"]
    if mode == "timing_without_lemmas":
        return ["assert property (prop); \n"]
    raise ValueError(f"unknown mode {mode!r}")


_ONE_BIT_ENUM = re.compile(r"\benum\s+logic\s*\{")


def normalize(source):
    """Spell a one-bit enum's width out: `enum logic {` becomes
    `enum logic [0:0] {`, the same type. EBMC 6.0 (0308d417) crashes while
    type-checking the short form (invariant violation in numeric_cast_v,
    found 6 Oct 2026), and the six files that use it (the gulwani_fig1a
    family, five hard and one easy) were set aside as unjudgeable for
    every model since 23 Sep. Applied to every variant, for every model."""
    return _ONE_BIT_ENUM.sub("enum logic [0:0] {", source)


def refused(lemma_exprs, source=None):
    """Why the first lemma the shared fact rule refuses may not be used, or
    None (oracle/fact_rule.py, 23 Dec 2026). A lemma is written as
    `property lemmaN; (LEMMA); endproperty`, so one that closed its own
    bracket could end the property and add an assumption. No answer ever
    scored PROVEN used anything the rule refuses (checked 23 Dec 2026 on
    23,694 saved answers). With the file's text (`source`) the functions
    and named constants a lemma uses are read too (27 Dec 2026)."""
    for e in lemma_exprs:
        why = problem(e, source)
        if why:
            return f"lemma {e!r} {why}"
    return None


def build_variant(source, lemma_exprs, mode):
    why = refused(lemma_exprs, source)
    if why:
        raise ValueError(why)
    lines = normalize(source).splitlines(keepends=True)
    at = insert_index(lines)
    blocks = [b + "\n" for b in wrap_lemmas(lemma_exprs,
                                             clocking_prefix(source))]
    lines[at:at] = blocks
    at += len(blocks)
    names = [f"lemma{i}" for i in range(len(lemma_exprs))]
    lines[at:at] = directives(names, mode)
    return "".join(lines)


def top_module(source):
    """The reset has to be scoped to the file's own top module. Most of
    their files declare `module main`, but the hard set names the module
    after the design, and `--reset main.rst` there dies with "failed to
    parse reset constraint" - which we were scoring as the model's miss."""
    mods = _MODULE.findall(source)
    if "main" in mods:
        return "main"
    return mods[-1] if mods else "main"


def ebmc_command(path, mode, rst, ebmc="ebmc", source=""):
    cmd = {
        "correctness": f"{ebmc} {path}",
        "one_induction": f"{ebmc} {path} --k-induction --bound 1",
        "one_inductive_with_prop": f"{ebmc} {path} --k-induction --bound 1",
        "correctness_bounded": f"{ebmc} {path} --bound {BMC_BOUND}",
        "k_induction": f"{ebmc} {path} --k-induction --bound {K_INDUCTION_BOUND}",
        "timing_with_lemmas": f"{ebmc} {path} --bound {BMC_BOUND}",
        "timing_without_lemmas": f"{ebmc} {path} --bound {BMC_BOUND}",
    }[mode]
    if rst:
        # ebmc 6.0 wants the module-scoped name; every benchmark file in
        # large_lemma_miners declares `module main`
        cmd += f" --reset {top_module(source)}.rst"
    return cmd + " --trace"


def parse_verdict(stdout, stderr, mode):
    """Their run_ebmc result logic, condensed to a verdict string."""
    strict = r"^\*\* Results:.* PROVED\s*$"
    bounded = r"^\*\* Results:.*PROVED up to bound.*"
    if re.search(bounded, stdout, re.M | re.S):
        return "TIMEOUT"
    pattern = strict if mode == "correctness" else "PROVED"
    if re.search(pattern, stdout, re.M | re.S):
        return "PROVEN"
    if "REFUTED" in stdout:
        return "CEX"
    if "INCONCLUSIVE" in stdout:
        return "INCONCLUSIVE"
    if "FAILURE:" in stdout or "Assertion failure" in stdout:
        return "ERROR"
    if stderr:
        return "ERROR"
    return "TIMEOUT"


JUDGEABLE_CACHE = Path(__file__).resolve().parent.parent / "results" \
    / "judgeable.json"


def judgeable(bench_path, cache=JUDGEABLE_CACHE, _run=None):
    """Can this benchmark be judged at all in one_inductive_with_prop?

    Some files error with NO lemmas attached, so no answer can ever
    succeed on them and they are not part of any model's denominator.
    Two causes, both measured 23 Sep 2026: a property that spans cycles
    (`|-> ##2`, `s_nexttime`), which EBMC's k-induction mode refuses, and
    the gulwani_fig1a family, where EBMC crashes on the file itself.

    Measured once per file and cached, because it is a property of the
    benchmark, not of the model being scored: 9 of 78 in the easy set,
    5 of 31 in the hard set."""
    import tempfile
    runner = _run or run
    path = Path(bench_path)
    cache = Path(cache)
    known = {}
    if cache.exists():
        known = json.loads(cache.read_text())
    if path.name in known:
        return known[path.name]["judgeable"]

    with tempfile.TemporaryDirectory() as d:
        res = runner(path, [], "one_inductive_with_prop", d)
    ok = res["verdict"] != "ERROR"
    known[path.name] = {"judgeable": ok, "without_lemmas": res["verdict"]}
    cache.parent.mkdir(parents=True, exist_ok=True)
    cache.write_text(json.dumps(known, indent=2, sort_keys=True))
    return ok


def run(bench_path, lemma_exprs, mode, workdir):
    source = Path(bench_path).read_text()
    why = refused(lemma_exprs, source)
    if why:                       # as a lemma the tool cannot read: ERROR
        return {"verdict": "ERROR", "time": 0.0, "cmd": None, "info": why,
                "stdout_tail": "", "stdout": "", "stderr": why}
    variant = build_variant(source, lemma_exprs, mode)
    out = Path(workdir) / f"{Path(bench_path).stem}_{mode}.sv"
    out.write_text(variant)
    cmd = ebmc_command(out, mode, rst=bool(_RST.search(source)), ebmc=EBMC,
                       source=source)
    t0 = time.perf_counter()
    try:
        r = subprocess.run(cmd, shell=True, capture_output=True, text=True,
                           errors="replace", timeout=TIMEOUT_S)
    except subprocess.TimeoutExpired as e:
        return {"verdict": "TIMEOUT", "time": TIMEOUT_S, "cmd": cmd,
                "stdout": _text(e.stdout), "stderr": _text(e.stderr)}
    # the whole output too (8 Oct 2026): a score must be checkable against
    # what the tool printed
    return {"verdict": parse_verdict(r.stdout, r.stderr, mode),
            "time": round(time.perf_counter() - t0, 2), "cmd": cmd,
            "stdout_tail": r.stdout[-400:], "stdout": r.stdout,
            "stderr": r.stderr}


def _text(x):
    """A timed-out run's partial output, which may come back as bytes."""
    if x is None:
        return ""
    return x.decode(errors="replace") if isinstance(x, bytes) else x


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--file", required=True, help="benchmark .sv")
    p.add_argument("--mode", default="k_induction",
                   choices=["correctness", "one_induction",
                            "one_inductive_with_prop", "k_induction",
                            "timing_with_lemmas", "timing_without_lemmas"])
    p.add_argument("--lemmas", nargs="*", default=[],
                   help="invariant expressions (plain boolean SVA bodies)")
    p.add_argument("--dry", action="store_true",
                   help="print instrumented file + command, run nothing")
    args = p.parse_args()

    source = Path(args.file).read_text()
    if args.dry:
        print(build_variant(source, args.lemmas, args.mode))
        print("# command:", ebmc_command(args.file, args.mode,
                                         rst=bool(_RST.search(source)),
                                         ebmc=EBMC, source=source))
        return
    import tempfile
    with tempfile.TemporaryDirectory() as d:
        res = run(args.file, args.lemmas, args.mode, d)
    print(f"{res['verdict']}  ({res['time']}s)")
    print("cmd:", res["cmd"])
    if res["verdict"] != "PROVEN":
        print(res.get("stdout_tail", ""))


if __name__ == "__main__":
    main()
