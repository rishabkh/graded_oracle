"""The daily cap (29 Dec 2026): every paid call is held against the run's
money before it is made, and nothing is asked once the money is spent."""
import json
import sys
import threading
import time
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
import llm_client                                                # noqa: E402
import spend_guard                                               # noqa: E402


@pytest.fixture
def money(monkeypatch, tmp_path):
    f = tmp_path / "2026-12-30" / "run_1.jsonl"
    monkeypatch.setenv("LLM_PROVIDER", "openai")
    monkeypatch.setenv("OPENAI_MODEL", "gpt-6.1-sol")
    monkeypatch.setenv("SYNTH_LAB", "1")
    monkeypatch.setenv("SYNTH_SPEND_FILE", str(f))
    monkeypatch.setenv("SYNTH_SPEND_LIMIT", "1.00")
    monkeypatch.setattr(spend_guard, "WAITS", (0, 0, 0))
    return f


def answer(tokens_in=1000, tokens_out=10_000, sent=None):
    def call(body, limit_s=None, retries=None):
        if sent is not None:
            sent.append((body, limit_s, retries))
        return "{}", {"input": tokens_in, "output": tokens_out}, "ok", "{}", None
    return call


def ask(**more):
    return llm_client.call_claude(model="claude-opus-5-5", user="write",
                                  **{"max_tokens": 128_000, **more})


def lines(f):
    return [json.loads(l) for l in f.read_text().splitlines()]


def test_what_a_call_cost_is_worked_out_from_its_tokens_and_logged(
        money, monkeypatch):
    sent = []
    monkeypatch.setattr(llm_client, "_call_openai", answer(sent=sent))
    ask()
    hold, paid = lines(money)
    assert paid["dollars"] == pytest.approx(0.102)       # $2 and $10 a million
    assert (paid["input"], paid["output"]) == (1000, 10_000)
    assert paid["model"] == "openai:gpt-6.1-sol" and paid["at"]
    assert hold["dollars"] > 0.4                  # the most it could have cost
    assert spend_guard.spent(money) == pytest.approx(0.102)
    body, limit_s, retries = sent[0]
    assert body["max_completion_tokens"] == 40_000
    assert retries == 0 and limit_s == spend_guard.LONGEST_S


def test_a_call_that_could_pass_the_limit_is_never_made(money, monkeypatch):
    sent = []
    monkeypatch.setattr(llm_client, "_call_openai",
                        answer(tokens_out=20_000, sent=sent))
    for _ in range(3):
        ask()                                                    # $0.20 each
    with pytest.raises(llm_client.SpendStop, match=r"\$0.61 of \$1.00"):
        ask()
    assert len(sent) == 3 and spend_guard.spent(money) < 1


def test_the_stop_is_not_an_error_a_program_may_swallow():
    assert not issubclass(llm_client.SpendStop, Exception)


def test_a_call_waits_for_money_held_by_calls_still_running(money, monkeypatch):
    monkeypatch.setattr(spend_guard, "LOOK_AGAIN_S", 0.01)
    go = threading.Event()

    def slow(body, limit_s=None, retries=None):
        go.wait(5)
        return "{}", {"input": 0, "output": 1000}, "ok", "{}", None
    monkeypatch.setattr(llm_client, "_call_openai", slow)
    threads = [threading.Thread(target=ask) for _ in range(5)]
    for t in threads:
        t.start()
    time.sleep(0.2)
    # $0.40 is held for each: two may run at once under $1.00
    assert sum(r["kind"] == "hold" for r in lines(money)) == 2
    go.set()
    for t in threads:
        t.join(5)
    assert spend_guard.spent(money) == pytest.approx(0.05)


