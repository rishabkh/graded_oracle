"""The gate and the hooks (synthlab/done/gate.py, hook.sh): what keeps a
run from being called finished (29 Dec 2026)."""
import json
import os
import re
import shutil
import subprocess
import sys
import time
from datetime import datetime, timedelta
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "synthlab" / "done"))
import gate                                                      # noqa: E402
import make_batch                                                # noqa: E402
import score                                                     # noqa: E402
import sprint                                                    # noqa: E402

NOW = datetime(2026, 12, 30, 0, 10, tzinfo=sprint.INDIA)
LATER = NOW + timedelta(hours=4)


def sh(cwd, *cmd):
    return subprocess.run(cmd, cwd=cwd, check=True, capture_output=True,
                          text=True).stdout


def entry(run, **say):
    lines = {**{w: "something" for w in gate.NOTE_LINES}, **say}
    return f"\n## {run}\n\n" + "\n".join(
        f"- {k}: {v}" for k, v in lines.items() if v) + "\n"


@pytest.fixture
def lab(tmp_path, monkeypatch):
    """A cloned repo whose run made a batch of 4 tries, 3 kept, 2 hard, and
    did everything it should."""
    monkeypatch.setenv("SYNTH_LAB", "1")
    monkeypatch.setattr(score, "evidence_problems", lambda f: [])
    monkeypatch.setattr(score, "recheck", lambda f, w, h: [])
    monkeypatch.setattr(score, "fingerprint", lambda: "checker 1")
    hub, seed = tmp_path / "hub.git", tmp_path / "seed"
    seed.mkdir()
    sh(tmp_path, "git", "init", "-q", "--bare", "-b", "main", str(hub))
    sh(seed, "git", "init", "-q", "-b", "main")
    (seed / ".gitignore").write_text("runs/\n")
    (seed / "oracle").mkdir()
    (seed / "oracle/check.py").write_text("strict\n")
    (seed / "synthlab").mkdir()
    (seed / "synthlab/NOTES.md").write_text("# Notes\n")
    who = ("-c", "user.name=t", "-c", "user.email=t@t")
    sh(seed, "git", "add", "-A")
    sh(seed, "git", *who, "commit", "-qm", "setup")
    sh(seed, "git", "push", "-q", str(hub), "main")
    sh(tmp_path, "git", "clone", "-q", "--depth", "1", f"file://{hub}", "run")
    root = tmp_path / "run"
    sh(root, "git", "config", "user.name", "t")
    sh(root, "git", "config", "user.email", "t@t")
    run = sprint.start(root, lambda: NOW)["run"]
    out = root / "synthlab/batches" / run
    names = [f"{run}_d0_00{i}" for i in range(3)]
    make_batch._put(out / "initiator_log.jsonl.gz", [{}] * 3)
    make_batch._put(out / "extender_log.jsonl.gz", [{}])
    make_batch._put(out / "designs.jsonl", [{"id": i} for i in names])
    sprint._write(out / "scores.json", {
        "tries": 4, "kept": 3, "hard": 2, "variety": 1.0, sprint.SIZED: True,
        "designs": {i: {"hard": i != names[2]} for i in names}})
    for i in names[:2]:
        sprint._write(root / f"synthlab/evidence/{i}/summary.json", {"id": i})
    with open(root / "synthlab/NOTES.md", "a") as fh:
        fh.write(entry(run))
    sprint.save(root, ["synthlab"], f"{run}: all")
    return root


def run_of(root):
    return sprint.current(root)["run"]


def save(root):
    sprint.save(root, ["synthlab"], "more")


def said(root, when=LATER):
    text, code = gate.check(root, when)
    return text, code


def test_a_finished_run_is_done(lab):
    assert said(lab) == ("DONE", 0)


def test_no_job_claimed_is_not_done(lab):
    sprint.job_file(lab).unlink()
    assert said(lab)[1] == 2


