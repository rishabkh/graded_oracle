"""Tests for the batch loop (no API, no sby): extendability stops,
task sampling policy, and the while-loop mechanics with an injected
executor — call cap, branch death, reformat retries, recursive
enqueue of promoted children.
"""
import sys
import random
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "extender"))

from batch import (DISTRACTOR_RATE, extendable, finalize_distractor,   # noqa: E402
                   run_loop, sample_task, without_wall)


def row(id="g0_001", gen=0, lines=40, top="m", invs=("a <= 2",)):
    return {"id": id, "generation": gen, "top_module": top, "clock": "clk",
            "antecedents": [], "sanity_covers": [],
            "verilog": "\n".join(["module %s (input wire clk, output reg [1:0] a);" % top]
                                 + ["// filler"] * (lines - 2) + ["endmodule"]),
            "invariants": list(invs), "metrics": {}}


# --- stopping conditions ---

def test_extendable_blocks_deep_generations():
    assert extendable(row(gen=2), 1.0, max_gen=3)
    assert not extendable(row(gen=3), 1.0, max_gen=3)


def test_extendable_blocks_thousand_lines():
    assert not extendable(row(lines=1001), 1.0)
    assert extendable(row(lines=999), 1.0)


def test_extendable_blocks_slow_without_run():
    # the checker's own 300 s limit since 17 Oct 2026 (was 60 s)
    assert not extendable(row(), 301.0)
    assert extendable(row(), 299.0)
    assert extendable(row(), None)      # no measurement -> allowed


def test_without_wall_reads_prove_durations():
    rec = {"result": {"without_invariants": {"runs": [
        {"mode": "prove", "duration_s": 3.0},
        {"mode": "prove", "duration_s": 121.0}]}}}
    assert without_wall(rec) == 121.0
    assert without_wall({"result": {}}) is None


# --- sampling policy ---

def test_sample_task_never_picks_guard_and_respects_eligibility():
    rng = random.Random(7)
    hidden = row(id="g0_002", top="w",
                 invs=("timer <= 8",))   # timer not a port -> ineligible
    pool = [row(), hidden]
    for _ in range(200):
        t = sample_task(rng, row(), pool)
        assert t["move"] != "GUARD"
        if t["ext_type"] == "compose":
            assert t["parent2_id"] != "g0_002"


def test_sample_task_draws_distractor_about_one_in_six():
    rng = random.Random(11)
    draws = [sample_task(rng, row(), [row()]) for _ in range(3000)]
    # one in six of the draws that are not a combination or a copy: those
    # are drawn first, 40% of the time for a parent that can be wrapped
    draws = [t for t in draws if t["ext_type"] not in ("compose", "replicate")]
    share = sum(t["ext_type"] == "distractor" for t in draws) / len(draws)
    assert abs(DISTRACTOR_RATE - 1 / 6) < 1e-9
    assert 0.12 < share < 0.21, share
    d = next(t for t in draws if t["ext_type"] == "distractor")
    assert d["move"] is None and d["parent2_id"] is None


def test_distractor_dead_logic_is_a_reformat_not_a_promotion():
    # yosys swept the added logic: the child is the parent with dead text.
    # NECESSARY is true but meaningless; it must not enter the corpus.
    dead = finalize_distractor({"verdict": "NECESSARY", "live": False})
    assert dead["verdict"] == "DEAD_LOGIC"
    live = finalize_distractor({"verdict": "NECESSARY", "live": True})
    assert live["verdict"] == "NECESSARY"
    other = finalize_distractor({"verdict": "PATCH_ERROR"})
    assert other["verdict"] == "PATCH_ERROR"


def test_sample_task_is_reproducible_with_seed():
    a = [sample_task(random.Random(3), row(), [row()]) for _ in range(5)]
    b = [sample_task(random.Random(3), row(), [row()]) for _ in range(5)]
    assert a == b


# --- the loop, with an injected executor ---

def necessary(task, corpus):
    # each child unique, or promote's content-hash dedup (correctly)
    # collapses them and the test would measure dedup, not the loop;
    # and each adds a clause of a new shape, or the progress rule
    # (correctly) turns it away as no harder than its parent
    parent = next(r for r in corpus if r["id"] == task["parent_id"])
    fresh = " + ".join(f"v{i}" for i in range(task["task_id"] + 2))
    return {"verdict": "NECESSARY", "extension_id": f"e{task['task_id']}",
            "ext_type": task["ext_type"], "move": task.get("move"),
            "parent_id": task["parent_id"],
            "child_verilog": row()["verilog"] + f"\n// grew {task['task_id']}",
            "invariants": list(parent["invariants"]) + [f"{fresh} == total"],
            "result": {}}


