"""One run's batch (synthlab/done/make_batch.py): what is asked for, what
happens after a stop, and what is saved (29 Dec 2026). The paid programs
are stand-ins here."""
import json
import sys
import time
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "synthlab" / "done"))
import checks                                                    # noqa: E402
import make_batch                                                # noqa: E402
import memory                                                    # noqa: E402
import sprint                                                    # noqa: E402

RUN = "2026-12-30_run3"


@pytest.fixture
def root(tmp_path):
    """A repo with 60 kinds, 30 of them about a memory."""
    f = tmp_path / make_batch.KINDS
    f.parent.mkdir(parents=True)
    f.write_text("\n".join([f"Widget FIFO {i}: a queue" for i in range(30)]
                           + [f"Blinker {i}: blinks" for i in range(30)]))
    codes = tmp_path / make_batch.HELD_OUT
    codes.parent.mkdir(parents=True)
    codes.write_text(checks.kind_code("Secret thing") + "\n")
    (tmp_path / "initiator/exemplars.json").write_text('{"A": {"x": 1}}')
    return tmp_path


def claim(**more):
    return {"run": RUN, "date": "2026-12-30", "may_spend": 10.0, "job":
            "best", "change": None, "version": [], "claimed":
            datetime.now(timezone.utc).isoformat(), **more}


# --- the kinds -------------------------------------------------------------

def test_a_third_of_the_kinds_are_about_a_memory(root):
    got = make_batch.draw_kinds(root, RUN, n=30)
    assert len(set(got)) == 30
    assert sum(map(memory.kind_is_memory, got)) == 10
    assert got == make_batch.draw_kinds(root, RUN, n=30)
    assert got != make_batch.draw_kinds(root, "2026-12-30_run4", n=30)


def test_kinds_used_by_earlier_batches_come_last(root):
    first = make_batch.draw_kinds(root, RUN, n=15)
    sprint._write(root / "synthlab/batches/a/plan.json", {"starts": [first]})
    assert not set(first) & set(make_batch.draw_kinds(root, "b_run1", n=15))


def test_a_held_out_kind_in_the_list_stops_everything(root):
    with open(root / make_batch.KINDS, "a") as fh:
        fh.write("\nSecret thing: hush\n")
    with pytest.raises(SystemExit, match="held out"):
        make_batch.draw_kinds(root, RUN)


def test_no_held_out_list_means_no_kinds(root):
    (root / make_batch.HELD_OUT).unlink()
    with pytest.raises(SystemExit, match="missing"):
        make_batch.draw_kinds(root, RUN)


def test_the_real_kinds_split_as_reported():
    pool = [l for l in (ROOT / make_batch.KINDS).read_text().splitlines() if l]
    about = [k for k in pool if memory.kind_is_memory(k)]
    assert len(pool) == 911 and len(about) == 180


# --- what is asked ---------------------------------------------------------

def change(root, name, batch):
    sprint._write(root / f"synthlab/changes/{name}/change.json",
                  {"what": "w", "why": "y", "batch": batch})


def scores(root, run, **why):
    sprint._write(root / f"synthlab/batches/{run}/scores.json", {
        "tries": 100, "kept": 70, "hard": 7, "variety": 1,
        "not_hard_because": why})


def test_the_reasons_told_start_with_the_missing_facts(root, tmp_path):
    change(root, "reasons", {"common_reasons": True})
    scores(root, "a", labeled=40, each_fact_needed=12, kind_allowed=3)
    scores(root, "b", labeled=5, needs_a_new_fact=2)
    work = tmp_path / "work"
    make_batch.what_is_asked(root, RUN, ["reasons"], work)
    ask = json.loads((work / "asking.json").read_text())
    first, second = [l for l in ask["initiator"]["extra"].splitlines()
                     if l[:2] in ("1.", "2.")]
    assert "Fewer than 3 of its facts" in first and "(12 designs)" in first
    assert "(45 designs)" in second
    assert "140 designs" in ask["initiator"]["extra"]
    assert "parent's facts" in ask["extender"]["extra"]
    assert "parent's facts" not in ask["initiator"]["extra"]


def hard(root, i, lines=20, **row):
    text = "module m;\n" * lines
    sprint._write(root / f"synthlab/evidence/{i}/given.json", {
        "row": {"id": i, "verilog": text, "invariants": ["a == b"], **row},
        "record": {"raw_json": json.dumps({"verilog": text, "of": i})}})