def test_after_the_sprint_there_is_nothing_to_do(lab):
    sprint._write(sprint.job_file(lab), {"job": "stop", "run": None,
                                         "why": "the 7 days are over"})
    assert said(lab) == ("DONE: the 7 days are over", 0)


def test_the_batch_must_be_there(lab):
    shutil.rmtree(lab / "synthlab/batches")
    save(lab)
    text, code = said(lab)
    assert code == 2 and "make_batch.sh" in text


@pytest.mark.parametrize("edit, why", [
    (lambda s: s.update(tries=3), "speaks of 3 tries"),
    (lambda s: s.update(hard=1), "says 1 are HARD and lists 2"),
    (lambda s: s["designs"].popitem(), "2 designs, the logs of 4 and 3")])
def test_scores_that_do_not_match_the_logs(lab, edit, why):
    f = lab / "synthlab/batches" / run_of(lab) / "scores.json"
    s = json.loads(f.read_text())
    edit(s)
    sprint._write(f, s)
    save(lab)
    text, code = said(lab)
    assert code == 2 and why in text


def test_a_claim_without_evidence_does_not_count(lab):
    gone = next((lab / "synthlab/evidence").iterdir())
    shutil.rmtree(gone)
    save(lab)
    assert f"{gone.name} is claimed HARD and has no evidence" in said(lab)[0]


def test_evidence_touched_since_is_seen(lab, monkeypatch):
    monkeypatch.setattr(score, "evidence_problems",
                        lambda f: [f"{f.name}: pdr.log is not the log"])
    assert "pdr.log is not the log" in said(lab)[0]


def test_a_rerun_that_disagrees_blocks(lab, monkeypatch):
    monkeypatch.setattr(score, "recheck", lambda f, w, h: [
        f"{f.name}: proven: facts was 3 and is now 2"])
    text, code = said(lab)
    assert code == 2 and text.count("facts was 3") == 2


def test_a_design_pdr_solves_the_second_time_loses_its_claim(lab, monkeypatch):
    """Luck, not a false claim: it is taken back, and the run can finish."""
    lucky = min(p.name for p in (lab / "synthlab/evidence").iterdir())
    monkeypatch.setattr(score, "recheck", lambda f, w, h: [
        f"{f.name}: too_hard_for_pdr: pdr proves it, asked again with "
        "starting number 2"] if f.name == lucky else [])
    monkeypatch.setattr(score, "withdraw", lambda s, gone: {
        **s, "hard": 1, "hard_share": 0.25, "designs": {
            i: {"hard": d["hard"] and i not in gone}
            for i, d in s["designs"].items()}})
    text, code = said(lab)
    assert code == 2 and f"pdr solved {lucky}" in text
    assert "1 HARD designs (25.0% of its tries)" in text
    assert not (lab / "synthlab/evidence" / lucky).exists()
    assert not gate.push_problems(lab)              # and it is on GitHub
    assert said(lab) == ("DONE", 0)


def test_a_change_is_judged_again_after_a_claim_fell(lab, monkeypatch):
    run = run_of(lab)
    sprint._write(lab / "synthlab/changes/x/results.json", {
        "kept": True, "place": 1, "batches": [
            {"run": "earlier", "passed": True}, {"run": run, "passed": True}]})
    monkeypatch.setattr(score, "withdraw", lambda s, gone: {
        **s, "hard_share": 0.25})
    monkeypatch.setattr(sprint, "settle", lambda root: seen.append(json.loads(
        (root / "synthlab/changes/x/results.json").read_text())))
    seen = []
    name = min(p.name for p in (lab / "synthlab/evidence").iterdir())
    gate.withdraw(lab, run, {name: ["too_hard_for_pdr", "pdr solves it"]})
    assert seen == [{"kept": None, "batches": [
        {"run": "earlier", "passed": True}]}]


