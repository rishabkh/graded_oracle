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

## 2026-12-31_run1
- Changed: nothing. This is the second of the two batches of the starting setup.
- Before: the first batch of the starting setup (2026-12-30_run4, 74 tries): 14.9% hard,
  66.2% kept, variety 100%.
- After: 42 tries (21 starts, 21 steps): 21.4% hard (9), 78.6% kept (33), variety 100%.
  Of the starts 2 of 21 came out HARD, of the extender's steps 7 of 21. Both batches
  together: 116 tries, 17.2% hard, 70.7% kept.
- Kept: nothing to judge, it is the starting setup. With 42 tries the batch is also under
  the 60 that a batch needs to judge a change by.
- Memory designs: 18 tried, 15 kept, 6 hard. By what the design really holds: with an
  array 9 hard of 21 kept, without one 0 of 12. With run4 that makes 19 of 50 against
  1 of 32.
- Why designs failed: of the 24 kept designs that are not HARD,
  - 12 needed fewer than 3 of their facts, and all 12 are starts. In the three opened
    the property needs only a record of the same event. In d0_001 `row_count` is a second
    copy of the number of set bits in `resident_rows`, and that one fact is enough. In
    d0_004 all three flags are read off a 4-state phase, and the 64-bit clamp beside
    them plays no part. In d0_012 the property is about one flag and one word of the
    output, and one fact about the stage before it is enough.
  - 10 were solved by pdr (4 starts, 6 steps). d0_000 has 28 bits of state, all small
    counters. In d1_010 and d1_012 the step added a queue of 6 or 7 places, but the facts
    say the same simple thing of each place by itself ("if the flag is set, the word is
    zero"), and no fact ties what is in one place to what is in another. So more state
    did not make these two harder. (It is no rule: d0_013 has facts of that kind too and is
    HARD, but there each one is about a 32-bit difference or comparison.)
  - The other 2 were labeled "wrong".
  - The 9 tries that were not kept: 3 starts whose proof ran out of time, and 6 steps (one
    false fact, one proof out of time, one patch that did not fit, one design that gets
    stuck, and both steps that combined two designs).
  - By kind of step: a memory 4 hard of 6 tried, a sub-unit 3 of 10, a second lane 0 of 3,
    combining two designs 0 of 2. With run4: a memory 8 of 22, a sub-unit 7 of 23, a
    second lane 0 of 7, combining 0 of 6.
- Spent: $5.08, $0.12 per try, of the $10.66 it could spend. No call to GPT failed.
- Next: the first try of `tell-common-reasons`, because needing fewer than 3 facts is the
  biggest reason in both batches (30 of 62 kept designs that are not HARD) and hits
  only starts. `add-a-memory-more-often` also looks promising from the numbers above, but
  they are few. No new change was written, since five are waiting. Ideas for when there is
  room: no steps that combine two designs, and asking that the facts about a memory tie its
  places together (a count, an order, a sum) and not say one thing of each place alone.
- Look at: d0_013 is HARD by the rules, but the scores list it as having fewer than 3
  different facts: its 6 facts are 2 facts, each said of 3 regions.
- For the time: the batch stopped at half its size because of time, not money. The first
  half took 129 minutes, not the 75 that are planned for, so the second did not fit before
  the 4-hour limit for new questions. The end of each part was a few proofs of up to 15
  minutes with the other cores idle. Scoring took 107 minutes, about 90 of them on one
  design, d0_017: it came with 138 facts, 136 stayed, and they are tried for removal one
  at a time, twice over, then each checked once more. run4 saw the same on its own d0_017.
  If batches of this size come again, the first tries of changes can't be judged.
