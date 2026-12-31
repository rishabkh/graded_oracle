"""The sprint's designs made into a training file (31 Dec 2026).

Rishab: train and test on Cannon once the sprint has about 1,000 kept
designs, "while keeping every training rule". The rules: no design labeled
wrong, none of a kind set aside for tests, no tricks, no copies (runs that
overlap cannot see each other's designs, so that is asked again here), none
on the kept-out list, every answer passes the benchmark's 1-step check with
facts its checker can read, and the best set's own lines stay as they are."""
import json
import random
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
for p in ("", "training", "extender", "initiator", "synthlab/done"):
    sys.path.insert(0, str(ROOT / p))

import checks                                                    # noqa: E402
import kept_out_designs                                          # noqa: E402
import leans_on                                                  # noqa: E402
import sprint_training_set as S                                  # noqa: E402
from solver_baseline import SOLVER_PROMPT                        # noqa: E402

YES = {r: True for r in ("made_by_gpt", "labeled", "kind_allowed",
                         "short_enough", "not_a_copy", "no_tricks",
                         "input_rules", "new_logic")}


# stand-ins for the kinds set aside for tests, scrambled as the real ones are
CODES = {checks.kind_code(f"Secret {i}") for i in range(S.LEAST_KINDS)}


def usable(designs):
    return S.usable(designs, CODES)


def text(name, body=None):
    """Names are hidden when designs are compared, so each has its own
    operators."""
    pick = random.Random(name)
    ops = ["+", "-", "&", "|", "^", "*", "<<", ">>", "&&", "||", "==", "<"]
    body = body or "\n".join(
        f"  always @(posedge clk) q{i} <= d "
        + " ".join(f"{pick.choice(ops)} d" for _ in range(7)) + ";"
        for i in range(9))
    return f"module {name}(input clk, input [7:0] d);\n{body}\nendmodule\n"


def design(name, run="r1", label="good", answers=YES, shapes=None, body=None,
           facts=("a == b",), kinds=("A queue: holds words",)):
    return {"run": run, "label": label, "answers": dict(answers),
            "kinds": list(kinds),
            "shapes": shapes if shapes is not None else [frozenset([name])],
            "row": {"id": f"{run}_{name}", "generation": 0,
                    "verilog": text(name, body), "top_module": name,
                    "construct": kinds[0] if kinds else None,
                    "invariants": list(facts)}}


def ids(designs):
    return [d["row"]["id"] for d in designs]


# --- which designs may be trained on ---------------------------------------

def test_good_and_weak_designs_are_taken():
    kept, out = usable([design("a"), design("bb", label="weak")])
    assert ids(kept) == ["r1_a", "r1_bb"] and out == {}


@pytest.mark.parametrize("label, why", [("wrong", "labeled wrong"),
                                        (None, "no label")])
def test_a_wrong_or_unlabeled_design_is_left_out(label, why):
    kept, out = usable([design("a", label=label)])
    assert kept == [] and out == {"r1_a": why}


@pytest.mark.parametrize("rule", ["made_by_gpt", "kind_allowed", "no_tricks",
                                  "short_enough", "not_a_copy", "input_rules",
                                  "new_logic"])
@pytest.mark.parametrize("answer", [False, None])
def test_a_design_that_fails_a_rule_of_the_sprint_is_left_out(rule, answer):
    kept, out = usable([design("a", answers={**YES, rule: answer})])
    assert kept == [] and rule in out["r1_a"]


def test_a_rule_nobody_asked_is_not_a_yes():
    answers = {k: v for k, v in YES.items() if k != "kind_allowed"}
    kept, out = usable([design("a", answers=answers)])
    assert kept == [] and "kind_allowed" in out["r1_a"]


# Rishab, 31 Dec 2026: "confirm the tool refuses to run when the list of
# set-aside kinds is missing, so a held-out kind can never reach training"

@pytest.mark.parametrize("kinds, why", [
    (["Secret 7: hides"], "its kind is set aside for tests"),
    (["  secret  7 : hides"], "its kind is set aside for tests"),
    (["A queue: holds words", "Secret 7: hides"],       # a grown design's
     "its kind is set aside for tests"),
    ([], "its kind is not known"), ([None], "its kind is not known")])
def test_a_kind_set_aside_for_tests_is_left_out_whatever_the_sprint_said(
        kinds, why):
    assert YES["kind_allowed"] is True
    kept, out = usable([design("a", kinds=kinds)])
    assert kept == [] and out == {"r1_a": why}


