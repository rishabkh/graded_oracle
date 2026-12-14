"""The cleaned kinds pool and the 100-kind test list (task A8 of the
harder-starting-designs plan, 14 Dec 2026).

The 6 Dec check found at least 36 of the 911 reusable kinds say in their
own text that they hold no state (the prover alone solved all 28 of their
designs), and 31 old hand-written kinds that spell out the rule a design
should hide. Rishab reads the candidates and decides the drops; a drop is
a file of kind names, one per line, given with --leave-out. A misspelt
name must stop the draw, or its kind would stay in without anyone
noticing. The test list takes one kind from each of 100 areas of the
cleaned pool and never a kind held out for the generation test.
No model is called here."""
import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "initiator"))

import catalog_kinds as ck                                       # noqa: E402

HELD_OUT = ck.LOGS / "kinds_unseen_100_even_2026-10-12.txt"


def _kind(name, cat="A1", source="oct8_drawn", text=None):
    return {"id": name, "name": name,
            "description": text or f"{name} keeps a counter register",
            "source": source, "category": cat,
            "judge1": {"primary": cat, "also": []},
            "judge2": {"primary": cat, "also": []}}


def _catalog(tmp_path, kinds):
    path = tmp_path / "kind_categories.json"
    path.write_text(json.dumps({"kinds": kinds}))
    return path


def _held_out(tmp_path, *names):
    path = tmp_path / "kinds_unseen_test.txt"
    path.write_text("".join(f"{n}: {n} does things\n" for n in names))
    return path


def _names_file(path, lines):
    path.write_text("".join(f"{l}\n" for l in lines))
    return path


def _drawn_names(out):
    return [l.split(":", 1)[0] for l in out.read_text().splitlines()]


def test_leave_out_removes_exactly_the_named_kinds(tmp_path):
    """Named kinds go, every other kind stays; a note after a tab, blank
    lines and # lines are not names; the note counts each file's names."""
    catalog = _catalog(tmp_path, [_kind(f"K{i}", cat=f"A{i % 3}")
                                  for i in range(9)] + [_kind("Test one")])
    held = _held_out(tmp_path, "Test one")
    drop = _names_file(tmp_path / "kinds_leave_out_test.txt", [
        "# two kinds to drop", "", "K1", "K4\tno registers\tA1: its text"])
    out = ck.draw_reusable(None, seed=7, name="cleaned", out_dir=tmp_path,
                           catalog=catalog, keep_out=[held], leave_out=[drop])
    assert sorted(_drawn_names(out)) == ["K0", "K2", "K3", "K5", "K6", "K7",
                                         "K8"]
    note = json.loads((tmp_path / "cleaned_note.json").read_text())
    assert note["left_out"] == {"kinds_leave_out_test.txt": 2}
    assert note["left"] == 7


def test_an_unknown_name_stops_the_run(tmp_path):
    catalog = _catalog(tmp_path, [_kind("K1"), _kind("K2")])
    held = _held_out(tmp_path, "Other")
    drop = _names_file(tmp_path / "drop.txt", ["K1", "K 2 misspelt"])
    with pytest.raises(ValueError, match="K 2 misspelt"):
        ck.draw_reusable(None, seed=7, name="x", out_dir=tmp_path,
                         catalog=catalog, keep_out=[held], leave_out=[drop])
    with pytest.raises(ValueError, match="K 2 misspelt"):
        ck.one_per_area(1, seed=7, name="y", out_dir=tmp_path,
                        catalog=catalog, keep_out=[held], leave_out=[drop])
    assert not (tmp_path / "x.txt").exists()
    assert not (tmp_path / "y.txt").exists()


