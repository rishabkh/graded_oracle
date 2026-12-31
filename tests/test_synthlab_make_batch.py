"""One run's batch (synthlab/done/make_batch.py): what is asked for, what
happens after a stop, and what is saved (29 Dec 2026). The paid programs
are stand-ins here."""
import ast
import json
import sys
import threading
import time
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "synthlab" / "done"))
import checks                                                    # noqa: E402
import leans_on                                                  # noqa: E402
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
    monkeypatch.setattr(make_batch, "FIRST", 10)
    monkeypatch.setattr(sprint, "save", lambda *a: None)
    monkeypatch.setattr(sprint, "settle", lambda *a: {})
    monkeypatch.setattr(Fake, "dies_at", None)
    monkeypatch.setattr(Fake, "score", lambda self: (
        self.save_batch(), {"tries": 31, "kept": 22, "hard": 2})[1])
    return lambda **more: Fake(claim(**more), root)


def test_a_batch_is_made_in_two_parts_each_half_steps(run):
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


def test_a_batch_is_made_with_the_numbers_the_file_itself_has(root,
                                                               monkeypatch):
    """31 Dec 2026: the other tests set FIRST themselves, so none saw that
    the file gave that name to two things, and a run stopped before its
    first question."""
    with open(root / make_batch.KINDS, "a") as fh:
        fh.write("".join(f"\nGadget {i}: does" for i in range(30)))
    monkeypatch.setattr(sprint, "save", lambda *a: None)
    monkeypatch.setattr(sprint, "settle", lambda *a: {})
    monkeypatch.setattr(Fake, "dies_at", None)
    monkeypatch.setattr(Fake, "score", lambda self: (
        self.save_batch(), {"tries": 84, "kept": 60, "hard": 9})[1])
    r = Fake(claim(may_spend=10.66), root)
    r.go()
    plan = json.loads((r.work / "plan.json").read_text())
    assert [len(part) for part in plan["starts"]] == [32, 10]
    assert len(make_batch._lines(r.starts)) == 42
    assert len(make_batch._lines(r.steps)) == 42


@pytest.mark.parametrize("file", sorted(
    p.name for p in (ROOT / "synthlab/done").glob("*.py")))
def test_no_script_gives_one_name_to_two_things(file):
    tree = ast.parse((ROOT / "synthlab/done" / file).read_text())
    names = Counter(
        name for node in tree.body for name in (
            [node.name] if hasattr(node, "name") else
            [n.id for t in getattr(node, "targets", [])
             for n in ast.walk(t) if isinstance(n, ast.Name)]))
    assert [n for n, k in names.items() if k > 1] == []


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


def test_what_an_earlier_run_left_is_checked_beside_the_making(
        run, root, monkeypatch):
    """Before it, a slow design would cost this run its second part."""
    import gate
    r, said, go_on = run(recheck=["an_earlier_run"]), [], threading.Event()
    slots = []

    def left(root_, claim, at_once=None):
        assert at_once == 1
        go_on.wait(10)
        return [f"checked {claim['recheck']}"]
    monkeypatch.setattr(gate, "check_left_over", left)
    monkeypatch.setattr(r, "say", said.append)
    real = r.call

    def call(*cmd, **more):
        if "--grade-slots" in cmd:
            slots.append(cmd[cmd.index("--grade-slots") + 1])
        if len(slots) == 2:
            go_on.set()         # it ends while the first steps are made
        got = real(*cmd, **more)
        if len(slots) == 2:
            time.sleep(0.2)
        return got
    r.call = call
    import score
    monkeypatch.setattr(score, "cores", lambda: 4)
    r.go()
    assert "checked ['an_earlier_run']" in said
    assert slots == [3, 3, 4, 4]        # one core is its, until it is over


