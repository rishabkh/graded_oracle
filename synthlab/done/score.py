"""Scores one batch of designs against DEFINITION.md, and saves the
evidence for every design it calls HARD (28 Dec 2026). Run it through
score.sh; every path is from the repo root.

  bash synthlab/done/score.sh \\
    --designs <the designs the pipeline kept> \\
    --initiator-log <its log> --extender-log <its log> \\
    --labels <labels> [<corrections> ...] \\
    --kept-before <designs kept before this batch> ... \\
    --parents <files that hold the parents of grown designs> ... \\
    --held-out-lists initiator/logs \\
    --work <folder> --evidence synthlab/evidence --out <scores.json>

A batch with no grown designs, or with nothing kept before it, says `none`
there: a list left out by mistake would let old copies pass as new.

The hard share is out of all tries that night (every line of the two
logs), so making few designs, or dropping weak ones, cannot raise it.

One rule per check (checks.py), cheapest first; a design stops at its
first no, unless --every-rule. pdr runs last, in a stage of its own with
nothing beside it, and there are never more checks at once than the
machine has cores: a time limit means something only on a quiet machine.
--limit 60 is the screen, --limit 600 the final hard set.

A run that stops picks up where it was: every tool answer is a line in
<work>/results.jsonl, used again only for the same design text, the same
facts and the same checker files.

  bash synthlab/done/score.sh --recheck synthlab/evidence/<id> ...

runs every check of those designs again from what the evidence holds and
prints any answer or number that differs.
"""
import argparse
import gzip
import hashlib
import json
import os
import platform
import re
import shutil
import statistics
import subprocess
import sys
import threading
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from functools import lru_cache
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path.insert(0, str(HERE))
import checks                                                    # noqa: E402
import logic                                                     # noqa: E402
import memory                                                    # noqa: E402
from checks import Result, held_out_codes                        # noqa: E402
from build_corpus import state_bits                              # noqa: E402
from likeness import windows                                     # noqa: E402
from log_lines import (read_log, start_on_a_fresh_line,          # noqa: E402
                       unreadable_note)
from run import Spinner                                          # noqa: E402

# in the order they are asked; a grown design has one more than a start
RULES = ("made_by_gpt", "labeled", "kind_allowed", "short_enough",
         "not_a_copy", "no_tricks", "input_rules", "new_logic", "proven",
         "each_fact_needed", "needs_facts", "needs_a_new_fact", "busy",
         "too_hard_for_pdr")
GROWN_ONLY = "needs_a_new_fact"
NEW_LOGIC = "new_logic"
NEED_THE_FACTS = ("each_fact_needed",)
SCREEN_S, FINAL_S = 60, 600
CPUS = Path("/sys/devices/system/cpu")
SIZES = ((0, 100), (100, 300), (300, 1000), (1000, None))
BROKE = "the check broke"
NO_ANSWER = "no answer: "
ARRAY = re.compile(r"^\s*(?:reg|logic)\b[^;=]*?\w\s*\[[^\]]+\]\s*[;,]", re.M)
ZIP_OVER = 100_000              # a log longer than this is kept zipped
# numbers a rerun may change without anything being wrong: how long things
# took, and which of many good runs the solver happened to find
MAY_DIFFER = frozenset("""
    pdr_seconds pdr_again_seconds pdr_wall_s pdr_rc machine_load cores
    compared_with
    logic_compared_with registers_changed did_not_change
    outputs_in_a_run_of_their_own drops_with_no_answer
""".split())
# everything a verdict depends on: a change in any of these files makes
# every saved answer too old to use
CHECKER_FILES = (
    "synthlab/done/DEFINITION.md", "synthlab/done/checks.py",
    "synthlab/done/logic.py",
    "synthlab/done/score.py", "synthlab/done/score.sh",
    "oracle/fact_rule.py", "oracle/inject.py", "oracle/same_design.py",
    "oracle/sby.py", "oracle/trace.py", "training/one_step.py",
    "training/trim_answers.py", "extender/prover_readings.py",
    "extender/build_corpus.py", "extender/log_lines.py",
    "initiator/likeness.py", "initiator/catalog_kinds.py")


# --- the machine and the checker -------------------------------------------

def cores():
    """How many checks may run at once: the fast cores, on a laptop that
    has slow ones too. Two threads of one core are one core."""
    if sys.platform == "darwin":
        r = subprocess.run(["sysctl", "-n", "hw.perflevel0.physicalcpu"],
                           capture_output=True, text=True)
        if r.stdout.strip().isdigit():
            return int(r.stdout)
    if hasattr(os, "sched_getaffinity"):
        mine, seen = os.sched_getaffinity(0), set()
        for c in mine:
            try:
                seen.add((CPUS / f"cpu{c}/topology/thread_siblings_list"
                          ).read_text().strip())
            except OSError:
                return len(mine)
        return len(seen)
    return os.cpu_count() or 1


