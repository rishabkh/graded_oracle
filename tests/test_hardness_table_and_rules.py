"""One table per design and the decision rules (14 Dec 2026 plan, tasks A5
and A6).

A6: the 16 Nov hand check of the pilot labels, as a label file. Its 13
false alarms count as not wrong (weak until Rishab says good or weak); its
14 borderline designs count as wrong until he decides.
"""
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "training"))

CORPUS = ROOT / "extender" / "corpus_initiator_pilot_300_and_grown_2026-11-14.jsonl"
CORRECTIONS = ROOT / "extender" / "labels_pilot_hand_check_corrections_2026-11-16.jsonl"
FALSE_ALARMS = set("p0_252 p0_120 p0_045 p0_072 p0_104 p0_090 p0_006 p0_162 "
                   "p1_057 p0_111 p0_039 p0_242 p1_059".split())
BORDERLINE = set("p0_001 p0_148 p0_037 p0_109 p0_128 p0_183 p0_222 p1_028 "
                 "p2_015 p0_189 p0_100 p1_020 p0_080 p0_213".split())


def test_corrections_file():
    rows = [json.loads(l) for l in CORRECTIONS.read_text().splitlines()]
    assert len(rows) == 27
    weak = {r["key"] for r in rows if r["label"] == "weak"}
    wrong = {r["key"] for r in rows if r["label"] == "wrong"}
    assert weak == FALSE_ALARMS and wrong == BORDERLINE
    for r in rows:
        assert r["reason"] == (
            "false alarm in the 16 Nov hand check; good or weak not decided"
            if r["key"] in FALSE_ALARMS else
            "borderline in the 16 Nov hand check; wrong until Rishab decides")


def test_corrections_read_as_id_labels_of_the_pilot_corpus():
    import build_generator_set as bgs
    from all_designs import key_of
    by_id = {json.loads(l)["id"]: key_of(json.loads(l)["verilog"])
             for l in CORPUS.read_text().splitlines()}
    labels = bgs.load_labels([f"{CORRECTIONS}={CORPUS}"])
    assert len(labels) == 27
    assert labels[by_id["p1_057"]] == "weak"
    assert labels[by_id["p2_015"]] == "wrong"


# --- A5: one table per design, and the decision rules ---------------------
#
# extender/hardness.py joins, for every design: its label (sound means good
# or weak), the prover's reading (proved, timed_out or unmeasured), our
# model's tries (never, almost or easy) and what the initiator was asked
# for (rule type, array trait, worked example, from the initiator's log).
# The rules' thresholds are module constants: D1_SHARE (0.6) and D1_TIMES
# (1.5); D2_TIMES (1.5); D3_PER_DOLLAR (1.25), D3_HALF (0.5) and
# COST_RATIO (0.124 / 0.072); D6_MULTIPLE (1.25). The tests below pin the
# behaviour at those values.

import pytest                                                    # noqa: E402

sys.path.insert(0, str(ROOT / "extender"))
import hardness as hd                                            # noqa: E402
from all_designs import key_of                                   # noqa: E402

PILOT_LABELS = ROOT / "extender" / "labels_initiator_pilot_300_and_grown_2026-11-14.jsonl"
PILOT_LOG = ROOT / "initiator" / "logs" / "initiator_pilot_300_before_big_run_2026-11-14.jsonl"
ARRAY = "data held in an array: keep the items in an array"
PLAIN = "plain synchronous style: one clock"


def _v(n):
    """A distinct small design for each n (distinct design keys)."""
    return (f"module m{n}(input clk, output reg [3:0] q);\n"
            f"  initial q = 4'd0;\n  always @(posedge clk) q <= q + 4'd{n % 7};\n"
            f"  always @(posedge clk) assert (q != 4'd15 || 1'b1);\nendmodule\n")