@pytest.mark.parametrize("left", [None, "", "# only words\n", "a few"])
@pytest.mark.parametrize("more", [(), ("--count",)])
def test_without_the_whole_list_of_kinds_set_aside_nothing_is_made(
        here, tmp_path, monkeypatch, left, more):
    monkeypatch.setattr(S, "collect", lambda root: pytest.fail("it went on"))
    if left is None:
        (here / S.HELD_OUT).unlink()
    else:
        (here / S.HELD_OUT).write_text(
            "\n".join(sorted(CODES)[1:]) if left == "a few" else left)
    with pytest.raises(SystemExit) as stop:
        make(here, tmp_path, None, *more)
    assert "set aside for tests" in str(stop.value)
    assert "nothing was made" in str(stop.value)
    assert not (tmp_path / "set.jsonl").exists()


def test_a_newer_list_beside_the_codes_counts_as_well(here):
    """On the laptop the lists themselves may be there too."""
    f = here / "initiator/logs/kinds_unseen_new.txt"
    f.parent.mkdir(parents=True)
    f.write_text("Newly hidden: does things\n")
    codes = S.set_aside_kinds(here)
    assert codes == CODES | {checks.kind_code("Newly hidden")}


def test_the_real_list_is_here_and_whole():
    assert len(S.set_aside_kinds(ROOT)) >= S.LEAST_KINDS == 100


def test_a_grown_design_has_the_kinds_of_all_it_was_grown_from():
    rows = {i: {"id": i, "parent": a, "parent2": b, "construct": k}
            for i, a, b, k in (("a", None, None, "One: x"),
                               ("b", None, None, "Two: y"),
                               ("c", "a", "b", "One: x"), ("d", "c", None, ""),
                               ("e", "gone", None, "One: x"))}
    assert S.kinds_of(rows["d"], rows) == ["One: x", "Two: y"]
    assert S.kinds_of(rows["a"], rows) == ["One: x"]
    assert S.kinds_of(rows["e"], rows) == [None]


def test_a_design_that_is_only_too_easy_is_still_trained_on():
    easy = {**YES, "proven": True, "each_fact_needed": False}
    kept, out = usable([design("a", answers=easy)])
    assert ids(kept) == ["r1_a"]


def test_a_copy_made_by_an_overlapping_run_is_left_out():
    same = "\n".join(f"  always @(posedge clk) q{i} <= q{i} + d;"
                     for i in range(9))
    kept, out = usable([design("a", "r1", body=same),
                          design("a", "r2", body=same, shapes=[frozenset("z")])])
    assert ids(kept) == ["r1_a"]
    assert "copy" in out["r2_a"] and "r1_a" in out["r2_a"]


def test_a_copy_of_only_the_logic_is_left_out_too():
    logic = [frozenset("abcde")]
    kept, out = usable([design("a", "r1", shapes=logic),
                          design("bb", "r2", shapes=logic)])
    assert ids(kept) == ["r1_a"] and "r1_a" in out["r2_bb"]


def test_one_new_property_is_enough_to_be_no_copy():
    kept, _ = usable([
        design("a", "r1", shapes=[frozenset("abcde")]),
        design("bb", "r2", shapes=[frozenset("abcde"), frozenset("xyz")])])
    assert len(kept) == 2


def test_within_a_run_the_runs_own_copy_check_stands():
    logic = [frozenset("abcde")]
    kept, _ = usable([design("a", shapes=logic), design("bb", shapes=logic)])
    assert len(kept) == 2


def test_a_design_on_the_kept_out_list_never_comes_back():
    listed = kept_out_designs.designs()[0]
    d = design("a")
    d["row"]["verilog"] = listed["verilog"]
    kept, out = usable([d])
    assert kept == [] and "kept-out list" in out["r1_a"]


# --- reading the sprint's branch -------------------------------------------

def sh(cwd, *cmd):
    return subprocess.run(cmd, cwd=cwd, check=True, capture_output=True,
                          text=True).stdout


def lines(path, rows):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(r) + "\n" for r in rows))


def leans(names, what="other"):
    return [{"key": n, "leans_on": what, "wording": leans_on.wording()}
            for n in names]


def batch(lab, run, designs, scored):
    folder = lab / "synthlab" / "batches" / run
    lines(folder / "leans_on.jsonl", leans(d["row"]["id"] for d in designs))
    lines(folder / "designs.jsonl", [d["row"] for d in designs])
    lines(folder / "labels.jsonl", [{"key": d["row"]["id"], "label": d["label"]}
                                    for d in designs])
    lines(folder / "logic.jsonl", [
        {"id": d["row"]["id"], "design": "x", "how": "y",
         "shapes": [sorted(s) for s in d["shapes"]]} for d in designs])
    if scored:
        (folder / "scores.json").write_text(json.dumps({
            "scored": scored, "tries": 60, "designs": {
                d["row"]["id"]: {"hard": False, "answers": d["answers"]}
                for d in designs}}))


