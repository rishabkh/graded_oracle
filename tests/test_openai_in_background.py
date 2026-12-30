"""Asking OpenAI in the background (30 Dec 2026). In the cloud every call
that kept its connection open for 5 minutes was cut off, and its answer was
lost: 40 calls on the sprint's first day. So a question is handed over, and
its answer fetched with short requests. A small local server stands in for
OpenAI, so nothing here is paid for."""
import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

import llm_client
import spend_guard

SCHEMA = {"type": "object", "properties": {"x": {"type": "integer"}},
          "required": ["x"], "additionalProperties": False}
USED = {"input_tokens": 1000, "output_tokens": 10_000, "total_tokens": 11_000,
        "input_tokens_details": {"cached_tokens": 0},
        "output_tokens_details": {"reasoning_tokens": 9000}}


def says(text='{"x": 1}', refusal=None):
    part = {"type": "refusal", "refusal": refusal} if refusal else \
        {"type": "output_text", "text": text, "annotations": []}
    return [{"type": "reasoning", "id": "r", "summary": []},
            {"type": "message", "id": "m", "role": "assistant",
             "status": "completed", "content": [part]}]


def state(status, **more):
    return {"id": "resp_1", "object": "response", "created_at": 1,
            "model": "gpt-6.1-sol", "status": status, "output": [],
            "parallel_tool_calls": True, "tool_choice": "auto", "tools": [],
            "usage": None, "error": None, "incomplete_details": None, **more}


DONE = state("completed", output=says(), usage=USED)


class StandIn:
    """`later`: what each look at the answer gets, the last one again and
    again: a response, or the number of an HTTP error."""

    def __init__(self):
        self.seen, self.later = [], [DONE]
        self.first = state("queued")
        self.after_cancel = state("cancelled", usage=USED)


@pytest.fixture
def openai(monkeypatch, tmp_path):
    has = StandIn()

    class Handler(BaseHTTPRequestHandler):
        def reply(self):
            raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
            has.seen.append((self.command, self.path,
                             json.loads(raw) if raw else None))
            if self.path.endswith("/cancel"):
                got = has.after_cancel
                has.later = [got]
            elif self.command == "POST":
                got = has.first
            else:
                got = has.later.pop(0) if len(has.later) > 1 else has.later[0]
            code = got if isinstance(got, int) else 200
            body = json.dumps({"error": {"message": "upstream request failed"}}
                              if code != 200 else got).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        do_GET = do_POST = reply

        def log_message(self, *a):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    monkeypatch.setenv("OPENAI_BASE_URL",
                       f"http://127.0.0.1:{server.server_port}/v1")
    monkeypatch.setenv("NO_PROXY", "127.0.0.1")
    monkeypatch.setenv("LLM_PROVIDER", "openai")
    monkeypatch.setenv("OPENAI_MODEL", "gpt-6.1-sol")
    monkeypatch.setenv("OPENAI_KEY_FROM_NETWORK", "1")
    monkeypatch.setenv("OPENAI_IN_BACKGROUND", "1")
    monkeypatch.setattr(llm_client, "_oa_client", None)
    monkeypatch.setattr(llm_client, "LOOK_EVERY_S", 0.01)
    for name in ("SYNTH_LAB", "SYNTH_SPEND_FILE", "SYNTH_SPEND_LIMIT",
                 "SYNTH_ASK_UNTIL"):
        monkeypatch.delenv(name, raising=False)
    yield has
    server.shutdown()


@pytest.fixture
def money(openai, monkeypatch, tmp_path):
    f = tmp_path / "spend.jsonl"
    monkeypatch.setenv("SYNTH_LAB", "1")
    monkeypatch.setenv("SYNTH_SPEND_FILE", str(f))
    monkeypatch.setenv("SYNTH_SPEND_LIMIT", "2.00")
    monkeypatch.setattr(spend_guard, "WAITS", ())
    return f


def ask(**more):
    return llm_client.call_claude(model="claude-opus-5-5", user="grow it",
                                  **{"max_tokens": 40_000, **more})