def _start(n, attempt, reading="proved", run="r1", construct=None, **kw):
    row = {"id": f"p0_{n:03d}", "generation": 0, "parent": None,
           "parent2": None, "construct": construct or f"Kind {n}: a kind",
           "source_run_id": run, "source_attempt": attempt,
           "verilog": _v(n), "invariants": ["q <= 4'd14"],
           "metrics": {"engine_alone": reading}}
    row.update(kw)
    return row


def _log(attempt, pattern, trait=PLAIN, exemplar="A_fifo",
         verdict="NECESSARY", run="r1"):
    return {"run_id": run, "attempt": attempt, "pattern": pattern + ": text",
            "trait": trait, "exemplar_id": exemplar, "verdict": verdict}


def _labels(rows, label_of):
    return {key_of(r["verilog"]): label_of[r["id"]] for r in rows
            if r["id"] in label_of}


def test_sound_rules():
    rows = [_start(i, i) for i in range(4)]
    labels = _labels(rows, {"p0_000": "good", "p0_001": "weak",
                            "p0_002": "wrong"})
    t = {d["id"]: d for d in hd.design_table(rows, labels, [], [])}
    assert [t[f"p0_00{i}"]["sound"] for i in range(4)] == \
        [True, True, False, False]           # no label: not sound


@pytest.mark.skipif(not (PILOT_LABELS.exists() and CORPUS.exists()),
                    reason="pilot files not here")
def test_the_corrections_file_wins():
    import build_generator_set as bgs
    rows = [json.loads(l) for l in CORPUS.read_text().splitlines()]
    labels = bgs.load_labels([f"{PILOT_LABELS}={CORPUS}",
                              f"{CORRECTIONS}={CORPUS}"])
    t = {d["id"]: d for d in hd.design_table(rows, labels, [], [])}
    assert t["p0_252"]["sound"] is True        # a false alarm: not wrong
    assert t["p2_015"]["sound"] is False       # borderline: wrong


def test_prover_word_unmeasured():
    words = [hd.prover_word({"metrics": {"engine_alone": w}})
             for w in ("proved", "timed_out", "not_tried", "error")]
    assert words == ["proved", "timed_out", "unmeasured", "unmeasured"]
    assert hd.prover_word({"metrics": {}}) == "unmeasured"
    assert hd.prover_word({}) == "unmeasured"


def test_pick_table_counts_toy():
    log = [_log(0, "Universality", ARRAY, "A_fifo"),
           _log(1, "Universality", PLAIN, "B_onehot"),
           _log(2, "Universality", PLAIN, "A_fifo", verdict="NOT_PROVEN"),
           _log(3, "Absence", ARRAY, "B_onehot"),
           _log(4, "Absence", PLAIN, "A_fifo"),
           _log(5, "Absence", PLAIN, "B_onehot", verdict="NOT_PROVEN")]
    rows = [_start(0, 0, "timed_out"), _start(1, 1, "not_tried"),
            _start(3, 3, "timed_out"), _start(4, 4, "proved")]
    labels = _labels(rows, {"p0_000": "good", "p0_001": "weak",
                            "p0_003": "wrong", "p0_004": "good"})
    tries = [{"id": "p0_000", "key": key_of(_v(0)), "tries": 8, "solved": 0}]
    t = hd.design_table(rows, labels, tries, log)
    by = {r["value"]: r for r in hd.pick_table(t, log, "pattern_type")}
    u, a = by["Universality"], by["Absence"]
    assert (u["tries"], u["passed"], u["sound"], u["sound_prover_hard"],
            u["sound_unmeasured"], u["sound_proved"],
            u["sound_model_hard"]) == (3, 2, 2, 1, 1, 0, 1)
    assert (a["tries"], a["passed"], a["sound"], a["sound_prover_hard"],
            a["sound_unmeasured"], a["sound_proved"],
            a["sound_model_hard"]) == (3, 2, 1, 0, 0, 1, 0)
    arr = {r["value"]: r for r in hd.pick_table(t, log, "array")}
    assert (arr[True]["tries"], arr[True]["sound"],
            arr[True]["sound_prover_hard"]) == (2, 1, 1)
    assert (arr[False]["tries"], arr[False]["sound"],
            arr[False]["sound_unmeasured"]) == (4, 2, 1)
    ex = {r["value"]: r for r in hd.pick_table(t, log, "exemplar_id")}
    assert (ex["A_fifo"]["tries"], ex["A_fifo"]["sound"]) == (3, 2)


