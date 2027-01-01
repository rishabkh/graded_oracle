# What each run does

The synthlab is a 7-day sprint. Six runs a day, each up to 6 hours on its own
cloud machine, try ways of asking GPT for hardware designs that come out HARD
(`synthlab/done/DEFINITION.md`). Days 1 to 5 are for learning which way of
asking works. Days 6 and 7 make designs with the best way found. After day 7
there are no more paid calls until Rishab has looked. A day is 24 hours, counted
from the start of the first run.

Runs overlap. They meet only in the branch `synthlab-sprint`. The scripts below
claim the job, keep to the money, score, judge and push. Do the steps in order.

## 1. Take a job

    bash synthlab/done/sprint.sh start

This goes to the branch, takes the next free job and sets aside its money.
- `NO JOB`: end here. Make no paid call.
- Anything else: read what it prints, then read the last 3 entries of
  `synthlab/NOTES.md`.

| Job | What it means |
|---|---|
| baseline, best | A batch with the starting setup, or with the best version so far. Go to step 3. |
| first try, second try | A batch that tests the named change. Go to step 3. |
| new change | No change is waiting. Do step 2 first. |
| make | Days 6 and 7: a batch with the best version. Go to step 3. |

## 2. Write a new change (only for the job "new change")

    bash synthlab/done/sprint.sh status

Look at why designs fail to count (`not_hard_because` in
`synthlab/batches/*/scores.json`), what was tried, and what came of it. Then
write one change, aimed at the biggest reason, in
`synthlab/changes/<a-short-name>/change.json`:

    {"what": "one sentence: what is different",
     "why": "one sentence: which reason it is aimed at, with its number",
     "by": "<this run's name>",
     "initiator": {"extra": "words added to its instructions",
                   "rewords": [{"in": "SYSTEM_PROMPT", "old": "...", "new": "..."}]},
     "extender": {"extra": "...",
                  "rewords": [{"in": "MOVES.STORAGE", "old": "...", "new": "..."}],
                  "settings": {"MULTIPLIER_RATE": 0.5}},
     "batch": {"mode": "two-step"}}

Leave out what you don't use. One change does one thing. It can:
- reword or add to the initiator's or the extender's instructions
  (`initiator/prompts.py`, `extender/extend.py`; read them, never edit them);
- give the initiator new open-source projects to draw ideas from: a
  `readmes.jsonl` beside change.json, one `{"repo": ..., "readme": ...}` a line,
  and `"batch": {"readmes": "readmes.jsonl"}`;
- have the extender combine two kept designs more or less often
  (`MULTIPLIER_RATE`), or change how often it takes each kind of step
  (`MOVE_WEIGHTS`);
- have the initiator write from a short description (`"mode": "two-step"`);
- ask for bigger designs (`"scales": "scales_biggest_for_trials.txt"`);
- let a start that had N steps wait while others have had fewer
  (`"batch": {"most_from_one_start": 3}`).

Mind the mix. Rishab wants memory designs to be 30 to 40% of the HARD designs and of the
kept ones, not more and not fewer, and the others to be of many different kinds. A
design is a memory design only when its property rests most directly on stored entries or
a queue's pointers and counts, not whenever it holds a memory, and not when it rests as
much on something else, like a deadline or a countdown. `status` shows the mix. Reach it by
making other kinds come out HARD more often, never by making fewer HARD memory designs. A
change whose two batches together move the mix away from that range, to either side, is not
kept. And one that does not get HARD up by 5 points is still kept when, on its two batches
together, HARD is not lower than before and the memory share of the HARD designs is at
least 15 points closer to that range. It gets that second batch only when the first alone
is at least 10 points closer.

Mind the kept share too. It may be at most 5 points under the starting setup's. Only when
HARD is at least 10 points over the starting setup's may it be up to 10 points under, and
then both batches are judged together.

Then test that it fits, and take it as this run's job:

    bash synthlab/done/sprint.sh check <a-short-name>
    bash synthlab/done/sprint.sh take <a-short-name>

