"""The copy measure (14 Dec 2026 plan, task A4).

How alike two designs are, the way the 6 Dec 2026 check measured it:
comments removed (solver_baseline.strip_comments), the text split into
tokens, every name made ID and every number or sized constant NUM, while
Verilog keywords, system names ($onehot), operators and punctuation stay.
Likeness is the share of 5-token windows the two designs have in common
(Jaccard of the two sets), and 0.0 when either has none. A renamed copy
with other widths scores 1.0.

Rishab's picks (6 Dec 2026): 0.7 or more to any kept design is a copy;
above 0.4 to the worked example a design was shown is copying the example.
On 6 Dec the 254 pilot starts had a median pair of 0.191 and a highest of
0.575; our own model's copies reached 0.868.

  venv/bin/python initiator/likeness.py --designs <corpus.jsonl> \\
    [--ids-file F] [--log <initiator log> ...] [--exemplars FILE ...] \\
    [--against <kept corpus> ...]

It prints the pairs at 0.7 or more (among the designs, and against each
--against file), the designs above 0.4 to the example they were shown, and
the median, 99th percentile and highest likeness. A row names its example
in `exemplar_id`; a corpus row does not, so --log looks it up in the
initiator's log by run and attempt.
"""
import argparse
import json
import re
import statistics
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(HERE))
from run import Spinner                                          # noqa: E402
from solver_baseline import strip_comments                       # noqa: E402

COPY = 0.7
COPIES_EXAMPLE = 0.4
WINDOW = 5
EXEMPLARS = HERE / "exemplars.json"

KEYWORDS = frozenset("""
always always_comb always_ff always_latch and assert assign assume automatic
begin bit break buf bufif0 bufif1 byte case casex casez cell cmos config
const constraint continue cover deassign default defparam design disable do
edge else end endcase endclocking endconfig endfunction endgenerate
endinterface endmodule endpackage endprimitive endprogram endproperty
endsequence endspecify endtable endtask enum event export extern final for
force foreach forever fork function generate genvar highz0 highz1 if iff
ifnone import initial inout input inside instance int integer interface join
join_any join_none large liblist library localparam logic longint
macromodule medium modport module nand negedge nmos nor not notif0 notif1
null or output package packed parameter pmos posedge primitive priority
program property pull0 pull1 pulldown pullup rcmos real realtime reg release
repeat restrict return rnmos rpmos rtran rtranif0 rtranif1 scalared sequence
shortint shortreal signed small specify specparam static string strong0
strong1 struct supply0 supply1 table task time tran tranif0 tranif1 tri tri0
tri1 triand trior trireg type typedef union unique unique0 unsigned use uwire
var vectored void wait wand weak0 weak1 while wire wor xnor xor
""".split())

# compiler directives stay; any other `NAME is a macro the designer named
DIRECTIVES = frozenset("""
`define `undef `ifdef `ifndef `elsif `else `endif `include `timescale
`default_nettype `resetall `celldefine `endcelldefine
""".split())

_TOKEN = re.compile(r"""
    (?P<num> \d[\d_]*\s*'[sS]?[bBoOdDhH]\s*[0-9a-fA-FxXzZ_?]+  # 4'd1 8'hFF
           | '[sS]?[bBoOdDhH]\s*[0-9a-fA-FxXzZ_?]+           # 'hFF
           | '[01xXzZ]                                       # '0 'x
           | \d[\d_]*(?:\.\d+)?(?:[eE][+-]?\d+)? )           # 12 1_000 1.5
  | (?P<sys> \$[A-Za-z_][\w$]* )
  | (?P<dir> `[A-Za-z_]\w* )
  | (?P<name> [A-Za-z_][\w$]* | \\\S+ )
  | (?P<op> <<<=|>>>=|<<<|>>>|===|!==|==\?|!=\?|\|->|\|=>|<<=|>>=|<<|>>
          | <=|>=|==|!=|&&|\|\||\*\*|->|~&|~\||~\^|\^~|\+:|-:|::|\+\+|--
          | \+=|-=|\*=|/=|%=|&=|\|=|\^=|\#\# )
  | (?P<other> \S )
""", re.X)


def masked_tokens(verilog):
    out = []
    for m in _TOKEN.finditer(strip_comments(verilog)):
        kind, text = m.lastgroup, m.group()
        if kind == "num":
            out.append("NUM")
        elif kind == "name":
            out.append(text if text in KEYWORDS else "ID")
        elif kind == "dir":
            out.append(text if text in DIRECTIVES else "ID")
        else:
            out.append(text)
    return out


def windows(verilog):
    toks = masked_tokens(verilog)
    return frozenset(tuple(toks[i:i + WINDOW])
                     for i in range(len(toks) - WINDOW + 1))


def jaccard(a, b):
    if not a or not b:
        return 0.0
    return len(a & b) / len(a | b)


