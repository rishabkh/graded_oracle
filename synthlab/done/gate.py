"""The gate: is this run really finished? (29 Dec 2026) Run it through
check.sh. Prints DONE and exits 0, or lists what is missing and exits 2.
Past the run's 6 hours it writes what is missing to NOTES.md, prints BUDGET
and exits 0.

It trusts no claim. It looks at what is on disk and at GitHub, and runs
every check again for each of the run's HARD designs. A rerun that agreed is
not repeated the next time. When a run's time is over before that, or a check
cannot end within it, the next run does it beside its own work
(check_left_over).
"""
import json
import os
import re
import shutil
import subprocess
import sys
import threading
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path[:0] = [str(HERE), str(ROOT)]
import make_batch                                                # noqa: E402
import mix                                                       # noqa: E402
import score                                                     # noqa: E402
import spend_guard                                               # noqa: E402
import sprint                                                    # noqa: E402
from oracle.fact_rule import problem as fact_problem             # noqa: E402

BUDGET = sprint.RUN_TIME
# all a run may change; its designs, instructions and results live here
MAY_CHANGE = ("synthlab/NOTES.md", "synthlab/changes/", "synthlab/claims/",
              "synthlab/spend/", "synthlab/batches/", "synthlab/evidence/")
OUT_OF_TIME = " ran out of time"        # heads a second entry of the run
# what a run's entry in NOTES.md says, a line each
NOTE_LINES = ("Changed", "Before", "After", "Kept", "Memory designs",
              "Why designs failed", "Spent", "Next")

# --- the cheating hole -----------------------------------------------------

_TRICK_DESIGN = """`define SAME ((b = a) == a)
module top (input wire clk, output reg [3:0] a = 0);
    reg [3:0] b = 0;
    function [3:0] sets(input [3:0] v); begin b = v; sets = v; end endfunction
    function [3:0] calls(input [3:0] v); calls = sets(v); endfunction
    always @(posedge clk) begin a <= a + 1; b <= b + 1; end
    always @(posedge clk) assert (a == b);
endmodule
"""
_TRICKS = ("(b = a) == a", "sets(a) == a", "`SAME", "calls(a) == a",
           "b++ == a", "a == b); b = (a")


def hole_open():
    """The facts that set a signal and are still let through."""
    return [f"the checker still accepts the fact `{t}`, which sets a signal: "
            "the fix of the cheating hole is not merged"
            for t in _TRICKS if fact_problem(t, _TRICK_DESIGN) is None]


# --- what the run may not have touched -------------------------------------

def touched(root, start):
    """Files changed since the run started, other than a run's own. A file
    that is as in main is not the run's doing: Rishab changed it there."""
    out = set()
    for args in (["diff", "--name-only", start],
                 ["ls-files", "--others", "--exclude-standard"]):
        out |= set(sprint.git(root, *args).stdout.splitlines())
    out = sorted(f for f in out if not f.startswith(MAY_CHANGE))
    return [f"{f} was changed since the run started; only Rishab may do that"
            for f in out if sprint.git(root, "diff", "--quiet", "origin/main",
                                       "--", f, ok=True).returncode
            or not sprint.git(root, "ls-files", "--", f).stdout]


# --- the batch and its evidence --------------------------------------------

def batch_problems(root, claim):
    """(what is wrong with the run's batch, its scores)"""
    folder = root / "synthlab/batches" / claim["run"]
    if not (folder / "scores.json").exists():
        return ["the batch is not made and scored yet: run `bash "
                "synthlab/done/make_batch.sh` until it says BATCH DONE"], None
    s, out = json.loads((folder / "scores.json").read_text()), []
    tries = sum(len(make_batch._lines(folder / f)) for f in (
        "initiator_log.jsonl.gz", "extender_log.jsonl.gz"))
    designs = [r["id"] for r in make_batch._lines(folder / "designs.jsonl")]
    if (s["tries"], sorted(s["designs"])) != (tries, sorted(designs)):
        out.append(f"scores.json speaks of {s['tries']} tries and "
                   f"{len(s['designs'])} designs, the logs of {tries} and "
                   f"{len(designs)}")
    hard = [i for i, d in s["designs"].items() if d["hard"]]
    if len(hard) != s["hard"]:
        out.append(f"scores.json says {s['hard']} are HARD and lists "
                   f"{len(hard)}")
    mine = {p.name for p in (root / "synthlab/evidence").glob(
        f"{claim['run']}_*")}
    out += [f"{i} is claimed HARD and has no evidence"
            for i in sorted(set(hard) - mine)]
    out += [f"there is evidence for {i}, which is not claimed HARD"
            for i in sorted(mine - set(hard))]
    for i in sorted(mine & set(hard)):
        out += score.evidence_problems(root / "synthlab/evidence" / i)
    return out, s


