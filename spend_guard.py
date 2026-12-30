"""The synthlab's cap on what a run spends at OpenAI (29 Dec 2026, Rishab:
a hard cap a day, enforced in our own code from the tokens each call used).

A run claims an amount for itself before it starts (synthlab/done/sprint.py)
and names it here through the environment:

  SYNTH_SPEND_FILE    the run's own spend log, a JSON line per event
  SYNTH_SPEND_LIMIT   the dollars it may reach
  SYNTH_ASK_UNTIL     no new call after this moment (seconds since 1970)

Before a call, the most it could cost is held in the log; once it is
answered, the hold is replaced by what its tokens cost at list price. A
call whose most could pass the limit waits for running calls to finish,
and if there is still no room, SpendStop ends the asking. So the limit is
never passed, even with many calls at once or after a crash: a hold stays
counted at its most until OpenAI has said what the call cost, also when it
gave no answer (30 Dec 2026). The log says why a call failed.

With SYNTH_LAB=1 and no claimed money there are no paid calls at all.
Outside the synthlab this file does nothing.
"""
import contextlib
import fcntl
import json
import os
import re
import threading
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path

FILE, LIMIT, LAB = "SYNTH_SPEND_FILE", "SYNTH_SPEND_LIMIT", "SYNTH_LAB"
UNTIL = "SYNTH_ASK_UNTIL"
MAX_ANSWER_TOKENS = 40_000      # the longest answer of the 14 Nov pilot: 26,700
LONGEST_S = 1200                # a call with no answer by then is given up
WAITS = (5, 20, 60)             # before asking a busy service again
LOOK_AGAIN_S = 2
_MONTHLY = ("insufficient_quota", "billing_hard_limit_reached",
            "exceeded your current quota", "billing hard limit")
# the log goes to GitHub, so an error in it holds no part of a key, and none
# of these names (sprint.py keeps to the same list)
_KEY = re.compile(r"\bsk-[\w*.-]+")
TOOLS = re.compile(r"\b(?:claude(?:[ -]code)?(?: (?:opus|sonnet|haiku|fable))?|"
                   r"opus|sonnet|haiku|anthropic)\b(?: \d+(?:\.\d+)*)?", re.I)


class SpendStop(BaseException):
    """No more paid calls in this run. Not an Exception, so that a program
    that carries on after a failed call does not carry on after this."""


def on():
    return bool(os.environ.get(FILE)) or os.environ.get(LAB) == "1"


@contextlib.contextmanager
def _open(path):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "a+") as fh:
        fcntl.flock(fh, fcntl.LOCK_EX)
        try:
            yield fh
        finally:
            fh.flush()
            fcntl.flock(fh, fcntl.LOCK_UN)


def _rows(fh):
    fh.seek(0)
    return [json.loads(l) for l in fh.read().splitlines() if l.strip()]


def _write(fh, kind, **more):
    at = datetime.now(timezone.utc).isoformat(timespec="seconds")
    fh.write(json.dumps({"kind": kind, "at": at, **more}) + "\n")


def _running(hold):
    """Is the call of this hold still being answered? One left by a program
    that has ended never will be."""
    if hold["program"] == os.getpid():
        return hold["id"] in _mine
    try:
        os.kill(hold["program"], 0)
        return True
    except OSError:
        return False


def _tally(rows):
    """(dollars counted, the holds with no answer yet)."""
    calls = {}
    for r in rows:
        if r["kind"] == "hold" or r["kind"] == "paid":
            calls[r["id"]] = r
    return (sum(r["dollars"] for r in calls.values()),
            [r for r in calls.values() if r["kind"] == "hold"])


def rows(path):
    """Everything a log says so far."""
    if not Path(path).exists():
        return []
    with _open(path) as fh:
        return _rows(fh)


def spent(path):
    """Dollars of a run's log, a call with no answer at its most."""
    return _tally(rows(path))[0]


_mine = set()           # this program's own calls still being answered
_now = threading.local()    # .call: (the log, the hold, the model) of this
                            # thread's call


def asked(response):
    """OpenAI's own number for the call this thread is making, so that its
    cost can be looked up even if this program dies."""
    if getattr(_now, "call", None):
        path, held, label = _now.call
        with _open(path) as fh:
            _write(fh, "asked", id=held, response=response, model=label)