def test_what_the_proofs_lean_on_is_asked_once_the_question_is_checked(
        run, root, monkeypatch):
    """After the scoring, whose evidence names the facts a HARD design can't
    do without, and before the batch is saved and judged. What an earlier run
    got no answer for is asked too, after its own."""
    asked = "synthlab/done/leans_on.py"
    r = run()
    r.go()
    assert asked not in [c[0] for c in r.calls]
    monkeypatch.setattr(leans_on, "is_checked", lambda root: True)
    order = []
    monkeypatch.setattr(Fake, "score", lambda self: (order.append("score"),
        self.save_batch(), {"tries": 31, "kept": 22, "hard": 2})[2])
    monkeypatch.setattr(sprint, "save", lambda *a: order.append("save"))

    class Asks(Fake):
        def call(self, *cmd, **more):
            if cmd[0] == asked:
                order.append("ask")
                self.calls.append(cmd)
                assert more["labels"]       # money is kept back for it
                rows = make_batch._lines(cmd[cmd.index("--designs") + 1])
                with open(cmd[cmd.index("--out") + 1], "a") as f:
                    for row in rows[:14]:       # the others are lost
                        f.write(json.dumps({
                            "key": row["id"], "leans_on": "other",
                            "wording": leans_on.wording()}) + "\n")
                return 0
            return super().call(*cmd, **more)
    r = Asks(claim(run="2026-12-30_run7"), root)
    r.go()
    mine = {d["id"] for d in make_batch._lines(r.folder() / "designs.jsonl")}
    before = {d["id"] for d in make_batch._lines(
        root / f"synthlab/batches/{RUN}/designs.jsonl")}
    assert order == ["score", *["ask"] * 3, "save"]
    got = set(leans_on.known(root))
    assert mine <= got and len(got & before) == 42 - len(mine)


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
    monkeypatch.setattr(make_batch, "FIRST", 32)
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
    (0.133, 0.182, 60),         # the dearest of its first four batches
    (0.12, 0.16, 60), (0.15, 0.25, 40), (0.3, 0.4, 20), (0.05, 0.3, 40),
    (0.4, 0.2, 20)])
def test_a_batch_is_half_steps_whatever_its_tries_cost(paid, start, step,
                                                       least):
    starts, steps, r = paid(start, step)
    # near even at the prices seen so far, even enough at any
    near = 0.1 if start < 0.14 and step < 0.19 else 0.2
    assert abs(starts - steps) <= max(2, near * starts), (starts, steps)
    assert sprint.even({"starts": starts, "steps": steps,
                        "tries": starts + steps})
    assert starts + steps >= least
    assert make_batch.spend_guard.spent(r.spend) <= 10.66 - \
        make_batch.FOR_LABELS


def test_one_pair_short_of_enough_is_made_after_all(paid):
    """A part of fewer than 4 starts is worth its time only when a batch
    could not be judged without it."""
    starts, steps, r = paid(0.1, 0.13)
    make_batch._put(r.starts, make_batch._lines(r.starts)[:28])
    make_batch._put(r.steps, make_batch._lines(r.steps)[:28])
    plan = json.loads((r.work / "plan.json").read_text())
    r.over, r.cost = (lambda: False), (lambda what: 0.12)

    def spent(dollars):
        r.spend.write_text(json.dumps({"kind": "paid", "id": "a",
                                       "dollars": dollars}) + "\n")
        return len(r.next_starts(plan)[0])
    assert spent(9.0) == 2              # for 60 tries
    assert spent(9.2) == 0              # money for one more is not enough
    make_batch._put(r.starts, make_batch._lines(r.starts) * 2)
    make_batch._put(r.steps, make_batch._lines(r.steps) * 2)
    assert spent(9.0) == 0


def test_little_money_buys_a_small_batch_that_is_still_even(paid):
    starts, steps, _ = paid(0.1, 0.13, may_spend=4.0)
    assert 8 <= starts <= 14 and abs(starts - steps) <= 1


def test_a_batch_no_step_can_be_made_for_ends(paid):
    starts, steps, r = paid(0.1, 0.13, parents=False)
    assert steps == 0 and starts <= 32          # no second part of starts
    assert make_batch._lines(r.folder() / "designs.jsonl")


# --- a batch that fits in the run's 6 hours (31 Dec 2026) ---------------------
# The second half used to need the time of a whole one: three batches in a row
# ended at 42 tries, too few to judge a change by. And one design with 138
# facts holds up the scoring for an hour and a half, and the second check too.

class Clock:
    """A day in a moment. What is done beside the making takes its time."""

    def __init__(self, monkeypatch):
        self.now = time.time()
        monkeypatch.setattr(make_batch.time, "time", lambda: self.now)


class SlowBeside(make_batch.Beside):
    """The same queue, with its work timed by the clock and not a thread."""
    clock, until = None, 0

    def start(self):
        self.catch_up()

    def catch_up(self):
        while self.todo and self.until <= self.clock.now:
            what, seconds, work = self.todo.pop(0)
            began = max(self.until, self.added.pop(0))
            self.until = began + work()
            self.now = began, seconds

    def add(self, *a):
        self.added = getattr(self, "added", []) + [self.clock.now]
        super().add(*a)

    def busy(self):
        self.catch_up()
        return self.until > self.clock.now

    def left_s(self):
        self.catch_up()
        return super().left_s() if self.busy() else 0

    def finish(self):
        self.catch_up()
        self.todo.clear()
        self.clock.now = max(self.clock.now, self.until)