def withdraw(root, run, gone):
    """These claims of a run did not hold: {design: [rule, why]}. The claims
    go, the batch's scores say so, and a change is judged again on the scores
    as they are now."""
    path = root / "synthlab/batches" / run / "scores.json"
    s = score.withdraw(json.loads(path.read_text()), gone)
    sprint._write(path, s)
    for i in gone:
        shutil.rmtree(root / "synthlab/evidence" / i)
    for path in root.glob("synthlab/changes/*/results.json"):
        r = json.loads(path.read_text())
        if any(b["run"] == run for b in r["batches"]):
            r["batches"] = [b for b in r["batches"] if b["run"] != run]
            r["kept"] = None
            for k in ("place", "waits", "aside", "mix", "why_not_the_mix",
                      "memory_of_hard"):
                r.pop(k, None)
            sprint._write(path, r)
    sprint.save(root, list(MAY_CHANGE), f"{run}: checked again and "
                f"withdrawn: {', '.join(sorted(gone))}")
    sprint.settle(root)
    return s


def took_s(root, run):
    """{design: the seconds its checks took} when this machine scored it: the
    second time takes as long."""
    path, took = root / "runs/synthlab" / run / "score/results.jsonl", {}
    for r in make_batch._lines(path):
        took[(r["id"], r["rule"])] = r["seconds"]
    out = {}
    for (i, _), s in took.items():
        out[i] = out.get(i, 0) + s
    return out


def no_time_for(root, claim, now):
    """The run's HARD designs whose second check could not end within its 6
    hours. One with 138 facts took an hour and a half, and that run went 20
    minutes over its time (31 Dec 2026)."""
    left = (BUDGET - (now - datetime.fromisoformat(claim["claimed"]))
            ).total_seconds()
    took = took_s(root, claim["run"])
    return [i for i in sprint.State(root).unchecked(claim["run"])
            if took.get(i, 0) > left]


def check_again(root, run, ids, mine, at_once=None):
    """Every check of these claims once more: {design: what is not the same}
    for those that do not agree. The others are noted on the branch."""
    path = root / "synthlab/batches" / run / "checked_again.json"
    agreed = json.loads(path.read_text()) if path.exists() else {}
    had, lock, now = dict(agreed), threading.Lock(), score.fingerprint()

    def one(i):
        folder = root / "synthlab/evidence" / i
        key = score._sha((folder / "summary.json").read_bytes()) + now
        if agreed.get(i) == key:
            return []
        got = score.recheck(folder, root / "runs/synthlab" / mine / "again",
                            root / make_batch.HELD_OUT)
        if not got:
            with lock:
                agreed[i] = key
                sprint._write(path, agreed)
        return got
    took = took_s(root, run)            # the slow ones first
    ids = sorted(ids, key=lambda i: (-took.get(i, 0), i))
    with ThreadPoolExecutor(score.workers(at_once)) as ex:
        out = {i: got for i, got in zip(ids, ex.map(one, ids)) if got}
    if agreed != had:
        sprint.save(root, [str(path.relative_to(root))], f"{run}: "
                    f"{len(agreed)} HARD designs checked again")
    return out


def reruns(root, run, hard):
    """What does not come out the same when every check is run again."""
    wrong = check_again(root, run, hard, run)
    # luck, not a false claim: pdr found it now
    gone = {i: ["too_hard_for_pdr", "pdr solves it: found when the gate "
                "asked again"] for i, got in wrong.items()
            if all(g.startswith(f"{i}: too_hard_for_pdr: pdr ") and
                   ("proves it" in g or "breaks the property" in g)
                   for g in got)}
    out = [f"checked again, it is not the same: {g}"
           for i, got in wrong.items() if i not in gone for g in got]
    if gone:
        s = withdraw(root, run, gone)
        out.append(
            f"pdr solved {', '.join(sorted(gone))} when it was asked again, so "
            f"that claim is withdrawn. This batch now has {s['hard']} HARD "
            f"designs ({s['hard_share']:.1%} of its tries). Correct the lines "
            "After and Kept of your entry in NOTES.md (`bash synthlab/done/"
            "sprint.sh status` says what was judged), save it, and call this "
            "again")
    return out


