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

    def call(self, *cmd, labels=False, limit=None):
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
                {"id": f"d0_{i:03d}", "parent": None, "verilog": "x",
                 "top_module": "m"}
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
                {"id": f"d1_{k:03d}", "parent": fresh[0], "verilog": "y",
                 "top_module": "m"}])
        return 0


@pytest.fixture
def run(root, monkeypatch):
    monkeypatch.setattr(make_batch, "STARTS", 20)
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
    assert (asked, grown) == ([10, 10], [10, 10])
    kinds = [x["construct"] for x in make_batch._lines(r.starts)]
    assert sorted(kinds) == sorted(sum(json.loads(
        (r.work / "plan.json").read_text())["starts"], []))
    assert Counter(map(memory.kind_is_memory, kinds))[True] == 7


def test_a_batch_is_half_starts_half_steps_and_fits_its_money():
    """What the pilot's questions cost: a start $0.086, a label $0.0087, a
    step $0.138 without those that add unneeded logic, $0.145 when most add a
    memory."""
    n = make_batch.STARTS
    assert n == 42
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
    assert len(make_batch._lines(r.steps)) == 20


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
    tried = {s["parent_id"] for s in make_batch._lines(r.steps)[:10]}
    assert tried <= set(a) and not tried & set(b)


def test_with_the_money_spent_the_rest_is_still_labeled_and_scored(run, root):
    r = run(may_spend=10.0)
    r.spend.parent.mkdir(parents=True)
    r.spend.write_text(json.dumps({"kind": "paid", "id": "a",
                                   "dollars": 1.0}) + "\n")
    real = r.call

    def call(*cmd, **more):
        got = real(*cmd, **more)
        if cmd[0].endswith("run.py"):
            r.spend.write_text(json.dumps({"kind": "paid", "id": "a",
                                           "dollars": 9.2}) + "\n")
        return got
    r.call = call
    r.go()
    assert len(make_batch._lines(r.starts)) == 10
    assert not r.steps.exists()
    assert len(make_batch._lines(r.folder() / "labels.jsonl")) == 10


# --- half starts and half steps, whatever the money buys (30 Dec 2026) -------
# In the sprint's first run the money ran short: 42 starts and 25 steps, and
# in its third 10 starts and no step at all. Steps come out HARD three times
# as often as starts, so such batches cannot be compared.

class Paid(Fake):
    """Each try costs its price, and no try is made that could pass the
    limit the program was given, as spend_guard sees to."""
    prices = {"run.py": 0.1, "batch.py": 0.13, "label_designs.py": 0}
    parents = True

    def call(self, *cmd, labels=False, limit=None):
        name = cmd[0].split("/")[-1]
        flag = {"run.py": "--n", "batch.py": "--max-calls"}.get(name)
        if flag:
            room = min(limit or 99, self.claim["may_spend"]
                       - make_batch.FOR_LABELS) - 0.4
            spent = make_batch.spend_guard.spent(self.spend)
            n = int(cmd[cmd.index(flag) + 1])
            buys = max(0, int((room - spent) / self.prices[name] + 1e-6))
            n = min(n, buys if self.parents or flag == "--n" else 0)
            cmd = list(cmd)
            cmd[cmd.index(flag) + 1] = n
            if flag == "--n":
                file = Path(cmd[cmd.index("--constructs") + 1])
                file.write_text("\n".join(file.read_text().splitlines()[:n]))
            self.spend.parent.mkdir(parents=True, exist_ok=True)
            with open(self.spend, "a") as fh:
                fh.write(json.dumps({"kind": "paid", "id": str(time.time()),
                                     "dollars": n * self.prices[name]}) + "\n")
        return super().call(*cmd, labels=labels, limit=limit)


@pytest.fixture
def paid(run, root, monkeypatch):
    monkeypatch.setattr(make_batch, "STARTS", 42)
    with open(root / make_batch.KINDS, "a") as fh:
        fh.write("".join(f"\nGadget {i}: does" for i in range(30)))

    def made(start, step, may_spend=10.66, **more):
        r = Paid(claim(may_spend=may_spend), root)
        r.prices = {**Paid.prices, "run.py": start, "batch.py": step}
        for k, v in more.items():
            setattr(r, k, v)
        r.go()
        return (len(make_batch._lines(r.starts)),
                len(make_batch._lines(r.steps)), r)
    return made