def test_a_child_no_harder_than_its_parent_counts_against_the_branch():
    """A proved child that adds no new kind of claim is turned away, and
    the loop must count that as a failed attempt. If it counted as a
    success, the parent would be put back and drawn forever."""
    calls = []
    def same(task, corpus):
        calls.append(task["task_id"])
        parent = next(r for r in corpus if r["id"] == task["parent_id"])
        return {"verdict": "NECESSARY", "extension_id": f"e{task['task_id']}",
                "ext_type": "structural", "parent_id": task["parent_id"],
                "child_verilog": row()["verilog"] + f"\n// {task['task_id']}",
                "invariants": list(parent["invariants"]), "result": {}}
    out = run_loop([row()], same, max_calls=50, rng=random.Random(0))
    assert out == []
    assert len(calls) == 3            # three failures, then the branch is dead


def test_loop_respects_hard_call_cap():
    calls = []
    def executor(task, corpus):
        calls.append(task)
        return necessary(task, corpus)
    run_loop([row()], executor, max_calls=5, max_gen=9, rng=random.Random(1))
    assert len(calls) == 5


def test_loop_branch_dies_after_three_consecutive_failures():
    calls = []
    def executor(task, corpus):
        calls.append(task)
        return {"verdict": "NOT_PROVEN", "parent_id": task["parent_id"],
                "extension_id": f"e{task['task_id']}", "result": {}}
    run_loop([row()], executor, max_calls=50, rng=random.Random(1))
    # only one branch existed; it must die after exactly 3 failures
    assert len(calls) == 3


def test_loop_reformat_retries_same_task_up_to_three_attempts():
    seen = []
    def executor(task, corpus):
        seen.append((task["task_id"], task["attempt"]))
        return {"verdict": "TRUNCATED", "parent_id": task["parent_id"],
                "extension_id": f"e{task['task_id']}.{task['attempt']}",
                "result": {}}
    run_loop([row()], executor, max_calls=50, rng=random.Random(1))
    # same task id retried with attempt 1,2,3 before the branch dies
    assert seen[0][0] == seen[1][0] == seen[2][0]
    assert [a for _, a in seen[:3]] == [1, 2, 3]


def test_loop_promotes_and_extends_children_recursively():
    generations = []
    def executor(task, corpus):
        parent = next(r for r in corpus if r["id"] == task["parent_id"])
        generations.append(parent.get("generation", 0))
        return necessary(task, corpus)
    new_rows = run_loop([row()], executor, max_calls=6, max_gen=3,
                        rng=random.Random(2))
    assert len(new_rows) == 6
    assert max(generations) >= 1      # some call extended a promoted child
    assert all(r["generation"] >= 1 for r in new_rows)


def test_loop_hands_fixer_verdicts_to_the_sink():
    # NOT_PROVEN routes to the fixer queue, not silently to branch death
    got = []
    def failing(task, corpus):
        return {"verdict": "NOT_PROVEN", "extension_id": f"e{task['task_id']}",
                "parent_id": task["parent_id"], "result": {}}
    run_loop([row()], failing, max_calls=3, rng=random.Random(0),
             on_fixer=got.append)
    assert len(got) == 3
    assert all(g["verdict"] == "NOT_PROVEN" for g in got)


# --- parallel workers ---

def test_parallel_loop_respects_hard_call_cap():
    import threading
    calls = []
    lock = threading.Lock()
    def exe(task, corpus):
        with lock:
            calls.append(task["task_id"])
        return {"verdict": "DECORATIVE", "extension_id": f"e{task['task_id']}",
                "parent_id": task["parent_id"], "result": {}}
    pool = [row(id=f"g0_{i:03d}") for i in range(20)]
    run_loop(pool, exe, max_calls=7, rng=random.Random(0), workers=4)
    assert len(calls) == 7


