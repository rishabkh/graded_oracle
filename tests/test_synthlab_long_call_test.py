"""The cloud test of one long call (synthlab/done/long_call_test.py, 30 Dec
2026): does an answer that takes longer than 5 minutes come back? OpenAI is a
stand-in here, so nothing is paid for."""
import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(ROOT / "synthlab" / "done"), str(ROOT / "tests")]
import long_call_test                                            # noqa: E402
import spend_guard                                               # noqa: E402
from test_openai_in_background import (DONE, USED, openai,       # noqa: E402,F401
                                       says, state)


@pytest.fixture
def made(openai, monkeypatch, tmp_path):                     # noqa: F811
    monkeypatch.setattr(long_call_test, "FOLDER", tmp_path / "test")
    monkeypatch.setattr(long_call_test, "PAST_S", 0.05)
    monkeypatch.setattr(spend_guard, "WAITS", ())
    for name in ("OPENAI_IN_BACKGROUND", "LLM_PROVIDER", spend_guard.FILE,
                 spend_guard.LIMIT, spend_guard.UNTIL):
        monkeypatch.setenv(name, "")    # so that what the script sets is
        monkeypatch.delenv(name)        # taken back after the test
    monkeypatch.setenv("SYNTH_LAB", "1")
    waits = [state("in_progress")] * 12

    def run(*after):
        openai.later = [*waits, *after]
        return long_call_test.main()
    run.openai, run.folder = openai, tmp_path / "test"
    return run


def test_a_long_answer_that_comes_back_passes(made, capsys):
    assert made(DONE) == 0
    out = capsys.readouterr().out
    assert "PASSED" in out and "$0.10" in out and "10,000" in out
    body = made.openai.seen[0][2]
    assert body["background"] is True and body["max_output_tokens"] == 40_000


def test_a_cut_off_long_answer_is_an_answer_too(made, capsys):
    assert made(state("incomplete", output=says("one"), usage=USED,
                          incomplete_details={"reason": "max_output_tokens"})
                    ) == 0
    assert "PASSED" in capsys.readouterr().out


def test_no_answer_fails_with_the_reason_and_the_cost(made, capsys):
    assert made(state("failed", usage=USED, error={
        "code": "server_error", "message": "It broke down."})) == 1
    out = capsys.readouterr().out
    assert "FAILED" in out and "It broke down." in out and "$0.10" in out


def test_a_door_that_is_shut_says_so(made, capsys):
    made.openai.first = 403
    assert made(DONE) == 1
    out = capsys.readouterr().out
    assert "FAILED" in out and "403" in out and "$0.00" in out


def test_a_quick_answer_proves_nothing_and_one_more_is_asked(
        made, capsys, monkeypatch):
    monkeypatch.setattr(long_call_test, "PAST_S", 60)
    small = {**USED, "output_tokens": 500}
    assert made(state("completed", output=says("no"), usage=small)) == 1
    out = capsys.readouterr().out
    assert "TOO QUICK" in out and "PASSED" not in out
    posts = [s for s in made.openai.seen if s[0] == "POST"]
    assert len(posts) == len(long_call_test.QUESTIONS) == 2


def test_it_is_paid_for_once(made, capsys):
    made(DONE)
    n = len(made.openai.seen)
    assert long_call_test.main() == 0
    assert len(made.openai.seen) == n
    assert capsys.readouterr().out.count("PASSED") == 2


def test_it_can_never_cost_more_than_50_cents(made):
    made(DONE)
    rows = [json.loads(l) for l in (made.folder / "spend.jsonl"
                                    ).read_text().splitlines()]
    assert long_call_test.MOST == 0.50
    assert max(r["dollars"] for r in rows if r["kind"] == "hold") <= 0.42


def test_only_the_cloud_makes_the_paid_call(made, monkeypatch, capsys):
    monkeypatch.delenv("OPENAI_KEY_FROM_NETWORK")
    assert made(DONE) == 1
    assert "nothing was asked" in capsys.readouterr().out
    assert made.openai.seen == []