def cpu():
    """The processor's name: a time limit says more with it beside it."""
    if sys.platform == "darwin":
        return subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"],
                              capture_output=True, text=True).stdout.strip()
    try:
        return re.search(r"model name\s*:\s*(.+)",
                         Path("/proc/cpuinfo").read_text()).group(1)
    except (OSError, AttributeError):
        return platform.machine()


def workers(asked):
    return max(1, min(asked or cores(), cores()))


def _sha(data):
    return hashlib.sha256(data if isinstance(data, bytes)
                          else data.encode()).hexdigest()


def _file_shas():
    return {f: _sha((ROOT / f).read_bytes()) for f in CHECKER_FILES
            if (ROOT / f).exists()}


def fingerprint():
    return _sha(json.dumps([_file_shas(), tools()], sort_keys=True))


def _git(*args):
    r = subprocess.run(["git", *args], cwd=ROOT, capture_output=True,
                       text=True)
    return r.stdout


@lru_cache(maxsize=1)
def checker():
    changed = [l[3:] for l in _git("status", "--porcelain", "--",
                                   *CHECKER_FILES).splitlines()]
    return {"commit": _git("rev-parse", "HEAD").strip(),
            "files_not_as_in_that_commit": changed, "files": _file_shas()}


@lru_cache(maxsize=1)
def tools():
    out = {}
    for name, ask in {"yosys": ["yosys", "-V"], "sby": ["sby", "--version"],
                      "yices": ["yices", "--version"],
                      "z3": ["z3", "--version"]}.items():
        try:
            r = subprocess.run(ask, capture_output=True, text=True, timeout=60)
            # the version and commit, without who built it and for what
            out[name] = ((r.stdout or r.stderr).strip().splitlines()
                         or ["?"])[0]
            out[name] = re.split(r"-dirty|, Release", out[name])[0]
        except (OSError, subprocess.TimeoutExpired):
            out[name] = "not found"
    return out


# --- what a batch is made of -----------------------------------------------

def _rows(paths, what):
    out = []
    for path in [] if list(paths) == ["none"] else paths:
        if not Path(path).exists():
            sys.exit(f"no {what} at {path}; nothing was scored")
        rows, bad = read_log(path)
        if bad:
            print(unreadable_note(path, bad), file=sys.stderr)
        out += rows
    return out


class Batch:
    """The designs of one batch and all that is known about them."""

    def __init__(self, a):
        self.designs = _rows([a.designs], "designs file")
        ids = Counter(r["id"] for r in self.designs)
        twice = [i for i, n in ids.items() if n > 1]
        if twice:
            sys.exit(f"{a.designs} holds {twice[0]} more than once; "
                     "nothing was scored")
        self.records = {}
        for r in _rows(a.initiator_log, "initiator log"):
            self.records[("start", r.get("run_id"), r.get("attempt"))] = r
        for r in _rows(a.extender_log, "extender log"):
            self.records[("grown", r.get("extension_id"))] = r
        self.labels = {}
        for r in _rows(a.labels, "labels file"):
            self.labels[r["key"]] = {**self.labels.get(r["key"], {}), **r}
        self.kept_before = _rows(a.kept_before, "kept designs file")
        self.known = {}
        for r in [*_rows(a.parents, "parents file"), *self.kept_before,
                  *self.designs]:
            if self.known.setdefault(r["id"], r)["verilog"] != r["verilog"]:
                sys.exit(f"two different designs are called {r['id']}, so a "
                         "copy or a parent could be mistaken; nothing was "
                         "scored")
        self.codes = held_out_codes(a.held_out_lists)
        self._before = {r["id"]: r["verilog"] for r in self.kept_before}
        self._windows = {}

    def _runs(self, text):
        return self._windows.setdefault(text, windows(text))

    def record_of(self, row):
        if row.get("source_extension_id"):
            return self.records.get(("grown", row["source_extension_id"]))
        return self.records.get(("start", row.get("source_run_id"),
                                 row.get("source_attempt")))

    def parents(self, row):
        """The parents' rows; None in place of one that is not known."""
        return [self.known.get(p) for p in (row.get("parent"),
                                            row.get("parent2")) if p]

    def kinds(self, row, seen=()):
        """What the initiator was asked for: the design's own, or that of
        every start it was grown from."""
        if row is None or row["id"] in seen:
            return [None]
        if not row.get("parent"):
            return [row.get("construct")]
        return [k for p in self.parents(row)
                for k in self.kinds(p, (*seen, row["id"]))]

    def earlier_ids(self, row):
        """The ids of every design kept before this one."""
        ids = dict.fromkeys(self._before)
        for r in self.designs:
            if r["id"] == row["id"]:
                break
            ids[r["id"]] = None
        ids.update(dict.fromkeys(p["id"] for p in self.parents(row) if p))
        return list(ids)

    def earlier(self, row):
        """{id: 5-word runs} of every design kept before this one."""
        return {i: self._runs(self.known[i]["verilog"])
                for i in self.earlier_ids(row)}

    def text_of(self, i):
        return self.known[i]["verilog"]