def _row(i, *, sound=True, prover="proved", cls=None, k=None, gen=0,
         group=None, pattern="Absence", array=False):
    return {"id": f"d{i:03d}", "key": f"k{i:03d}", "generation": gen,
            "group": group or f"g{i:03d}", "sound": sound, "prover": prover,
            "tries": None if cls is None else 8, "solved": k,
            "model_class": cls, "pattern_type": pattern, "array": array,
            "exemplar_id": "A_fifo", "lines": 40, "facts": 2}


def _shares(a_hard, a, b_hard, b):
    """a prover-hard designs (a_hard of them model-hard) and b designs the
    prover proved alone (b_hard of them model-hard)."""
    t, i = [], 0
    for n, hard_n, prover in ((a, a_hard, "timed_out"), (b, b_hard, "proved")):
        for j in range(n):
            t.append(_row(i, prover=prover,
                          cls="never" if j < hard_n else "easy",
                          k=0 if j < hard_n else 8))
            i += 1
    return t


def test_d1_holds_and_fails():
    r = hd.prover_predicts(_shares(7, 10, 3, 10))      # 0.7 vs 0.3
    assert r["holds"] and r["hard_by"] == "prover"
    r = hd.prover_predicts(_shares(7, 10, 6, 10))      # 0.7 vs 0.6
    assert not r["holds"] and r["hard_by"] == "model"
    r = hd.prover_predicts(_shares(7, 10, 0, 0))       # no B
    assert not r["holds"] and r["hard_by"] == "model"
    # at the thresholds: 0.6 and 1.5 times both hold; a little less fails
    assert hd.prover_predicts(_shares(6, 10, 4, 10))["holds"]
    assert not hd.prover_predicts(_shares(59, 100, 1, 10))["holds"]
    assert not hd.prover_predicts(_shares(60, 100, 41, 100))["holds"]
    # designs without both readings do not count
    t = _shares(7, 10, 3, 10) + [_row(90, prover="unmeasured", cls="easy",
                                      k=8),
                                 _row(91, prover="timed_out")]
    assert hd.prover_predicts(t)["a"] == 10


def _patterns(hard_per_type, tries_per_type=50, hard_by="prover"):
    """A table and a log: each rule type tried tries_per_type times, with
    hard_per_type[type] sound hard starts."""
    t, log, i = [], [], 0
    for ptype, n_hard in hard_per_type.items():
        for j in range(tries_per_type):
            log.append(_log(i, ptype))
            hard = j < n_hard
            t.append(_row(i, pattern=ptype,
                          prover="timed_out" if hard else "proved",
                          cls="never" if hard else "easy",
                          k=0 if hard else 8))
            i += 1
    return t, log


OTHERS = ("Precedence", "Bounded Response, safety form",
          "Bounded Existence, at most k", "Absence", "Chain Precedence")


def test_d2():
    t, log = _patterns({"Universality": 12, **{p: 4 for p in OTHERS}})
    r = hd.universality_rule(t, log, "prover")       # 3 times the others
    assert r["holds"] and r["ratio"] == pytest.approx(3.0)
    t, log = _patterns({"Universality": 6, **{p: 5 for p in OTHERS}})
    assert not hd.universality_rule(t, log, "prover")["holds"]   # 1.2 times
    # exactly 1.5 times holds
    t, log = _patterns({"Universality": 6, **{p: 4 for p in OTHERS}})
    assert hd.universality_rule(t, log, "prover")["holds"]
    # "model" counts our model's failures instead of the prover's
    t, log = _patterns({"Universality": 12, **{p: 4 for p in OTHERS}})
    for d in t:
        d["model_class"] = "easy"
    assert not hd.universality_rule(t, log, "model")["holds"]