def test_parallel_loop_actually_overlaps():
    import threading, time
    active, peak = [0], [0]
    lock = threading.Lock()
    def exe(task, corpus):
        with lock:
            active[0] += 1
            peak[0] = max(peak[0], active[0])
        time.sleep(0.05)
        with lock:
            active[0] -= 1
        return {"verdict": "DECORATIVE", "extension_id": f"e{task['task_id']}",
                "parent_id": task["parent_id"], "result": {}}
    pool = [row(id=f"g0_{i:03d}") for i in range(8)]
    run_loop(pool, exe, max_calls=8, rng=random.Random(0), workers=4)
    assert peak[0] > 1


def test_parallel_loop_checkpoints_each_promotion():
    saved = []
    def exe(task, corpus):
        return necessary(task, corpus)
    pool = [row(id=f"g0_{i:03d}", top=f"m{i}") for i in range(4)]
    out = run_loop(pool, exe, max_calls=4, rng=random.Random(0),
                   workers=2, on_promote=saved.append)
    assert len(saved) == len(out) > 0
    assert {r["id"] for r in saved} == {r["id"] for r in out}


def test_loop_can_start_from_the_deepest_rows_first():
    """With a shuffled frontier, a run of 60 calls over 100 generation-zero
    rows never reaches a child, which is why generation 2 only ever
    appeared in later runs. Depth order draws the deep rows first."""
    corpus = [
        dict(row(), id="g0_a", generation=0, parent=None),
        dict(row(), id="g1_a", generation=1, parent="g0_a"),
        dict(row(), id="g2_a", generation=2, parent="g1_a"),
        dict(row(), id="g0_b", generation=0, parent=None),
    ]
    seen = []

    def executor(task, rows):
        seen.append(task["parent_id"])
        return {"verdict": "NOT_PROVEN", "parent_id": task["parent_id"],
                "extension_id": f"e{task['task_id']}", "result": {}}

    run_loop(corpus, executor, max_calls=2, rng=random.Random(0),
             order="depth")
    assert seen[0] == "g2_a"


def test_every_record_names_the_model_that_made_it(monkeypatch):
    """Rows generated by a locally served Qwen must be distinguishable
    from rows generated by Opus: they are training data, and a corpus
    that cannot say who wrote each row cannot be reasoned about later."""
    import batch
    rec = {}
    monkeypatch.setattr(batch, "call_model",
                        lambda p, s: (None, {"input": 1, "output": 2},
                                      "refusal"))
    monkeypatch.setattr(batch, "dump", lambda r: rec.update(r))
    task = {"task_id": 1, "attempt": 1, "ext_type": "structural",
            "move": "STAGE", "parent_id": "g0_000", "k": 1}
    parent = {"id": "g0_000", "top_module": "m", "verilog": "",
              "property": [], "invariants": []}
    batch._real_executor(task, [parent])
    assert rec["model"] and rec["effort"]


import pytest                                                    # noqa: E402

# Each extension type's reasoning fields, as its schema requires them.
REASONING = {
    "structural": {"new_state": "s", "coupling": "c",
                   "induction_gap": "fake state g", "why_parent_insufficient": "w"},
    "second": {"claim": "c", "shared_state": "s", "new_state": "n",
               "not_inductive_alone": "fake state g", "shared_clause": "x"},
    "replicate": {"pool_scheme": "p", "induction_gap": "fake state g",
                  "why_aggregate_needed": "w"},
    "compose": {"glue_scheme": "g", "induction_gap": "fake state g",
                "why_parents_insufficient": "w"},
}


@pytest.mark.parametrize("ext_type", sorted(REASONING))
def test_batch_record_keeps_the_models_reasoning(monkeypatch, ext_type):
    """The prompts ask for the fake state that fools the proof
    (induction_gap / not_inductive_alone) and the model pays to write
    it. Found 4 Oct 2026: the batch runner dropped it, so 372 corpus
    rows lost the reasoning a second training run needs."""
    import batch
    rec = {}
    reply = dict(REASONING[ext_type], patch="", invariants=[])
    monkeypatch.setattr(batch, "call_model",
                        lambda p, s: (reply, {"input": 1, "output": 2}, "end"))
    for grader in ("grade_step4", "grade_replicate", "grade_compose"):
        monkeypatch.setattr(batch, grader, lambda *a, **k: None)
    monkeypatch.setattr(batch, "dump", lambda r: rec.update(r))
    task = {"task_id": 1, "attempt": 1, "ext_type": ext_type,
            "move": "STAGE" if ext_type == "structural" else None,
            "parent_id": "g0_000", "k": 1, "instances": 2}
    parent = {"id": "g0_000", "top_module": "m", "verilog": "",
              "property": [], "invariants": []}
    if ext_type == "compose":
        task["parent2_id"] = "g0_001"
        corpus = [parent, dict(parent, id="g0_001")]
    else:
        corpus = [parent]
    batch._real_executor(task, corpus)
    for field, text in REASONING[ext_type].items():
        assert rec.get(field) == text, f"{field} not saved"