def test_a_waiting_call_does_not_give_up_while_a_cost_is_written_down(
        money, monkeypatch):
    monkeypatch.setattr(spend_guard, "LOOK_AGAIN_S", 0.01)
    body, got = {"messages": [], "max_completion_tokens": 1000}, []

    def price(label, tokens_in, tokens_out):
        if tokens_out == 10:        # the true cost, worked out slowly
            time.sleep(0.2)
            return 0.01
        return 0.6                  # two such do not fit under $1.00

    def one():
        try:
            spend_guard.call("m", body, lambda *a: (time.sleep(0.05), {
                "input": 0, "output": 10}), price)
            got.append("answered")
        except spend_guard.SpendStop as exc:
            got.append(str(exc))
    threads = [threading.Thread(target=one) for _ in range(2)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(5)
    assert got == ["answered"] * 2


class Refused(Exception):
    def __init__(self, status, code=None, text="no"):
        super().__init__(text)
        self.status_code, self.code = status, code


@pytest.mark.parametrize("exc", [
    Refused(429, "insufficient_quota"),
    Refused(429, None, "You exceeded your current quota, please check"),
    Refused(400, "billing_hard_limit_reached")])
def test_openai_refusing_for_the_monthly_limit_ends_the_run_at_once(
        money, monkeypatch, exc):
    tries = []

    def call(body, limit_s=None, retries=None):
        tries.append(1)
        raise exc
    monkeypatch.setattr(llm_client, "_call_openai", call)
    with pytest.raises(llm_client.SpendStop, match="monthly limit"):
        ask()
    assert len(tries) == 1
    monkeypatch.setattr(llm_client, "_call_openai", answer())
    with pytest.raises(llm_client.SpendStop, match="monthly limit"):
        ask()                       # nor is anything asked later in the run
    assert spend_guard.spent(money) == 0


def test_a_busy_service_is_asked_again_and_costs_nothing(money, monkeypatch):
    left = [Refused(429), Refused(429)]

    def call(body, limit_s=None, retries=None):
        if left:
            raise left.pop()
        return answer()(body)
    monkeypatch.setattr(llm_client, "_call_openai", call)
    ask()
    assert spend_guard.spent(money) == pytest.approx(0.102)


def test_a_lost_answer_may_have_been_paid_for_so_it_stays_counted(
        money, monkeypatch):
    def call(body, limit_s=None, retries=None):
        raise TimeoutError("no answer")
    monkeypatch.setattr(llm_client, "_call_openai", call)
    with pytest.raises((TimeoutError, llm_client.SpendStop)):
        ask()
    assert spend_guard.spent(money) > 0.4


def test_the_reason_a_call_failed_is_written_down(money, monkeypatch):
    left = [Refused(502, None, "upstream request failed"), Refused(429)]

    def call(body, limit_s=None, retries=None):
        if left:
            raise left.pop()
        return answer()(body)
    monkeypatch.setattr(llm_client, "_call_openai", call)
    ask()
    busy, cut = [r for r in lines(money) if r["kind"] == "failed"]
    assert "429" in busy["error"]
    assert cut["error"] == "Refused 502: upstream request failed"
    assert cut["seconds"] >= 0 and cut["at"]
    holds = [r["id"] for r in lines(money) if r["kind"] == "hold"]
    assert [busy["id"], cut["id"]] == holds[:2]


def test_the_reason_holds_no_key_and_names_no_tool(money, monkeypatch):
    """The spend log goes to GitHub, where everyone can read it."""
    def call(body, limit_s=None, retries=None):
        raise Refused(401, "invalid_api_key", "Incorrect API key provided: "
                      "sk-proj-ab12***********wxYZ. Sent by Anthropic.")
    monkeypatch.setattr(llm_client, "_call_openai", call)
    with pytest.raises(Refused):
        ask()
    text = money.read_text()
    assert "Incorrect API key" in text
    for word in ("sk-proj", "ab12", "wxYZ", "nthropic"):
        assert word not in text


def test_a_mistake_of_ours_is_not_asked_again(money, monkeypatch):
    tries = []

    def call(body, limit_s=None, retries=None):
        tries.append(1)
        raise Refused(401)
    monkeypatch.setattr(llm_client, "_call_openai", call)
    with pytest.raises(Refused):
        ask()
    assert len(tries) == 1 and spend_guard.spent(money) == 0


def test_no_paid_call_in_the_synthlab_without_claimed_money(monkeypatch):
    monkeypatch.setenv("LLM_PROVIDER", "openai")
    monkeypatch.setenv("SYNTH_LAB", "1")
    monkeypatch.delenv("SYNTH_SPEND_FILE", raising=False)
    monkeypatch.setattr(llm_client, "_call_openai",
                        lambda *a, **k: pytest.fail("called"))
    with pytest.raises(llm_client.SpendStop, match="no money was claimed"):
        ask()


def test_no_new_call_after_the_runs_time_is_over(money, monkeypatch):
    monkeypatch.setattr(llm_client, "_call_openai", answer())
    monkeypatch.setenv("SYNTH_ASK_UNTIL", str(time.time() + 60))
    ask()
    monkeypatch.setenv("SYNTH_ASK_UNTIL", str(time.time() - 1))
    with pytest.raises(llm_client.SpendStop, match="time"):
        ask()


def test_only_openai_is_paid_for_in_the_synthlab(money, monkeypatch):
    monkeypatch.setenv("LLM_PROVIDER", "anthropic")
    monkeypatch.setattr(llm_client, "_call_anthropic",
                        lambda *a, **k: pytest.fail("called"))
    with pytest.raises(llm_client.SpendStop, match="only OpenAI"):
        ask()


def test_outside_the_synthlab_nothing_changes(monkeypatch):
    for name in ("SYNTH_LAB", "SYNTH_SPEND_FILE", "SYNTH_SPEND_LIMIT"):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("LLM_PROVIDER", "openai")
    sent = []
    monkeypatch.setattr(llm_client, "_call_openai", answer(sent=sent))
    ask()
    assert sent[0][0]["max_completion_tokens"] == 128_000
    assert sent[0][1:] == (None, None)