def _arrays(arr_hard, non_hard, arr_model_hard, tries=100):
    t, log, i = [], [], 0
    for array, n_hard in ((True, arr_hard), (False, non_hard)):
        for j in range(tries):
            log.append(_log(i, "Absence", ARRAY if array else PLAIN))
            hard = j < n_hard
            model_hard = array and j < arr_model_hard
            t.append(_row(i, array=array,
                          prover="timed_out" if hard else "proved",
                          cls="never" if model_hard else "easy",
                          k=0 if model_hard else 8))
            i += 1
    return t, log


def test_d3_per_dollar():
    # per-try ratio 1.55 is under 1.25 x 1.72 (2.15): fails on cost
    t, log = _arrays(31, 20, 31)
    r = hd.array_rule(t, log, "prover")
    assert r["per_try_ratio"] == pytest.approx(1.55) and not r["i"]
    assert not r["holds"]
    # 2.4, and our model fails at least half of the prover-hard array starts
    t, log = _arrays(48, 20, 24)
    r = hd.array_rule(t, log, "prover")
    assert r["per_try_ratio"] == pytest.approx(2.4) and r["i"] and r["ii"]
    assert r["holds"]
    # 2.4, but our model solves most of them: (ii) fails
    t, log = _arrays(48, 20, 23)
    r = hd.array_rule(t, log, "prover")
    assert r["i"] and not r["ii"] and not r["holds"]
    # judged by our model's failures, (ii) is already covered and skipped
    t, log = _arrays(48, 20, 48)
    for d in t:
        d["model_class"] = "never" if d["prover"] == "timed_out" else "easy"
    r = hd.array_rule(t, log, "model")
    assert r["ii"] is None and r["holds"]


def test_d6_mark():
    # 26 sound hard starts in 300 tries: ceil(1.25 x 26/300 x 100) = 11
    t = [_row(i, prover="timed_out") for i in range(26)]
    log = [_log(i, "Absence") for i in range(300)]
    assert hd.hard_mark(t, log, "prover") == 11
    t = [_row(i, prover="timed_out") for i in range(58)]
    assert hd.hard_mark(t, log, "prover") == 25
    # grown designs and unsound ones are not starts' yield
    t += [_row(100, prover="timed_out", gen=1),
          _row(101, prover="timed_out", sound=False)]
    assert hd.hard_mark(t, log, "prover") == 25


def _sides(split):
    return {name: set(ids) for name, ids in split.items()}


def test_split_keeps_groups_apart():
    t = [
        # a parent and its child (one lineage, one group), both never solved
        _row(0, cls="never", k=0, group="kind A"),
        _row(1, cls="never", k=0, gen=1, group="kind A"),
        # two tries of one kind: one almost solved, one easy
        _row(2, cls="almost", k=1, group="kind B"),
        _row(3, cls="easy", k=7, group="kind B"),
        _row(4, cls="never", k=0, group="kind D"),
        _row(5, cls="almost", k=2, group="kind E"),
        _row(6, cls="easy", k=8, group="kind F"),
        _row(7, cls="easy", k=6, group="kind G"),
        _row(8, cls="easy", k=5, group="kind H"),
    ]
    group_of = {d["id"]: d["group"] for d in t}
    for seed in range(40):
        split = hd.split_for_training(t, n_max=10, kept_out=2, seed=seed)
        sides = _sides(split)
        for g in set(group_of.values()):
            on = [s for s, ids in sides.items()
                  if any(group_of[i] == g for i in ids)]
            assert len(on) <= 1, (seed, g, on)
        # kept out: whole groups made only of model-hard designs
        assert len(sides["kept_out"]) == 2
        kept_groups = {group_of[i] for i in sides["kept_out"]}
        assert kept_groups in ({"kind A"}, {"kind D", "kind E"})
        # the mixed kind goes to the hard side; its easy try is left out
        assert "d003" not in sides["easy_arm"]


