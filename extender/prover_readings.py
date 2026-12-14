"""A prover reading for every design (14 Dec 2026 plan, task A2).

Rishab, 14 Dec 2026: hard means a design our best model can't solve, and
the prover's reading - can abc pdr prove the property alone, with no facts,
in 120 s - is the free early sign. The checker makes that reading only as
its second opinion, when k-induction without facts stops short (rc 4). So
32 of the 201 sound pilot starts have none: 27 were never tried, because
k-induction without facts ran into its 300 s limit first, and 5 stopped
with abc's "Design contains 'x' or 'z' bits. Use 'setundef'".

This tool runs the missing readings: the design as written (the property
inline, no facts), mode prove, abc pdr, 120 s - the checker's own second
opinion. A design abc refuses for undefined bits runs once more with
"techmap" and "setundef -anyseq" after "prep", so each undefined bit can
take any value, and its row says so. Any other failure stays "error"
(unmeasured), never "timed_out", which would count it as hard.

Rows whose metrics.engine_alone is already proved or timed_out are copied
unchanged. It works on any jsonl with verilog and top_module; a row with no
id goes by its key.

  cd ~/Desktop/HarvardResearch/graded_oracle
  hwtools
  caffeinate -i venv/bin/python extender/prover_readings.py \\
    --corpus extender/corpus_initiator_pilot_300_and_grown_2026-11-14.jsonl \\
    --out extender/corpus_..._with_every_prover_reading_YYYY-MM-DD.jsonl \\
    --log extender/logs/prover_readings_..._YYYY-MM-DD.jsonl --workers 6

--out is never written over. --log gets one line per design read and is
only ever appended to: a stopped run started again skips the designs in it.
The proof folders go next to the log, in <log name>_proofs.
"""
import argparse
import datetime
import json
import re
import sys
import tempfile
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(HERE))
from oracle.sby import PDR_ENGINE, run_sby, sby_available        # noqa: E402
from all_designs import key_of                                   # noqa: E402
from build_corpus import engine_word                             # noqa: E402
from distractor import Spinner                                   # noqa: E402
from label_designs import say                                    # noqa: E402
from log_lines import (read_log, start_on_a_fresh_line,          # noqa: E402
                       unreadable_note)

TIMEOUT_S = 120     # the checker's pdr limit (initiator/run.py GRADE_KWARGS)
DEPTH = 20          # the checker's k-induction depth; abc pdr ignores it
WORKERS = 6
# no reading: never tried, stopped with an error, or a row built before the
# reading existed (21 Oct 2026)
NEEDS = (None, "not_tried", "error")
XZ_TEXT = "Design contains 'x' or 'z' bits"
# sby's own aig step lowers the design (techmap) after the job's script, and
# that is where an out-of-range index read turns into x bits; "setundef"
# right after "prep" finds none of them. Checked 14 Dec 2026 with the real
# tools on a copy of p0_003's pattern: with techmap first a true property
# is proved and a false one still fails.
SETUNDEF = ("techmap", "setundef -anyseq")


def needs_reading(row):
    return (row.get("metrics") or {}).get("engine_alone") in NEEDS


def row_id(row):
    return row.get("id") or key_of(row["verilog"])


def _refused_for_undefined_bits(outcome):
    """abc's refusal shows in sby's log or only on its screen output
    (sby_stdout.txt, where the 14 Dec check found it)."""
    texts = [outcome.log_text or ""]
    stdout = Path(outcome.workdir).parent / "sby_stdout.txt"
    if stdout.exists():
        texts.append(stdout.read_text(errors="replace"))
    return any(XZ_TEXT in t for t in texts)


def _prove_alone(sv, top_module, workdir, timeout_s, script_extra):
    return run_sby("alone", sv, top_module, "prove", DEPTH, timeout_s,
                   workdir, engine=PDR_ENGINE, script_extra=script_extra)


def read_alone(verilog, top_module, workdir, timeout_s=TIMEOUT_S):
    """One design's reading, run in `workdir`: {"engine_alone", "rc",
    "wall_s", "setundef"}. wall_s is the time of the run that gave it."""
    workdir = Path(workdir)
    workdir.mkdir(parents=True, exist_ok=True)
    sv = workdir / "design.sv"
    sv.write_text(verilog)
    outcome = _prove_alone(sv, top_module, workdir, timeout_s, ())
    setundef = False
    if engine_word(outcome.rc) == "error" and \
            _refused_for_undefined_bits(outcome):
        setundef = True
        outcome = _prove_alone(sv, top_module, workdir, timeout_s, SETUNDEF)
    return {"engine_alone": engine_word(outcome.rc), "rc": outcome.rc,
            "wall_s": round(outcome.duration_s, 2), "setundef": setundef}


def _with_reading(row, reading):
    out = dict(row)
    metrics = dict(row.get("metrics") or {})
    metrics["engine_alone"] = reading["engine_alone"]
    metrics["engine_alone_filled"] = {
        "made": reading["made"], "timeout_s": reading["timeout_s"],
        "setundef": reading["setundef"], "wall_s": reading["wall_s"],
        "rc": reading["rc"]}
    out["metrics"] = metrics
    return out


def logged_readings(log_path):
    """{(id, key): log line} for every design the log already holds. Both
    must match, so a log line about another design is never reused."""
    if not log_path:
        return {}
    lines, unreadable = read_log(log_path)
    if unreadable:
        print(unreadable_note(log_path, unreadable))
    return {(r["id"], r["key"]): r for r in lines}


def _folder_name(text):
    return re.sub(r"[^\w.-]", "_", text)[:40] + "_"