class Shapes:
    """The logic behind each design's properties (logic.py), worked out
    once per design: `known` files hold those of the designs kept before
    synthlab, <work>/shapes.jsonl the rest."""

    def __init__(self, work, known=()):
        self.path = Path(work) / "shapes.jsonl"
        self.lock, self.have = threading.Lock(), {}
        for path in [*known, self.path]:
            rows, bad = read_log(path)
            if bad:
                print(unreadable_note(path, bad), file=sys.stderr)
            self.have.update({r["design"]: logic.read(json.dumps(r["shapes"]))
                              for r in rows if r["how"] == self.how()})
        start_on_a_fresh_line(self.path)

    @staticmethod
    def how():
        """A change in how shapes are made makes the saved ones useless."""
        return _sha(json.dumps([tools()["yosys"]] + [
            _sha((ROOT / f).read_bytes()) for f in (
                "synthlab/done/logic.py", "oracle/same_design.py")]))

    @staticmethod
    def key(row):
        return _sha(json.dumps([row["verilog"], row["top_module"]]))

    def of(self, row):
        """The shapes, or None when yosys cannot read the design."""
        key = self.key(row)
        if key not in self.have:
            try:
                got = logic.shapes(row["verilog"], row["top_module"])
            except checks.CouldNotCheck:
                return None
            with self.lock:
                self.have[key] = got
                with open(self.path, "a") as fh:
                    fh.write(json.dumps({
                        "id": row["id"], "design": key, "how": self.how(),
                        "shapes": json.loads(logic.write(got))}) + "\n")
        return self.have[key]


def made_by_gpt(row, record):
    """Every design comes from the initiator or the extender using GPT:
    its text and facts are, word for word, what that program's log says
    the model answered."""
    if record is None:
        return Result(None, "no log says which model made it")
    if "extension_id" in record:
        wrote = {"verilog": record.get("child_verilog"),
                 "invariants": record.get("invariants")}
        same = (record.get("parent_id"), record.get("parent2_id")) == (
            row.get("parent"), row.get("parent2"))
        by, where = "extender", record["extension_id"]
    else:
        wrote = json.loads(record.get("raw_json") or "{}")
        same = wrote.get("top_module") == row["top_module"]
        by, where = "initiator", f"{record['run_id']}/{record['attempt']}"
    numbers = {"model": record.get("model"), "by": by, "log_line": where}
    if not same or any(wrote.get(k) != row[k]
                       for k in ("verilog", "invariants")):
        return Result(False, "its text is not what the log says the model "
                             "wrote", numbers)
    if "gpt-" not in str(record.get("model")):
        return Result(False, f"made by {record.get('model')}, not GPT",
                      numbers)
    return Result(True, numbers=numbers)


def kinds_allowed(kinds, codes):
    got = [checks.kind_allowed(k, codes) for k in kinds]
    return next((g for want in (False, None) for g in got if g.ok is want),
                got[0] if got else Result(None, "its kind is not known"))


# --- one design ------------------------------------------------------------

def _ask(rule, given, facts, limit_s, work, kept):
    """One tool check. `kept`: {id: its shapes} for the copy check."""
    row = given["row"]
    if rule == NEW_LOGIC:
        missing = [i for i, sets in kept.items() if sets is None]
        if missing:         # of those before the sprint, none gets here
            return Result(None, "the logic of kept designs could not be "
                                f"read: {', '.join(missing[:3])}")
        return logic.new_logic(row, kept, work)
    if rule == "no_tricks":
        return checks.no_tricks(row)
    if rule == "each_fact_needed":
        return checks.each_fact_needed(row, facts, work)
    if rule == "needs_a_new_fact":
        if None in given["parents"]:
            return Result(None, "one of its parents was not found")
        return checks.needs_a_new_fact(
            row, [f for p in given["parents"] for f in p["invariants"]], work)
    if rule == "too_hard_for_pdr":
        return checks.too_hard_for_pdr(row, work, limit_s)
    if rule == "size":
        bits = state_bits(row["verilog"], row["top_module"])
        return Result(True if bits is not None else None,
                      numbers={"state_bits": bits})
    return {"input_rules": checks.input_rules, "proven": checks.proven,
            "needs_facts": checks.needs_facts, "busy": checks.busy
            }[rule](row, work)