def test_split_order():
    t = [_row(0, cls="almost", k=1), _row(1, cls="never", k=0),
         _row(2, cls="almost", k=2), _row(3, cls="never", k=0),
         _row(4, cls="easy", k=3), _row(5, cls="easy", k=8),
         _row(6, cls="easy", k=5),
         _row(7, cls="easy", k=8, sound=False),      # not sound: never used
         _row(8)]                                    # no tries: never used
    split = hd.split_for_training(t, n_max=3, kept_out=0, seed=1)
    # almost before never (more solved first), up to n_max
    assert split["hard_arm"][:2] == ["d002", "d000"]
    assert split["hard_arm"][2] in ("d001", "d003")
    # easy by k descending, the same size as the hard arm
    assert split["easy_arm"] == ["d005", "d006", "d004"]
    assert split["kept_out"] == []
    # fewer easy designs than hard ones: both arms take the smaller size
    split = hd.split_for_training(t[:5], n_max=4, kept_out=0, seed=1)
    assert split["hard_arm"] == ["d002"] and split["easy_arm"] == ["d004"]


def test_groups_follow_the_lineage_root_and_join_combined_parents():
    a = _start(0, 0, construct="Kind A: first")
    b = _start(1, 1, construct="Kind B: second")
    c = _start(2, 2, construct="Kind C: third")
    child = {"id": "p1_000", "generation": 1, "parent": "p0_000",
             "parent2": None, "verilog": _v(10), "invariants": [],
             "metrics": {"engine_alone": "timed_out"}}
    grandchild = dict(child, id="p2_000", generation=2, parent="p1_000",
                      verilog=_v(11))
    combined = dict(child, id="p1_001", parent="p0_001", parent2="p0_002",
                    verilog=_v(12))
    t = {d["id"]: d for d in hd.design_table(
        [a, b, c, child, grandchild, combined], {}, [], [])}
    assert t["p1_000"]["group"] == t["p2_000"]["group"] == t["p0_000"]["group"]
    # a design grown from two parents joins their two groups into one
    assert t["p0_001"]["group"] == t["p0_002"]["group"] == \
        t["p1_001"]["group"]
    assert t["p0_000"]["group"] != t["p0_001"]["group"]
    # open-source designs group by the real module they came from
    os_rows = [dict(_start(5 + i, None, construct=None), id=f"os0_00{i}",
                    construct=None, open_source={"seed": seed})
               for i, seed in enumerate(["repo/fifo", "repo/fifo",
                                         "repo/arb"])]
    t = {d["id"]: d for d in hd.design_table(os_rows, {}, [], [])}
    assert t["os0_000"]["group"] == t["os0_001"]["group"] != \
        t["os0_002"]["group"]


def test_the_pick_fields_come_from_the_log():
    rows = [_start(0, 3, "timed_out")]
    log = [_log(3, "Bounded Existence, at most k", ARRAY, "D_timer64")]
    [d] = hd.design_table(rows, {}, [], log)
    assert (d["pattern_type"], d["array"], d["exemplar_id"]) == \
        ("Bounded Existence, at most k", True, "D_timer64")
    assert d["lines"] == 5 and d["facts"] == 1


@pytest.mark.skipif(not (PILOT_LABELS.exists() and CORPUS.exists()
                         and PILOT_LOG.exists()),
                    reason="pilot files not here")
