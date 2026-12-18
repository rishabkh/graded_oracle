"""Our best model tries each design N times (14 Dec 2026 plan, task A3).

Rishab, 14 Dec 2026: hard means a design our best model can't solve. The
judge is the seed-2 model trained on the 869-pair set
extender/sft_train_good_weak_open_source_unlabeled_not_wrong_remaining_good_weak_2026-11-05.jsonl,
served with training/serve.sbatch. It gets the question it was trained on
(initiator/solver_baseline.py SOLVER_PROMPT with the design as written, as
training/build_sft.py builds it) at the server's default temperature, and
each answer is checked at the initiator's acceptance settings: k-induction
depth 20, 300 s, pdr 120 s, cover depth "auto". Only the proof with the
model's facts runs; solved means it is PROVEN.

k is the number of tries solved: k = 0 is "never", 1 to a quarter of the
tries "almost" (STP's "at most a quarter", arXiv 2502.00212), more "easy".
Model-hard means never or almost.

An answer is MALFORMED, and not solved, when it does not parse, was cut
off, names signals outside the top module, breaks the answer rules, or the
checker cannot read it. A try whose question never got an answer (a
dropped connection) is not written: a rerun asks it again.

  cd ~/Desktop/HarvardResearch/graded_oracle
  hwtools
  QWEN_BASE_URL=http://localhost:8000/v1 QWEN_API_KEY=none QWEN_MODEL=llm \\
  caffeinate -i venv/bin/python initiator/model_tries.py \\
    --corpus <designs.jsonl> --ids-file <ids.txt> --tries 8 --workers 6 \\
    --expect-model <the judge's path, as the server reports it> \\
    --out extender/logs/judge_tries_..._YYYY-MM-DD.jsonl \\
    --summary extender/judge_tries_..._summary_YYYY-MM-DD.jsonl

--expect-model is checked before anything is asked: both the base model and
every fine-tune are served under the alias "llm", so only the path the
server reports tells them apart. --out gets one row per try and is only
appended to; a stopped run started again skips the tries in it. The
summary (one row per design) is written once every try is in, and never
over an existing file.

Time limits (15 Dec 2026, from the review he pasted): a right answer must
have time to be proven. Three grown designs were kept only by the
extender's 900 s second check, so at 300 s even a perfect answer may read
"not solved" there. A rehearsal with the right answers (a stand-in server
answering each design with its own planted facts, --timeout-s 900) records
how long each takes; the real run then gives each design
REHEARSAL_TIMES times that with --time-limits-from, never under
--timeout-s. A design whose right answer was not proven in the rehearsal
is left out and named: no answer could be.
"""
import argparse
import json
import math
import os
import re
import shutil
import sys
import tempfile
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent / "extender"))
from oracle import grade, parse_generator_output                 # noqa: E402
from oracle.contract import ContractViolation                    # noqa: E402
from oracle.inject import InjectionError, inject_invariants      # noqa: E402
from oracle.types import Tier                                    # noqa: E402
from riscv_score import served_model                             # noqa: E402
from run import Spinner                                          # noqa: E402
from solver_baseline import (SOLVER_PROMPT, out_of_scope,        # noqa: E402
                             solve_qwen)
from all_designs import key_of                                   # noqa: E402
from log_lines import (read_log, start_on_a_fresh_line,          # noqa: E402
                       unreadable_note)

TRIES = 8
WORKERS = 6
# the initiator's acceptance settings (initiator/run.py GRADE_KWARGS): a
# design whose planted facts needed 250 s would otherwise count as never
# solved even with the right answer
GRADE = dict(timeout_s=300, pdr_timeout_s=120, cover_depth="auto")
# a design's time limit in the real run: this many times the time its
# right answer took in the rehearsal (the review, 15 Dec 2026)
REHEARSAL_TIMES = 3
CLASSES = ("never", "almost", "easy")
ENV = ("QWEN_BASE_URL", "QWEN_API_KEY", "QWEN_MODEL")