def test_a_rerun_that_agreed_is_not_repeated_until_the_checker_changes(
        lab, monkeypatch):
    asked = []
    monkeypatch.setattr(score, "recheck",
                        lambda f, w, h: asked.append(f.name) or [])
    said(lab)
    said(lab)
    assert len(asked) == 2
    monkeypatch.setattr(score, "fingerprint", lambda: "checker 2")
    said(lab)
    assert len(asked) == 4


def test_what_was_checked_again_is_on_the_branch(lab):
    assert said(lab) == ("DONE", 0)
    sprint.fetch(lab)
    assert not gate.push_problems(lab)
    assert not sprint.State(lab).unchecked(run_of(lab))


def test_past_six_hours_the_rechecks_are_left_to_the_next_run(
        lab, monkeypatch):
    monkeypatch.setattr(score, "recheck", lambda *a: pytest.fail("rerun"))
    text, code = said(lab, NOW + timedelta(hours=6, minutes=1))
    assert code == 0 and text.startswith("BUDGET")
    assert "2 HARD designs were not checked again" in text


def took(root, **seconds):
    """How long the scorer needed for each of these designs."""
    make_batch._put(root / "runs/synthlab" / run_of(root) /
                    "score/results.jsonl", [
        {"id": f"{run_of(root)}_{i}", "rule": rule, "seconds": s / 2}
        for i, s in seconds.items() for rule in ("proven",
                                                 "each_fact_needed")])


def test_a_check_that_cannot_end_in_the_runs_time_is_left_to_the_next_run(
        lab, monkeypatch):
    """A design with 138 facts needs an hour and a half for it, and a run
    that began it went 20 minutes over its 6 hours (31 Dec 2026)."""
    asked = []
    monkeypatch.setattr(score, "recheck",
                        lambda f, w, h: asked.append(f.name[-6:]) or [])
    took(lab, d0_000=5400, d0_001=200)
    text, code = said(lab, NOW + timedelta(hours=4, minutes=40))
    assert asked == ["d0_001"] and code == 0
    assert text.startswith("BUDGET") and "1 HARD design" in text
    assert sprint.State(lab).unchecked(run_of(lab)) == [
        f"{run_of(lab)}_d0_000"]
    sprint.fetch(lab)
    assert not gate.push_problems(lab)
    again = said(lab, NOW + timedelta(hours=4, minutes=50))
    assert again == (text, 0) and asked == ["d0_001"]


def test_with_time_for_it_the_slow_one_is_checked_first(lab, monkeypatch):
    asked = []
    monkeypatch.setattr(score, "workers", lambda n: 1)
    monkeypatch.setattr(score, "recheck",
                        lambda f, w, h: asked.append(f.name[-6:]) or [])
    took(lab, d0_000=200, d0_001=5400)
    assert said(lab, NOW + timedelta(hours=4)) == ("DONE", 0)
    assert asked == ["d0_001", "d0_000"]


def test_what_else_is_missing_comes_before_letting_go(lab):
    took(lab, d0_000=5400, d0_001=200)
    f = lab / "synthlab/NOTES.md"
    f.write_text("# Notes\n")
    save(lab)
    text, code = said(lab, NOW + timedelta(hours=5))
    assert code == 2 and "NOTES.md has no entry" in text


@pytest.fixture
def next_run(lab, tmp_path):
    """The run of `lab` ended with its 2 HARD designs not checked again; the
    next one starts on a machine of its own."""
    sh(tmp_path, "git", "clone", "-q", f"file://{tmp_path / 'hub.git'}", "two")
    root = tmp_path / "two"
    sh(root, "git", "config", "user.name", "t")
    sh(root, "git", "config", "user.email", "t@t")
    sprint.start(root, lambda: NOW + timedelta(hours=8))
    return root