def test_the_examples_are_hard_designs_as_gpt_wrote_them(root, tmp_path):
    change(root, "shown", {"hard_examples": 3})
    for i in range(4):
        hard(root, f"s{i}")
    hard(root, "g1", parent="s0")
    hard(root, "long", lines=400)
    batch = make_batch.what_is_asked(root, RUN, ["shown"], tmp_path / "w")
    pool = json.loads(Path(batch["exemplars"]).read_text())
    assert len(pool) == 3 and all(k.startswith("hard_s") for k in pool)
    assert "hard_long" not in pool
    said = json.loads((tmp_path / "w/asking.json").read_text())
    assert "- a == b" in said["extender"]["extra"]
    assert "initiator" not in said


def test_one_hard_design_is_shown_beside_the_usual_examples(root, tmp_path):
    change(root, "shown", {"hard_examples": 3})
    hard(root, "s1")
    batch = make_batch.what_is_asked(root, RUN, ["shown"], tmp_path / "w")
    assert set(json.loads(Path(batch["exemplars"]).read_text())) == {
        "hard_s1", "A"}


def test_nothing_to_show_or_tell_stops_before_any_call(root, tmp_path):
    change(root, "shown", {"hard_examples": 3})
    change(root, "reasons", {"common_reasons": True})
    for name in ("shown", "reasons"):
        with pytest.raises(SystemExit, match="nothing was asked"):
            make_batch.what_is_asked(root, RUN, [name], tmp_path / name)


# --- making, stopping and going on -----------------------------------------

class Fake(make_batch.Run):
    """The programs replaced by ones that write what those would."""
    dies_at = None

    def call(self, *cmd, labels=False):
        self.calls = getattr(self, "calls", []) + [cmd]
        if len(self.calls) == self.dies_at:
            raise KeyboardInterrupt
        arg = lambda f: cmd[cmd.index(f) + 1]                    # noqa: E731
        if cmd[0].endswith("run.py"):
            with open(self.starts, "a") as fh:
                for k in Path(arg("--constructs")).read_text().splitlines():
                    fh.write(json.dumps({"construct": k}) + "\n")
        elif cmd[0].endswith("build_corpus.py"):
            old = [r for r in make_batch._lines(self.corpus) if r["parent"]]
            make_batch._put(self.corpus, [
                {"id": f"d0_{i:03d}", "parent": None, "verilog": "x"}
                for i, _ in enumerate(make_batch._lines(self.starts))] + old)
        elif cmd[0].endswith("label_designs.py"):
            make_batch._put(self.labels, [
                {"key": r["id"], "label": "good"}
                for r in make_batch._lines(self.corpus)])
        elif cmd[0].endswith("extender/batch.py"):
            self.grow.mkdir(exist_ok=True)
            rows, n = make_batch._lines(self.corpus), int(arg("--max-calls"))
            fresh = arg("--start").split(",")
            with open(self.steps, "a") as fh:
                for i in range(n):
                    fh.write(json.dumps({"extension_id": str(time.time()),
                                         "parent_id": fresh[i % len(fresh)]})
                             + "\n")
            k = sum(bool(r["parent"]) for r in rows)
            make_batch._put(self.corpus, rows + [
                {"id": f"d1_{k:03d}", "parent": fresh[0], "verilog": "y"}])
        return 0


@pytest.fixture
def run(root, monkeypatch):
    monkeypatch.setattr(make_batch, "STARTS", 20)
    monkeypatch.setattr(make_batch, "STEPS", 11)
    monkeypatch.setattr(sprint, "save", lambda *a: None)
    monkeypatch.setattr(sprint, "settle", lambda *a: {})
    monkeypatch.setattr(Fake, "dies_at", None)
    monkeypatch.setattr(Fake, "score", lambda self: (
        self.save_batch(), {"tries": 31, "kept": 22, "hard": 2})[1])
    return lambda **more: Fake(claim(**more), root)


def test_a_batch_is_made_in_two_even_halves(run):
    r = run()
    r.go()
    programs = [c[0].split("/")[-1] for c in r.calls]
    assert programs == ["run.py", "build_corpus.py", "label_designs.py",
                        "batch.py"] * 2 + ["label_designs.py"]
    asked = [c[c.index("--n") + 1] for c in r.calls if "--n" in c]
    grown = [c[c.index("--max-calls") + 1] for c in r.calls
             if "--max-calls" in c]
    assert (asked, grown) == ([10, 10], [6, 5])
    kinds = [x["construct"] for x in make_batch._lines(r.starts)]
    assert sorted(kinds) == sorted(sum(json.loads(
        (r.work / "plan.json").read_text())["starts"], []))
    assert Counter(map(memory.kind_is_memory, kinds))[True] == 7