def test_one_per_area_takes_at_most_one_kind_per_area(tmp_path):
    """Four of five areas, one kind each, never a held-out or left-out
    kind; the same seed draws the same list; more areas than are left
    stops with the count."""
    kinds = [_kind(f"{a}-{i}", cat=a) for a in ("A1", "A2", "A3", "A4", "A5")
             for i in range(4)]
    catalog = _catalog(tmp_path, kinds)
    held = _held_out(tmp_path, "A1-0", "A2-1", "A3-2")
    drop = _names_file(tmp_path / "drop.txt", ["A4-0", "A4-1", "A5-3"])
    out = ck.one_per_area(4, seed=3, name="per_area", out_dir=tmp_path,
                          catalog=catalog, keep_out=[held], leave_out=[drop])
    names = _drawn_names(out)
    areas = [n.split("-")[0] for n in names]
    assert len(names) == 4 and len(set(areas)) == 4
    assert not set(names) & {"A1-0", "A2-1", "A3-2", "A4-0", "A4-1", "A5-3"}
    note = json.loads((tmp_path / "per_area_note.json").read_text())
    assert (note["seed"], note["areas"], note["areas_drawn"]) == (3, 5, 4)
    again = ck.one_per_area(4, seed=3, name="again", out_dir=tmp_path,
                            catalog=catalog, keep_out=[held],
                            leave_out=[drop])
    assert again.read_text() == out.read_text()
    with pytest.raises(ValueError, match="only 5 areas"):
        ck.one_per_area(6, seed=3, name="six", out_dir=tmp_path,
                        catalog=catalog, keep_out=[held], leave_out=[drop])
    assert not (tmp_path / "six.txt").exists()


def test_new_lists_never_write_over_a_file(tmp_path):
    catalog = _catalog(tmp_path, [_kind("K1", cat="A1"), _kind("K2", cat="A2")])
    held = _held_out(tmp_path, "Other")
    (tmp_path / "taken.txt").write_text("an earlier list\n")
    with pytest.raises(FileExistsError):
        ck.one_per_area(2, seed=3, name="taken", out_dir=tmp_path,
                        catalog=catalog, keep_out=[held], leave_out=[])
    with pytest.raises(FileExistsError):
        ck.draw_reusable(2, seed=3, name="taken", out_dir=tmp_path,
                         catalog=catalog, keep_out=[held])
    assert (tmp_path / "taken.txt").read_text() == "an earlier list\n"


def test_the_real_test_list_has_one_kind_per_area_and_no_held_out_kind(
        tmp_path):
    """On the real catalog, with the old kinds left out: 100 kinds from
    100 different areas, none of the generation test's 100 kinds and none
    of the old ones."""
    held = ck._names(HELD_OUT.read_text().splitlines())
    assert len(held) == 100
    old = ck.write_old_kinds_leave_out(out_dir=tmp_path, day="test")
    out = ck.one_per_area(100, seed=20261214, name="kinds_test_100",
                          out_dir=tmp_path, leave_out=[old])
    lines = out.read_text().splitlines()
    by_line = {ck.construct_line(k): k
               for _, k in ck.reusable_kinds(keep_out=[HELD_OUT])}
    kinds = [by_line[l] for l in lines]
    assert len(kinds) == 100
    assert len({k["category"] for k in kinds}) == 100
    assert not {k["name"] for k in kinds} & held
    assert not [k for k in kinds if k["source"] == "original_32"]


def test_the_old_kinds_file_lists_the_31_old_kinds_in_the_pool(tmp_path):
    out = ck.write_old_kinds_leave_out(out_dir=tmp_path, day="2026-12-14")
    assert out.name == "kinds_leave_out_original_31_2026-12-14.txt"
    names = ck.read_leave_out([out])[str(out)]
    assert len(names) == 31
    catalog = {k["name"]: k for k in
               json.loads(ck.CATEGORIES.read_text())["kinds"]}
    assert {catalog[n]["source"] for n in names} == {"original_32"}
    pool = {k["name"] for _, k in ck.reusable_kinds()}
    assert names <= pool
    with pytest.raises(FileExistsError):
        ck.write_old_kinds_leave_out(out_dir=tmp_path, day="2026-12-14")


def test_candidates_flag_a_stateless_kind_and_not_a_stateful_one(tmp_path):
    """The kinds whose own text says they hold no state are listed with the
    words that flagged them; a kind with registers is not."""
    catalog = _catalog(tmp_path, [
        _kind("Half adder", cat="A1", text="Adds two bits purely "
              "combinationally, with no stored state."),
        _kind("Inhibit gate", cat="A2", text="Outputs A AND NOT B; it holds "
              "no internal state."),
        _kind("Binary encoder", cat="A3", text="Converts an asserted input "
              "line into its binary index, combinationally."),
        _kind("Sync FIFO", cat="A4", text="Holds a write pointer, a read "
              "pointer and an occupancy counter."),
        _kind("Test one", cat="A4", text="Has no registers at all.")])
    held = _held_out(tmp_path, "Test one")
    rows = ck.stateless_candidates(catalog, keep_out=[held])
    flagged = {k["name"]: (words, strong) for k, words, strong in rows}
    assert set(flagged) == {"Half adder", "Inhibit gate", "Binary encoder"}
    assert flagged["Half adder"] == (["purely combinationally",
                                      "no stored state"], True)
    assert flagged["Inhibit gate"] == (["no internal state"], True)
    # 'combinational' alone is a weaker sign, listed last
    assert flagged["Binary encoder"] == (["combinationally"], False)
    assert rows[-1][0]["name"] == "Binary encoder"