@pytest.fixture
def here(tmp_path):
    github, lab, mine = (tmp_path / n for n in ("github", "lab", "mine"))
    sh(tmp_path, "git", "init", "-q", "--bare", "-b", "main", str(github))
    sh(tmp_path, "git", "clone", "-q", str(github), str(lab))
    for k, v in (("user.name", "t"), ("user.email", "t@t")):
        sh(lab, "git", "config", k, v)
    (lab / "README").write_text("x")
    lines(lab / S.HELD_OUT, [])
    (lab / S.HELD_OUT).write_text("# scrambled\n" + "\n".join(CODES) + "\n")
    sh(lab, "git", "add", "."), sh(lab, "git", "commit", "-qm", "main")
    sh(lab, "git", "push", "-q", "origin", "main")
    sh(tmp_path, "git", "clone", "-q", str(github), str(mine))
    sh(lab, "git", "checkout", "-qb", "synthlab-sprint")
    batch(lab, "2026-12-31_run1", [design("bb", "2026-12-31_run1")], "2026-12-31T02")
    batch(lab, "2026-12-30_run4", [design("a", "2026-12-30_run4"),
                                   design("ccc", "2026-12-30_run4", "wrong")],
          "2026-12-30T21")
    batch(lab, "2026-12-31_run2", [design("dddd", "2026-12-31_run2")], None)
    # asked on the laptop, before the runs asked it themselves
    lines(lab / leans_on.EARLIER, leans(["2026-12-30_run1_d0_011"]))
    for name, hard in (("2026-12-30_run1_d0_011", True),
                       ("2026-12-30_run1_d0_012", False),
                       ("2026-12-30_run4_a", True)):
        folder = lab / "synthlab" / "evidence" / name
        folder.mkdir(parents=True)
        row = {**design("first")["row"], "id": name}
        (folder / "given.json").write_text(json.dumps(
            {"row": row, "label": {"key": name, "label": "good"},
             "kinds": ["A queue: holds words"]}))
        (folder / "summary.json").write_text(json.dumps({"hard": hard}))
    sh(lab, "git", "add", "."), sh(lab, "git", "commit", "-qm", "designs")
    sh(lab, "git", "push", "-q", "origin", "synthlab-sprint")
    return mine


def test_it_reads_the_finished_batches_and_the_hard_designs_kept_before(here):
    got = S.collect(here)
    # the first three runs' hard designs, then the batches as they were scored;
    # a batch that is not scored yet is left for later
    assert ids(got) == ["2026-12-30_run1_d0_011", "2026-12-30_run4_a",
                        "2026-12-30_run4_ccc", "2026-12-31_run1_bb"]
    assert [d["label"] for d in got] == ["good", "good", "wrong", "good"]
    assert got[1]["shapes"] == [frozenset(["a"])]
    assert [d["hard"] for d in got] == [True, False, False, False]
    assert [d["leans_on"] for d in got] == ["other"] * 4
    # this copy of the repo stays where it was
    assert sh(here, "git", "branch", "--show-current").strip() == "main"
    kept, out = usable(got)
    assert len(kept) == 3 and list(out) == ["2026-12-30_run4_ccc"]


# --- 30 to 40% memory designs ----------------------------------------------

def many(memory_hard, memory, other_hard, other):
    """That many designs of each sort; the HARD ones are among the kept."""
    out = []
    for what, hard, n in (("memory", True, memory_hard),
                          ("memory", False, memory - memory_hard),
                          ("other", True, other_hard),
                          ("other", False, other - other_hard)):
        out += [{**design(f"{what}{hard}{i}", kinds=(f"kind {i % 7}: x",)),
                 "hard": hard, "leans_on": what} for i in range(n)]
    return out


@pytest.mark.parametrize("counts, taken", [
    # (memory HARD, memory, other HARD, other): there, and taken
    ((28, 60, 17, 110), (11, 43, 17, 100)),     # too many HARD ones
    ((28, 90, 17, 90), (11, 60, 17, 90)),       # too many of both
    ((5, 90, 11, 90), (5, 60, 11, 90)),         # too many of the kept
    ((7, 40, 14, 90), (7, 40, 14, 90)),         # in the range: all of them
    ((7, 30, 14, 100), (7, 30, 14, 70)),        # too few of the kept
    ((3, 40, 20, 90), (3, 40, 7, 77)),          # too few HARD ones
    ((3, 12, 20, 90), (3, 12, 7, 28)),          # too few of both
    ((0, 9, 0, 0), (0, 0, 0, 0))])              # nothing to go with them