def test_a_batch_is_half_starts_half_steps_and_fits_its_money():
    """What the pilot's questions cost: a start $0.086, a label $0.0087, a
    step $0.138 without those that add unneeded logic, $0.145 when most add a
    memory. When the money runs out only steps are left to cut, and steps are
    what comes out HARD, so nearly all of them must fit."""
    n = make_batch.STARTS
    assert make_batch.STEPS == n == 42
    held = 0.45             # set aside for a question until it is answered
    room = sprint.DAY_CAP / sprint.RUNS_A_DAY - make_batch.FOR_LABELS - held
    assert n * 0.086 + n * 0.138 < room
    assert n * 0.086 + (n - 2) * 0.145 < room
    # all of a half's designs can be labeled with what is kept back for it
    assert 48 * 0.0087 + 0.17 < make_batch.FOR_LABELS < 0.8


@pytest.mark.parametrize("n", range(1, 10))
def test_a_run_that_dies_anywhere_goes_on_without_asking_twice(run, n,
                                                               monkeypatch):
    monkeypatch.setattr(Fake, "dies_at", n)
    with pytest.raises(KeyboardInterrupt):
        run().go()
    monkeypatch.setattr(Fake, "dies_at", None)
    r = run()
    r.go()
    kinds = [x["construct"] for x in make_batch._lines(r.starts)]
    assert len(kinds) == len(set(kinds)) == 20
    assert len(make_batch._lines(r.steps)) == 11


def test_what_an_earlier_run_left_is_checked_before_anything_is_asked(
        run, monkeypatch):
    import gate
    r, said = run(recheck=["an_earlier_run"]), []
    monkeypatch.setattr(gate, "check_left_over", lambda root, claim: [
        f"checked {claim['recheck']} after {len(getattr(r, 'calls', []))} "
        "calls"])
    monkeypatch.setattr(r, "say", said.append)
    r.go()
    assert said[0] == "checked ['an_earlier_run'] after 0 calls"


def test_a_finished_batch_is_not_made_again(run):
    run().go()
    r = run()
    r.go()
    assert not hasattr(r, "calls")


def test_the_second_half_grows_designs_not_tried_yet(run):
    r = run()
    r.go()
    a, b = ([c[c.index("--start") + 1].split(",") for c in r.calls
             if "--start" in c])
    tried = {s["parent_id"] for s in make_batch._lines(r.steps)[:6]}
    assert tried <= set(a) and not tried & set(b)


def test_with_the_money_spent_the_rest_is_still_labeled_and_scored(run, root):
    r = run(may_spend=10.0)
    r.spend.parent.mkdir(parents=True)
    r.spend.write_text(json.dumps({"kind": "paid", "id": "a",
                                   "dollars": 1.0}) + "\n")
    real = r.call

    def call(*cmd, labels=False):
        got = real(*cmd, labels=labels)
        if cmd[0].endswith("run.py"):
            r.spend.write_text(json.dumps({"kind": "paid", "id": "a",
                                           "dollars": 9.2}) + "\n")
        return got
    r.call = call
    r.go()
    assert len(make_batch._lines(r.starts)) == 10
    assert not r.steps.exists()
    assert len(make_batch._lines(r.folder() / "labels.jsonl")) == 10


def test_designs_get_names_no_other_run_uses(run):
    r = run()
    r.go()
    rows = make_batch._lines(r.folder() / "designs.jsonl")
    grown = [x for x in rows if x["parent"]]
    assert all(x["id"].startswith(RUN + "_d") for x in rows)
    assert {x["parent"] for x in grown} <= {x["id"] for x in rows}
    steps = make_batch._lines(r.folder() / "extender_log.jsonl.gz")
    assert {s["parent_id"] for s in steps} <= {x["id"] for x in rows}
    assert {l["key"] for l in make_batch._lines(
        r.folder() / "labels.jsonl")} == {x["id"] for x in rows}


def test_the_programs_get_the_runs_money_less_what_labels_need(root,
                                                               monkeypatch):
    seen = []
    monkeypatch.setattr(make_batch.subprocess, "run", lambda cmd, **k: (
        seen.append(k["env"]), type("R", (), {"returncode": 0}))[1])
    r = make_batch.Run(claim(), root)
    r.call("x.py")
    r.call("y.py", labels=True)
    assert [e["SYNTH_SPEND_LIMIT"] for e in seen] == ["9.30", "10.00"]
    assert float(seen[0]["SYNTH_ASK_UNTIL"]) > time.time()
    assert "SYNTH_ASK_UNTIL" not in seen[1]
    assert all(e["SYNTH_LAB"] == "1" and e["LLM_PROVIDER"] == "openai"
               and e["SYNTH_SPEND_FILE"].endswith(f"{RUN}.jsonl")
               for e in seen)