def test_the_real_candidates_hold_a_known_stateless_kind_and_no_stateful_one():
    rows = ck.stateless_candidates()
    names = {k["name"] for k, _, _ in rows}
    assert {"Half adder", "AND gate", "Barrel shifter"} <= names
    assert "Wear-leveling mapping table" not in names
    assert "LED pattern sequencer" not in names
    assert sum(strong for _, _, strong in rows) >= 36   # the 6 Dec count


def test_the_candidates_file_names_each_kind_with_its_words(tmp_path):
    """One line per kind: name, the words, then its area and text, apart by
    tabs; with the lines he keeps, the same file serves as a leave-out
    list. It never writes over a file."""
    catalog = _catalog(tmp_path, [
        _kind("Inhibit gate", cat="A2", text="Holds no internal state."),
        _kind("Sync FIFO", cat="A4", text="Holds an occupancy counter.")])
    held = _held_out(tmp_path, "Other")
    out = tmp_path / "kinds_stateless_candidates_test.txt"
    ck.write_stateless_candidates(out, catalog, keep_out=[held])
    body = [l for l in out.read_text().splitlines() if not l.startswith("#")]
    assert body == ["Inhibit gate\tno internal state\t"
                    "A2: Holds no internal state."]
    assert ck.read_leave_out([out], catalog) == {str(out): {"Inhibit gate"}}
    with pytest.raises(FileExistsError):
        ck.write_stateless_candidates(out, catalog, keep_out=[held])


def test_the_command_line_passes_the_leave_out_lists(monkeypatch, capsys):
    seen = {}

    def draw(n, seed, name, **kw):
        seen.update(n=n, seed=seed, name=name, **kw)
        return Path("catalog") / f"{name}.txt"
    monkeypatch.setattr(ck, "draw_reusable", draw)
    monkeypatch.setattr(ck, "one_per_area", draw)
    ck.main(["--draw-reusable", "0", "--seed", "3", "--name", "cleaned",
             "--leave-out", "a.txt", "--leave-out", "b.txt"])
    assert seen == {"n": None, "seed": 3, "name": "cleaned",
                    "leave_out": ["a.txt", "b.txt"]}
    seen.clear()
    ck.main(["--one-per-area", "100", "--seed", "5", "--name", "test_100",
             "--leave-out", "a.txt"])
    assert seen == {"n": 100, "seed": 5, "name": "test_100",
                    "leave_out": ["a.txt"]}
    assert "test_100.txt" in capsys.readouterr().out


@pytest.mark.parametrize("argv, needs", [
    (["--one-per-area", "100", "--leave-out", "a.txt"], "--name"),
    (["--one-per-area", "100", "--name", "x"], "--leave-out")])
def test_the_one_per_area_list_needs_a_name_and_the_drops(monkeypatch, argv,
                                                           needs):
    monkeypatch.setattr(ck, "one_per_area", lambda *a, **kw: pytest.fail(
        "nothing may be drawn"))
    with pytest.raises(SystemExit) as stop:
        ck.main(argv)
    assert needs in str(stop.value)


def test_the_command_line_writes_the_candidates_and_old_kinds_files(
        monkeypatch, capsys):
    seen = []
    monkeypatch.setattr(ck, "write_stateless_candidates",
                        lambda out: seen.append(Path(out)) or (Path(out), 2, 1))
    monkeypatch.setattr(ck, "write_old_kinds_leave_out",
                        lambda: seen.append("old") or Path("old.txt"))
    ck.main(["--stateless-candidates"])
    assert seen[0].parent == ck.OUT_DIR
    assert seen[0].name.startswith("kinds_stateless_candidates_20")
    ck.main(["--old-kinds-leave-out"])
    assert seen[1] == "old"