def lines(f, kind=None):
    rows = [json.loads(l) for l in f.read_text().splitlines()]
    return [r for r in rows if kind in (None, r.get("kind"))]


# --- the question and the answer ---------------------------------------------

def test_the_question_is_handed_over_and_the_answer_fetched_later(openai):
    openai.later = [state("queued"), state("in_progress"), DONE]
    text, usage, stop = ask(system="You extend designs.", schema=SCHEMA,
                            effort="high")
    assert json.loads(text) == {"x": 1} and stop == "ok"
    assert usage == {"input": 1000, "output": 10_000}
    (_, path, body), *looks = openai.seen
    assert path == "/v1/responses" and body["background"] is True
    assert [(m, p) for m, p, _ in looks] == [
        ("GET", "/v1/responses/resp_1")] * 3
    # the same question, in the words of this door
    assert body["model"] == "gpt-6.1-sol"
    assert body["input"] == [
        {"role": "system", "content": "You extend designs."},
        {"role": "user", "content": "grow it"}]
    assert body["max_output_tokens"] == 40_000
    assert body["reasoning"] == {"effort": "high"}
    assert body["text"]["format"] == {
        "type": "json_schema", "name": "output", "strict": True,
        "schema": SCHEMA}


def test_the_call_log_keeps_the_question_in_its_usual_form(openai, tmp_path):
    with llm_client.call_log(tmp_path / "calls.jsonl"):
        ask(system="S")
    [entry] = lines(tmp_path / "calls.jsonl")
    assert [m["role"] for m in entry["request"]["messages"]] == ["system",
                                                                 "user"]
    assert entry["raw"] == '{"x": 1}'


def test_a_refusal_and_a_cut_off_answer_read_as_they_did(openai):
    openai.later = [state("completed", output=says(refusal="no"), usage=USED)]
    assert ask()[::2] == (None, "refusal")
    openai.later = [state("incomplete", output=says('{"x": '), usage=USED,
                          incomplete_details={"reason": "max_output_tokens"})]
    assert ask()[::2] == (None, "length")
    openai.later = [state("incomplete", output=[], usage=USED,
                          incomplete_details={"reason": "content_filter"})]
    assert ask()[::2] == (None, "refusal")


def test_a_look_that_fails_does_not_lose_the_answer(openai):
    openai.later = [502, state("in_progress"), 503, 429, DONE]
    assert ask()[2] == "ok"
    assert sum(m == "POST" for m, *_ in openai.seen) == 1       # asked once


def test_without_the_switch_a_call_is_made_as_before(openai, monkeypatch):
    monkeypatch.delenv("OPENAI_IN_BACKGROUND")
    openai.first = {
        "id": "x", "object": "chat.completion", "created": 1, "model": "m",
        "choices": [{"index": 0, "finish_reason": "stop", "message": {
            "role": "assistant", "content": '{"x": 1}'}}],
        "usage": {"prompt_tokens": 3, "completion_tokens": 2,
                  "total_tokens": 5}}
    assert ask()[1] == {"input": 3, "output": 2}
    assert [p for _, p, _ in openai.seen] == ["/v1/chat/completions"]


# --- what a call is counted at -----------------------------------------------

def test_an_answered_call_is_counted_at_its_cost(openai, money):
    ask()
    assert spend_guard.spent(money) == pytest.approx(0.102)
    [asked] = lines(money, "asked")
    assert asked["response"] == "resp_1"
    assert asked["id"] == lines(money, "hold")[0]["id"]


def test_a_call_with_no_answer_in_time_is_ended_and_counted_at_its_cost(
        openai, money, monkeypatch):
    monkeypatch.setattr(spend_guard, "LONGEST_S", 0.1)
    openai.later = [state("in_progress")]
    with pytest.raises(llm_client.NoAnswer, match="no answer in"):
        ask()
    assert openai.seen[-2][1].endswith("/resp_1/cancel") or \
        openai.seen[-1][1].endswith("/resp_1/cancel")
    assert spend_guard.spent(money) == pytest.approx(0.102)
    [failed] = lines(money, "failed")
    assert "no answer in" in failed["error"] and failed["seconds"] >= 0.1


