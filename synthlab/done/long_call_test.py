"""Does an answer that takes GPT longer than 5 minutes come back whole to a
cloud machine? On the sprint's first day 40 such answers were lost. This asks
the way a batch now does (OPENAI_IN_BACKGROUND, llm_client.py), with
questions that take that long: five the initiator asked in the third run,
word for word, each cut off at 5 minutes every time (30 Dec 2026).

  bash synthlab/done/long_call_test.sh      again while it says STILL GOING

Three are asked at once, and the others only while nothing is proven and
there is money for them. It costs about $0.60 and can never cost more than
$1.00. The answers are looked at for one thing, whether they are whole, and
thrown away: none is saved, and none becomes a design. A second run shows
the first one's result and asks nothing. It prints

  PASSED     one answer took more than 5.5 minutes and came back whole
  FAILED     a question got no answer, and none passed; with the reason
  NOT WHOLE  an answer took that long and came back, but not to its end
  TOO QUICK  no answer took that long, so this proves nothing
"""
import json
import os
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path[:0] = [str(ROOT), str(Path(__file__).resolve().parent)]
import llm_client                                                # noqa: E402
import spend_guard                                               # noqa: E402
import sprint                                                    # noqa: E402

FOLDER = ROOT / "runs/synthlab/long_call_test_with_run_3_questions"
QUESTIONS = Path(__file__).with_name("long_call_questions.json")
MOST = 1.00             # dollars, all questions together
AT_ONCE = 3
PAST_S = 330            # clearly longer than the 5 minutes that cut us off
# the longest of November's 161 answers to such questions had 26,748; with
# 30,000, three calls at their dearest stay under the cap
TOKENS = 30_000
ONE_CALL = 0.33         # dollars; the most one of them can cost


def say(text):
    now = datetime.now(sprint.INDIA).strftime("%H:%M:%S")
    # in one piece, as three questions speak at the same moment
    print(f"[{now}] {text}\n", end="", flush=True)


def ask(question, asked):
    """How long the answer took, whether it came and is whole, and what to
    say of it. The answer itself is let go of here."""
    name, began = question["kind"].split(":")[0], time.monotonic()
    say(f"asked: {name}")
    try:
        text, usage, _ = llm_client.call_claude(
            model=None, max_tokens=TOKENS, system=asked["system"],
            user=question["user"], schema=asked["schema"],
            effort=asked["effort"])
        got = {"came": True, "whole": bool(text) and set(
            asked["schema"]["required"]) <= set(json.loads(text)),
            "said": f"{usage['output']:,} tokens"}
    except (Exception, spend_guard.SpendStop) as exc:
        got = {"came": False, "whole": False, "said": spend_guard._reason(exc)}
    got["took"] = time.monotonic() - began
    say(f"{'answered' if got['came'] else 'no answer'} after "
        f"{got['took']:.0f} seconds"
        + ("" if got["whole"] or not got["came"] else ", but not whole")
        + f": {name}: {got['said']}")
    return got


def verdict(got):
    lost = [g for g in got if not g["came"]]
    late = [g for g in got if g["came"] and g["took"] > PAST_S]
    good = [g for g in late if g["whole"]]
    no_answer = f"{len(lost)} of {len(got)} questions got no answer: " \
        + "; ".join(sorted({g["said"] for g in lost}))
    if good:
        best = max(good, key=lambda g: g["took"])
        return 0, (f"PASSED: an answer that took {best['took'] / 60:.1f} "
                   f"minutes came back whole ({best['said']})"
                   + (f". But {no_answer}" if lost else ""))
    if lost:
        return 1, f"FAILED: {no_answer}"
    longest = max(g["took"] for g in got) / 60
    if late:
        return 1, (f"NOT WHOLE: an answer that took {longest:.1f} minutes "
                   "came back, but it did not reach its end")
    return 1, (f"TOO QUICK: the longest of {len(got)} answers took "
               f"{longest:.1f} minutes, so this proves nothing")


def try_out(spend):
    asked = json.loads(QUESTIONS.read_text())
    left, got = asked["questions"], []
    while left and all(g["came"] for g in got) and verdict_open(got):
        # only as many as there is money for now: one that waited for money
        # would look longer than it is
        room = MOST - spend_guard.spent(spend)
        now = left[:min(AT_ONCE, int(room / ONE_CALL))]
        if not now:
            break
        left = left[len(now):]
        with ThreadPoolExecutor(len(now)) as pool:
            got += pool.map(lambda q: ask(q, asked), now)
    return verdict(got)


def verdict_open(got):
    """Is nothing proven yet?"""
    return not got or verdict(got)[0] != 0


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
        # nothing is asked twice: a lost try and a quick second one would
        # look like one long answer that came back
        spend_guard.WAITS = ()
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