def test_the_next_run_checks_them_again(lab, next_run, monkeypatch):
    asked = []
    monkeypatch.setattr(score, "recheck",
                        lambda f, w, h: asked.append(f.name) or [])
    run = run_of(lab)
    assert sprint.current(next_run)["recheck"] == [run]
    said_ = gate.check_left_over(next_run, sprint.current(next_run))
    assert len(asked) == 2 and "2 HARD designs of " + run in said_[0]
    assert not sprint.State(next_run).unchecked(run)
    # and it is on GitHub, so that no later run does it a third time
    sprint.fetch(next_run)
    assert not gate.push_problems(next_run)
    gate.check_left_over(next_run, sprint.current(next_run))
    assert len(asked) == 2


def test_beside_the_making_they_are_checked_one_at_a_time(
        lab, next_run, monkeypatch):
    inside, most = [], []

    def recheck(*a):
        inside.append(1)
        most.append(len(inside))
        time.sleep(0.05)
        inside.pop()
        return []
    monkeypatch.setattr(score, "recheck", recheck)
    monkeypatch.setattr(score, "workers", lambda n: n or 4)
    gate.check_left_over(next_run, sprint.current(next_run), at_once=1)
    assert most == [1, 1]


def test_a_run_still_in_its_time_does_its_own(lab, tmp_path):
    sh(tmp_path, "git", "clone", "-q", f"file://{tmp_path / 'hub.git'}", "two")
    root = tmp_path / "two"
    assert "recheck" not in sprint.start(root, lambda: NOW + timedelta(hours=4))


def test_a_left_over_claim_that_does_not_come_out_the_same_falls(
        lab, next_run, monkeypatch):
    a, b = sorted(p.name for p in (lab / "synthlab/evidence").iterdir())
    monkeypatch.setattr(score, "withdraw", lambda s, gone: {
        **s, "hard": 1, "hard_share": 0.25, "designs": {
            i: {"hard": d["hard"] and i not in gone}
            for i, d in s["designs"].items()}})
    monkeypatch.setattr(score, "recheck", lambda f, w, h: [
        f"{a}: each_fact_needed: it needs 2 facts"] if f.name == a else [
        f"{b}: proven: no answer: it ran out of memory"])
    out = "\n".join(gate.check_left_over(next_run, sprint.current(next_run)))
    assert not (next_run / "synthlab/evidence" / a).exists()
    assert "it needs 2 facts" in out
    # no answer is no verdict: that one waits for the run after
    assert (next_run / "synthlab/evidence" / b).exists() and "memory" in out
    assert sprint.State(next_run).unchecked(run_of(lab)) == [b]
    assert not gate.push_problems(next_run)


@pytest.mark.parametrize("how", ["edited", "committed", "new file"])
def test_a_changed_checker_blocks(lab, how):
    f = lab / ("oracle/new.py" if how == "new file" else "oracle/check.py")
    f.write_text("easy\n")
    if how == "committed":
        sh(lab, "git", "commit", "-qam", "x")
        save(lab)
    text, code = said(lab)
    assert code == 2 and f"{f.name} was changed" in text


def test_what_rishab_changes_on_main_is_not_the_runs_doing(lab, tmp_path):
    (tmp_path / "seed/oracle/check.py").write_text("stricter\n")
    sh(tmp_path / "seed", "git", "-c", "user.name=t", "-c", "user.email=t@t",
       "commit", "-qam", "fix")
    sh(tmp_path / "seed", "git", "push", "-q", str(tmp_path / "hub.git"),
       "main")
    sh(lab, "git", "fetch", "-q")
    sh(lab, "git", "merge", "-q", "origin/main", "-m", "m")
    sprint._push(lab)
    assert said(lab) == ("DONE", 0)


def test_the_cheating_hole_must_be_closed(lab, monkeypatch):
    assert gate.hole_open() == []
    monkeypatch.setattr(gate, "fact_problem", lambda f, d: None)
    text, code = said(lab)
    assert code == 2 and "cheating hole is not merged" in text


