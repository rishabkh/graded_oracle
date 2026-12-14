"""Extender step 1: flatten the NECESSARY triples out of the initiator's
run log into one generation-zero corpus file, and establish the four
baseline metrics that later generations will be compared against.

No LLM, no API. Per triple:
  state_bits           flop bits counted by yosys (proc; opt; techmap; stat)
  pdr_wall_s           PDR wall time on the without-run, from the log evidence
  clause_count         number of invariant clauses
  invariant_templates  each clause with identifiers -> id, constants -> N,
                       so family collapse is a number, not an eyeball
  engine_alone         could abc pdr prove the property with no facts:
                       proved, timed_out, error or not_tried (21 Oct 2026)

  venv/bin/python extender/build_corpus.py            # needs yosys (hwtools)
  venv/bin/python extender/build_corpus.py --no-yosys # skip state_bits

Writes extender/corpus.jsonl (one row per triple: id, design, property,
invariants, generation 0, parent null, metrics) and prints the four
distributions.
"""
import argparse
import json
import re
import shutil
import statistics
import string
import subprocess
import sys
import tempfile
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
SOURCE_LOG = HERE.parent / "initiator" / "logs" / "attempts.jsonl"
CORPUS = HERE / "corpus.jsonl"

# --- invariant template: mask names and constants, keep structure ---

_TOKEN = re.compile(r"""
    \d+'[bodhBODH][0-9a-fA-FxXzZ_?]+     # sized literal  4'b0001
  | \$[A-Za-z_][A-Za-z0-9_]*             # system function $onehot
  | [A-Za-z_][A-Za-z0-9_]*               # identifier
  | \d+                                  # bare number
  | <<<?|>>>?|<=|>=|==|!=|&&|\|\||\|->   # multi-char operators
  | \S                                   # any other single char
""", re.X)


# A concat whose first element is an all-zeros constant is zero-extension —
# width plumbing, not shape. {1'b0, x} collapses to x so that the width-safe
# and plain spellings of one relation count as one family. A NONZERO leading
# constant ({1'b1, x}) or a trailing constant ({cnt, 1'b1}) is a genuine
# concat and is left alone.
_ZERO_EXT = re.compile(r"\{\s*\d+'[bodhBODH][0_]+\s*,\s*([^{},]+?)\s*\}")


def _strip_zero_ext(expr):
    prev = None
    while prev != expr:
        prev, expr = expr, _ZERO_EXT.sub(r"\1", expr)
    return expr


def template(expr):
    """Normalize an invariant expression to its shape: identifiers become
    `id`, numeric constants become `N`, operators and structure remain.
    Zero-extensions are stripped first — see _strip_zero_ext."""
    out = []
    for tok in _TOKEN.findall(_strip_zero_ext(expr)):
        if re.fullmatch(r"\d+'[bodhBODH][0-9a-fA-FxXzZ_?]+|\d+", tok):
            out.append("N")
        elif tok.startswith("$"):
            out.append(tok)
        elif re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", tok):
            out.append("id")
        else:
            out.append(tok)
    return " ".join(out)


# --- property extraction: the assertion text inside the verilog ---

def _mask_comments(source):
    source = re.sub(r"/\*.*?\*/", lambda m: " " * len(m.group(0)), source, flags=re.S)
    return re.sub(r"//[^\n]*", lambda m: " " * len(m.group(0)), source)


def assert_spans(clean):
    """(start, open paren, close paren, concurrent) for every assertion in
    comment-masked source, in order. Reads `assert (e)` and, since 19 Oct
    2026, `assert property (e)`: 29 of the 252 starting designs write the
    second, and the extender saw no property for them at all."""
    out = []
    for m in re.finditer(r"\bassert\b", clean):
        i = m.end()
        while i < len(clean) and clean[i].isspace():
            i += 1
        concurrent = clean.startswith("property", i) and \
            not re.match(r"\w", clean[i + 8:i + 9])
        if concurrent:
            i += len("property")
            while i < len(clean) and clean[i].isspace():
                i += 1
        if i >= len(clean) or clean[i] != "(":
            continue
        depth, j = 0, i
        while j < len(clean):
            if clean[j] == "(":
                depth += 1
            elif clean[j] == ")":
                depth -= 1
                if depth == 0:
                    break
            j += 1
        out.append((m.start(), i, j, concurrent))
    return out