class Timed(Paid):
    """A run whose programs take the time they took in the cloud: `minutes`
    are those of 21 starts and of 21 steps, of which 20 are the slowest
    try's. `slow`: the start with 138 facts, 90 minutes a check."""
    minutes, slow, longest = (60, 70), None, 20

    def __init__(self, claim, root, clock):
        super().__init__(claim, root)
        self.clock, self.beside.clock = clock, clock
        self.began = datetime.fromisoformat(claim["claimed"]).timestamp()
        self.parts = []

    def make_beside(self):
        return SlowBeside(self.say)

    def hours(self):
        return (self.clock.now - self.began) / 3600

    def call(self, *cmd, **more):
        got = super().call(*cmd, **more)
        flag = {"run.py": 0, "batch.py": 1}.get(cmd[0].split("/")[-1])
        if flag is not None:
            n = int(cmd[cmd.index(("--n", "--max-calls")[flag]) + 1])
            self.parts.append(n)
            self.clock.now += 60 * (self.longest + n / 21 * (
                self.minutes[flag] - self.longest))
            if flag == 1:               # two of three are kept, as in the cloud
                rows = make_batch._lines(self.corpus)
                make_batch._put(self.corpus, rows + [
                    {"id": f"d2_{len(rows) + i:03d}", "parent": "d0_000",
                     "verilog": "z", "top_module": "m"}
                    for i in range(n // 3)])
        elif cmd[0].endswith("label_designs.py"):
            self.clock.now += 120
        elif self.slow is not None:
            rows = make_batch._lines(self.corpus)
            for r in rows:
                if r["id"] == f"d0_{self.slow:03d}":
                    r["invariants"] = ["x"] * 138
            make_batch._put(self.corpus, rows)
        return got

    def look(self, row):
        self.looked[row["id"]] = 5400
        return 5400


@pytest.fixture
def timed(paid, root, monkeypatch):
    clock = Clock(monkeypatch)

    def made(minutes, slow=None, **more):
        r = Timed(claim(may_spend=16.0, claimed=datetime.fromtimestamp(
            clock.now, timezone.utc).isoformat()), root, clock)
        r.minutes, r.slow = minutes, slow
        for k, v in more.items():
            setattr(r, k, v)
        r.go()
        return r
    return made


def ends(r):
    """When the run is over, in hours: scored, and also its HARD designs
    checked a second time."""
    n = len(make_batch._lines(r.corpus))
    done = r.hours() + (2 + 0.5 * n + 5) / 60
    again = max([5 + 0.3 * n] + [s / 60 for s in r.looked.values()]) / 60
    return done, done + again


# what 21 starts and 21 steps took in the sprint's first four runs
REAL = [(46, 72), (66, 62), (59, 88), (84, 107)]


@pytest.mark.parametrize("minutes", REAL)
def test_every_batch_so_far_would_have_been_big_enough_to_judge(timed,
                                                                minutes):
    r = timed(minutes)
    starts, steps = (len(make_batch._lines(f)) for f in (r.starts, r.steps))
    assert starts == steps and starts + steps >= sprint.FEWEST_TRIES
    assert ends(r)[1] <= 6


@pytest.mark.parametrize("minutes", REAL)
@pytest.mark.parametrize("slow", [0, 31, 33, 41])
def test_a_slow_design_does_not_push_the_run_over_its_time(timed, minutes,
                                                           slow):
    """It may come in the first part or in the second one. The batch is
    scored in time always; its own second check goes to the next run when it
    doesn't fit."""
    r = timed(minutes, slow)
    n = len(make_batch._lines(r.starts))
    assert 2 * n >= sprint.FEWEST_TRIES
    assert ends(r)[0] <= 6
    if slow == 0 and sum(minutes) < 150:
        assert ends(r)[1] <= 6          # known early, so there is room for it


def test_the_second_part_is_as_big_as_the_time_left_allows(timed):
    assert timed((46, 72)).parts == [32, 32, 10, 10]


def test_with_less_time_left_the_second_part_is_smaller(timed):
    """Here for the second check of a slow design, known from the start."""
    r = timed((46, 72), slow=0)
    first, _, n, m = r.parts
    assert first == 32 and n == m and make_batch.LEAST_ROUND <= n < 10
    assert ends(r)[1] <= 6


def test_with_no_time_left_there_is_no_second_part(timed):
    assert timed((84, 107)).parts == [32, 32]


def test_the_times_are_still_known_after_a_stop(paid, root, monkeypatch):
    """A machine that started again goes by what the first part took."""
    _, _, r = paid(0.1, 0.13)
    make_batch._put(r.costs, [
        {"what": "start", "tries": 32, "dollars": 3, "seconds": 6000},
        {"what": "step", "tries": 30, "dollars": 3, "seconds": 7000},
        {"what": "step", "tries": 2, "dollars": 3, "seconds": 1400}])
    again = Paid(claim(), root)
    whole = again.seconds_for("start", 32), again.seconds_for("step", 32)
    assert whole == (6000, 8400)
    assert make_batch.LONGEST_S < again.seconds_for("start", 8) < 3000
    # a batch begun by the old scripts noted no times: then the usual ones
    make_batch._put(r.costs, [{"what": "start", "tries": 21, "dollars": 2}])
    assert again.seconds_for("start", 32) == make_batch.START_S


def test_the_checks_of_a_design_with_many_facts_start_early(run, monkeypatch):
    """On one core, beside the making, where the scorer finds them: it asks
    the same questions, and an answer is used again for the same design,
    facts and checker only."""
    import score
    asked, r = [], run()
    monkeypatch.setattr(score, "fingerprint", lambda: "checker 1")

    def ask(rule, given, facts, limit_s, work, *a):
        asked.append((rule, given["row"]["id"], len(facts), limit_s))
        return checks.Result(True, numbers={"facts": ["a", "b", "c"]})
    monkeypatch.setattr(score, "ask", ask)
    many = ["f"] * make_batch.SLOW_FACTS
    rows = [{"id": f"d0_{i:03d}", "parent": None, "top_module": "m",
             "verilog": str(i), "invariants": f}
            for i, f in enumerate((many, ["f"], many, many + ["g"]))]
    make_batch._put(r.corpus, rows)
    make_batch._put(r.labels, [{"key": "d0_002", "label": "wrong"}])
    r.look_ahead()
    r.beside.finish_all()
    assert asked == [("proven", f"{RUN}_d0_003", 0, 60),
                     ("each_fact_needed", f"{RUN}_d0_003", 3, 60),
                     ("proven", f"{RUN}_d0_000", 0, 60),
                     ("each_fact_needed", f"{RUN}_d0_000", 3, 60)]
    assert set(r.looked) == {"d0_000", "d0_003"}
    r.look_ahead()                      # each design once
    again = run()                       # and not again after a stop
    again.look_ahead()
    again.beside.finish_all()
    assert len(asked) == 4
    saved = score.Saved(r.work / "score")
    given = {"row": {**rows[0], "id": "any"}}
    assert saved.get("proven", saved.key("proven", given, 60)).ok is True


def test_a_design_that_cannot_be_hard_gets_no_second_check(run, monkeypatch):
    import score
    r = run()
    monkeypatch.setattr(score, "fingerprint", lambda: "checker 1")
    monkeypatch.setattr(score, "ask", lambda *a: checks.Result(None, "time"))
    make_batch._put(r.corpus, [{"id": "d0_000", "parent": None, "verilog": "",
                                "top_module": "m", "invariants": ["f"] * 50}])
    r.look_ahead()
    r.beside.finish_all()
    assert r.looked == {"d0_000": 0}


def test_what_runs_beside_the_making_never_stops_it():
    said = []
    b = make_batch.Beside(said.append)

    def breaks():
        raise SystemExit("it broke")
    done = []
    b.add("the first", 5, breaks)
    b.add("the second", 5, lambda: done.append(1))
    b.finish_all()
    assert said == ["the first stopped: it broke"] and done == [1]
    assert not b.busy() and b.left_s() == 0


def test_when_the_making_ends_only_the_check_that_runs_is_waited_for():
    """The scorer does the others itself, on all cores."""
    b, go_on, done = make_batch.Beside(print), threading.Event(), []
    b.add("a", 100, lambda: (go_on.wait(10), done.append("a")))
    b.add("b", 200, lambda: done.append("b"))
    assert b.busy() and 290 < b.left_s() <= 300
    threading.Timer(0.1, go_on.set).start()
    b.finish()
    assert done == ["a"] and not b.busy()


def test_the_batch_says_how_many_of_each_it_holds(paid):
    _, _, r = paid(0.1, 0.13)
    s = json.loads((r.folder() / "scores.json").read_text())
    assert (s["starts"], s["steps"]) == (42, 42) or s["starts"] == s["steps"]
    assert s[sprint.SIZED] is True      # if it is small, it still counts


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


def test_a_change_can_limit_the_steps_from_one_start(run, root):
    sprint._write(root / "synthlab/changes/spread/change.json",
                  {"what": "w", "why": "y",
                   "batch": {"most_from_one_start": 3}})
    for version, said in (([], None), (["spread"], 3)):
        r = run(run=f"2026-12-30_run{8 + len(version)}", version=version)
        r.go()
        grown = [c for c in r.calls if c[0] == "extender/batch.py"]
        assert grown and all(
            (c[c.index("--most-from-one-start") + 1] if
             "--most-from-one-start" in c else None) == said for c in grown)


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