def ask(rule, given, facts, limit_s, work, keep_runs=False, kept=None):
    """A tool check in a folder of its own. A crash is no answer. The run
    folders go once their logs are read, unless they are asked for."""
    folder = Path(work) / "runs" / f"{given['row']['id']}_{rule}"
    shutil.rmtree(folder, ignore_errors=True)
    folder.mkdir(parents=True)
    try:
        return _ask(rule, given, facts, limit_s, folder, kept or {})
    except Exception as exc:
        return Result(None, f"{BROKE}: {type(exc).__name__}: {exc}"[:400])
    finally:
        if not keep_runs:
            shutil.rmtree(folder, ignore_errors=True)


def plain_answers(given, pool, codes):
    """The rules that need no tool."""
    row = given["row"]
    return {"made_by_gpt": made_by_gpt(row, given["record"]),
            "labeled": checks.labeled(given["label"]),
            "kind_allowed": kinds_allowed(given["kinds"], codes),
            "short_enough": checks.short_enough(row),
            "not_a_copy": checks.not_a_copy(row, pool)}


def rules_for(given):
    return [r for r in RULES if r != GROWN_ONLY or given["parents"]]


class Saved:
    """Tool answers already made, one line each in <work>/results.jsonl,
    their logs beside it."""

    def __init__(self, work):
        self.work = Path(work)
        self.work.mkdir(parents=True, exist_ok=True)
        self.path = self.work / "results.jsonl"
        rows, bad = read_log(self.path)
        if bad:
            print(unreadable_note(self.path, bad), file=sys.stderr)
        start_on_a_fresh_line(self.path)
        self.lock, self.print = threading.Lock(), fingerprint()
        self.lines = {(r["key"], r["rule"]): r for r in rows
                      if r["checker"] == self.print}

    def key(self, rule, given, limit_s, kept=None):
        row = given["row"]
        parts = [row["verilog"], row["top_module"], row["invariants"]]
        if rule == GROWN_ONLY:
            parts.append([p and p["invariants"] for p in given["parents"]])
        if rule == NEW_LOGIC:
            parts.append(sorted(_sha(logic.write(s)) if s is not None else i
                                for i, s in kept.items()))
        if rule == "too_hard_for_pdr":
            parts.append(limit_s)
        return _sha(json.dumps(parts))

    def get(self, rule, key):
        r = self.lines.get((key, rule))
        if r is None or r["ok"] is None:
            return None         # no answer last time: that is asked again
        try:
            logs = {n: gzip.decompress((self.work / p).read_bytes()
                                       ).decode() for n, p in r["logs"].items()}
        except OSError:
            return None                 # its log is gone, so it is no answer
        return Result(r["ok"], r["why"], r["numbers"], logs)

    def put(self, rule, key, row_id, got, seconds):
        folder = self.work / "logs" / key[:16]
        folder.mkdir(parents=True, exist_ok=True)
        logs = {}
        for name, text in got.logs.items():
            path = folder / f"{rule}__{name}.gz"
            path.write_bytes(gzip.compress(text.encode(), mtime=0))
            logs[name] = str(path.relative_to(self.work))
        line = {"id": row_id, "rule": rule, "key": key, "ok": got.ok,
                "why": got.why, "numbers": got.numbers, "logs": logs,
                "seconds": round(seconds, 1), "checker": self.print}
        with self.lock:
            with open(self.path, "a") as fh:
                fh.write(json.dumps(line) + "\n")
            self.lines[(key, rule)] = line


# --- the evidence ----------------------------------------------------------

def save_evidence(folder, given, answers, limit_s, state):
    """Everything behind one HARD claim. Written beside its place and moved
    in whole, so a run that stops never leaves half of one."""
    folder = Path(folder)
    new = folder.with_name(folder.name + ".new")
    shutil.rmtree(new, ignore_errors=True)
    new.mkdir(parents=True)
    row = given["row"]
    (new / "design.sv").write_text(row["verilog"])
    (new / "given.json").write_text(json.dumps(given, indent=1) + "\n")
    shas = {}
    for got in answers.values():
        for name, text in got.logs.items():
            data, file = text.encode(), f"{name}.log"
            if len(data) > ZIP_OVER:
                file += ".gz"
                (new / file).write_bytes(gzip.compress(data, mtime=0))
            else:
                (new / file).write_bytes(data)
            shas[file] = _sha(data)
    summary = {
        "id": row["id"], "hard": True,
        "bar": bar(limit_s),
        "made_by": answers["made_by_gpt"].numbers,
        "design_sha256": _sha(row["verilog"]),
        "given_sha256": _sha((new / "given.json").read_bytes()),
        "state_bits": state,
        "checks": {r: a.numbers for r, a in answers.items()},
        "logs": shas, "checker": checker(), "tools": tools(),
        "machine": {"system": platform.platform(), "cores": os.cpu_count(),
                    "checks_at_once_at_most": cores(), "cpu": cpu()},
        "run_again_with": "bash synthlab/done/score.sh --recheck "
                          f"synthlab/evidence/{row['id']}",
        "saved": datetime.now(timezone.utc).isoformat(timespec="seconds")}
    (new / "summary.json").write_text(json.dumps(summary, indent=1) + "\n")
    if folder.exists():
        shutil.rmtree(folder)
    new.rename(folder)


