"""The cloud test of long calls (synthlab/done/long_call_test.py, 30 Dec
2026): does an answer that takes longer than 5 minutes come back whole? A
small local server stands in for OpenAI, so nothing is paid for."""
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(ROOT / "synthlab" / "done"), str(ROOT / "tests")]
import llm_client                                                # noqa: E402
import long_call_test                                            # noqa: E402
import spend_guard                                               # noqa: E402
from test_openai_in_background import USED, says, state          # noqa: E402

ASKED = json.loads(long_call_test.QUESTIONS.read_text())
KINDS = [q["kind"].split(":")[0] for q in ASKED["questions"]]
SECRET = "a_design_nobody_may_keep"
DESIGN = json.dumps({k: SECRET for k in ASKED["schema"]["required"]})
# "5.5 minutes", a longer answer and a quick one, in seconds. A quick one must
# stay under PAST on a machine that is busy with other tests too
PAST, LONG, SHORT = 3, 3.2, 0.02
CUT = {"incomplete_details": {"reason": "max_output_tokens"}}


def whole(tokens=17_000):
    return state("completed", output=says(DESIGN),
                 usage={**USED, "input_tokens": 4000, "output_tokens": tokens})


@pytest.fixture
def made(monkeypatch, tmp_path):
    """made(answers): run it; the nth question of the file gets the nth
    (seconds, answer), the last one again for the questions after it."""
    jobs, posts, busy = {}, [], [0, 0]

    class Handler(BaseHTTPRequestHandler):
        def reply(self):
            raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
            code, got = 200, None
            if self.command == "POST" and not self.path.endswith("cancel"):
                body = json.loads(raw)
                n = [q["user"] for q in ASKED["questions"]].index(
                    body["input"][-1]["content"])
                posts.append((n, body))
                takes, answer = run.answers[min(n, len(run.answers) - 1)]
                if isinstance(answer, int):
                    code = answer
                else:
                    jobs[f"resp_{n}"] = time.monotonic() + takes, answer
                    busy[0] += 1
                    busy[1] = max(busy)
                    got = {**state("queued"), "id": f"resp_{n}"}
            else:
                name = self.path.split("/")[-1]
                ready, answer = jobs[name]
                got = {**state("in_progress"), "id": name}
                if time.monotonic() >= ready:
                    got = {**answer, "id": name}
                    busy[0] -= 1
            text = json.dumps(got or {"error": {"message": "no entry"}})
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(text)))
            self.end_headers()
            self.wfile.write(text.encode())
        do_GET = do_POST = reply

        def log_message(self, *a):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    for name in ("OPENAI_IN_BACKGROUND", "LLM_PROVIDER", spend_guard.FILE,
                 spend_guard.LIMIT, spend_guard.UNTIL):
        monkeypatch.setenv(name, "")    # so that what the script sets is
        monkeypatch.delenv(name)        # taken back after the test
    monkeypatch.setenv("OPENAI_BASE_URL",
                       f"http://127.0.0.1:{server.server_port}/v1")
    monkeypatch.setenv("NO_PROXY", "127.0.0.1")
    monkeypatch.setenv("OPENAI_MODEL", "gpt-6.1-sol")
    monkeypatch.setenv("OPENAI_KEY_FROM_NETWORK", "1")
    monkeypatch.setenv("SYNTH_LAB", "1")
    monkeypatch.setattr(llm_client, "_oa_client", None)
    monkeypatch.setattr(llm_client, "LOOK_EVERY_S", 0.01)
    monkeypatch.setattr(spend_guard, "WAITS", spend_guard.WAITS)
    monkeypatch.setattr(long_call_test, "FOLDER", tmp_path / "test")
    monkeypatch.setattr(long_call_test, "PAST_S", PAST)
    llm_client._openai()        # its start takes a second, which is no wait

    def run(*answers):
        run.answers = answers
        return long_call_test.main()
    run.posts, run.busy, run.folder = posts, busy, tmp_path / "test"
    yield run
    server.shutdown()


def test_one_long_answer_that_comes_back_whole_is_enough(made, capsys):
    assert made((SHORT, whole(9000)), (LONG, whole()), (SHORT, whole())) == 0
    out = capsys.readouterr().out
    assert "PASSED" in out and "17,000 tokens" in out
    assert sorted(n for n, _ in made.posts) == [0, 1, 2]    # and no more
    assert made.busy[1] == 3                                # at once


def test_it_asks_what_the_batch_asked(made):
    made((LONG, whole()))
    _, body = made.posts[0]
    assert body["background"] is True
    assert body["reasoning"] == {"effort": "high"}
    assert body["max_output_tokens"] == long_call_test.TOKENS == 30_000
    assert body["text"]["format"]["schema"]["required"]
    assert body["input"][0]["content"] == ASKED["system"]