def test_real_pilot_recount():
    """Part 1.2 of the plan, exactly, from the pilot's own files."""
    import build_generator_set as bgs
    from collections import Counter
    rows = [json.loads(l) for l in CORPUS.read_text().splitlines()]
    log = [json.loads(l) for l in PILOT_LOG.read_text().splitlines()]
    labels = bgs.load_labels([f"{PILOT_LABELS}={CORPUS}",
                              f"{CORRECTIONS}={CORPUS}"])
    t = hd.design_table(rows, labels, [], log)
    starts = [d for d in t if d["generation"] == 0 and d["sound"]]
    assert len(starts) == 201
    assert Counter(d["prover"] for d in starts) == \
        {"proved": 143, "timed_out": 26, "unmeasured": 32}
    grown = [d for d in t if d["generation"] > 0 and d["sound"]]
    assert Counter(d["prover"] for d in grown) == \
        {"timed_out": 36, "unmeasured": 15, "proved": 2}

    def table(field):
        return {r["value"]: (r["tries"], r["sound_prover_hard"],
                             r["sound_unmeasured"], r["sound_proved"])
                for r in hd.pick_table(t, log, field)}
    assert table("pattern_type") == {
        "Universality": (50, 11, 8, 17),
        "Precedence": (50, 5, 6, 21),
        "Bounded Response, safety form": (50, 4, 2, 28),
        "Bounded Existence, at most k": (50, 3, 7, 21),
        "Absence": (50, 2, 5, 26),
        "Chain Precedence": (50, 1, 4, 30)}
    assert table("array") == {True: (40, 5, 9, 6), False: (260, 21, 23, 137)}
    assert table("exemplar_id") == {
        "B_onehot": (75, 10, 13, 32), "A_fifo": (75, 8, 4, 33),
        "C_kitest": (75, 6, 5, 42), "D_timer64": (75, 2, 10, 36)}


def _cli_files(tmp_path):
    rows = [_start(0, 0, "timed_out"), _start(1, 1, "proved"),
            _start(2, 2, "not_tried"), _start(3, 3, "timed_out")]
    corpus = tmp_path / "corpus.jsonl"
    corpus.write_text("".join(json.dumps(r) + "\n" for r in rows))
    labels = tmp_path / "labels.jsonl"
    labels.write_text("".join(
        json.dumps({"key": f"p0_00{i}", "label": lab}) + "\n"
        for i, lab in enumerate(["good", "weak", "good", "wrong"])))
    log = tmp_path / "log.jsonl"
    log.write_text("".join(json.dumps(_log(i, "Absence")) + "\n"
                           for i in range(5)))
    return corpus, labels, log


def test_cli_writes_the_hard_field(tmp_path, capsys):
    corpus, labels, log = _cli_files(tmp_path)
    out = tmp_path / "table.jsonl"
    ids = tmp_path / "sound_ids.txt"
    assert hd.main(["--corpus", str(corpus), "--labels",
                    f"{labels}={corpus}", "--log", str(log),
                    "--hard-by", "prover", "--out", str(out),
                    "--sound-ids-out", str(ids)]) == 0
    rows = {r["id"]: r for r in map(json.loads, out.read_text().splitlines())}
    assert [rows[f"p0_00{i}"]["hard"] for i in range(4)] == \
        [True, False, None, True]
    assert rows["p0_000"]["key"] == key_of(_v(0))
    assert ids.read_text().split() == ["p0_000", "p0_001", "p0_002"]
    printed = capsys.readouterr().out
    assert "D1" in printed and "D6" in printed


def test_cli_refuses_existing_files(tmp_path):
    corpus, labels, log = _cli_files(tmp_path)
    out = tmp_path / "table.jsonl"
    out.write_text("old\n")
    assert hd.main(["--corpus", str(corpus), "--labels",
                    f"{labels}={corpus}", "--out", str(out)]) == 2
    assert out.read_text() == "old\n"
    ids = tmp_path / "ids.txt"
    ids.write_text("old\n")
    assert hd.main(["--corpus", str(corpus), "--labels",
                    f"{labels}={corpus}", "--out", str(tmp_path / "new.jsonl"),
                    "--sound-ids-out", str(ids)]) == 2
    assert not (tmp_path / "new.jsonl").exists()


