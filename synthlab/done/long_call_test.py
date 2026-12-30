"""Does an answer that takes longer than 5 minutes come back to a cloud
machine? One paid question, the way a batch now asks (OPENAI_IN_BACKGROUND,
llm_client.py). On the sprint's first day 40 such answers were lost.

  bash synthlab/done/long_call_test.sh      again while it says STILL GOING

It costs about $0.40 and can never cost more than $0.50. A second run shows
the first one's result and asks nothing. It prints PASSED, FAILED with the
reason, or TOO QUICK when the answer took too little time to prove anything.
"""
import json
import os
import sys
import time
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path[:0] = [str(ROOT), str(Path(__file__).resolve().parent)]
import llm_client                                                # noqa: E402
import spend_guard                                               # noqa: E402
import sprint                                                    # noqa: E402

FOLDER = ROOT / "runs/synthlab/long_call_test"
MOST = 0.50             # dollars, both questions together
PAST_S = 330            # clearly longer than the 5 minutes that cut us off
TOKENS = 40_000         # the longest answer a batch allows
_LONG = ("This is a test of a slow connection, so the answer has to be very "
         "long. The length is the whole point: do not shorten it, skip "
         "nothing, and do not explain anything. ")
QUESTIONS = (
    _LONG + "Write every whole number from 1 to 5000 in English words, in "
    "order, one per line.",
    _LONG + "For every whole number n from 1 to 1500, in order, write one "
    "line that says in English words what n, n times 3 and n times 7 are.")


def now():
    return datetime.now(sprint.INDIA).strftime("%H:%M:%S")


def ask(question, spend):
    """(did an answer come, how long it took, what to say of it)."""
    before, began = spend_guard.spent(spend), time.monotonic()
    print(f"[{now()}] asked; waiting for the answer", flush=True)
    try:
        _, usage, stop = llm_client.call_claude(
            model=None, max_tokens=TOKENS, user=question, effort="low")
        came, said = stop != "refusal", (
            f"{usage['output']:,} tokens" + (
                ", up to the limit we set" if stop == "length" else ""))
    except (Exception, spend_guard.SpendStop) as exc:
        why = [r["error"] for r in spend_guard.rows(spend)
               if r["kind"] == "failed"]
        came, said = False, "; ".join(why) or str(exc)
    took = time.monotonic() - began
    print(f"[{now()}] {'answered' if came else 'no answer'} after {took:.0f} "
          f"seconds: {said}. Counted at "
          f"${spend_guard.spent(spend) - before:.2f}", flush=True)
    return came, took, said


def try_out(spend):
    for question in QUESTIONS:
        came, took, said = ask(question, spend)
        if not came:
            return 1, f"FAILED: {said}"
        if took > PAST_S:
            return 0, (f"PASSED: an answer that took {took / 60:.1f} minutes "
                       "came back")
    return 1, ("TOO QUICK: the answers came back, but in less than "
               f"{PAST_S / 60:.1f} minutes, so this proves nothing")


def main():
    result, spend = FOLDER / "result.json", FOLDER / "spend.jsonl"
    if not result.exists():
        if os.environ.get("OPENAI_KEY_FROM_NETWORK") != "1":
            print("this is a test of the cloud machines, and this is not one "
                  "of them; nothing was asked")
            return 1
        os.environ.update({
            "LLM_PROVIDER": "openai", "OPENAI_IN_BACKGROUND": "1",
            spend_guard.FILE: str(spend), spend_guard.LIMIT: f"{MOST:.2f}"})
        os.environ.pop(spend_guard.UNTIL, None)
        code, said = try_out(spend)
        calls = [r["response"] for r in spend_guard.rows(spend)
                 if r["kind"] == "asked"]
        sprint._write(result, {
            "code": code, "said": said + f". Cost: "
            f"${spend_guard.spent(spend):.2f}. OpenAI's numbers for it: "
            + (", ".join(calls) or "none")})
    got = json.loads(result.read_text())
    print(got["said"])
    return got["code"]


if __name__ == "__main__":
    sys.exit(main())