def extract_asserts(source):
    """Return the expression of every assertion, in order.
    Balanced-paren scan; comments masked first."""
    clean = _mask_comments(source)
    return [clean[i + 1:j].strip() for _, i, j, _ in assert_spans(clean)]


# --- copied text (19 Oct 2026) ---
# Two designs of the 18 Oct trial grew mostly by writing one block once per
# slot (q0_len, q1_len, ... q7_len): 61% and 83% of their new lines. A line
# that differs from another only in the digits of its names, or in a
# constant index, is a copy. Values (8'd0, 6'b100111) still tell lines
# apart, so the rows of a lookup table are not copies.

_BASED = re.compile(r"\d*'[sS]?[bodhBODH][0-9a-fA-FxXzZ_?]+")
_NAME = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
_KEYWORDS_ONLY = {"begin", "end", "else", "endcase", "endmodule",
                  "endfunction", "endgenerate", "default", "initial"}


def line_shape(line):
    """The line with the digits in its names and its constant indexes
    blanked; sized values are kept."""
    values = []

    def keep(m):
        values.append(m.group(0))
        return f"\x00{len(values) - 1}\x00"
    s = _BASED.sub(keep, line.strip())
    s = _NAME.sub(lambda m: re.sub(r"\d+", "#", m.group(0)), s)
    s = re.sub(r"\[\s*\d+\s*\]", "[#]", s)
    return re.sub(r"\x00(\d+)\x00", lambda m: values[int(m.group(1))], s)


def _counts(line):
    """A line of real content: not blank, and not only keywords."""
    s = line.strip()
    names = _NAME.findall(_BASED.sub(" ", s))
    return bool(s) and not (set(names) <= _KEYWORDS_ONLY and "=" not in s)


def copied_lines(lines):
    """How many of `lines` are copies: in each group of three or more
    lines of the same shape, all but the first."""
    shapes = Counter(line_shape(l) for l in lines if _counts(l))
    return sum(n - 1 for n in shapes.values() if n >= 3)


def honest_lines(verilog):
    """Lines of real content, each copy counted once (copied_lines)."""
    lines = [l for l in _mask_comments(verilog).splitlines() if _counts(l)]
    return len(lines) - copied_lines(lines)


# --- metrics from the log evidence ---

def pdr_wall_s(record):
    """Wall time of the PDR second-opinion run on the without-invariants
    leg — already measured, sitting in the evidence."""
    runs = (record.get("result") or {}).get("without_invariants", {}).get("runs", [])
    for run in runs:
        if run.get("engine") == "abc pdr" and any(
                str(n).startswith("pdr_second_opinion") for n in run.get("notes", [])):
            return run.get("duration_s")
    return None


def without_main_s(record):
    """Wall time of the main proof run on the without-invariants leg: the
    k-induction run, not the pdr second opinion or other side checks. The
    branch stop reads this (17 Oct 2026): it used to read the slowest
    prove run, so a second opinion capped at 120 s ended lineages whose
    main check took under a second."""
    runs = ((record.get("result") or {}).get("without_invariants")
            or {}).get("runs") or []
    times = [r.get("duration_s") for r in runs
             if r.get("mode") == "prove" and r.get("engine") != "abc pdr"
             and r.get("duration_s") is not None]
    return max(times) if times else None


# --- could the automatic engine prove it alone? (21 Oct 2026) ---
# Rishab approved ("make all 1-8 changes"). Gary (formal verification
# expert): engineers write helper facts by hand where the automatic engines
# get stuck. The checker already runs one such engine, abc pdr, on the
# proof without facts whenever k-induction does not close there (the
# "second opinion"). Measured 21 Oct 2026 from the logs: it proved the
# property with no facts for 198 of the 252 starting designs of 9 Oct
# (79%) and ran out of its 120 s for 36 (14%); for 15 of the 19 designs
# kept in the 21 Oct trial it proved it alone. A design the engine proves
# alone needs no hand-written facts from anyone.

# most wanted first: batch.py grows the timed_out rows first and the proved
# ones last (batch.ENGINE_RANK)
ENGINE_ALONE = ("timed_out", "error", "not_tried", "proved")


def engine_word(rc):
    """The word for one abc pdr run's rc: "proved" (0), "timed_out" (8, or
    None when the outer guard stopped it) or "error" (anything else, a
    refuted property and a missing rc included). One place for the mapping
    since 14 Dec 2026: the prover reading tool (extender/prover_readings.py)
    uses it too."""
    if rc == 0:
        return "proved"
    if rc in (8, None):
        return "timed_out"
    return "error"


