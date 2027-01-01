"""What the property of a kept design rests most directly on: stored data or
something else (31 Dec 2026, Rishab).

Rishab wants 30 to 40% memory designs among the HARD and among the kept ones. A
design counts as one only when its property rests most directly on stored
entries or a queue's pointers and counts, not whenever it holds a memory
somewhere. No script could tell the two apart well enough, so GPT is asked,
one design a question, after the batch is scored. It costs about a cent a
design. The answer changes no label and no score.

The first two wordings failed their check: 37 of 45 and 37 of 47 answers
agreed with the designs read one by one. GPT's reading was the one Rishab
wants: a property with a queue only on the side is "other", and so is one that
rests on stored data and on something else as well, when neither clearly
dominates. The question now says both, and each new wording is tested on
designs GPT was not asked about.

  venv/bin/python synthlab/done/leans_on.py --check
      on Rishab's laptop, once: asks about the HARD designs that were read one
      by one first (leans_on_read_one_by_one.json). When at least 9 in 10
      answers agree, it asks about every kept design of the sprint so far, and
      from then on the runs ask too. If fewer do, no run asks.
  python synthlab/done/leans_on.py --designs F --evidence DIR --out F
      in a run (make_batch.py): every design of F without an answer
"""
import argparse
import hashlib
import json
import os
import sys
import threading
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path[:0] = [str(HERE), str(ROOT), str(ROOT / "initiator")]
import llm_client                                                # noqa: E402

READ = "synthlab/done/leans_on_read_one_by_one.json"
CHECKED = "synthlab/done/leans_on_checked.json"
# the designs of the batches made before the question was asked in the runs
EARLIER = "synthlab/done/leans_on_first_batches.jsonl"
MAY_DIFFER = 0.1                # of the designs read one by one
EFFORT, MAX_TOKENS = "medium", 16000
WAYS = ("memory", "other")

RUBRIC = """\
You are sorting hardware designs for a formal-verification research project.

Each design comes with a property (what a prover proves about it) and helper facts (relations that always hold and that the prover needs for it). Say whether it is a memory design. A design counts as memory only when its property rests most directly on stored entries or a queue's pointers and counts. Many designs hold a queue or a table on the side; that alone does not count, however many of the facts are about it.

Read the design, then go through the facts one by one and count each as one of these:
- stored: it is about what the entries of a memory, table, register file, cache, stack, FIFO or queue hold, about which entries are valid, or about the storage's own bookkeeping: its read and write pointers, or how many of its entries are in use.
- other: anything else. For example a countdown, a deadline, time passed or time left, a mask, items counted at several points of a pipeline, credits, requests in flight, running sums, the phase of a state machine, the bits of a shift register, how far a search or a serial transfer has come, who holds a grant, or arithmetic on registers.

Three points:
- A fact written out once for each entry (entry 0, entry 1, and so on) is one fact: count it once.
- An array counts as storage when its entries are written at one time and read or looked up later. Settings registers, pipeline stages and the one word being worked on now are not storage.
- Go by the facts and the property, not by the design's name.

Then decide, and not by the two counts. Start from the property and ask which facts give it most directly: those that tie the very signals it names to the rest of the design.
- "memory": stored facts clearly dominate. What the property says is about what is stored, or about a queue's pointers and counts.
- "other": the property rests mainly on something else, like a countdown, a mask or a deadline, with a queue only on the side. Or it needs stored facts and something else as well, like a deadline, a countdown, a running sum, the phase of a state machine or arithmetic on registers: when neither clearly dominates, it is "other". A deadline or a count that is kept in an entry and compared with a clock or a counter outside it is such a case.
When there are several properties, say "memory" only when stored facts clearly dominate for more than half of them. When in doubt, say "other".

Reply with JSON: {"stored_facts": how many, "other_facts": how many, "why": "one sentence in plain English", "leans_on": "memory" or "other"}
"""

SCHEMA = {"type": "object",
          "properties": {"stored_facts": {"type": "integer"},
                         "other_facts": {"type": "integer"},
                         "why": {"type": "string"},
                         "leans_on": {"type": "string", "enum": list(WAYS)}},
          "required": ["stored_facts", "other_facts", "why", "leans_on"],
          "additionalProperties": False}