@pytest.mark.parametrize("start, step, least", [
    (0.099, 0.126, 82),         # the prices of the sprint's first run
    (0.12, 0.16, 60), (0.15, 0.25, 40), (0.3, 0.4, 20), (0.05, 0.3, 40),
    (0.4, 0.2, 20)])
def test_a_batch_is_half_steps_whatever_its_tries_cost(paid, start, step,
                                                       least):
    starts, steps, r = paid(start, step)
    assert abs(starts - steps) <= max(2, 0.1 * starts), (starts, steps)
    assert starts + steps >= least
    assert make_batch.spend_guard.spent(r.spend) <= 10.66 - \
        make_batch.FOR_LABELS


def test_little_money_buys_a_small_batch_that_is_still_even(paid):
    starts, steps, _ = paid(0.1, 0.13, may_spend=4.0)
    assert 8 <= starts <= 14 and abs(starts - steps) <= 1


def test_a_batch_no_step_can_be_made_for_ends(paid):
    starts, steps, r = paid(0.1, 0.13, parents=False)
    assert steps == 0 and starts <= 21          # no second half of starts
    assert make_batch._lines(r.folder() / "designs.jsonl")


@pytest.mark.parametrize("hours, starts", [(3, 21), (5, 41)])
def test_no_round_is_begun_that_the_time_is_too_short_for(
        paid, root, monkeypatch, hours, starts):
    """Its starts would be made and their steps would not."""
    now = [time.time()]
    monkeypatch.setattr(make_batch.time, "time", lambda: now[0])
    r = Paid(claim(may_spend=10.66), root)
    r.until, real = now[0] + hours * 3600, r.call

    def call(*cmd, **more):             # half an hour each: 2 hours a round
        now[0] += 1800
        return real(*cmd, **more)
    r.call = call
    r.go()
    assert len(make_batch._lines(r.starts)) == starts
    assert len(make_batch._lines(r.steps)) == starts


def test_the_batch_says_how_many_of_each_it_holds(paid):
    _, _, r = paid(0.1, 0.13)
    s = json.loads((r.folder() / "scores.json").read_text())
    assert (s["starts"], s["steps"]) == (42, 42) or s["starts"] == s["steps"]


def test_only_designs_that_may_grow_are_named_as_parents(run):
    """--start names the designs to grow; if all of them were left out, no
    step would be made at all."""
    r = run()
    make_batch._put(r.corpus, [{"id": f"d0_{i:03d}", "parent": None,
                                "top_module": "m", "verilog": str(i)}
                               for i in range(8)])
    make_batch._put(r.labels, [{"key": f"d0_{i:03d}", "label": "wrong" if i < 2
                                else "good"} for i in range(7)])
    from extender import moves_check
    rows = make_batch._lines(r.corpus)
    make_batch._put(r.grow / "moves.jsonl", [
        {"design": moves_check.key(rows[i]), "ok": ok}
        for i, ok in ((2, False), (3, None), (4, True))])
    assert r.may_grow() == ["d0_004", "d0_005", "d0_006"]


def test_designs_that_stand_still_are_not_grown(run):
    r = run()
    r.go()
    assert all("--moves-check" in c for c in r.calls
               if c[0].endswith("extender/batch.py"))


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
    r.call("x.py", limit=4)
    assert seen[2]["SYNTH_SPEND_LIMIT"] == "4.00"
    assert all(e["OPENAI_IN_BACKGROUND"] == "1" for e in seen)
    assert all(e["SYNTH_LAB"] == "1" and e["LLM_PROVIDER"] == "openai"
               and e["SYNTH_SPEND_FILE"].endswith(f"{RUN}.jsonl")
               for e in seen)


def test_a_call_lost_when_a_program_died_is_counted_at_its_cost(
        root, monkeypatch):
    looked = []
    monkeypatch.setattr(make_batch.subprocess, "run", lambda *a, **k: type(
        "R", (), {"returncode": 1})())
    monkeypatch.setattr(make_batch.llm_client, "settle_lost_calls",
                        looked.append)
    r = make_batch.Run(claim(), root)
    r.call("x.py")
    assert looked == [r.spend]