def likeness(a, b):
    return jaccard(windows(a), windows(b))


def closest(verilog, pool, skip=None):
    """(id, likeness) of the design in `pool` (id -> verilog) most like
    `verilog`, leaving out the id `skip`; (None, 0.0) for an empty pool."""
    mine = windows(verilog)
    best, value = None, 0.0
    for pid, other in pool.items():
        if pid == skip:
            continue
        v = jaccard(mine, windows(other))
        if best is None or v > value:
            best, value = pid, v
    return best, value


def _rows(path):
    return [json.loads(l) for l in Path(path).read_text().splitlines()
            if l.strip()]


def _read_ids(path):
    return {l.strip() for l in Path(path).read_text().splitlines()
            if l.strip() and not l.lstrip().startswith("#")}


def _percentile(values, share):
    s = sorted(values)
    return s[min(len(s) - 1, int(share * len(s)))]


def _spread_text(values):
    if not values:
        return "no pairs"
    return (f"median {statistics.median(values):.3f}, 99th percentile "
            f"{_percentile(values, 0.99):.3f}, highest {max(values):.3f}")


def main(argv=None):
    p = argparse.ArgumentParser(
        description="Copies among designs, against kept designs, and of "
                    "the worked example each design was shown.")
    p.add_argument("--designs", required=True, help="designs (jsonl)")
    p.add_argument("--ids-file", default=None,
                   help="only these designs (one id per line)")
    p.add_argument("--log", nargs="*", default=[],
                   help="initiator logs: which example each attempt showed")
    p.add_argument("--exemplars", nargs="*", default=None,
                   help=f"example files (default {EXEMPLARS.name})")
    p.add_argument("--against", nargs="*", default=[],
                   help="kept designs to compare with (jsonl)")
    args = p.parse_args(argv)

    rows = _rows(args.designs)
    if args.ids_file:
        wanted = _read_ids(args.ids_file)
        rows = [r for r in rows if r.get("id") in wanted]
    shown_by_attempt = {}
    for path in args.log:
        for r in _rows(path):
            if r.get("exemplar_id"):
                shown_by_attempt[(r.get("run_id"), r.get("attempt"))] = \
                    r["exemplar_id"]
    examples = {}
    for path in (args.exemplars or [EXEMPLARS]):
        for eid, e in json.loads(Path(path).read_text()).items():
            examples[eid] = e["verilog"]

    ids = [r["id"] for r in rows]
    sets = {}
    with Spinner(lambda: f"likeness: reading designs ({len(sets)}/"
                         f"{len(rows)})"):
        for r in rows:
            sets[r["id"]] = windows(r["verilog"])

    pairs = []
    done = [0]
    with Spinner(lambda: f"likeness: {done[0]}/{len(ids)} designs "
                         "compared"):
        for i, a in enumerate(ids):
            for b in ids[i + 1:]:
                pairs.append((jaccard(sets[a], sets[b]), a, b))
            done[0] += 1
    values = [v for v, _, _ in pairs]
    copies = sorted((x for x in pairs if x[0] >= COPY), reverse=True)
    print(f"likeness of {len(ids)} designs ({len(pairs)} pairs): "
          f"{_spread_text(values)}")
    print(f"pairs at {COPY} or more: {len(copies)}")
    for v, a, b in copies:
        print(f"  {a} ~ {b}: {v:.3f}")

    for path in args.against:
        kept = {r["id"]: windows(r["verilog"]) for r in _rows(path)}
        found, best = [], []
        with Spinner(f"likeness: against {Path(path).name}"):
            for a in ids:
                for kid, ks in kept.items():
                    v = jaccard(sets[a], ks)
                    best.append(v)
                    if v >= COPY:
                        found.append((v, a, kid))
        print(f"against {path} ({len(kept)} designs): {_spread_text(best)}")
        print(f"pairs at {COPY} or more: {len(found)}")
        for v, a, kid in sorted(found, reverse=True):
            print(f"  {a} ~ {kid}: {v:.3f}")

    shown = []
    unknown = 0
    for r in rows:
        eid = r.get("exemplar_id") or shown_by_attempt.get(
            (r.get("source_run_id"), r.get("source_attempt")))
        if eid is None or eid not in examples:
            unknown += 1
            continue
        shown.append((jaccard(sets[r["id"]], windows(examples[eid])),
                      r["id"], eid))
    over = sorted((x for x in shown if x[0] > COPIES_EXAMPLE), reverse=True)
    print(f"{len(shown)} designs say which example they were shown"
          + (f" ({unknown} do not)" if unknown else "") + ": "
          + _spread_text([v for v, _, _ in shown]))
    print(f"above {COPIES_EXAMPLE} to the example shown: {len(over)}")
    for v, a, eid in over:
        print(f"  {a} ~ {eid}: {v:.3f}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