def engine_alone(record):
    """What the abc pdr run on the without-invariants leg found: "proved"
    (rc 0: it proved the property with no helper facts), "timed_out" (rc 8,
    or None when the outer guard stopped it), "error" (any other rc, a
    refuted property included), or "not_tried" (no such run: k-induction
    closed or ran out of time first, or the record has no result). A run
    that does not say its rc is an "error", never "timed_out", which is
    the most wanted."""
    runs = ((record.get("result") or {}).get("without_invariants")
            or {}).get("runs") or []
    for run in runs:
        if run.get("engine") == "abc pdr" and run.get("mode") == "prove":
            return engine_word(run.get("rc", "missing"))
    return "not_tried"


def engine_alone_share(rows):
    """`timed_out 36 (14%), ..., proved 198 (79%)` over the rows'
    metrics.engine_alone, most wanted first; a row built before 21 Oct
    2026 has none and counts as "unknown"."""
    counts = Counter((r.get("metrics") or {}).get("engine_alone")
                     or "unknown" for r in rows)
    return ", ".join(f"{k} {counts[k]} ({100 * counts[k] / len(rows):.0f}%)"
                     for k in ENGINE_ALONE + ("unknown",)
                     if counts[k]) or "no rows"


# stat prints count first, then cell name:  "       26   $_SDFFE_PP0P_"
_DFF_LINE = re.compile(r"^\s+(\d+)\s+(\$_[A-Z]*DFF[A-Z0-9_]*)\s*$", re.M)


def count_dff_bits(stat_output):
    """Sum the single-bit flop cells in yosys `stat` output."""
    return sum(int(n) for n, _ in _DFF_LINE.findall(stat_output)) or None


def state_bits(verilog, top_module):
    """Flop bits per yosys: proc; opt; techmap lowers registers to
    single-bit $_DFF_* cells, so the cell count IS the bit count. `memory`
    first turns storage arrays into registers too (8 Oct 2026): without it
    a 32x8 array counted as nothing, so storage-heavy designs looked tiny.
    `flatten` merges the modules first (17 Oct 2026): `stat` lists every
    module once and then the whole design again, so a top with three 8-bit
    counters and a 4-bit pool read as 40 bits instead of 28."""
    if shutil.which("yosys") is None:
        return None
    with tempfile.TemporaryDirectory() as d:
        f = Path(d) / "design.sv"
        f.write_text(verilog)
        try:
            out = subprocess.run(["yosys", "-p", _state_script(f, top_module)],
                                 capture_output=True, text=True, timeout=300)
        except subprocess.TimeoutExpired:
            return None
    if out.returncode != 0:
        return None
    return count_dff_bits(out.stdout)


def _state_script(path, top_module):
    return (f"read_verilog -sv {path}; hierarchy -top {top_module}; "
            "proc; flatten; opt; memory; opt; techmap; opt; stat")


def yosys_read_error(verilog, top_module):
    """Why state_bits got nothing back, in yosys's own words, for the
    retry's lesson: until 27 Oct 2026 the retry heard only that the child
    "does not read in yosys". "" when yosys is missing or says nothing."""
    if shutil.which("yosys") is None:
        return ""
    with tempfile.TemporaryDirectory() as d:
        f = Path(d) / "design.sv"
        f.write_text(verilog)
        try:
            out = subprocess.run(["yosys", "-p", _state_script(f, top_module)],
                                 capture_output=True, text=True, timeout=300)
        except subprocess.TimeoutExpired:
            return "yosys took more than 300 s to read it"
    return yosys_error_text(out.stdout + out.stderr, f, verilog)


def yosys_error_text(output, path, source):
    """yosys's first error, said so a retry can act on it: the line number
    and what that line of the design reads, and never the temporary
    file's path."""
    line = next((l.strip() for l in output.splitlines() if "ERROR" in l), "")
    if not line:
        return ""
    m = re.match(rf"^{re.escape(str(path))}:(\d+): ERROR: (.*)$", line)
    if m:
        n, text = int(m.group(1)), f"line {m.group(1)}: {m.group(2).strip()}"
        lines = source.splitlines()
        if 0 < n <= len(lines):
            text += f" Line {n} reads: {lines[n - 1].strip()}"
        return text
    return line.split("ERROR:", 1)[-1].strip().replace(str(path),
                                                       Path(path).name)