# The time one answer may take. 16000 tokens from the 32B judge, 6
# answers at once, can take longer than the client's default 600 s; an
# answer that times out is lost and asked again, so a design whose
# answers loop every time would never get its summary. Given an hour
# (16000 tokens at under 5 a second), such an answer stops at the
# length limit and counts as a broken, failed try, as in scoring.
ANSWER_TIME_S = 3600


def solve_judge(prompt_text):
    return solve_qwen(prompt_text, timeout_s=ANSWER_TIME_S)


# the served model; tests put a fake here
solve = solve_judge


def list_models():
    from openai import OpenAI
    return OpenAI(base_url=os.environ["QWEN_BASE_URL"],
                  api_key=os.environ.get("QWEN_API_KEY") or "none"
                  ).models.list()


def sby_available():
    return shutil.which("sby") is not None


def model_class(solved, tries):
    if solved == 0:
        return "never"
    if solved <= tries // 4:
        return "almost"
    return "easy"


def plan_jobs(ids, tries, done):
    """Every (id, try) still to run, by id and then by try."""
    return [(i, t) for i in ids for t in range(tries) if (i, t) not in done]


def question(row):
    return SOLVER_PROMPT.format(verilog=row["verilog"])


def _malformed(reason, invariants=None):
    return {"tier": "MALFORMED", "solved": False, "malformed": True,
            "reason": reason, "solver_invariants": invariants,
            "grade_wall_s": 0.0}


def grade_answer(row, invariants, workdir_root, timeout_s=None):
    """The model's facts checked as the initiator checks a design, the
    proof with the facts only: {"tier", "solved", "reason",
    "grade_wall_s", "malformed"}. Solved means PROVEN. `timeout_s` replaces
    the acceptance setting's time limit (300 s) for each step of the
    check; the other settings stay."""
    settings = dict(GRADE, timeout_s=timeout_s or GRADE["timeout_s"])
    payload = {"verilog": row["verilog"], "top_module": row["top_module"],
               "clock": row.get("clock") or "clk",
               "antecedents": row.get("antecedents") or [],
               "sanity_covers": row.get("sanity_covers") or [],
               "invariants": invariants}
    t0 = time.monotonic()
    try:
        gen = parse_generator_output(json.dumps(payload))
        injected = inject_invariants(gen.verilog, gen.prop.top_module,
                                     gen.prop.invariants)
    except (ContractViolation, InjectionError) as exc:
        return {"tier": "MALFORMED", "solved": False, "malformed": True,
                "reason": f"{type(exc).__name__}: {exc}",
                "grade_wall_s": round(time.monotonic() - t0, 2)}
    with tempfile.TemporaryDirectory() as td:
        sv = Path(td) / f"{gen.prop.top_module}.sv"
        sv.write_text(injected.text)
        result = grade(sv, gen.prop, workdir_root=Path(workdir_root),
                       **settings)
    return {"tier": result.tier.name, "solved": result.tier is Tier.PROVEN,
            "reason": result.reason,
            "grade_wall_s": round(time.monotonic() - t0, 2),
            # the checker could not read the answer (as solver_baseline's
            # classify counts a with-leg ERROR)
            "malformed": result.tier is Tier.ERROR}


class ToolsBroken(RuntimeError):
    """The checker failed on an answer and then on a design known to
    pass: the tools are broken, not the answer."""


# review note 103 (18 Dec 2026): a checker ERROR counts as a failed try,
# so tools that break mid-run (a full disk, a missing solver) would make
# every later design read "never solved". After an ERROR, this worked
# example is checked with its own facts; it passes in about a second.
KNOWN_GOOD = "B_onehot"


def tools_work(workdir_root):
    """Does the checker still prove a design known to pass?"""
    ex = json.loads((HERE / "exemplars.json").read_text())[KNOWN_GOOD]
    got = grade_answer(dict(ex, id=KNOWN_GOOD), ex["invariants"],
                       Path(workdir_root) / f"known_good_{KNOWN_GOOD}")
    return bool(got["solved"])