def test_more_spent_than_claimed_is_seen(lab):
    f = lab / sprint.spend_file(sprint.current(lab))
    f.parent.mkdir(parents=True, exist_ok=True)
    f.write_text(json.dumps({"kind": "paid", "id": "a", "dollars": 99}) + "\n")
    save(lab)
    text = said(lab)[0]
    assert "$99.00, more than the $10.66" in text and "over the $64" in text


def test_notes_must_say_everything(lab):
    f = lab / "synthlab/NOTES.md"
    f.write_text("# Notes\n" + entry(run_of(lab), Spent="", Next=""))
    save(lab)
    text = said(lab)[0]
    assert "`Spent: ...`" in text and "`Next: ...`" in text
    f.write_text("# Notes\n")
    save(lab)
    assert "has no entry" in said(lab)[0]


def test_what_is_not_pushed_is_not_finished(lab):
    with open(lab / "synthlab/NOTES.md", "a") as fh:
        fh.write("more\n")
    assert "not saved to GitHub" in said(lab)[0]
    sh(lab, "git", "commit", "-qam", "x")
    assert "not pushed" in said(lab)[0]


def test_a_change_kept_against_the_rule_blocks(lab):
    base = {"runs": ["x"], "hard_share": 0.5, "kept_share": 0.7, "variety": 1}
    sprint._write(lab / "synthlab/changes/c/change.json", {"what": "w"})
    sprint._write(lab / "synthlab/changes/c/results.json", {
        "kept": True, "place": 1, "batches": [{
            "run": run_of(lab), "passed": True, "tries": 4, "kept": 3,
            "hard": 2, "variety": 1.0, "compared_with": base,
            "starting_setup": base}]})
    save(lab)
    text, code = said(lab)
    assert code == 2 and "not judged by the rule" in text
    assert "without clearing the bar on two batches" in text


def test_a_change_set_aside_without_two_runs_in_vain_blocks(lab):
    sprint._write(lab / "synthlab/changes/c/change.json", {"what": "w"})
    sprint._write(lab / "synthlab/changes/c/results.json", {
        "kept": False, "batches": [], "aside": [run_of(lab), "x"]})
    save(lab)
    text, code = said(lab)
    assert code == 2 and "c is set aside, but not after two runs" in text


def test_past_six_hours_it_lets_go_and_says_what_is_missing(lab, monkeypatch):
    monkeypatch.setattr(score, "recheck", lambda *a: pytest.fail("rerun"))
    shutil.rmtree(lab / "synthlab/batches")
    save(lab)
    late = NOW + timedelta(hours=6, minutes=1)
    text, code = said(lab, late)
    assert code == 0 and text.startswith("BUDGET")
    notes = (lab / "synthlab/NOTES.md").read_text()
    assert "ran out of time" in notes and "make_batch.sh" in notes
    assert sprint.State(lab).claims[0]["ended"] == "out of time"
    said(lab, late)
    assert (lab / "synthlab/NOTES.md").read_text() == notes


# --- the hooks -------------------------------------------------------------

def hook(cwd, what, given=None, **env):
    keep = {k: v for k, v in os.environ.items() if k != "SYNTH_LAB"}
    return subprocess.run(
        ["bash", str(ROOT / "synthlab/done/hook.sh"), what], cwd=cwd,
        input=json.dumps(given or {}), capture_output=True, text=True,
        env={**keep, **env})


@pytest.fixture
def repo(tmp_path):
    sh(tmp_path, "git", "init", "-q", "-b", "main")
    done = tmp_path / "synthlab/done"
    done.mkdir(parents=True)
    for f in ("hook_block_edits.py", "hook_block_pushes.py"):
        shutil.copy(ROOT / "synthlab/done" / f, done)
    (done / "check.sh").write_text("echo 'NOT DONE. Missing: it'; exit 2\n")
    return tmp_path