# --- a separate corpus gets separate logs (8 Oct 2026) -------------------
# --corpus used to change only the corpus: the extension, queue and fixer
# logs stayed v2's, so a later promote or fix run could copy catalog
# designs into v2's corpus.

def _logs(monkeypatch, tmp_path):
    import json
    import batch as B
    import distractor as D
    monkeypatch.setattr(D, "OUT_LOG", tmp_path / "v2_extensions.jsonl")
    monkeypatch.setattr(B, "QUEUE_LOG", tmp_path / "v2_queue.jsonl")
    monkeypatch.setattr(B, "FIXER_QUEUE", tmp_path / "v2_fixer.jsonl")
    corpus = tmp_path / "corpus_catalog.jsonl"
    corpus.write_text(json.dumps({"id": "c0_000", "generation": 0}) + "\n")

    def fake_loop(rows, executor, **kw):
        kw["on_task"]({"task_id": "t1"})
        D.dump({"extension_id": "e1"})
        kw["on_fixer"]({"extension_id": "e1"})
        return []
    monkeypatch.setattr(B, "run_loop", fake_loop)
    return B, corpus


def test_another_corpus_without_its_own_logs_is_refused(monkeypatch, tmp_path):
    import pytest
    B, corpus = _logs(monkeypatch, tmp_path)
    with pytest.raises(SystemExit):
        B.main(["--max-calls", "1", "--corpus", str(corpus)])
    assert not list(tmp_path.glob("v2_*"))


def test_a_log_dir_takes_all_three_logs(monkeypatch, tmp_path):
    B, corpus = _logs(monkeypatch, tmp_path)
    logs = tmp_path / "catalog_logs"
    B.main(["--max-calls", "1", "--corpus", str(corpus), "--log-dir", str(logs)])
    # and the run's realism report beside them (21 Oct 2026)
    assert sorted(p.name for p in logs.iterdir()) == [
        "batch_queue.jsonl", "extensions.jsonl", "fixer_queue.jsonl",
        "realism_report.txt"]
    assert not list(tmp_path.glob("v2_*"))


# --- batch mode for the extender (8 Oct 2026) ------------------------------
# --batch opens llm_client's batch gate around the same loop, so the
# workers' calls go out as half-price Message Batches. When a batch comes
# back, many answers arrive at once; checking them all together would
# overload the machine and push checks past their time limit, which
# changes verdicts. So checking runs a few at a time.

def _structural_out():
    return {"invariants": ["a == b"], "new_state": "s", "coupling": "c",
            "induction_gap": "g", "why_parent_insufficient": "w"}


def test_checking_runs_only_a_few_at_a_time(monkeypatch):
    import threading
    import time
    import batch
    live, most = [0], [0]
    lock = threading.Lock()

    def slow_grade(parent, ext_type, out, record):
        with lock:
            live[0] += 1
            most[0] = max(most[0], live[0])
        time.sleep(0.05)
        with lock:
            live[0] -= 1
        record["verdict"] = "NOT_PROVEN"
        return record
    monkeypatch.setattr(batch, "call_model",
                        lambda p, s: (_structural_out(), {"input": 1, "output": 1}, "ok"))
    monkeypatch.setattr(batch, "grade_step4", slow_grade)
    monkeypatch.setattr(batch, "dump", lambda r: None)
    monkeypatch.setattr(batch, "GRADE_SLOTS", threading.BoundedSemaphore(2))
    parent = {"id": "c0_000", "top_module": "m", "verilog": "", "property": [],
              "invariants": []}
    tasks = [{"task_id": i, "attempt": 1, "ext_type": "structural",
              "move": "STAGE", "parent_id": "c0_000", "k": 1} for i in range(6)]
    threads = [threading.Thread(target=batch._real_executor, args=(t, [parent]))
               for t in tasks]
    [t.start() for t in threads]
    [t.join(timeout=10) for t in threads]
    assert most[0] == 2


