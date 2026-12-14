"""A new first letter for every new design file (task A13 of the
harder-starting-designs plan, 14 Dec 2026).

A grown design takes only its parent's first letter (extender/promote.py:
the parent p0_097 gives p1_000, p1_001, ...). Two design files that share
a first letter would so give two different designs the same id, and the
labels, the 1-step log and the hardness table all name designs by id. So
build_corpus.py refuses an --id-prefix whose first letter already starts
ids in another extender/corpus_*.jsonl, and says which letters are free.
Rebuilding a file keeps its own letter."""
import json
import string
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import extender.build_corpus as bc                               # noqa: E402
from tests.test_build_corpus import RECORD                       # noqa: E402


def _corpus(path, *ids):
    """Rows by id, built as the builder builds them; the digit after the
    letter is the generation."""
    path.write_text("".join(
        json.dumps(dict(bc.flatten_record(RECORD, 0), id=i,
                        generation=int(i[1]))) + "\n" for i in ids))
    return path


@pytest.fixture
def folder(tmp_path, monkeypatch):
    """A design folder holding two files, lettered p and c, and a log of
    one passing design."""
    monkeypatch.setattr(bc, "CORPUS", tmp_path / "corpus.jsonl")
    _corpus(tmp_path / "corpus_pilot.jsonl", "p0_000", "p1_000")
    _corpus(tmp_path / "corpus_catalog.jsonl", "c0_000")
    log = tmp_path / "log.jsonl"
    log.write_text(json.dumps(RECORD) + "\n")
    return tmp_path, log


def _build(log, out, prefix):
    bc.main(["--no-yosys", "--source", str(log), "--out", str(out),
             "--id-prefix", prefix])
    return [json.loads(l)["id"] for l in out.read_text().splitlines()]


def test_a_letter_another_design_file_uses_is_refused(folder):
    tmp_path, log = folder
    out = tmp_path / "corpus_new_run.jsonl"
    with pytest.raises(SystemExit) as stop:
        _build(log, out, "p0")
    assert "corpus_pilot.jsonl" in str(stop.value)
    assert not out.exists()


def test_the_message_lists_the_free_letters(folder):
    tmp_path, log = folder
    with pytest.raises(SystemExit) as stop:
        _build(log, tmp_path / "corpus_new_run.jsonl", "c0")
    free = [c for c in string.ascii_lowercase if c not in "cp"]
    assert "free letters: " + ", ".join(free) in str(stop.value)


def test_a_free_letter_is_taken(folder):
    tmp_path, log = folder
    assert _build(log, tmp_path / "corpus_new_run.jsonl", "q0") == ["q0_000"]


def test_rebuilding_a_file_keeps_its_own_letter(folder):
    """The file being written does not count against itself: its rows are
    merged with the new ones, as before."""
    tmp_path, log = folder
    ids = _build(log, tmp_path / "corpus_pilot.jsonl", "p0")
    assert "p0_000" in ids and "p1_000" in ids


def test_a_prefix_a_grown_design_cannot_read_is_refused(folder):
    """promote.py reads a letter and a digit at the start of the parent's
    id; any other prefix gives grown ids starting with g."""
    tmp_path, log = folder
    out = tmp_path / "corpus_new_run.jsonl"
    for prefix in ("pilot", "Q0", "0q"):
        with pytest.raises(SystemExit, match="a letter and a digit"):
            _build(log, out, prefix)
    assert not out.exists()


def test_the_real_design_files_letters():
    """Read-only, on the real folder: the letters in use on 14 Dec 2026."""
    used = bc.used_letters()
    assert set("bcegmoprstuw") <= set(used)
    assert "corpus_initiator_pilot_300_and_grown_2026-11-14.jsonl" in used["p"]