def test_cli_split_out_writes_three_id_lists(tmp_path):
    corpus, labels, log = _cli_files(tmp_path)
    summary = tmp_path / "summary.jsonl"
    summary.write_text("".join(json.dumps(
        {"id": f"p0_00{i}", "key": key_of(_v(i)), "tries": 8, "solved": k})
        + "\n" for i, k in [(0, 0), (1, 8), (2, 1)]))
    split = tmp_path / "split"
    assert hd.main(["--corpus", str(corpus), "--labels",
                    f"{labels}={corpus}", "--tries-summary", str(summary),
                    "--out", str(tmp_path / "t.jsonl"),
                    "--split-out", str(split), "--kept-out", "1"]) == 0
    got = {p.name: p.read_text().split() for p in split.iterdir()}
    assert sorted(got) == ["easy_arm_ids.txt", "hard_arm_ids.txt",
                           "kept_out_ids.txt"]
    assert len(got["kept_out_ids.txt"]) == 1
    assert got["hard_arm_ids.txt"] and got["easy_arm_ids.txt"] == ["p0_001"]


def _summary_file(path, model, solved=((0, 0), (1, 8), (2, 1))):
    path.write_text("".join(json.dumps(
        {"id": f"p0_00{i}", "key": key_of(_v(i)), "tries": 8, "solved": k,
         "served_model": model}) + "\n" for i, k in solved))
    return path


def test_cli_names_the_model_whose_tries_it_read(tmp_path, capsys):
    corpus, labels, log = _cli_files(tmp_path)
    # the same model, once written with a trailing slash
    one = _summary_file(tmp_path / "one.jsonl", "/x/judge/merged/",
                        solved=((0, 0), (1, 8)))
    two = _summary_file(tmp_path / "two.jsonl", "/x/judge/merged",
                        solved=((2, 1),))
    assert hd.main(["--corpus", str(corpus), "--labels",
                    f"{labels}={corpus}", "--tries-summary", str(one),
                    str(two), "--out", str(tmp_path / "t.jsonl")]) == 0
    assert "our model's tries were made by /x/judge/merged" in \
        capsys.readouterr().out


def test_cli_stops_on_tries_by_two_models(tmp_path, capsys):
    """Step 4 serves four models through the same port: one model's tries
    must never be read as another's."""
    corpus, labels, log = _cli_files(tmp_path)
    one = _summary_file(tmp_path / "one.jsonl", "/x/judge/merged",
                        solved=((0, 0), (1, 8)))
    two = _summary_file(tmp_path / "two.jsonl", "/x/other/merged",
                        solved=((2, 1),))
    out = tmp_path / "t.jsonl"
    assert hd.main(["--corpus", str(corpus), "--labels",
                    f"{labels}={corpus}", "--tries-summary", str(one),
                    str(two), "--out", str(out)]) == 2
    assert not out.exists()
    err = capsys.readouterr().err
    assert "/x/judge/merged" in err and "/x/other/merged" in err


def test_examples_stop_without_the_held_out_kinds_file(tmp_path, capsys):
    """Without the file of held-out kinds the example candidates could
    include a held-out kind: the report stops rather than drop the
    check without a word."""
    corpus, labels, log = _cli_files(tmp_path)
    out = tmp_path / "t.jsonl"
    missing = tmp_path / "no_such_kinds_file.txt"
    assert hd.main(["--corpus", str(corpus), "--labels",
                    f"{labels}={corpus}", "--examples",
                    "--test-kinds", str(missing), "--out", str(out)]) == 2
    assert not out.exists()
    assert str(missing) in capsys.readouterr().err