GPT's instructions ban `assume`. A change that lifts or rewords that ban can be
tested, but it is kept only once Rishab says so. The script sees to that.

## 3. Make the batch

    bash synthlab/done/make_batch.sh

It makes 60 to 84 tries: 32 starts by the initiator and a step by the extender for
every start, then as many more of both as the money and the run's 6 hours have room
for. If the money buys fewer, it asks for fewer of both, so a batch is always half
and half. (One that broke off with less than 40% of either, or with
fewer than 60 tries, can't judge a change; `status` says so. After two runs that
gave nothing to judge it by, a change is set aside.) The extender grows no design
that was labeled wrong or that stands still (rule 5a). Then the script labels the
tries, scores them, asks what each property rests most directly on, saves the evidence and
judges the change. If an earlier run
had no time to check its HARD designs a second time, it does that beside the making
and says what came of it: name it in your entry. It takes 3 to 5 hours. Each call
waits 9 minutes at most: call it again until it prints `BATCH DONE`. Don't do other work
meanwhile, and don't read its log unless it stops with an error. If the money runs
out it stops making designs, then labels and scores the ones it has. That is fine.

A third of the starts are asked to be about a memory, and about a third of the
extender's steps to add one. That is built in. So is this: the extender takes no
step that adds logic the property doesn't need (`DISTRACTOR_RATE` is 0), because
rule 4 never counts such a design. Leave that as it is.

## 4. Study why designs failed

    bash synthlab/done/sprint.sh status

Read `not_hard_because`, `memory` and `every_answer` in this batch's
`scores.json`. For the two biggest reasons, open 3 failed designs each in
`designs.jsonl` and see what they have in common. If that gives you a good idea
and fewer than 4 changes are waiting, write it as a change (step 2, without
`take`). On days 5 to 7, don't.

## 5. Write the entry

Add this to the end of `synthlab/NOTES.md`, with this run's name in the heading:

    ## <run>
    - Changed: <what was tested, in one sentence, or nothing>
    - Before: <hard, kept and variety shares of the version compared with>
    - After: <the same for this batch>
    - Kept: <yes, no, or needs its second batch; if no, why>
    - Memory designs: <what `status` says of this batch's mix: the memory share of the
      HARD and of the kept designs, how many kinds, the biggest family>
    - Why designs failed: <the two biggest reasons, with numbers, and what you saw>
    - Spent: <dollars, and dollars per try>
    - Next: <the next thing to try, and why>

Then:

    bash synthlab/done/sprint.sh save "<run>: notes"

## 6. Finish

    bash synthlab/done/check.sh

It checks every HARD design of this batch a second time. Call it again while it
says `STILL GOING`. The run is done when it prints `DONE`.
If the prover solves a claimed design when the gate asks it again, the script takes
that claim back and tells you which lines of your entry to correct.
If it prints a list, fix what is on it and call it again. `BUDGET` means the 6
hours are over, or that a slow check no longer fits in them and is left to the next
run: end here.

## Rules

- Every design comes from the initiator or the extender using GPT. Never write or
  fix a design, a fact or a label yourself.
- Never open a test or benchmark design, nor the held-out kinds list. Never use
  the held-out list to choose what to make.
- Write only `synthlab/NOTES.md` and your own folder in `synthlab/changes/`. All
  else is closed, also through the shell. If a script is broken, say so in
  NOTES.md, run `bash synthlab/done/sprint.sh end "<what is broken>"` and stop.
- Paid calls are made only by `make_batch.sh`. If it says OpenAI refused a call for
  the monthly limit, make no more in this run. The spend log (`synthlab/spend/`)
  has a `failed` line with the reason for every call that got no answer: when there
  are many, say so in your entry.
- Commit and push only through `sprint.sh`, and only to `synthlab-sprint`. Never
  run `git commit` yourself, never touch main, and never open or merge a pull
  request. A hook blocks all three.
- In notes, changes and messages say "the run". Never name the tool or the model
  that does the run, and add no line about who wrote something.
- Don't start helper agents.

Milestone: 200 designs that pass the final 10-minute bar.