def wording():
    """A short code for the question as it is worded now."""
    return hashlib.sha256(RUBRIC.encode()).hexdigest()[:12]


def _rows(path):
    path = Path(path)
    return [json.loads(l) for l in path.read_text().splitlines()
            if l.strip()] if path.exists() else []


def question(row, needed=None):
    """`needed`: the facts its proof can't do without, when they are known."""
    props = row.get("property") or []
    props = [props] if isinstance(props, str) else props
    facts = needed or row.get("invariants") or []
    return (RUBRIC + f"\nTop module: {row['top_module']}\n"
            + "Property:\n" + "".join(f"- {p}\n" for p in props)
            + ("Facts the proof can't do without:\n" if needed
               else "Helper facts:\n")
            + "".join(f"- {f}\n" for f in facts)
            + f"\nThe design:\n{row['verilog']}\n")


def ask(row, needed=None, call=None):
    out = {"key": row["id"], "wording": wording(), "leans_on": None}
    try:
        text, usage, stop = (call or llm_client.call_claude)(
            model=llm_client.OPENAI_MODEL_DEFAULT, max_tokens=MAX_TOKENS,
            user=question(row, needed), schema=SCHEMA, effort=EFFORT)
        got = json.loads(text) if text else {}
    except Exception as exc:            # one design never stops the others
        return {**out, "error": f"{type(exc).__name__}: {exc}"[:300]}
    out.update(usage=usage, stop=stop, by=llm_client.model_label(
        llm_client.OPENAI_MODEL_DEFAULT))
    if got.get("leans_on") in WAYS:
        out.update({k: got.get(k) for k in SCHEMA["required"]})
    return out


def answers(rows):
    """{design: "memory" or "other"}, by the question as it is worded now."""
    return {r["key"]: r["leans_on"] for r in rows
            if r.get("leans_on") and r.get("wording") == wording()}


def read(path):
    return answers(_rows(path))


def known(root=ROOT):
    """The answers of all batches so far."""
    out = read(Path(root) / EARLIER)
    for p in sorted(Path(root).glob("synthlab/batches/*/leans_on.jsonl")):
        out.update(read(p))
    return out


def ask_all(rows, needed, out, call=None, workers=8, on_answer=None):
    """Ask about every design that has no answer in `out` yet."""
    out, lock = Path(out), threading.Lock()
    have = read(out)
    todo = [r for r in rows if r["id"] not in have]
    out.parent.mkdir(parents=True, exist_ok=True)

    def one(row):
        got = ask(row, needed.get(row["id"]), call)
        with lock:
            with out.open("a") as f:
                f.write(json.dumps(got) + "\n")
            if on_answer:
                on_answer(got)
    with ThreadPoolExecutor(workers) as ex:
        list(ex.map(one, todo))
    return len(todo)


def needed_facts(folder):
    """{design: the facts its proof can't do without} of the HARD ones, whose
    evidence says so."""
    out = {}
    for p in Path(folder).glob("*/summary.json"):
        facts = json.loads(p.read_text())["checks"]["proven"].get("facts")
        if facts:
            out[p.parent.name] = facts
    return out


# --- is the question any good? ---------------------------------------------

def is_checked(root=ROOT):
    path = Path(root) / CHECKED
    got = json.loads(path.read_text()) if path.exists() else {}
    return got.get("passed") is True and got.get("wording") == wording()


def sprint_designs(root):
    """Every kept design on the sprint's branch at GitHub, and the facts the
    HARD ones can't do without. This copy of the repo stays as it is."""
    import model_check
    git = model_check._git
    git(root, "fetch", "-q", "origin", model_check.BRANCH)
    names = git(root, "ls-tree", "-r", "--name-only", "FETCH_HEAD",
                "synthlab/batches/", "synthlab/evidence/").splitlines()
    files = model_check._files(root, [n for n in names if n.endswith(
        ("/designs.jsonl", "/given.json", "/summary.json"))])
    rows, needed = {}, {}
    for n, text in files.items():
        if n.endswith("/designs.jsonl"):
            rows.update({r["id"]: r for r in map(json.loads,
                                                 text.splitlines())})
    for n, text in files.items():
        i = n.split("/")[2]
        if n.endswith("/given.json"):
            rows.setdefault(i, json.loads(text)["row"])
        elif n.endswith("/summary.json"):
            facts = json.loads(text)["checks"]["proven"].get("facts")
            if facts:
                needed[i] = facts
    return [rows[i] for i in sorted(rows)], needed