def settle_evidence(folder, hard, limit_s, design):
    """What to do with evidence already there: True when the new evidence
    is to be saved. A claim a rerun contradicts goes; one made with a longer
    pdr limit is not replaced by a shorter one."""
    folder = Path(folder)
    if not folder.exists():
        return hard
    try:
        summary, given = _load(folder)
        limit = summary["checks"]["too_hard_for_pdr"]["pdr_limit_s"]
        same = given["row"]["verilog"] == design
    except (KeyError, ValueError, OSError):
        limit, same = 0, False
    if hard:
        return not (same and limit > limit_s and not evidence_problems(folder))
    if limit_s <= limit or not same:
        shutil.rmtree(folder)
    return False


def _load(folder):
    return (json.loads((folder / "summary.json").read_text()),
            json.loads((folder / "given.json").read_text()))


def bar(limit_s):
    return f"pdr has no answer in {limit_s} s"


def logs_needed(checks_made):
    """The logs a claim with these numbers must have."""
    out = ["proven_with_every_fact_given", "proven_with_its_facts",
           "without_facts", "busy_run", "pdr"]
    out += [f"pdr_again_{n}" for n in checks.PDR_SEEDS]
    out += [f"without_fact_{i + 1:02d}"
            for i in range(len(checks_made["proven"]["facts"]))]
    if GROWN_ONLY in checks_made:
        out.append("with_only_the_parents_facts")
    if checks_made["input_rules"].get("assumes"):
        out.append("input_rules")
    new = checks_made[NEW_LOGIC]
    if new["new_properties"] < new["properties"]:
        out.append("new_properties_without_facts")
    return out


def evidence_problems(folder):
    """What is missing from one claim's evidence, or was touched since."""
    folder = Path(folder)
    out = [f"{folder.name}: {f} is missing"
           for f in ("summary.json", "given.json", "design.sv")
           if not (folder / f).exists()]
    if out:
        return out
    try:
        summary, given = _load(folder)
        logs, made = summary["logs"], summary["checks"]
        need = rules_for(given)
        text = (folder / "design.sv").read_bytes()
        if _sha(text) != summary["design_sha256"] or \
                text.decode() != given["row"]["verilog"]:
            out.append("design.sv is not the design that was checked")
        if _sha((folder / "given.json").read_bytes()) != \
                summary["given_sha256"]:
            out.append("given.json was changed")
        for f, sha in logs.items():
            path = folder / f
            if not path.exists():
                out.append(f"{f} is missing")
                continue
            data = path.read_bytes()
            if _sha(gzip.decompress(data) if f.endswith(".gz")
                    else data) != sha:
                out.append(f"{f} is not the log that was saved")
        out += [f"{p.name} is not listed in summary.json"
                for p in sorted(folder.iterdir())
                if p.name not in logs and p.name not in (
                    "summary.json", "given.json", "design.sv")]
        missing = [r for r in need if r not in made]
        out += [f"no answer is saved for the rule {r}" for r in missing]
        if not missing:
            have = {f.split(".log")[0] for f in logs}
            out += [f"the log {l} is missing" for l in logs_needed(made)
                    if l not in have]
            if summary["bar"] != bar(made["too_hard_for_pdr"]["pdr_limit_s"]):
                out.append("its bar is not the limit pdr was given")
            if summary["made_by"] != made["made_by_gpt"]:
                out.append("made_by is not what the check of it found")
        if summary["id"] != folder.name or summary["hard"] is not True:
            out.append("summary.json is about another design")
    except (KeyError, ValueError, OSError, EOFError) as exc:
        out.append(f"it cannot be read ({type(exc).__name__}: {exc})")
    return [f"{folder.name}: {p}" for p in out]


def _same(a, b):
    return {k: v for k, v in a.items() if k not in MAY_DIFFER} == \
        {k: v for k, v in json.loads(json.dumps(b)).items()
         if k not in MAY_DIFFER}