def test_batch_option_opens_the_gate_around_the_same_loop(monkeypatch, tmp_path):
    import json
    import batch
    import llm_client
    seen = {}

    def fake_loop(rows, executor, **kw):
        seen["gate_open"] = llm_client._gate is not None
        seen["slots"] = batch.GRADE_SLOTS._initial_value \
            if batch.GRADE_SLOTS is not None else None
        seen["workers"] = kw["workers"]
        return []
    monkeypatch.setattr(batch, "run_loop", fake_loop)
    # main() quiets the shared spinner for its workers: put it back after,
    # or every later test's spinner stays silent (10 Nov 2026)
    monkeypatch.setattr(batch.Spinner, "quiet", False)
    monkeypatch.delenv("LLM_PROVIDER", raising=False)
    corpus = tmp_path / "corpus_catalog.jsonl"
    corpus.write_text(json.dumps({"id": "c0_000", "generation": 0}) + "\n")
    batch.main(["--max-calls", "8", "--corpus", str(corpus), "--log-dir",
                str(tmp_path / "logs"), "--batch", "--workers", "8",
                "--grade-slots", "3"])
    assert seen == {"gate_open": True, "slots": 3, "workers": 8}
    assert llm_client._gate is None and batch.GRADE_SLOTS is None


def test_a_record_made_in_batch_mode_says_so(monkeypatch):
    import batch
    import llm_client
    rec = {}
    monkeypatch.setattr(batch, "call_model",
                        lambda p, s: (None, {"input": 1, "output": 2}, "refusal"))
    monkeypatch.setattr(batch, "dump", lambda r: rec.update(r))
    monkeypatch.setattr(llm_client, "_gate", object())
    task = {"task_id": 1, "attempt": 1, "ext_type": "structural",
            "move": "STAGE", "parent_id": "c0_000", "k": 1}
    batch._real_executor(task, [{"id": "c0_000", "top_module": "m",
                                 "verilog": "", "property": [], "invariants": []}])
    assert rec["batch"] is True


def test_the_extender_logs_every_call_next_to_its_logs(monkeypatch, tmp_path):
    import json
    import batch
    import llm_client
    seen = {}

    def fake_loop(rows, executor, **kw):
        seen["call_log"] = llm_client._call_log_path
        return []
    monkeypatch.setattr(batch, "run_loop", fake_loop)
    corpus = tmp_path / "corpus_catalog.jsonl"
    corpus.write_text(json.dumps({"id": "c0_000", "generation": 0}) + "\n")
    logs = tmp_path / "logs"
    batch.main(["--max-calls", "1", "--corpus", str(corpus), "--log-dir", str(logs)])
    assert seen["call_log"] == logs / "calls.jsonl"


# --- at most so many steps from one start (31 Dec 2026) ---

def _tried(pool, max_calls, **more):
    import collections
    tried = collections.Counter()
    seq = iter(range(1000))

    def exe(task, corpus):
        """Every step fails but for g0_000 and what grows from it."""
        p = next(r for r in corpus if r["id"] == task["parent_id"])
        while p.get("parent"):
            p = next(r for r in corpus if r["id"] == p["parent"])
        tried[p["id"]] += 1
        if p["id"] != "g0_000":
            return {"verdict": "NO_PARTNER", "extension_id": f"n{next(seq)}",
                    "parent_id": task["parent_id"], "result": {}}
        return necessary(task, corpus)
    run_loop(pool, exe, max_calls=max_calls, rng=random.Random(3), **more)
    return tried


def test_no_start_takes_more_than_its_share_of_the_steps():
    """Of the sprint's first 39 HARD designs 5 came from one start."""
    pool = [row(id=f"g0_{i:03d}", top=f"m{i}") for i in range(4)]
    tried = _tried(pool, 11, most_from_one_start=3)
    assert sum(tried.values()) == 11 and max(tried.values()) == 3


def test_steps_of_an_earlier_part_count_too():
    pool = [row(id=f"g0_{i:03d}", top=f"m{i}") for i in range(4)]
    tried = _tried(pool, 6, most_from_one_start=3,
                   steps_before=["g0_001"] * 3 + ["g0_002"] * 2)
    assert tried["g0_001"] == 0 and tried["g0_002"] <= 1


def test_the_limit_never_costs_a_step():
    """As many steps as starts matters more: with every start at its limit,
    the next one in line is grown all the same."""
    pool = [row(id=f"g0_{i:03d}", top=f"m{i}") for i in range(2)]
    assert sum(_tried(pool, 9, most_from_one_start=2).values()) == 9