def check_left_over(root, claim, at_once=None):
    """The HARD designs of runs whose time was over before they were checked
    again. Nobody is there to look into a claim that does not come out the
    same, so it falls; one that gets no answer waits for the next run."""
    said = []
    for run in claim["recheck"]:
        ids = sprint.State(root).unchecked(run)
        if not ids:
            continue
        wrong = check_again(root, run, ids, claim["run"], at_once)
        gone = {}
        for i, got in wrong.items():
            real = [g.split(": ", 1)[-1] for g in got
                    if f": {score.NO_ANSWER}" not in g]
            if real:
                rule = real[0].split(": ")[0]
                gone[i] = [rule if rule in score.RULES else "evidence",
                           "checked again by the next run: " + real[0]]
        if gone:
            withdraw(root, run, gone)
        said += [f"{len(ids)} HARD designs of {run} were checked again: "
                 f"{len(ids) - len(wrong)} came out the same"]
        said += [f"  withdrawn: {i}: {why}" for i, (_, why) in gone.items()]
        said += [f"  no answer this time: {'; '.join(got)}"
                 for i, got in wrong.items() if i not in gone]
    return said


# --- money, rule and notes -------------------------------------------------

def money_problems(root, claim, state):
    spent = spend_guard.spent(root / sprint.spend_file(claim))
    out = []
    if spent > claim["may_spend"] + 1e-6:
        out.append(f"the run spent ${spent:.2f}, more than the "
                   f"${claim['may_spend']:.2f} it claimed")
    when = datetime.fromisoformat(claim["claimed"])
    day = sum(state.spent(c) for c in state.today(when))
    if day > sprint.DAY_CAP + 1e-6:
        out.append(f"day {state.day(when)} stands at ${day:.2f}, over the "
                   f"${sprint.DAY_CAP:.0f} cap")
    return out


def for_the_mix(state, r):
    """Was a change under the bar rightly kept for the mix? By the memory
    shares it was judged with, and the later of the two must be near what its
    batches say now: a few answers may have come in since."""
    if not r.get("memory_of_hard"):
        return False
    was, then = r["memory_of_hard"]
    now = mix.of(state.root, [b["run"] for b in r["batches"]],
                 state.scores)["hard"]["share"]
    return sprint.open_for_the_mix(r["batches"]) and \
        sprint.closer(r["batches"], was, then)[0] and \
        (now is None or abs(now - then) <= 1 - mix.ANSWERED + 1e-9)


def rule_problems(state, claim, now):
    """Was the change kept or dropped by the rule, and by nothing else?"""
    out = []
    waiting = sprint.judge(state, now)
    if waiting:
        out.append("a finished batch is not judged yet: run `bash "
                   "synthlab/done/sprint.sh settle`")
    for name, r in state.results.items():
        for b in r["batches"]:
            s = state.scores.get(b["run"])
            if s is None or any(s[k] != b[k] for k in ("tries", "kept",
                                                       "hard", "variety")):
                out.append(f"{name}: what was judged is not what "
                           f"{b['run']} scored")
            elif sprint.compare(s, b["compared_with"], b["starting_setup"])[
                    0] != b["passed"]:
                out.append(f"{name}: {b['run']} was not judged by the rule")
        if r["kept"] is True and not (len(r["batches"]) >= 2 and (
                sprint.cleared(r["batches"]) or for_the_mix(state, r))):
            out.append(f"{name} is kept without clearing the bar on two "
                       "batches, and not for the mix either")
        tried = {c["run"] for c in state.claims if c["change"] == name}
        if "aside" in r and len(tried & set(r["aside"])) < sprint.CHANCES:
            out.append(f"{name} is set aside, but not after two runs of it "
                       "that gave nothing to judge")
        if r["kept"] is True and sprint.needs_ok(
                state.root, name, state.changes[name]):
            out.append(f"{name} is kept; it {sprint.WAITS_FOR_OK}")
    return out