def _folder_name(text):
    return re.sub(r"[^\w.-]", "_", text)[:40]


def try_once(row, t, workdir_root, serving, timeout_s=None):
    """One try: ask, then check with `timeout_s` (default: the acceptance
    setting). An exception from the model's endpoint goes up to the
    caller, and the try is not written."""
    timeout_s = timeout_s or GRADE["timeout_s"]
    rid = row.get("id") or key_of(row["verilog"])
    t0 = time.monotonic()
    invariants, err = solve(question(row))
    solve_wall_s = round(time.monotonic() - t0, 2)
    rec = {"id": rid, "key": key_of(row["verilog"]), "try": t,
           "served_model": serving, "timeout_s": timeout_s}
    if invariants is None:
        rec.update(_malformed(err))
    elif out_of_scope(invariants, row["verilog"], row["top_module"]):
        bad = sorted(out_of_scope(invariants, row["verilog"],
                                  row["top_module"]))
        rec.update(_malformed(
            f"out-of-scope identifiers {bad}: not signals of the top "
            "module", invariants))
    else:
        rec["solver_invariants"] = invariants
        rec.update(grade_answer(
            row, invariants,
            Path(workdir_root) / f"{_folder_name(rid)}_t{t}",
            timeout_s=timeout_s))
        if rec["tier"] == "ERROR" and not tools_work(workdir_root):
            raise ToolsBroken(
                f"{rid} try {t}: the checker failed ({rec['reason']}), and "
                f"then failed on {KNOWN_GOOD}, a design known to pass")
    rec["solve_wall_s"] = solve_wall_s
    rec["timestamp"] = datetime.now().isoformat(timespec="seconds")
    return rec


def summarize(try_rows, tries):
    """One row per design, in the order the designs first appear: tries
    counted once each, and only tries 0 .. tries-1."""
    seen, order, per = set(), [], {}
    for r in try_rows:
        pair = (r["id"], r["try"])
        if r["try"] >= tries or pair in seen:
            continue
        seen.add(pair)
        if r["id"] not in per:
            order.append(r["id"])
            per[r["id"]] = {"id": r["id"], "key": r.get("key"), "tries": 0,
                            "solved": 0, "malformed": 0,
                            # whose tries: step 4 serves four models in
                            # turn through the same port
                            "served_model": r.get("served_model")}
        s = per[r["id"]]
        s["tries"] += 1
        s["solved"] += bool(r.get("solved"))
        s["malformed"] += bool(r.get("malformed"))
    out = []
    for i in order:
        s = per[i]
        s["class"] = model_class(s["solved"], s["tries"])
        out.append(s)
    return out


def time_limits(rehearsal_rows, rows, floor):
    """Each design's time limit from a rehearsal's tries: REHEARSAL_TIMES
    times the longest time its right answer took to be proven, rounded up,
    never under `floor`. A design the rehearsal did not prove, or proved
    with another design text, gets none."""
    limits = {}
    for r in rehearsal_rows:
        row = rows.get(r.get("id"))
        if (not r.get("solved") or row is None
                or r.get("key") != key_of(row["verilog"])):
            continue
        limit = max(floor, math.ceil(REHEARSAL_TIMES
                                     * float(r["grade_wall_s"])))
        limits[r["id"]] = max(limits.get(r["id"], floor), limit)
    return limits


def read_ids(path):
    """An ids file: one id per line; blank lines and # lines are skipped."""
    ids = []
    for line in Path(path).read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#") and line not in ids:
            ids.append(line)
    return ids


def _rows(path):
    path = Path(path)
    if not path.exists():
        return []
    return [json.loads(l) for l in path.read_text().splitlines() if l.strip()]


def _same_model(a, b):
    return str(a or "").rstrip("/") == str(b or "").rstrip("/")


def _stop(text):
    print(text, file=sys.stderr)
    return 2


