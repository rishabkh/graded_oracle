"""Collects every design our programs kept before the sprint, so that a copy
of one never counts as new (29 Dec 2026). Run once on the laptop, before
the setup is merged; the cloud only reads what it writes:

  designs_before_the_sprint.jsonl.gz          name, top module and text
  designs_before_the_sprint_logic.jsonl.gz    the logic behind their
                                              properties (logic.py)

  hwtools
  caffeinate -i venv/bin/python synthlab/done/designs_before.py
"""
import gzip
import json
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path[:0] = [str(HERE)]
import make_batch                                                # noqa: E402
import score                                                     # noqa: E402
from run import Spinner                                          # noqa: E402

FILES = ("extender/corpus*.jsonl", "extender/all_unique_designs_*.jsonl")


def collect(root=ROOT):
    """One row per different text, named after the file it was found in."""
    seen, out = set(), []
    for pattern in FILES:
        for path in sorted(root.glob(pattern)):
            for line in path.read_text().splitlines():
                r = json.loads(line) if line.strip() else {}
                text, top = r.get("verilog"), r.get("top_module")
                key = " ".join((text or "").split())
                if not key or not top or key in seen:
                    continue
                seen.add(key)
                name = r.get("id") or r.get("key") or "?"
                out.append({"id": f"before_{len(out):04d}_{name}",
                            "found_in": path.name, "top_module": top,
                            "verilog": text})
    return out


def main():
    rows = collect()
    make_batch._put(ROOT / make_batch.BEFORE, rows)
    work = ROOT / "runs/synthlab/designs_before"
    work.mkdir(parents=True, exist_ok=True)
    shapes, done, bad = score.Shapes(work), [0], []

    def one(r):
        if shapes.of(r) is None:
            bad.append(r["id"])
        done[0] += 1
    with Spinner(lambda: f"reading the logic of {done[0]} of {len(rows)}"), \
            ThreadPoolExecutor(score.cores()) as ex:
        list(ex.map(one, rows))
    now = {shapes.key(r) for r in rows}
    logic = [r for r in make_batch._lines(work / "shapes.jsonl")
             if r["how"] == shapes.how() and r["design"] in now]
    (ROOT / make_batch.BEFORE_LOGIC).write_bytes(gzip.compress(
        "".join(json.dumps(r) + "\n" for r in logic).encode(), mtime=0))
    print(f"{len(rows)} designs from before the sprint; the logic of "
          f"{len(rows) - len(bad)} could be read")
    if bad:
        print("not read:", ", ".join(bad[:10]))


if __name__ == "__main__":
    main()