def test_example_candidates():
    long_body = "".join(f"  wire w{i} = a[0];\n" for i in range(40))
    two_regs = ("module ex(input clk, input go);\n  reg [3:0] a = 4'd0;\n"
                "  reg [3:0] b = 4'd0;\n" + long_body +
                "  always @(posedge clk) if (go) begin a <= a + 4'd1; "
                "b <= b + 4'd1; end\n"
                "  always @(posedge clk) assert (a == b);\nendmodule\n")
    rows = [
        dict(_start(0, 0, "timed_out", verilog=two_regs),
             invariants=["a == b"]),
        dict(_start(1, 1, "proved", verilog=two_regs.replace("go", "go2")),
             invariants=["a == b"]),
        # one register per fact only: left out
        dict(_start(2, 2, "timed_out", verilog=two_regs.replace("go", "g3")),
             invariants=["a <= 4'd9", "b <= 4'd9"]),
        # i_ce: left out
        dict(_start(3, 3, "timed_out",
                    verilog=two_regs.replace("input go", "input i_ce, "
                                             "input go")),
             invariants=["a == b"]),
        # too short: left out
        dict(_start(4, 4, "timed_out", verilog=_v(4)),
             invariants=["q == q"]),
        # a held-out kind: left out
        dict(_start(5, 5, "timed_out", verilog=two_regs.replace("go", "g5"),
                    construct="Secret kind: held out"),
             invariants=["a == b"]),
        # an open-source design without a label counts as sound
        dict(_start(6, None, "not_tried",
                    verilog=two_regs.replace("go", "g6")),
             id="os0_000", construct=None, invariants=["a == b"],
             open_source={"seed": "repo/ex"}),
    ]
    labels = _labels(rows, {f"p0_00{i}": "good" for i in range(6)})
    t = hd.design_table(rows, labels, [], [])
    got = hd.example_candidates(t, rows, test_kinds={"secret kind"})
    assert [c["id"] for c in got] == ["p0_000", "os0_000", "p0_001"]
    assert [c["source"] for c in got] == ["pilot", "open-source", "pilot"]


@pytest.mark.skipif(not (PILOT_LABELS.exists() and CORPUS.exists()
                         and PILOT_LOG.exists()),
                    reason="pilot files not here")
def test_real_pilot_report(tmp_path, capsys):
    """The whole report on the pilot's own files gives the plan's
    'measured today' answers (Part 1.4): D2 holds (0.22 against 0.06),
    D3 (i) fails (about 0.9 times per dollar), and the D6 mark is 11."""
    ids = tmp_path / "sound_ids.txt"
    assert hd.main(["--corpus", str(CORPUS), "--labels",
                    f"{PILOT_LABELS}={CORPUS}", f"{CORRECTIONS}={CORPUS}",
                    "--log", str(PILOT_LOG), "--hard-by", "prover",
                    "--out", str(tmp_path / "table.jsonl"),
                    "--sound-ids-out", str(ids)]) == 0
    text = capsys.readouterr().out
    assert "D2: Universality 0.220 sound hard starts per try, the others " \
        "0.060" in text and "holds" in text.split("D2:")[1].split("\n")[0]
    d3 = text.split("D3:")[1].split("\n")[0]
    assert "(i) fails" in d3
    # no tries yet: (ii) is not known, rather than failed
    assert "(ii) not known yet: our model has tried none of them" in d3
    assert "the step-6 mark is 11 in 100 starts" in text
    assert len(ids.read_text().split()) == 254       # 201 starts, 53 grown
    r = hd.array_rule(
        hd.design_table(
            [json.loads(l) for l in CORPUS.read_text().splitlines()],
            __import__("build_generator_set").load_labels(
                [f"{PILOT_LABELS}={CORPUS}", f"{CORRECTIONS}={CORPUS}"]),
            [], [json.loads(l) for l in PILOT_LOG.read_text().splitlines()]),
        [json.loads(l) for l in PILOT_LOG.read_text().splitlines()],
        "prover")
    assert r["per_dollar_ratio"] == pytest.approx(0.9, abs=0.01)