def test_a_question_openai_never_began_costs_nothing(openai, money,
                                                     monkeypatch):
    monkeypatch.setattr(spend_guard, "LONGEST_S", 0.05)
    openai.later, openai.after_cancel = [state("queued")], state("cancelled")
    with pytest.raises(llm_client.NoAnswer):
        ask()
    assert spend_guard.spent(money) == 0


def test_an_answer_that_came_just_before_the_end_is_used(openai, money,
                                                         monkeypatch):
    monkeypatch.setattr(spend_guard, "LONGEST_S", 0.05)
    openai.later, openai.after_cancel = [state("in_progress")], DONE
    assert ask()[2] == "ok"
    assert spend_guard.spent(money) == pytest.approx(0.102)


def test_a_failed_answer_gives_its_reason_and_its_cost(openai, money):
    openai.later = [state("failed", usage=USED, error={
        "code": "server_error", "message": "The model broke down."})]
    with pytest.raises(llm_client.NoAnswer, match="broke down"):
        ask()
    [failed] = lines(money, "failed")
    assert "server_error" in failed["error"] and "broke down" in \
        failed["error"]
    assert spend_guard.spent(money) == pytest.approx(0.102)


def test_with_no_word_of_the_cost_the_most_stays_counted(openai, money):
    openai.later = [state("failed", error={"code": "server_error",
                                           "message": "x"})]
    with pytest.raises(llm_client.NoAnswer):
        ask()
    assert spend_guard.spent(money) == pytest.approx(0.4, abs=0.01)


def test_a_failed_answer_is_asked_again(openai, money, monkeypatch):
    monkeypatch.setattr(spend_guard, "WAITS", (0,))
    openai.later = [state("failed", usage=USED, error={
        "code": "server_error", "message": "x"}), DONE]
    assert ask()[2] == "ok"
    assert spend_guard.spent(money) == pytest.approx(0.204)


# --- a call whose program died -----------------------------------------------

def dead(money, **asked):
    """A call left behind by a program that is no longer there."""
    rows = [{"kind": "hold", "id": "a", "dollars": 0.4, "program": 2 ** 22}]
    if asked:
        rows.append({"kind": "asked", "id": "a", **asked})
    money.write_text("".join(json.dumps(r) + "\n" for r in rows))


def test_its_cost_is_looked_up(openai, money):
    dead(money, response="resp_1", model="openai:gpt-6.1-sol")
    assert llm_client.settle_lost_calls(money) == 1
    assert spend_guard.spent(money) == pytest.approx(0.102)
    assert llm_client.settle_lost_calls(money) == 0


def test_one_still_being_answered_is_ended_first(openai, money):
    openai.later = [state("in_progress")]
    dead(money, response="resp_1", model="openai:gpt-6.1-sol")
    assert llm_client.settle_lost_calls(money) == 1
    assert ("POST", "/v1/responses/resp_1/cancel") in [
        s[:2] for s in openai.seen]
    assert spend_guard.spent(money) == pytest.approx(0.102)


def test_one_that_cannot_be_looked_up_stays_at_its_most(openai, money):
    dead(money)
    assert llm_client.settle_lost_calls(money) == 0
    dead(money, response="resp_1", model="openai:gpt-6.1-sol")
    openai.later = [404]
    assert llm_client.settle_lost_calls(money) == 0
    assert spend_guard.spent(money) == 0.4


def test_a_call_of_a_program_still_running_is_left_alone(openai, money):
    import os
    dead(money, response="resp_1", model="openai:gpt-6.1-sol")
    text = money.read_text().replace(str(2 ** 22), str(os.getppid()))
    money.write_text(text)
    assert llm_client.settle_lost_calls(money) == 0 and openai.seen == []