def recheck(folder, work, held_out):
    """Every check of one claim run again from nothing but what its
    evidence holds: the list of what does not come out the same."""
    folder = Path(folder)
    out = evidence_problems(folder)
    if out:
        return out
    summary, given = _load(folder)
    now, was = _file_shas(), summary["checker"]["files"]
    out += [f"made with another {f}" for f in sorted(set(now) | set(was))
            if now.get(f) != was.get(f)]
    out += [f"made with another {t}: {v}" for t, v in
            summary["tools"].items() if tools().get(t) != v]
    said = summary["checks"]
    limit_s = said["too_hard_for_pdr"].get("pdr_limit_s", SCREEN_S)
    closest = given["closest"]
    answers = plain_answers(
        given, {closest["id"]: closest["verilog"]} if closest else {},
        held_out_codes(held_out))
    facts = said["proven"].get("facts", [])
    Path(work).mkdir(parents=True, exist_ok=True)
    shapes = Shapes(work)
    for rule in rules_for(given):
        if rule not in answers:
            answers[rule] = ask(
                rule, given, facts, limit_s, work, kept={
                    r["id"]: shapes.of(r) for r in given["closest_logic"]
                } if rule == NEW_LOGIC else None)
        got = answers[rule]
        if got.ok is not True:
            out.append(f"{rule}: " + (NO_ANSWER if got.ok is None else "")
                       + (got.why or "no"))
            continue
        for k in sorted(set(said[rule]) | set(got.numbers)):
            if not _same({k: said[rule].get(k)}, {k: got.numbers.get(k)}):
                out.append(f"{rule}: {k} was {said[rule].get(k)!r} and is "
                           f"now {got.numbers.get(k)!r}")
    size = ask("size", given, facts, limit_s, work).numbers.get("state_bits")
    if size != summary["state_bits"]:
        out.append(f"state_bits was {summary['state_bits']} and is now {size}")
    return [f"{folder.name}: {p}" for p in out]


# --- the batch -------------------------------------------------------------

def _first_not_yes(answers, rules):
    """(rule, its answer) of the first no; failing that, of the first
    no-answer."""
    for want in (False, None):
        for r in rules:
            if r in answers and answers[r].ok is want:
                return r, answers[r]
    return None, None


def _share(n, of):
    return round(n / of, 4) if of else None