# --- flatten ---

def flatten_record(record, idx, prefix="g0"):
    """`prefix` names a separate corpus (the catalog run's "c0"). A row
    also keeps the kinds file, size seed and design trait that made it,
    when the run recorded them."""
    t = json.loads(record["raw_json"])
    invariants = t.get("invariants", [])
    row = {
        "id": f"{prefix}_{idx:03d}",
        "generation": 0,
        "parent": None,
        "source_run_id": record.get("run_id"),
        "source_attempt": record.get("attempt"),
        # which seeds made it: the variety measurement needs these on the
        # row, not only in the run log
        # which prompt wrote it: the cap on design size changes over
        # time, and a score move is unreadable without knowing which
        # population a row came from. None for rows made before the stamp.
        "prompt_version": record.get("prompt_version"),
        "readme_id": record.get("readme_id"),
        "construct": record.get("construct"),
        "style": record.get("style"),
        "pattern": record.get("pattern"),
        "scope": record.get("scope"),
        "top_module": t["top_module"],
        "clock": t.get("clock", "clk"),
        "antecedents": t.get("antecedents", []),
        "sanity_covers": t.get("sanity_covers", []),
        "verilog": t["verilog"],
        "property": extract_asserts(t["verilog"]),
        "invariants": invariants,
        "metrics": {
            "state_bits": None,          # filled by main() when yosys runs
            "coi_ratio": None,           # filled by main() when yosys runs
            "pdr_wall_s": pdr_wall_s(record),
            # could abc pdr prove it with no facts? (21 Oct 2026)
            "engine_alone": engine_alone(record),
            "clause_count": len(invariants),
            "invariant_templates": [template(x) for x in invariants],
        },
    }
    # "trait": the design trait the generator drew since 21 Oct 2026
    # (asynchronous reset, handshake, ...); kept on the row like the size
    # seed (22 Oct 2026, review finding F10: it was dropped here)
    for key in ("constructs_file", "scale", "seed_weights", "model",
                "trait"):
        if key in record:
            row[key] = record[key]
    return row


# --- distributions ---

def _spread(name, values):
    vals = [v for v in values if v is not None]
    if not vals:
        print(f"{name}: no data")
        return
    print(f"{name}: n={len(vals)} min={min(vals):.2f} "
          f"median={statistics.median(vals):.2f} max={max(vals):.2f}")


def since_run(records, cutoff):
    """The old starting designs were seeded from placeholder readmes. A
    fresh corpus takes only the runs after the cutoff; the run ids are
    timestamps, so a plain string compare is the whole test."""
    if not cutoff:
        return records
    return [r for r in records if (r.get("run_id") or "") >= cutoff]


def merge_corpus(g0_rows, existing_rows):
    """A rebuild regenerates generation zero from the run log; promoted
    later generations live only in corpus.jsonl and must survive."""
    return g0_rows + [r for r in existing_rows
                      if r.get("generation", 0) > 0]


def print_distributions(rows):
    print(f"\n=== generation-zero baseline over {len(rows)} triples ===")
    _spread("state_bits", [r["metrics"]["state_bits"] for r in rows])
    _spread("coi_ratio", [r["metrics"].get("coi_ratio") for r in rows])
    _spread("pdr_wall_s", [r["metrics"]["pdr_wall_s"] for r in rows])
    print("engine alone (abc pdr, no facts):", engine_alone_share(rows))

    clauses = Counter(r["metrics"]["clause_count"] for r in rows)
    print("clause_count:", dict(sorted(clauses.items())))

    fams = Counter(t for r in rows for t in r["metrics"]["invariant_templates"])
    total = sum(fams.values())
    print(f"invariant templates: {total} clauses, {len(fams)} distinct shapes")
    for shape, n in fams.most_common(12):
        print(f"  {n:3d}  {shape}")


def used_letters(folder=None, skip=None):
    """{first letter: names of the files} for the ids of every
    corpus_*.jsonl in `folder` (default: the main corpus's folder,
    extender/), leaving out `skip`, the file being rebuilt (14 Dec 2026)."""
    folder = Path(folder or CORPUS.parent)
    skip = Path(skip).resolve() if skip else None
    used = {}
    for path in sorted(folder.glob("corpus_*.jsonl")):
        if skip is not None and path.resolve() == skip:
            continue
        for line in path.read_text().splitlines():
            rid = str(json.loads(line).get("id") or "") if line.strip() else ""
            if rid[:1].isalpha():
                used.setdefault(rid[0].lower(), set()).add(path.name)
    return used