def check(root=ROOT, call=None):
    """Ask about the designs read one by one, and say whether 9 in 10 answers
    agree. Only then the sprint's other designs are asked about."""
    from run import Spinner
    root = Path(root)
    given = json.loads((root / READ).read_text())
    if given["wording"] != wording():
        sys.exit("the question was reworded after these designs were read: "
                 "others must be read first; nothing was called")
    if call is None:
        try:
            llm_client._openai()
        except RuntimeError as exc:         # no key
            sys.exit(str(exc))
    was = {i: d["leans_on"] for i, d in given["designs"].items()}
    out, now = root / EARLIER, {"done": 0, "of": 0}

    def count(_):
        now["done"] += 1
    with Spinner(lambda: "asking GPT: {done} of {of} designs".format(**now)):
        rows, needed = sprint_designs(root)
        older = _rows(root / given["from"]) if given.get("from") else []
        first = [r for r in rows + older if r["id"] in was]
        needed = {**needed, **{i: d["facts"] for i, d in
                               given["designs"].items() if d.get("facts")}}
        now["of"] = len(first)
        ask_all(first, needed, out, call, on_answer=count)
    got = read(out)
    differ = sorted(i for i in was if got.get(i) != was[i])
    passed = len(differ) <= MAY_DIFFER * len(was)
    (root / CHECKED).write_text(json.dumps({
        "wording": wording(), "read": len(was),
        "agree": len(was) - len(differ), "passed": passed,
        "differ": {i: {"read": was[i], "answered": got.get(i)}
                   for i in differ}}, indent=1) + "\n")
    print(f"{len(was) - len(differ)} of {len(was)} answers agree with the "
          "designs read one by one")
    why = {r["key"]: r.get("why") or r.get("error") or "no usable answer"
           for r in _rows(out)}
    for i in differ:
        print(f"  {i}: read as {was[i]} ({given['designs'][i]['why']})\n"
              f"    GPT says {got.get(i)}: {why.get(i, 'it was not found')}")
    if len(was.keys() - got.keys()) > 0 and not passed:
        print("some designs got no answer: run the same command again, it "
              "asks only about those")
        return False
    if not passed:
        print("NOT GOOD ENOUGH: no run will ask this question. The sprint's "
              "other designs were not asked about")
        return False
    now.update(done=0, of=sum(r["id"] not in got for r in rows))
    with Spinner(lambda: "asking GPT: {done} of {of} designs".format(**now)):
        ask_all(rows, needed, out, call, on_answer=count)
    got = read(out)
    n = Counter(got.get(r["id"], "no answer") for r in rows)
    print(f"GOOD: all {len(rows)} kept designs so far: {n['memory']} memory, "
          f"{n['other']} other, {n['no answer']} without an answer")
    return True


def main(argv=None):
    p = argparse.ArgumentParser(description="Does a design's property "
                                            "rest on stored data?")
    p.add_argument("--check", action="store_true")
    p.add_argument("--designs")
    p.add_argument("--evidence")
    p.add_argument("--out")
    p.add_argument("--workers", type=int, default=8)
    a = p.parse_args(argv)
    os.environ["LLM_PROVIDER"] = "openai"       # GPT made them and labels them
    if a.check:
        check()                                 # the cost is said at the end
        return 0
    if not (a.designs and a.evidence and a.out):
        p.error("say --designs, --evidence and --out, or --check")
    if not is_checked():
        print("the question has not passed its check, so nothing was asked")
        return 0
    ask_all(_rows(a.designs), needed_facts(a.evidence), a.out,
            workers=a.workers)
    return 0


if __name__ == "__main__":
    sys.exit(main())