def test_memory_designs_are_30_to_40_percent_of_both(counts, taken):
    designs = many(*counts)
    chosen, spare = S.hold_the_mix(designs)
    memory = [d for d in chosen if d["leans_on"] == "memory"]
    others = [d for d in chosen if d["leans_on"] == "other"]
    assert (sum(d["hard"] for d in memory), len(memory),
            sum(d["hard"] for d in others), len(others)) == taken
    for of in (chosen, [d for d in chosen if d["hard"]]):
        n = sum(d["leans_on"] == "memory" for d in of)
        assert 0.3 * len(of) <= n + 1e-9 and n <= 0.4 * len(of) + 1e-9
    # nothing is lost, and the order stays
    assert ids([d for d in designs if d in chosen]) == ids(chosen)
    assert len(chosen) + len(spare) == len(designs)


def test_with_no_memory_design_at_all_the_others_are_not_thrown_away(capsys):
    """30% of nothing would leave an empty file. It says so instead."""
    designs = many(0, 6, 5, 14)
    chosen, _ = S.hold_the_mix(designs)
    assert sum(d["hard"] for d in chosen) == 5
    S.say_mix("in the file", chosen)
    assert "0 of 5 (0%) HARD ones, not 30 to 40%" in capsys.readouterr().out


def test_the_memory_designs_taken_are_of_many_kinds():
    designs = many(0, 40, 0, 12)
    chosen, _ = S.hold_the_mix(designs)
    of_memory = [d["kinds"][0] for d in chosen if d["leans_on"] == "memory"]
    assert len(of_memory) == 8 and len(set(of_memory)) == 7


def test_the_others_left_out_are_of_the_kinds_there_are_most_of():
    designs = many(0, 3, 0, 12)
    for d in designs[-6:]:
        d["kinds"] = ["a crowded kind: x"]
    chosen, _ = S.hold_the_mix(designs)
    others = [d["kinds"][0] for d in chosen if d["leans_on"] == "other"]
    assert len(others) == 7 and others.count("a crowded kind: x") == 1


# --- the 1-step check ------------------------------------------------------

def tier(answers):
    asked = []

    def prove(row, facts, work, depth=1, name=None):
        asked.append(row["id"])
        assert facts == row["invariants"] and depth == 1
        got = answers[row["id"]]
        return {"tier": got.pop(0) if isinstance(got, list) else got}
    return prove, asked


def test_only_answers_shown_to_pass_the_1_step_check_pass(tmp_path):
    rows = [design(n)["row"] for n in ("a", "bb", "ccc")]
    prove, _ = tier({"r1_a": "INDUCTIVE", "r1_bb": "NOT_INDUCTIVE",
                     "r1_ccc": "TIMEOUT"})
    got = S.one_step_answers(rows, tmp_path / "log.jsonl", 2, prove)
    assert got == {"r1_a": "INDUCTIVE", "r1_bb": "NOT_INDUCTIVE",
                   "r1_ccc": "TIMEOUT"}


def test_a_rerun_asks_only_what_has_no_answer_yet(tmp_path):
    rows = [design(n)["row"] for n in ("a", "bb")]
    log = tmp_path / "log.jsonl"
    S.one_step_answers(rows, log, 1, tier(
        {"r1_a": "INDUCTIVE", "r1_bb": "TIMEOUT"})[0])
    prove, asked = tier({"r1_bb": "INDUCTIVE"})
    assert S.one_step_answers(rows, log, 1, prove) == {
        "r1_a": "INDUCTIVE", "r1_bb": "INDUCTIVE"}
    assert asked == ["r1_bb"]


def test_an_answer_counts_only_for_the_same_design_and_facts(tmp_path):
    row, log = design("a")["row"], tmp_path / "log.jsonl"
    S.one_step_answers([row], log, 1, tier({"r1_a": "INDUCTIVE"})[0])
    changed = {**row, "invariants": ["a == c"]}
    got = S.one_step_answers([changed], log, 1,
                             tier({"r1_a": "NOT_INDUCTIVE"})[0])
    assert got == {"r1_a": "NOT_INDUCTIVE"}


def test_a_check_that_breaks_is_no_pass(tmp_path):
    def broken(*a, **k):
        raise OSError("no space")
    got = S.one_step_answers([design("a")["row"]], tmp_path / "l", 1, broken)
    assert got == {"r1_a": "CRASH"}


# --- the file --------------------------------------------------------------