def test_a_long_answer_stopped_by_our_limit_is_not_whole(made, capsys):
    cut = {**whole(30_000), "status": "incomplete", **CUT,
           "output": says(DESIGN[:-20])}
    assert made((LONG, cut)) == 1
    out = capsys.readouterr().out
    assert "NOT WHOLE" in out and "PASSED" not in out


def test_half_a_design_is_not_whole(made, capsys):
    half = state("completed", output=says(DESIGN[:-20]), usage=USED)
    assert made((LONG, half)) == 1
    assert "NOT WHOLE" in capsys.readouterr().out


def test_no_answer_fails_with_the_reason_and_nothing_more_is_asked(
        made, capsys):
    broken = state("failed", usage=USED, error={
        "code": "server_error", "message": "It broke down."})
    assert made((SHORT, whole()), (LONG, broken), (SHORT, whole())) == 1
    out = capsys.readouterr().out
    assert "FAILED" in out and "It broke down." in out
    assert len(made.posts) == 3


def test_a_pass_still_tells_of_the_ones_that_got_no_answer(made, capsys):
    broken = state("failed", usage=USED, error={
        "code": "server_error", "message": "It broke down."})
    assert made((LONG, whole()), (SHORT, broken), (SHORT, whole())) == 0
    said = capsys.readouterr().out.splitlines()[-1]
    assert "PASSED" in said and "1 of 3" in said and "It broke down." in said


def test_a_door_that_is_shut_says_so(made, capsys):
    assert made((0, 403)) == 1
    out = capsys.readouterr().out
    assert "FAILED" in out and "403" in out and "$0.00" in out


def test_no_question_is_asked_twice(made):
    """Else a lost try and a quick second one would look like one long
    answer that came back."""
    made((0, 500))
    assert sorted(n for n, _ in made.posts) == [0, 1, 2]


def test_quick_answers_prove_nothing_and_the_others_are_asked(made, capsys):
    assert made((SHORT, whole(9000)), (SHORT, whole(9000)),
                (SHORT, whole(9000)), (LONG, whole())) == 0
    assert sorted(n for n, _ in made.posts) == [0, 1, 2, 3, 4]
    assert "PASSED" in capsys.readouterr().out


def test_when_all_are_quick_it_says_so(made, capsys):
    assert made((SHORT, whole(9000))) == 1
    out = capsys.readouterr().out
    assert "TOO QUICK" in out and "PASSED" not in out
    assert len(made.posts) == len(ASKED["questions"]) == 5


def test_only_what_the_money_buys_is_asked_after_the_first_three(made):
    """Three answers at $0.21 leave room for one more, not for two; a call
    that had to wait for money would look longer than it is."""
    made((SHORT, whole(20_000)))
    assert len(made.posts) == 4


def test_it_can_never_cost_more_than_a_dollar(made):
    made((SHORT, whole(30_000)))
    rows = spend_guard.rows(made.folder / "spend.jsonl")
    holds = [r["dollars"] for r in rows if r["kind"] == "hold"]
    assert long_call_test.MOST == 1.00
    assert max(holds) <= long_call_test.ONE_CALL and sum(holds[:3]) <= 1.00
    assert spend_guard.spent(made.folder / "spend.jsonl") <= 1.00
    assert len(made.posts) == 3


def test_nothing_that_comes_back_is_kept(made, capsys):
    made((LONG, whole()))
    assert SECRET not in capsys.readouterr().out
    files = [p for p in made.folder.rglob("*") if p.is_file()]
    assert sorted(p.name for p in files) == ["result.json", "spend.jsonl"]
    assert not any(SECRET in p.read_text() for p in files)


def test_it_is_paid_for_once(made, capsys):
    made((LONG, whole()))
    assert long_call_test.main() == 0
    assert len(made.posts) == 3
    assert capsys.readouterr().out.count("PASSED") == 2


def test_only_the_cloud_makes_the_paid_calls(made, monkeypatch, capsys):
    monkeypatch.delenv("OPENAI_KEY_FROM_NETWORK")
    assert made((LONG, whole())) == 1
    assert "nothing was asked" in capsys.readouterr().out
    assert made.posts == []


def test_the_questions_are_the_ones_that_were_cut_off_every_time():
    """Run 3 asked these five 16 times, and no answer came within the 5
    minutes the cloud allowed."""
    assert len(set(KINDS)) == 5
    assert [q["cut_off"] for q in ASKED["questions"]] == [4, 3, 3, 3, 3]