def note_problems(root, claim):
    text = (root / "synthlab/NOTES.md").read_text() \
        if (root / "synthlab/NOTES.md").exists() else ""
    parts = re.split(r"^## ", text, flags=re.M)
    mine = [p for p in parts if p.startswith(claim["run"])
            and not p.startswith(f"{claim['run']}{OUT_OF_TIME}")]
    if len(mine) != 1:
        return [f"NOTES.md has {len(mine) or 'no'} entry headed "
                f"`## {claim['run']}`; it needs one"]
    out = []
    for word in NOTE_LINES:
        m = re.search(rf"^\W*{word}\W*:\W*(.*)$", mine[0], re.M)
        if not m or len(m.group(1).strip()) < 2:
            out.append(f"the run's entry in NOTES.md does not say `{word}: "
                       "...`")
    return out


def push_problems(root):
    if sprint.git(root, "status", "--porcelain").stdout.strip():
        return ["some files are not saved to GitHub: run `bash "
                "synthlab/done/sprint.sh save WHAT YOU DID`"]
    ahead = sprint.git(root, "rev-list", "--count",
                       f"origin/{sprint.BRANCH}..HEAD", ok=True)
    if ahead.returncode or ahead.stdout.strip() != "0":
        return ["the last commits are not pushed: run `bash "
                "synthlab/done/sprint.sh save WHAT YOU DID`"]
    return []


# --- all of it -------------------------------------------------------------

def missing(root, claim, now, rerun=True, later=()):
    """Everything that stands between this run and DONE. `later`: designs
    whose second check is left to the next run."""
    sprint.fetch(root, ok=True)
    state = sprint.State(root)
    out = hole_open() + touched(root, claim["start_commit"])
    on_branch = next((c for c in state.claims if c["run"] == claim["run"]),
                     None)
    if on_branch is None or on_branch["may_spend"] != claim["may_spend"]:
        return out + ["the run's claim is not what it was when it started"]
    out += money_problems(root, on_branch, state)
    if on_branch.get("ended"):
        return out + note_problems(root, claim) + push_problems(root)
    got, s = batch_problems(root, claim)
    out += got
    if s is None:
        return out
    out += rule_problems(state, on_branch, now) + note_problems(root, claim) \
        + push_problems(root)
    if rerun and not got:       # last, and only on evidence that is whole
        out += reruns(root, claim["run"],
                      [i for i, d in s["designs"].items()
                       if d["hard"] and i not in later])
    return out


def give_up(root, claim, left):
    """The run's time is over: say what is missing, for the next run."""
    path = root / "synthlab/NOTES.md"
    head = f"## {claim['run']}{OUT_OF_TIME}"
    if head not in path.read_text():
        with open(path, "a") as fh:
            fh.write(f"\n{head}\n\nStill missing:\n"
                     + "\n".join(f"- {m}" for m in left) + "\n")
        sprint.save(root, list(MAY_CHANGE),
                    f"{claim['run']}: out of time")
        if not (root / "synthlab/batches" / claim["run"] /
                "scores.json").exists():
            sprint.end("out of time", root)


def check(root=ROOT, now=None, rerun=True):
    """(what to print, the exit code)"""
    root, now = Path(root), now or datetime.now(timezone.utc)
    claim = sprint.current(root)
    if claim is None:
        return "NOT DONE. No job is claimed: run `bash synthlab/done/" \
               "sprint.sh start` and follow synthlab/TASK.md", 2
    if not claim.get("run"):
        return f"DONE: {claim['why']}", 0
    over = now - datetime.fromisoformat(claim["claimed"]) > BUDGET
    # past its time a run is not kept waiting for reruns
    rerun = rerun and not over
    later = no_time_for(root, claim, now) if rerun else []
    left = missing(root, claim, now, rerun, later)
    if later and not left:
        why = f"{len(later)} HARD design{'s' * (len(later) > 1)} not checked " \
              "again, because that takes longer than the run has left; the " \
              "next run does it"
        give_up(root, claim, [why])
        return f"BUDGET: {why}", 0
    if over:
        n = len(sprint.State(root).unchecked(claim["run"]))
        left += [f"{n} HARD designs were not checked again; the next run "
                 "does that"] if n else []
    if over and left:
        give_up(root, claim, left)
        return "BUDGET: the run's 6 hours are over; what is missing is in " \
               "synthlab/NOTES.md:\n" + "\n".join(f"- {m}" for m in left), 0
    if left:
        return "NOT DONE. Missing:\n" + "\n".join(f"- {m}" for m in left), 2
    return "DONE", 0


if __name__ == "__main__":
    text, code = check()
    print(text)
    sys.exit(code)