def _reason(exc):
    """Why a call failed, as the log may say it."""
    status = getattr(exc, "status_code", None)
    text = f"{type(exc).__name__}{f' {status}' if status else ''}: {exc}"
    text = TOOLS.sub("the run", _KEY.sub("(key)", text))
    return " ".join(text.split())[:300]


def look_up(path, used, price):
    """Settle the calls of programs that died: `used(response)` gives the
    tokens OpenAI says a call used, or None. How many it could settle."""
    log = rows(path)
    calls, n = {r["id"]: r for r in log if r["kind"] == "asked"}, 0
    for hold in _tally(log)[1]:
        call = calls.get(hold["id"])
        got = used(call["response"]) if call and not _running(hold) else None
        if got is None:
            continue
        with _open(path) as fh:
            _write(fh, "paid", id=hold["id"], model=call["model"], **got,
                   dollars=round(price(call["model"], got["input"],
                                       got["output"]), 6))
        n += 1
    return n


def _hold(path, limit, most):
    """Reserve `most` dollars; the hold's id. Waits for running calls."""
    while True:
        with _open(path) as fh:
            rows = _rows(fh)
            stop = next((r["why"] for r in rows if r["kind"] == "stop"), None)
            if stop:
                raise SpendStop(stop)
            total, waiting = _tally(rows)
            if total + most <= limit:
                call = uuid.uuid4().hex[:12]
                _mine.add(call)
                _write(fh, "hold", id=call, dollars=round(most, 6),
                       program=os.getpid())
                return call
            if not any(_running(r) for r in waiting):
                raise SpendStop(f"the run's money is spent: ${total:.2f} of "
                                f"${limit:.2f}, and the next call could cost "
                                f"${most:.2f}")
        time.sleep(LOOK_AGAIN_S)


def call(label, body, send, price):
    """One OpenAI call under the cap. `send(limit_s, retries)` makes it and
    returns (text, usage, ...); `price(label, tokens_in, tokens_out)` says
    what tokens cost."""
    path = os.environ.get(FILE)
    if not path or not os.environ.get(LIMIT):
        raise SpendStop("no money was claimed for this run; nothing was "
                        "called")
    limit = float(os.environ[LIMIT])
    # a token is about 3 characters of code; 2 here, to count too much
    most = price(label, len(json.dumps(body["messages"])) // 2,
                 body["max_completion_tokens"])
    for wait in (*WAITS, None):
        if time.time() > float(os.environ.get(UNTIL) or "inf"):
            raise SpendStop("the run's time for making designs is over")
        held, began = _hold(path, limit, most), time.monotonic()
        _now.call = path, held, label

        def settle(dollars, **more):
            with _open(path) as fh:
                _write(fh, "paid", id=held, dollars=round(dollars, 6),
                       model=label, **more)
        try:
            got = send(LONGEST_S, 0)
        except Exception as exc:
            status = getattr(exc, "status_code", None)
            said = f"{getattr(exc, 'code', '')} {exc}".lower()
            with _open(path) as fh:
                _write(fh, "failed", id=held, error=_reason(exc),
                       seconds=round(time.monotonic() - began, 1))
            if any(m in said for m in _MONTHLY):
                settle(0)
                why = ("OpenAI refused a call for the key's monthly limit: "
                       "no more calls in this run")
                with _open(path) as fh:
                    _write(fh, "stop", why=why)
                raise SpendStop(why) from exc
            refused = isinstance(status, int) and 400 <= status < 500
            used = getattr(exc, "usage", None)
            if refused:                 # an answer that says no is not billed
                settle(0)
            elif used:                  # OpenAI said what it used even so
                settle(price(label, used["input"], used["output"]), **used)
            # anything else may have been written and billed: the hold stays
            if wait is None or refused and status not in (408, 409, 429):
                raise
            time.sleep(wait)
            continue
        else:
            usage = got[1] or {}
            settle(price(label, usage.get("input") or 0,
                         usage.get("output") or 0),
                   input=usage.get("input"), output=usage.get("output"))
            return got
        finally:                        # only once its cost is written down
            _mine.discard(held)
            _now.call = None
