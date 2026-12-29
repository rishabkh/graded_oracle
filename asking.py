"""How a synthlab run changes what GPT is asked, without touching code
(29 Dec 2026).

A change is a small JSON file the environment names (SYNTH_ASKING). The
initiator's prompts.py and the extender's extend.py and batch.py each read
their part as they load:

  {"initiator": {"extra": "words added to the end of its instructions",
                 "rewords": [{"in": "SYSTEM_PROMPT", "old": "...",
                              "new": "..."}]},
   "extender":  {"extra": "...",
                 "rewords": [{"in": "MOVES.STORAGE", ...}],
                 "settings": {"MULTIPLIER_RATE": 0.5,
                              "MOVE_WEIGHTS": {"PEER": 1}}}}

Only words and the settings in SETTINGS can change. The checks are out of
reach: they are in other files, and nothing here can name them. A change
that does not fit (words that are not there, or are there twice) stops the
program before any call. With no file set, every question is what it was.
"""
import hashlib
import json
import os
import re

ENV = "SYNTH_ASKING"
PARTS = ("extra", "rewords", "settings")
# the extender's numbers a change may set, with the values allowed
SHARES = ("MULTIPLIER_RATE", "DISTRACTOR_RATE")
WEIGHTS = "MOVE_WEIGHTS"


class CannotApply(ValueError):
    """The change does not fit the text it is meant for."""


def read():
    path = os.environ.get(ENV)
    if not path:
        return {}
    with open(path) as fh:
        change = json.load(fh)
    unknown = set(change) - {"initiator", "extender"}
    if unknown:
        raise CannotApply(f"{path} does not know {', '.join(sorted(unknown))}")
    return change


def sha():
    """A short code for the change in use; None with none."""
    change = read()
    return hashlib.sha256(json.dumps(change, sort_keys=True).encode()
                          ).hexdigest()[:12] if change else None


def _reword(names, r):
    name, _, key = r["in"].partition(".")
    holder, at = (names.get(name), key) if key else (names, name)
    text = holder.get(at) if isinstance(holder, dict) else None
    if not isinstance(text, str):
        raise CannotApply(f"there is no text called {r['in']}")
    n = text.count(r["old"]) if r["old"] else 0
    if n != 1:
        raise CannotApply(f"{r['old'][:60]!r} is not in {r['in']}" if not n
                          else f"{r['old'][:60]!r} is {n} times in {r['in']}")
    holder[at] = text.replace(r["old"], r["new"])


def _set(names, settings, wanted):
    for name, value in wanted.items():
        if name not in settings:
            raise CannotApply(f"{name} may not be changed; these may: "
                              + ", ".join(sorted(settings)))
        if name == WEIGHTS:
            for step, n in value.items():
                if step not in settings[name]:
                    raise CannotApply(f"there is no step called {step}")
                if not isinstance(n, int) or not 0 <= n <= 20:
                    raise CannotApply(f"{step}: a weight is a whole number "
                                      "from 0 to 20")
            value = {**settings[name], **value}
        elif not isinstance(value, (int, float)) or not 0 <= value <= 1:
            raise CannotApply(f"{name} is a share, between 0 and 1")
        names[name] = value


def apply_to(names, change, settings=None):
    """Change `names` (a module's own names) as `change` says. `settings`:
    the numbers this file lets a change set, as they are now."""
    unknown = set(change) - set(PARTS)
    if unknown:
        raise CannotApply(f"a change does not know {', '.join(sorted(unknown))}")
    for r in change.get("rewords") or []:
        _reword(names, r)
    if change.get("extra"):
        names["SYSTEM_PROMPT"] = (names["SYSTEM_PROMPT"].rstrip("\n")
                                  + "\n\n" + change["extra"].strip() + "\n")
    if change.get("settings"):
        _set(names, settings or {}, change["settings"])


def words(program, names):
    """For the file that holds a program's instructions, at its end."""
    change = dict(read().get(program) or {})
    if change.get("settings") and program == "extender":
        del change["settings"]                  # numbers() reads those
    apply_to(names, change)


def numbers(program, names):
    """For the file that holds a program's settings, after they are set."""
    change = read().get(program) or {}
    apply_to(names, {"settings": change.get("settings") or {}},
             {n: names[n] for n in (*SHARES, WEIGHTS) if n in names})


def touches_assume(change):
    """Does it speak of `assume`, which the instructions ban today?"""
    return bool(re.search(r"\bassum", json.dumps(change), re.I))