def main(argv=None):
    p = argparse.ArgumentParser(
        description="Our best model tries each design N times; each answer "
                    "is checked at the initiator's acceptance settings.")
    p.add_argument("--corpus", required=True, help="designs (jsonl)")
    p.add_argument("--ids-file", default=None,
                   help="the designs to try, one id per line (default: all)")
    p.add_argument("--tries", type=int, default=TRIES)
    p.add_argument("--workers", type=int, default=WORKERS,
                   help="tries at once, each asking and then checking")
    p.add_argument("--out", required=True,
                   help="one row per try, appended to; a rerun skips the "
                        "tries in it")
    p.add_argument("--summary", default=None,
                   help="one row per design, written once every try is in; "
                        "never written over")
    p.add_argument("--expect-model", default=None,
                   help="the path the server must report for its model "
                        "(needed unless --dry)")
    p.add_argument("--workdir", default=None,
                   help="proof folders (default: <out name>_proofs next to "
                        "--out)")
    p.add_argument("--timeout-s", type=int, default=GRADE["timeout_s"],
                   help="the checker's time limit for each step of a check "
                        "(default: the acceptance setting, "
                        f"{GRADE['timeout_s']} s)")
    p.add_argument("--time-limits-from", default=None,
                   help="the tries log of a rehearsal with the right "
                        f"answers: each design gets {REHEARSAL_TIMES} times "
                        "the time its right answer took, never under "
                        "--timeout-s; a design whose right answer was not "
                        "proven there is left out")
    p.add_argument("--dry", action="store_true",
                   help="count the tries to run; ask nothing")
    args = p.parse_args(argv)

    out = Path(args.out)
    summary_path = Path(args.summary) if args.summary else None
    serving = None
    if not args.dry:
        # before anything is asked: the endpoint, the tools and the model
        if not args.expect_model:
            return _stop("give --expect-model: the judge's path as the "
                         "server reports it; nothing was asked")
        missing = [v for v in ENV if not os.environ.get(v)]
        if missing:
            return _stop(f"missing env: {', '.join(missing)} - export them "
                         "in this shell first; nothing was asked")
        if not sby_available():
            return _stop("sby is not on PATH: activate hwtools first, "
                         "nothing was asked")
        serving = served_model(list_models())
        if not _same_model(serving, args.expect_model):
            return _stop(f"the server is serving {serving!r}, not "
                         f"{args.expect_model!r}; nothing was asked")
    if summary_path and summary_path.exists():
        return _stop(f"{summary_path} already exists and is never written "
                     "over; nothing was asked")

    rows = {}
    for r in _rows(args.corpus):
        rows.setdefault(r.get("id") or key_of(r["verilog"]), r)
    ids = read_ids(args.ids_file) if args.ids_file else list(rows)
    absent = [i for i in ids if i not in rows]
    if absent:
        return _stop(f"{len(absent)} id(s) are not in {args.corpus}, e.g. "
                     f"{absent[0]}; nothing was asked")
    limits = {i: args.timeout_s for i in ids}
    if args.time_limits_from:
        rehearsal = Path(args.time_limits_from)
        if not rehearsal.exists():
            return _stop(f"{rehearsal} does not exist; nothing was asked")
        found = time_limits(read_log(rehearsal)[0], rows, args.timeout_s)
        left = [i for i in ids if i not in found]
        if len(left) == len(ids):
            return _stop(f"no design here has a proven right answer in "
                         f"{rehearsal.name}; nothing was asked")
        if left:
            print(f"{len(left)} design(s) left out: their right answer was "
                  f"not proven in {rehearsal.name}, so no answer could be: "
                  + ", ".join(left))
        ids = [i for i in ids if i in found]
        limits = {i: found[i] for i in ids}
        longer = [i for i in ids if limits[i] > args.timeout_s]
        print(f"time limits from {rehearsal.name}: {len(longer)} design(s) "
              f"get more than {args.timeout_s} s"
              + (f" (longest {max(limits.values())} s)" if longer else ""))
    earlier, unreadable = read_log(out)
    if unreadable:
        print(unreadable_note(out, unreadable))
    others = sorted({str(r.get("served_model")) for r in earlier
                     if not args.dry
                     and not _same_model(r.get("served_model"), serving)})
    if others:
        return _stop(f"{out} holds tries by another model ({others[0]}); "
                     "use a new --out; nothing was asked")
    done = {(r["id"], r["try"]) for r in earlier}
    jobs = plan_jobs(ids, args.tries, done)
    print(f"{len(ids)} designs x {args.tries} tries = "
          f"{len(ids) * args.tries} tries; {len(ids) * args.tries - len(jobs)}"
          f" already in {out.name}; {len(jobs)} to run")
    if args.dry:
        return 0

    workdir = (Path(args.workdir) if args.workdir
               else out.parent / f"{out.stem}_proofs")
    out.parent.mkdir(parents=True, exist_ok=True)
    start_on_a_fresh_line(out)
    state = {"done": 0, "solved": 0, "lost": 0}
    broken = None
    spinner = Spinner(lambda: f"judge tries: done {state['done']}/"
                              f"{len(jobs)}, solved {state['solved']}")
    pool = ThreadPoolExecutor(max_workers=max(1, args.workers))
    try:
        with spinner, open(out, "a") as fh:
            futures = {pool.submit(try_once, rows[i], t, workdir, serving,
                                   limits[i]): (i, t) for i, t in jobs}
            for fut in as_completed(futures):
                i, t = futures[fut]
                try:
                    rec = fut.result()
                except ToolsBroken as exc:
                    # tries still running are not written either: the
                    # tools that judged them may be broken too
                    broken = str(exc)
                    pool.shutdown(wait=False, cancel_futures=True)
                    break
                except Exception as exc:
                    state["lost"] += 1
                    spinner.say(f"{i} try {t}: no answer ({type(exc).__name__}"
                                f": {exc}); not written, a rerun asks again")
                    continue
                fh.write(json.dumps(rec) + "\n")
                fh.flush()
                state["done"] += 1
                state["solved"] += bool(rec["solved"])
                spinner.say(f"{i} try {t}: {rec['tier']}"
                            f"{' (solved)' if rec['solved'] else ''} "
                            f"({rec['solve_wall_s']} s + "
                            f"{rec['grade_wall_s']} s)")
    except BaseException:
        # a crash or Ctrl-C: drop the tries not started yet; the finished
        # ones are in --out, so a rerun goes on from there
        pool.shutdown(wait=False, cancel_futures=True)
        raise
    finally:
        pool.shutdown(wait=True)
    if broken:
        return _stop(f"stopped: {broken}. The checking tools are broken "
                     "(a full disk? hwtools?); that try and the ones still "
                     f"running were not written. {state['done']} tries "
                     "done before it are kept: fix the tools and run the "
                     "same command again")

    every = [r for r in read_log(out)[0]
             if r["id"] in rows and r["id"] in ids]
    summary = summarize(every, args.tries)
    short = [s for s in summary if s["tries"] < args.tries]
    short += [{"id": i} for i in ids if i not in {s["id"] for s in summary}]
    print(f"tries this run: {state['done']} done, {state['solved']} solved, "
          f"{state['lost']} lost")
    if short:
        print(f"{len(short)} design(s) still miss tries, e.g. "
              f"{short[0]['id']}: run again to finish them"
              + ("; the summary waits until then" if summary_path else ""))
        return 0
    classes = Counter(s["class"] for s in summary)
    print("designs: " + ", ".join(f"{c} {classes[c]}" for c in CLASSES)
          + f" (model-hard = never + almost: "
            f"{classes['never'] + classes['almost']} of {len(summary)})")
    if summary_path:
        with open(summary_path, "x") as fh:
            for s in summary:
                fh.write(json.dumps(s) + "\n")
        print(f"wrote {len(summary)} designs -> {summary_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