def base(path):
    path.write_text("".join(json.dumps(
        {"prompt": SOLVER_PROMPT.format(verilog=text(n)),
         "completion": '{"invariants": ["x == y"]}', "holdout": held}) + "\n"
        for n, held in (("base", False), ("held", True))))
    return path


def make(here, tmp_path, prove, *more):
    out = tmp_path / "set.jsonl"
    S.main(["--base", str(base(tmp_path / "base.jsonl")), "--out", str(out),
            "--log", str(tmp_path / "log.jsonl"), *more], root=here,
           prove=prove)
    return out


def test_the_best_set_stays_as_it_is_and_the_designs_come_after(
        here, tmp_path, capsys):
    prove, _ = tier({"2026-12-30_run1_d0_011": "INDUCTIVE",
                     "2026-12-30_run4_a": "NOT_INDUCTIVE",
                     "2026-12-31_run1_bb": "INDUCTIVE"})
    out = make(here, tmp_path, prove)
    before = (tmp_path / "base.jsonl").read_text()
    assert out.read_text().startswith(before)
    added = [json.loads(l) for l in out.read_text()[len(before):].splitlines()]
    assert [r["holdout"] for r in added] == [False, False]
    assert added[1]["prompt"] == SOLVER_PROMPT.format(verilog=text("bb"))
    said = capsys.readouterr().out
    assert "4 kept" in said and "labeled wrong: 1" in said
    assert "2026-12-30_run4_a" in said and "1-step" in said


def test_facts_the_benchmarks_checker_cannot_read_are_left_out(
        here, tmp_path, monkeypatch):
    real = S.collect(here)
    real[-1]["row"]["invariants"] = ["$onehot(st)"]
    monkeypatch.setattr(S, "collect", lambda root: real)
    out = make(here, tmp_path, lambda *a, **k: {"tier": "INDUCTIVE"})
    assert "$onehot" not in out.read_text()
    assert len(out.read_text().splitlines()) == 2 + 2


def test_count_makes_no_file_and_no_check(here, tmp_path, capsys):
    out = make(here, tmp_path, None, "--count")
    assert not out.exists() and not (tmp_path / "log.jsonl").exists()
    said = capsys.readouterr().out
    assert "4 kept" in said and "3 may be trained on" in said


def test_it_never_writes_over_a_file(here, tmp_path):
    (tmp_path / "set.jsonl").write_text("mine")
    with pytest.raises(SystemExit, match="exists"):
        make(here, tmp_path, None)
    assert (tmp_path / "set.jsonl").read_text() == "mine"


def test_the_mix_is_held_after_all_checks_and_the_spare_are_kept(
        here, tmp_path, monkeypatch, capsys):
    """A design of another kind that fails a check makes no room."""
    designs = many(0, 6, 0, 7)
    monkeypatch.setattr(S, "collect", lambda root: designs)
    monkeypatch.setattr(S, "usable", lambda d, codes: (d, {}))
    out = make(here, tmp_path, lambda row, *a, **k: {
        "tier": "NOT_INDUCTIVE" if row["id"] == "r1_otherFalse0"
        else "INDUCTIVE"})
    assert len(out.read_text().splitlines()) == 2 + 6 + 4
    spare = [json.loads(l) for l in Path(
        str(out)[:-6] + "_kept_aside_for_the_mix.jsonl"
    ).read_text().splitlines()]
    assert len(spare) == 2 and spare[0]["verilog"]
    said = capsys.readouterr().out
    assert "4 of 10 (40%)" in said
    assert "2 designs are kept aside" in said and "2 memory, 0 other" in said


def test_no_file_is_made_while_some_designs_have_no_answer(
        here, tmp_path, monkeypatch):
    designs = many(1, 2, 1, 5)
    designs[0]["leans_on"] = None
    monkeypatch.setattr(S, "collect", lambda root: designs)
    monkeypatch.setattr(S, "usable", lambda d, codes: (d, {}))
    with pytest.raises(SystemExit, match="1 of 7 designs.*leans_on.py --check"):
        make(here, tmp_path, lambda *a, **k: {"tier": "INDUCTIVE"})
    assert not (tmp_path / "set.jsonl").exists()
    make(here, tmp_path, None, "--count")       # counting still works


def test_it_says_how_much_of_the_answer_text_is_new(here, tmp_path, capsys):
    """The storage set (8 Nov 2026): 24% of the pairs held 79% of the answer
    text, and the easy score fell from 13.56 to 8.17."""
    make(here, tmp_path, lambda *a, **k: {"tier": "INDUCTIVE"})
    said = capsys.readouterr().out
    assert "of the examples" in said and "of the answer text" in said
