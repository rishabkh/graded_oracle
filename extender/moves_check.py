"""Does a design really do something? Asked before anything is grown from it
(30 Dec 2026, Rishab: "Stop the extender from growing parents that failed the
busy check").

In the sprint's first run seven designs failed the rule that 80% of the
registers and every output must change in a run from reset. Four of them
came from one start that had failed it too, or from its children: a step
adds logic to a design and hardly ever wakes the rest of it. The rule is the
one the designs are scored by (synthlab/done/checks.py, `busy`). It mostly
takes a second. A design with no answer is not grown either, for what is
grown from it would get none.

Only with batch.py's --moves-check; without it nothing here is used.
"""
import hashlib
import json
import sys
import tempfile
import threading
from pathlib import Path

DONE = Path(__file__).resolve().parent.parent / "synthlab" / "done"


def _busy(row, work):
    if str(DONE) not in sys.path:
        sys.path.insert(0, str(DONE))
    import checks
    return checks.busy(row, work)


def key(row):
    """A design's name in the file of answers: a mark of its text and its
    facts, which can show that an output is meant to stay still."""
    return hashlib.sha256(json.dumps(
        [row["verilog"], row["top_module"], row.get("invariants", [])]
    ).encode()).hexdigest()[:16]


class MovesCheck:
    """(True, False or None for no answer; why not) for a design. Answers are
    kept in `path`, by the design's text and facts, so later runs need not
    ask again: not for a design whose search ran out of time either, which
    takes 10 minutes. Only a check that broke is tried again in the next
    run."""

    def __init__(self, path):
        self.path, self.lock = Path(path), threading.Lock()
        self.known = {}
        if self.path.exists():
            for line in self.path.read_text().splitlines():
                if line.strip():
                    r = json.loads(line)
                    if not r.get("broke"):
                        self.known[r["design"]] = (r["ok"], r["why"])

    def __call__(self, row):
        k = key(row)
        if k in self.known:
            return self.known[k]
        broke = {}
        with tempfile.TemporaryDirectory() as work:
            try:
                got = _busy(row, Path(work))
                ok, why = got.ok, got.why
            except Exception as exc:
                ok, why = None, f"{type(exc).__name__}: {exc}"[:300]
                broke = {"broke": True}
        with self.lock:
            self.known[k] = ok, why
            self.path.parent.mkdir(parents=True, exist_ok=True)
            with self.path.open("a") as f:
                f.write(json.dumps({"design": k, "id": row.get("id"),
                                    "ok": ok, "why": why, **broke}) + "\n")
        return ok, why