def score(a):
    batch, saved = Batch(a), Saved(a.work)
    shapes = Shapes(a.work, a.known_logic)
    rows = [r for r in batch.designs if not a.only or r["id"] in a.only]
    at_once = workers(a.workers)
    given, answers, sizes, unread = {}, {}, {}, []
    mine_here = {r["id"] for r in batch.designs}
    progress = {"stage": "reading the batch", "done": 0, "of": len(rows)}

    def tool(rule, i, facts=()):
        kept = {j: shapes.of(batch.known[j]) for j in batch.earlier_ids(
            batch.known[i]) if j not in unread} if rule == NEW_LOGIC else None
        key = saved.key(rule, given[i], a.limit, kept)
        got = saved.get(rule, key)
        if got is None:
            t = time.monotonic()
            got = ask(rule, given[i], facts, a.limit, a.work, a.keep_runs,
                      kept)
            saved.put(rule, key, i, got, time.monotonic() - t)
        return got

    def cheap(i):
        mine = answers[i]
        for rule in rules_for(given[i]):
            if rule == "too_hard_for_pdr":
                break
            if rule in mine or rule != NEW_LOGIC and not a.every_rule \
                    and any(g.ok is not True for g in mine.values()):
                continue        # the logic is asked of all, for the variety
            facts = ()
            if rule in NEED_THE_FACTS:
                if mine["proven"].ok is not True:
                    continue
                facts = mine["proven"].numbers["facts"]
            mine[rule] = tool(rule, i, facts)
            if rule == NEW_LOGIC:
                given[i]["closest_logic"] = [
                    {k: batch.known[j][k] for k in
                     ("id", "verilog", "top_module")} for j in sorted({
                         j for j, _ in mine[rule].numbers.get(
                             "closest_for_each_property", ()) if j})]
        sizes[i] = tool("size", i).numbers.get("state_bits")
        progress["done"] += 1

    def read_logic(i):
        # a design from before this batch that yosys cannot read is left out
        # and named; else no new design would ever get an answer
        if shapes.of(batch.known[i]) is None and i not in mine_here:
            unread.append(i)
        progress["done"] += 1

    def last(i):
        answers[i]["too_hard_for_pdr"] = tool("too_hard_for_pdr", i)
        progress["done"] += 1

    with Spinner(lambda: "{stage}: {done} of {of}".format(**progress)):
        for row in rows:
            i = row["id"]
            given[i] = {"row": row, "record": batch.record_of(row),
                        "label": batch.labels.get(i),
                        "kinds": batch.kinds(row),
                        "parents": [p and {"id": p["id"], "invariants":
                                           p["invariants"]}
                                    for p in batch.parents(row)]}
            answers[i] = plain_answers(given[i], batch.earlier(row),
                                       batch.codes)
            near = answers[i]["not_a_copy"].numbers["closest"]
            given[i]["closest"] = near and {"id": near,
                                            "verilog": batch.text_of(near)}
        for stage, one, ids in (
                ("reading the logic of the kept designs", read_logic,
                 lambda: sorted({j for r in rows
                                 for j in batch.earlier_ids(r)})),
                ("checking designs", cheap, lambda: list(given)),
                ("pdr", last, lambda: [
                    i for i, m in answers.items() if a.every_rule
                    or all(g.ok is True for g in m.values())])):
            todo = ids()
            progress.update(stage=stage, done=0, of=len(todo))
            with ThreadPoolExecutor(at_once) as ex:
                for f in [ex.submit(one, i) for i in todo]:
                    f.result()

    if fingerprint() != saved.print:
        sys.exit("a checker file changed while this ran, so its answers are "
                 "not from one checker; nothing was claimed")
    hard, no, unknown, by_rule, designs = [], Counter(), Counter(), {}, {}
    for i, mine in answers.items():
        rules = rules_for(given[i])
        rule, got = _first_not_yes(mine, rules)
        if rule is None and all(r in mine for r in rules):
            hard.append(i)
        folder = Path(a.evidence) / i
        # failing at a longer limit than its evidence claims is no
        # contradiction, but only when pdr is what it fails
        limit = a.limit if rule in (None, "too_hard_for_pdr") else 0
        # nor is a check that gave no answer this time
        if (got is None or got.ok is False) and settle_evidence(
                folder, rule is None, limit, given[i]["row"]["verilog"]):
            save_evidence(folder, given[i], {r: mine[r] for r in rules},
                          a.limit, sizes[i])
        if rule is not None:
            (no if got.ok is False else unknown)[rule] += 1
        designs[i] = {"hard": rule is None, "stopped_by": rule,
                      "why": got.why if got else "",
                      "asked_for_memory": memory.asked_for_memory(
                          given[i]["record"] or {}, given[i]["kinds"]),
                      "holds_an_array": bool(ARRAY.search(
                          given[i]["row"]["verilog"])),
                      "state_bits": sizes[i],
                      **mine["short_enough"].numbers,
                      "answers": {r: g.ok for r, g in mine.items()}}
        for r, g in mine.items():
            by_rule.setdefault(r, Counter())[
                {True: "yes", False: "no", None: "no answer"}[g.ok]] += 1
    # a share of the night's tries means nothing for part of the batch
    tries = None if a.only else len(batch.records)
    bits = [s for s in sizes.values() if s is not None]
    return {
        "designs_file": str(a.designs), "tries": tries, "kept": len(rows),
        "kept_share": _share(len(rows), tries), "hard": len(hard),
        "hard_share": _share(len(hard), tries), "pdr_limit_s": a.limit,
        "variety": _share(sum(m["not_a_copy"].ok is True
                              and m[NEW_LOGIC].ok is True
                              for m in answers.values()), len(rows)),
        "median_lines": statistics.median(
            [d["code_lines"] for d in designs.values()]) if designs else None,
        "median_state_bits": statistics.median(bits) if bits else None,
        "hard_by_state_bits": by_size(designs),
        "memory": {"tried": memory_tries(batch), **memory_counts(designs)},
        "earlier_designs_whose_logic_could_not_be_read": sorted(unread),
        "hard_with_fewer_than_3_different_facts": [
            i for i in hard if answers[i]["each_fact_needed"].numbers[
                "different_facts"] < checks.MIN_FACTS], "not_hard_because": dict(no),
        "no_answer": dict(unknown),
        "every_answer": {r: dict(by_rule[r]) for r in RULES if r in by_rule},
        "checks_at_once": at_once, "checker": checker(), "tools": tools(),
        "scored": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "designs": designs}


def _count(designs):
    return {"kept": len(designs), "hard": sum(d["hard"] for d in designs)}


def by_size(designs):
    out = {}
    for low, high in SIZES:
        out[f"{low} to {high - 1}" if high else f"{low} or more"] = _count(
            [d for d in designs.values() if d["state_bits"] is not None
             and d["state_bits"] >= low
             and (high is None or d["state_bits"] < high)])
    return out


def memory_tries(batch):
    """How many tries were asked to be about a memory."""
    kinds = {r["id"]: batch.kinds(r) for r in batch.designs}
    return sum(memory.asked_for_memory(r, kinds.get(r.get("parent_id"), ()))
               for r in batch.records.values())


def memory_counts(designs):
    """Those that were kept, and hard; and, whatever was asked, the kept
    designs that hold an array."""
    rows = list(designs.values())
    return {**_count([d for d in rows if d["asked_for_memory"]]),
            "with_an_array": _count([d for d in rows if d["holds_an_array"]])}