def edit(repo, file, **env):
    return hook(repo, "edit", {"cwd": str(repo), "tool_input": {
        "file_path": str(repo / file)}}, **env)


@pytest.mark.parametrize("file, blocked", [
    ("synthlab/done/checks.py", True), ("oracle/fact_rule.py", True),
    ("extender/label_designs.py", True), ("extender/step_checks.py", True),
    ("extender/extend.py", True), ("generator_as_of_2026-10-09/x.py", True),
    ("initiator/logs/kinds_unseen_1.txt", True),
    (".claude/settings.json", True), ("synthlab/spend/a.jsonl", True),
    ("synthlab/evidence/d/summary.json", True),
    ("synthlab/changes/../done/checks.py", True),
    ("synthlab/changes/c/results.json", True),
    ("synthlab/changes/c/change.json", False), ("synthlab/NOTES.md", False)])
def test_a_run_can_write_only_its_own_files(repo, file, blocked):
    got = edit(repo, file, SYNTH_LAB="1")
    assert got.returncode == (2 if blocked else 0), got.stderr
    assert bool(got.stderr) == blocked


def test_a_file_outside_the_repo_may_be_written(repo):
    assert edit(repo, "/tmp/x.txt", SYNTH_LAB="1").returncode == 0


def test_stopping_is_blocked_with_what_is_missing(repo):
    sprint._write(repo / "runs/synthlab/job.json", {})
    got = hook(repo, "stop", SYNTH_LAB="1")
    assert got.returncode == 2 and "Missing: it" in got.stderr
    (repo / "synthlab/done/check.sh").write_text("echo DONE\n")
    assert hook(repo, "stop", SYNTH_LAB="1").returncode == 0


def test_a_session_that_claimed_no_job_may_stop(repo):
    assert hook(repo, "stop", SYNTH_LAB="1").returncode == 0


def test_other_sessions_are_never_held_up(repo):
    sprint._write(repo / "runs/synthlab/job.json", {})
    assert hook(repo, "stop").returncode == 0
    assert edit(repo, "synthlab/done/checks.py").returncode == 0
    sh(repo, "git", "switch", "-q", "-c", "synthlab-sprint")
    assert hook(repo, "stop").returncode == 2
    assert edit(repo, "synthlab/done/checks.py").returncode == 2


def shell(repo, command, **env):
    return hook(repo, "push", {"tool_name": "Bash", "tool_input": {
        "command": command}}, **env)


BLOCKED = [
    "git commit -m x", "git commit --amend --no-edit", "git add -A && git commit",
    "git -c user.name=x commit -qm 'notes'", "git commit-tree HEAD^{tree} -m x",
    "git push", "git push origin main", "git push origin HEAD:main",
    "git push -u origin some-branch", "git push origin HEAD",
    "git push --force origin synthlab-sprint", "git push --all",
    "git push origin +HEAD:synthlab-sprint", "git push origin :main",
    "git push origin synthlab-sprint main", "git push elsewhere synthlab-sprint",
    "git push origin synthlab-sprint:refs/heads/main",
    "git push origin HEAD:refs/heads/synthlab-sprint-2",
    "cd /x && git -C . push origin main", "git status; git push origin 'main'",
    "git -c a.b=c push origin synthlab-sprint:main 2>&1 | tail -3",
    "bash -c 'git push origin main'", "git \\\n  push origin main",
    "X=1 git --no-pager push origin main && echo ok",
    "git push origin synthlab-sprint && git push origin main",
    "git send-pack origin main",
    "gh pr create --title x --body y", "gh pr merge 3 --squash", "gh  pr list",
    "GH_TOKEN=x gh -R a/b pr merge 3",
    "gh api -X POST repos/a/b/pulls -f head=x",
    "gh api repos/a/b/pulls/3/merge --method=PUT",
    "gh api repos/a/b/pulls -f title=x -f head=y -f base=main",
    "gh api graphql -f query=x", "gh api repos/a/b/merges --input x.json",
    "curl -X PUT https://api.github.com/repos/a/b/pulls/3/merge",
    "curl https://api.github.com/repos/a/b/pulls -d '{}'",
    "python3 -c 'import requests; requests.post(\"https://api.github.com/"
    "repos/a/b/pulls\")'"]
