"""Designs that may not be trained on (28 Dec 2026).

training/kept_out_designs.jsonl has one line per design: its key (the same
key our corpora use), its text, why, since when, the names it went by, and
the training files that already hold it. Old files stay as they are, as a
record of what a model was trained on. The trainers (train_lora.py and
train_dpo.py) call leave_out after they choose the held-back rows, so no
file, whoever wrote it, can bring one back, and leaving one out moves no
other row. pick_training_designs.py leaves them out of new sets too.
"""
import json
from pathlib import Path

LIST = Path(__file__).resolve().parent / "kept_out_designs.jsonl"


def designs():
    """The list. A missing file stops the run: an empty list would quietly
    let every design back in."""
    return [json.loads(l) for l in LIST.read_text().splitlines() if l.strip()]


def keys():
    return {d["key"]: d["why"] for d in designs()}


def _flat(text):
    return " ".join(str(text).split())


def _texts(value):
    """Every piece of text in a pair, JSON answers opened up."""
    if isinstance(value, dict):
        value = list(value.values())
    if isinstance(value, list):
        return [t for v in value for t in _texts(v)]
    if not isinstance(value, str):
        return []
    try:
        inside = json.loads(value)
    except ValueError:
        return [value]
    return [value] + (_texts(inside) if isinstance(inside, (dict, list))
                      else [])


def leave_out(pairs):
    """The pairs that show no design on the list, in order, whether in the
    question, an earlier message or the answer. What goes is printed."""
    listed = [(d["key"], d["why"], _flat(d["verilog"])) for d in designs()]
    kept, gone = [], {}
    for p in pairs:
        text = [_flat(t) for t in _texts(p)]
        hit = next(((k, why) for k, why, v in listed
                    if any(v in t for t in text)), None)
        if hit:
            gone[hit] = gone.get(hit, 0) + 1
        else:
            kept.append(p)
    for (k, why), n in gone.items():
        print(f"  left out {n} pair(s) showing design {k}, which is kept "
              f"out of training: {why}")
    return kept