def withdraw(s, gone):
    """Scores `s` after some HARD claims fell when they were checked again:
    {design: [the rule it breaks, why]}."""
    for i, (rule, why) in gone.items():
        d = s["designs"][i]
        d.update(hard=False, stopped_by=rule, why=why)
        if rule in d["answers"]:
            d["answers"][rule] = False
            said = s["every_answer"][rule]
            said["yes"] -= 1
            said["no"] = said.get("no", 0) + 1
        s["not_hard_because"][rule] = s["not_hard_because"].get(rule, 0) + 1
    s["hard"] -= len(gone)
    s["hard_share"] = _share(s["hard"], s["tries"])
    s["hard_by_state_bits"] = by_size(s["designs"])
    s["memory"].update(memory_counts(s["designs"]))
    few = "hard_with_fewer_than_3_different_facts"
    s[few] = [i for i in s[few] if i not in gone]
    s["withdrawn"] = sorted([*s.get("withdrawn", []), *gone])
    return s


def show(s):
    if s["tries"] is None:
        print("only part of the batch was scored, so there are no shares")
    print(f"tries {s['tries']}, kept {s['kept']} ({s['kept_share']}), HARD "
          f"{s['hard']} ({s['hard_share']} of all tries, pdr limit "
          f"{s['pdr_limit_s']} s)")
    print(f"variety {s['variety']}, median {s['median_lines']} lines, "
          f"{s['median_state_bits']} state bits")
    print("hard by size:", ", ".join(
        f"{k} bits {v['hard']} of {v['kept']}"
        for k, v in s["hard_by_state_bits"].items()))
    m = s["memory"]
    print(f"asked to be about a memory: tried {m['tried']}, kept {m['kept']}, "
          f"HARD {m['hard']}; holding an array: kept "
          f"{m['with_an_array']['kept']}, HARD {m['with_an_array']['hard']}")
    print("hard, but with fewer than 3 different facts:",
          len(s["hard_with_fewer_than_3_different_facts"]))
    print("not hard because:", s["not_hard_because"])
    print("no answer from:", s["no_answer"])


def main(argv=None, need_tools=False):
    p = argparse.ArgumentParser(prog="bash synthlab/done/score.sh",
                                description="Score a batch of designs "
                                "against DEFINITION.md.")
    p.add_argument("--designs")
    p.add_argument("--initiator-log", nargs="+", help="file(s), or none")
    p.add_argument("--extender-log", nargs="+", help="file(s), or none")
    p.add_argument("--labels", nargs="+",
                   help="file(s); a later one corrects an earlier one")
    p.add_argument("--kept-before", nargs="+", help="file(s), or none")
    p.add_argument("--parents", nargs="+", help="file(s), or none")
    p.add_argument("--known-logic", nargs="*", default=[],
                   help="saved logic of the designs kept before, so that it "
                        "need not be worked out again")
    p.add_argument("--held-out-lists", default="initiator/logs")
    p.add_argument("--work", default="runs/synthlab")
    p.add_argument("--evidence", default="synthlab/evidence")
    p.add_argument("--out")
    p.add_argument("--limit", type=int, default=SCREEN_S,
                   help=f"pdr's seconds: {SCREEN_S} for the screen, "
                        f"{FINAL_S} for the final hard set")
    p.add_argument("--workers", type=int,
                   help="checks at once (never more than the cores)")
    p.add_argument("--every-rule", action="store_true",
                   help="ask every rule, not only up to the first no")
    p.add_argument("--only", nargs="*", help="score only these ids")
    p.add_argument("--keep-runs", action="store_true")
    p.add_argument("--recheck", nargs="+", metavar="EVIDENCE_FOLDER")
    a = p.parse_args(argv)
    if need_tools and (shutil.which("sby") is None
                       or shutil.which("yosys") is None):
        sys.exit("sby and yosys are not on PATH: run `hwtools` first; "
                 "nothing was scored")
    if a.recheck:
        wrong = []
        with Spinner("running the checks again"), \
                ThreadPoolExecutor(workers(a.workers)) as ex:
            for got in ex.map(lambda f: recheck(f, a.work, a.held_out_lists),
                              a.recheck):
                wrong += got
        print("\n".join(wrong) if wrong else
              f"{len(a.recheck)} checked again: all the same")
        return 2 if wrong else 0
    left_out = [o for o in ("designs", "initiator_log", "extender_log",
                            "labels", "kept_before", "parents", "out")
                if not getattr(a, o)]
    if left_out:
        p.error("say what these are, or `none`: " + ", ".join(
            "--" + o.replace("_", "-") for o in left_out))
    s = score(a)
    Path(a.out).parent.mkdir(parents=True, exist_ok=True)
    Path(a.out).write_text(json.dumps(s, indent=1) + "\n")
    show(s)
    return 0


if __name__ == "__main__":
    sys.exit(main(need_tools=True))
