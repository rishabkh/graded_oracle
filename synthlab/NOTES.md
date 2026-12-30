# Synthlab notes

One entry per run, oldest first (the form is in `synthlab/TASK.md`). The next
job comes from `bash synthlab/done/sprint.sh start`, not from here.

## Before the sprint (setup, 29 Dec 2026)

The starting setup was measured on the 450 tries of mid-November (300 starts by
the initiator, 150 steps by the extender), with today's rules:

- 340 kept (76%), 39 HARD (8.7% of the tries), variety 93%.
- Of the steps by the extender 16% came out HARD, of the initiator's starts 5%. So
  a batch of the sprint is half starts and half steps.
- Not all steps are alike. Adding a sub-unit, a memory or a second lane: 24 HARD of
  115 tried (a sub-unit 11 of 46, a memory 9 of 37, a second lane 4 of 32).
  Combining two designs: none of 14. Adding logic the property does not need: none
  of 21, and by the rules it never can be, so the sprint takes no such step.
- Why the others failed, by the first rule each broke: fewer than 3 of its facts
  were needed 150, labeled "wrong" 86, pdr solves it 38, a copy of an earlier
  design 11, only copied logic behind its property 7. Nine got no answer from a
  check.
- Bigger designs do better: of those over 300 bits of state 34 of 189 were HARD,
  of the smaller ones 5 of 151.
- Asked to be about a memory: 90 tried, 57 kept, 12 HARD (13%, against 7.5% of
  the rest).

These numbers are a guide only. Every change is judged against the sprint's own
batches.

- Next: two batches of the starting setup, then the first tries of
  `tell-common-reasons`, `show-hard-designs`, `ask-for-bigger-designs` and
  `add-a-memory-more-often`: six batches, which is day 1.

## The first start (30 Dec 2026, three runs)

The sprint was stopped after three runs, because every call to GPT longer than 5
minutes was cut off. That is fixed, and the 7 days start again from nothing. These
three runs count in no comparison, no day and no cap. Their files and their own
entries are in the branch `synthlab-first-three-runs`.

- run1, starting setup: 67 tries (42 starts, 25 steps), 56 kept, 6 HARD. run2, the
  same: 38 tries (21 and 17), 26 kept, 0 HARD. run3, first try of
  `tell-common-reasons`: 10 tries, all starts, 5 kept, 2 HARD. These numbers are a
  weak guide: the slowest answers are missing from all three.
- Their HARD designs are kept. They were judged twice more, on the laptop, with today's
  rules: 7 of the 8 hold, and so does `run1_d1_014`, which only an alarm output had
  kept out. These 8 are in `synthlab/evidence/`, and count towards the milestone.
  `run1_d1_000` is out: pdr proved it in 15 s in one of the four times it was fully
  checked. An answer in any try counts, so a few HARD designs will fall at the final
  bar too.
- All 87 designs they kept are on the list that no new design may copy.
- Of the 82 designs the starting setup kept, 37 needed fewer than 3 of their facts, 36
  of them starts. In those that were opened, the property compares two records of the
  same event, so one fact is enough. 25 were solved by pdr. In those that were opened,
  the property rests on a little control state, however wide the data beside it, and
  one step on an easy start mostly left it easy.
- Rule 5a changed since: an alarm output that the property and the facts prove never
  goes off no longer counts against a design.
- Runs started on 30 Dec go on from run4, so that no name is used twice.

- Next: as planned before the sprint, two batches of the starting setup, then the
  first tries of the changes in line.

## 2026-12-30_run4
- Changed: nothing. This is the first of the two batches of the starting setup.
- Before: no earlier batch of the sprint to compare with. The November pilot, as a
  guide only: 8.7% hard, 76% kept, variety 93%.
- After: 74 tries (37 starts, 37 steps): 14.9% hard (11), 66.2% kept (49), variety
  100%. Of the starts 3 of 37 came out HARD, of the extender's steps 8 of 37.
- Kept: nothing to judge. This batch is what the first changes will be compared with.
- Memory designs: 30 tried, 17 kept, 4 hard. Counted by what the design really holds,
  asked for or not, those with an array did far better: 10 hard of 29 kept, against 1
  of 20 without one.
- Why designs failed: of the 38 kept designs that are not HARD,
  - 18 needed fewer than 3 of their facts, and all 18 are starts. In the three opened
    (d0_002, d0_008, d0_024) the property is a bound or a check on a stored record, and
    one fact says exactly what that record is (`pending_count == valid_population`,
    `dirty_count == dirty_total`). That fact alone finishes the proof, and the memory or
    pipeline beside it plays no part in it.
  - 11 were solved by pdr (6 starts, 5 steps). In two of the three opened (d0_012,
    d0_026) the property rests on a few control bits, a 4-state phase or a ring of
    sync flags, however wide the data. In the third (d0_030) the counters are 64 bits
    wide but never pass 8, and the four banks are separate copies of one small problem.
  - The rest: 7 labeled "wrong", 1 wrote 'bz, and 1 got no answer (d1_007, the 1-step
    check with all its facts ran out of time).
  - The 25 tries that were not kept: 6 starts and 7 steps whose own proof ran out of
    time or failed, and 12 steps turned away before that. All 4 steps that combined two
    designs were among those 12, each because the new property read no register the old
    ones did not. By kind of step: a sub-unit 4 hard of 13 tried, a memory 4 of 16, a
    second lane 0 of 4, combining two designs 0 of 4.
- Spent: $9.79, $0.13 per try. No call to GPT failed.
- Next: the second batch of the starting setup is already running (2026-12-31_run1).
  After it `tell-common-reasons`, because needing fewer than 3 facts is again the
  biggest reason and here it hit only starts. No new change was written, since five are
  waiting. One to write when there is room: no steps that combine two designs
  (`MULTIPLIER_RATE` 0), 0 hard of 4 here and 0 of 14 in the pilot. One batch is few
  tries, so treat all these shares as rough.
- For the time: scoring took 81 minutes, about an hour of it on one design, d0_017. It
  came with 72 facts, and they are tried for removal one at a time.