def fill(rows, workdir, workers, log_path, timeout_s=TIMEOUT_S, ids=None):
    """The rows with a reading filled in wherever one is needed, in their
    order. Readings already in the log are taken from it; the rest run
    `workers` at a time, each in its own folder under `workdir`, and each
    goes into the log as soon as it is done. `ids` limits the readings to
    those rows."""
    out = list(rows)
    done = logged_readings(log_path)
    todo = []
    for i, row in enumerate(rows):
        if not needs_reading(row) or (ids is not None
                                      and row_id(row) not in ids):
            continue
        key = key_of(row["verilog"])
        logged = done.get((row_id(row), key))
        if logged is not None:
            out[i] = _with_reading(row, logged)
        else:
            todo.append((i, row, key))
    if not todo:
        return out
    workdir = Path(workdir)
    workdir.mkdir(parents=True, exist_ok=True)
    made = datetime.date.today().isoformat()

    def one(i, row, key):
        folder = tempfile.mkdtemp(prefix=_folder_name(row_id(row)),
                                  dir=workdir)
        reading = read_alone(row["verilog"], row["top_module"], folder,
                             timeout_s)
        return i, row, {"id": row_id(row), "key": key, **reading,
                        "timeout_s": timeout_s, "made": made}

    n = 0
    spinner = Spinner(f"prover readings: 0/{len(todo)} done", always=True)
    if log_path:
        start_on_a_fresh_line(log_path)
    log_fh = open(log_path, "a") if log_path else None
    pool = ThreadPoolExecutor(max_workers=max(1, workers))
    try:
        with spinner:
            futures = [pool.submit(one, *job) for job in todo]
            for fut in as_completed(futures):
                i, row, line = fut.result()
                if log_fh:
                    log_fh.write(json.dumps(line) + "\n")
                    log_fh.flush()
                out[i] = _with_reading(row, line)
                n += 1
                say(f"[{n}/{len(todo)}] {line['id']}: {line['engine_alone']}"
                    + (" (undefined bits set to any value)"
                       if line["setundef"] else "")
                    + f" in {line['wall_s']} s")
                spinner.label = f"prover readings: {n}/{len(todo)} done"
    except BaseException:
        # a crash or Ctrl-C: drop the readings not started yet; the log
        # keeps the finished ones, so a rerun goes on from there
        pool.shutdown(wait=False, cancel_futures=True)
        raise
    finally:
        pool.shutdown(wait=True)
        if log_fh:
            log_fh.close()
    return out


def reading_counts(rows):
    counts = Counter({"proved": 0, "timed_out": 0, "unmeasured": 0})
    for row in rows:
        word = (row.get("metrics") or {}).get("engine_alone")
        counts[word if word in ("proved", "timed_out") else "unmeasured"] += 1
    return counts


def _counts_text(counts):
    return (f"proved {counts['proved']}, timed_out {counts['timed_out']}, "
            f"unmeasured {counts['unmeasured']}")


def read_ids(path):
    """An ids file: one id per line; blank lines and # lines are skipped."""
    return {line.strip() for line in Path(path).read_text().splitlines()
            if line.strip() and not line.lstrip().startswith("#")}


def main(argv=None):
    p = argparse.ArgumentParser(
        description="Fill in the prover's reading (abc pdr alone, no facts) "
                    "for every design that has none.")
    p.add_argument("--corpus", required=True, help="designs (jsonl)")
    p.add_argument("--out", required=True,
                   help="new file for the designs with readings; never "
                        "written over")
    p.add_argument("--log", default=None,
                   help="one line per design read, appended to; a rerun "
                        "skips the designs in it")
    p.add_argument("--workdir", default=None,
                   help="proof folders (default: <log name>_proofs next to "
                        "the log)")
    p.add_argument("--workers", type=int, default=WORKERS,
                   help=f"readings at once (default {WORKERS})")
    p.add_argument("--timeout-s", type=int, default=TIMEOUT_S)
    p.add_argument("--ids-file", default=None,
                   help="read only these ids (one per line)")
    args = p.parse_args(argv)

    out = Path(args.out)
    if out.exists():
        print(f"{out} already exists and is never written over; nothing "
              "was run", file=sys.stderr)
        return 2
    if not sby_available():
        print("sby is not on PATH: activate hwtools first, nothing was run",
              file=sys.stderr)
        return 2
    rows = [json.loads(line) for line in
            Path(args.corpus).read_text().splitlines() if line.strip()]
    ids = read_ids(args.ids_file) if args.ids_file else None
    if ids is not None:
        missing = ids - {row_id(r) for r in rows}
        if missing:
            say(f"{len(missing)} id(s) in {args.ids_file} are not in the "
                f"corpus, e.g. {sorted(missing)[0]}")
    log = Path(args.log) if args.log else None
    if args.workdir:
        workdir = Path(args.workdir)
    elif log:
        workdir = log.parent / f"{log.stem}_proofs"
    else:
        workdir = HERE / "logs" / f"{out.stem}_proofs"

    before = reading_counts(rows)
    wanted = [r for r in rows if needs_reading(r)
              and (ids is None or row_id(r) in ids)]
    say(f"{len(rows)} designs in {args.corpus}; {len(wanted)} need a "
        "reading")
    filled = fill(rows, workdir, args.workers, log, args.timeout_s, ids)
    with open(out, "x") as fh:
        for row in filled:
            fh.write(json.dumps(row) + "\n")
    after = reading_counts(filled)
    setundef = sum(1 for r in filled if ((r.get("metrics") or {}).get(
        "engine_alone_filled") or {}).get("setundef"))
    print(f"before: {_counts_text(before)}")
    print(f"after: {_counts_text(after)}")
    if setundef:
        print(f"{setundef} reading(s) with undefined bits set to any value")
    print(f"wrote {len(filled)} rows -> {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