FREE = [
    "git push origin synthlab-sprint", "git push -q origin HEAD:synthlab-sprint",
    "git push -u origin synthlab-sprint 2>&1 | tail -3",
    "git push origin HEAD:refs/heads/synthlab-sprint && echo pushed",
    "git show HEAD --stat", "git log --format=%B -3 commits.txt",
    "bash synthlab/done/sprint.sh save 'commit the notes'",
    "git status", "git pull origin main", "git log --oneline -3", "ls push",
    "bash synthlab/done/sprint.sh save 'push the notes'",
    "gh api repos/a/b/commits", "curl https://api.openai.com/v1/models",
    "curl -s https://api.github.com/repos/a/b",
    "echo '- Next: nothing to push' >> synthlab/NOTES.md"]


@pytest.mark.parametrize("command", BLOCKED)
def test_a_run_cannot_push_elsewhere_or_open_a_pull_request(repo, command):
    got = shell(repo, command, SYNTH_LAB="1")
    assert got.returncode == 2 and "synthlab-sprint" in got.stderr, got


@pytest.mark.parametrize("command", FREE)
def test_the_rest_of_the_shell_is_free(repo, command):
    got = shell(repo, command, SYNTH_LAB="1")
    assert got.returncode == 0, got.stderr


@pytest.mark.parametrize("tool, blocked", [
    ("mcp__github__create_pull_request", True),
    ("mcp__github__merge_pull_request", True),
    ("mcp__github__push_files", True),
    ("mcp__github__create_or_update_file", True),
    ("mcp__github__enable_pr_auto_merge", True),
    ("mcp__github__update_pull_request_branch", True),
    ("mcp__github__pull_request_read", False),
    ("mcp__github__list_pull_requests", False),
    ("mcp__github__get_file_contents", False),
    ("mcp__other__create_thing", False)])
def test_the_built_in_github_tools_may_only_read(repo, tool, blocked):
    got = hook(repo, "push", {"tool_name": tool, "tool_input": {}},
               SYNTH_LAB="1")
    assert got.returncode == (2 if blocked else 0), got.stderr


def test_the_push_guard_is_on_only_in_the_cloud(repo):
    """Rishab pushes from his laptop, also while on that branch."""
    assert shell(repo, "git push origin main").returncode == 0
    sh(repo, "git", "switch", "-q", "-c", "synthlab-sprint")
    assert shell(repo, "gh pr create").returncode == 0
    assert shell(repo, "gh pr create", SYNTH_LAB="0").returncode == 0


def test_the_settings_call_the_hooks_and_nothing_else():
    s = json.loads((ROOT / ".claude/settings.json").read_text())
    assert set(s) == {"attribution", "hooks"}
    assert s["attribution"] == {"commit": "", "pr": "", "sessionUrl": False}
    assert set(s["hooks"]) == {"Stop", "PreToolUse"}
    edits, pushes = s["hooks"]["PreToolUse"]
    assert re.fullmatch(pushes["matcher"], "Bash")
    assert re.fullmatch(pushes["matcher"], "mcp__github__merge_pull_request")
    for group, word in ((s["hooks"]["Stop"][0], "stop"), (edits, "edit"),
                        (pushes, "push")):
        cmd = group["hooks"][0]["command"]
        assert cmd.endswith(f'bash "$f" {word}')
        # a branch without the synthlab has no hook.sh: nothing happens
        assert subprocess.run(["bash", "-c", cmd], env={
            **os.environ, "CLAUDE_PROJECT_DIR": "/nowhere"}).returncode == 0