def letter_refusal(prefix, out):
    """Why `prefix` cannot start the ids of a new file `out`, or None. A
    grown design takes only its parent's first letter when the parent's id
    starts with a letter and a digit (promote.py), so a new file needs a
    first letter no other design file uses, or two designs would share an
    id."""
    if not re.match(r"[a-z]\d", prefix):
        return (f"--id-prefix {prefix!r} must start with a letter and a "
                "digit, such as q0: a grown design reads its parent's first "
                "letter that way")
    used = used_letters(skip=out)
    if prefix[0] not in used:
        return None
    free = [c for c in string.ascii_lowercase if c not in used]
    return (f"ids starting with {prefix[0]!r} are already in "
            f"{', '.join(sorted(used[prefix[0]]))}: grown designs take "
            "their parent's first letter, so two files sharing one give "
            f"different designs the same id; free letters: {', '.join(free)}")


def main(argv=None):
    p = argparse.ArgumentParser()
    p.add_argument("--no-yosys", action="store_true",
                   help="skip the state_bits metric")
    p.add_argument("--since", default=None, metavar="RUN_ID",
                   help="keep only initiator runs at or after this run id, "
                        "e.g. 2026-09-15_00h00m00s - the fresh corpus "
                        "leaves the placeholder-readme designs behind")
    p.add_argument("--source", default=None,
                   help="attempts log to read instead of the initiator's")
    p.add_argument("--out", default=None,
                   help="corpus file to write instead of extender/corpus.jsonl")
    p.add_argument("--id-prefix", default="g0",
                   help='row id prefix, a letter and a digit; its letter '
                        'must start no ids in another extender/corpus_*.jsonl '
                        '(the catalog run used "c0", the 14 Nov pilot "p0")')
    args = p.parse_args(argv)
    if args.source and not args.out:
        # 8 Oct 2026: --source alone rebuilt v2's corpus from the catalog
        # log and replaced all 228 of its first-generation rows
        sys.exit("--source needs --out: a separate log must not be written "
                 "into extender/corpus.jsonl; nothing was written")
    source = Path(args.source) if args.source else SOURCE_LOG
    corpus = Path(args.out) if args.out else CORPUS
    refusal = letter_refusal(args.id_prefix, corpus)
    if refusal:
        sys.exit(f"{refusal}; nothing was written")

    records = [json.loads(line) for line in source.read_text().splitlines()
               if line.strip()]
    records = since_run(records, args.since)
    necessary = [r for r in records if r.get("verdict") == "NECESSARY"]
    print(f"{len(necessary)} NECESSARY triples from {source.name}")

    rows = [flatten_record(r, i, args.id_prefix)
            for i, r in enumerate(necessary)]

    if not args.no_yosys:
        if shutil.which("yosys") is None:
            sys.exit("yosys not on PATH - run `hwtools` first, "
                     "or pass --no-yosys")
        from coi import coi_ratio
        # here, not at the top: distractor imports this module
        from distractor import Spinner
        for n, row in enumerate(rows, 1):
            with Spinner(f"measuring {row['id']} with yosys ({n}/{len(rows)})"):
                row["metrics"]["state_bits"] = state_bits(
                    row["verilog"], row["top_module"])
                row["metrics"]["coi_ratio"] = coi_ratio(
                    row["verilog"], row["top_module"])
            print(f"  {row['id']} {row['top_module']:24s} "
                  f"state_bits={row['metrics']['state_bits']} "
                  f"coi={row['metrics']['coi_ratio']}")

    existing = ([json.loads(l) for l in corpus.read_text().splitlines()]
                if corpus.exists() else [])
    rows = merge_corpus(rows, existing)
    with corpus.open("w") as f:
        for row in rows:
            f.write(json.dumps(row) + "\n")
    n_later = sum(1 for r in rows if r.get("generation", 0) > 0)
    print(f"\nwrote {len(rows)} rows -> {corpus} "
          f"({n_later} promoted row(s) preserved)")

    print_distributions(rows)


if __name__ == "__main__":
    main()
