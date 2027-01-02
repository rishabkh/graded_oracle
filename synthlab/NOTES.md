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

## 2026-12-31_run2
- Changed: first try of `tell-common-reasons`: GPT is told the three most common reasons
  why earlier designs did not count, starting with needing fewer than 3 facts.
- Before: the starting setup, both batches together (116 tries): 17.2% hard, 70.7% kept,
  variety 100%.
- After: 42 tries (21 starts, 21 steps): 28.6% hard (12), 54.8% kept (23), variety 100%.
  Of the starts 7 of 21 came out HARD (before: 5 of 58), of the extender's steps 5 of 21
  (before: 15 of 58).
- Kept: not judged. The batch has 42 tries, under the 60 that are needed to judge a change,
  and not because of the change's merit: see "For the time" below.
- Memory designs: 16 tried, 5 kept, 2 hard. By what the design really holds: with an array
  10 hard of 15 kept, without one 2 of 8.
- Why designs failed: of the 11 kept designs that are not HARD,
  - None needed fewer than 3 of its facts. Before it was 30 of 62, so what the change
    is aimed at did go away in this batch.
  - 5 were solved by pdr, all starts, and the run opened all five. In each, the facts are
    bounds or pin a register to a plain function of other registers in the same cycle: d0_001 three copies of a table
    entry, d0_011 three stages of one xorshift, d0_013 each row's image is the inverse of
    its bitmap, d0_010 two counts equal to two indexes. d0_009 is a 6-step chain of phases
    where each result is a function of the one before, plus one small sum of two timers. So
    three facts are needed, but each is easy to find by itself. d0_013 has 899 bits of
    state and two arrays, so size did not help.
  - 3 got no answer from the search for a run of 300 cycles that changes an output (rule 5a):
    d0_007 `out_valid`, d1_002 `stage_full`, d1_003 `out_ack_failures`. By reading the
    text, two of them can't change in 300 cycles. In d1_002 every queue place is reserved
    before a word comes in, so the staging queue is emptied each cycle and never fills. In
    d1_003 a missing acknowledgement is seen only after about 100 bits of a CAN frame at 4
    cycles a bit, some 400 cycles. In d0_007 a response needs only a search through 16
    slots, so there the reason is not clear.
  - The other 3: 2 labeled "wrong", and d2_001 stands still (18 of its 22 registers never
    change in the 30-cycle run).
  - The bigger loss is among the 19 tries that were not kept: 15 of them (6 starts, 9 steps)
    ran out of time in their own proof, 36% of the tries. Before it was 18 of 116 (16%). Of
    the 6 starts, 4 hold a queue or memory and say one long fact of every place in it, with
    the distance from the read pointer worked out inside each fact; the other 2 are read
    from tables of computed constants. All 9 steps added a store of 4 to 8 places, with 15
    to 42 facts. The change may be the cause, since it asks for "sums over several entries,
    and stored data that must match other state", but 42 tries can't show that.
  - The last 4: two steps with an invalid input rule, one that gets stuck, one patch that
    did not fit.
  - By kind of step: a sub-unit 2 hard of 8 tried, a memory 1 of 8, a second lane 2 of 5.
- Spent: $6.68, $0.16 per try, of the $12.28 it could spend. No call to GPT failed.
- Next: `tell-common-reasons` again, on a batch big enough to judge. Its share of HARD
  designs is the best so far, but it is one small batch. No new change was written, since
  five are waiting. An idea for when there is room: tell GPT that the proof must also finish
  fast (at most 4 places in a queue, a power of two, so that a pointer distance is a plain
  subtraction), aimed at the 36% that ran out of time. A second: facts that build up over
  time (a sum, a count, an order) and not only registers that are a function of others.
- Look at: d0_012 is HARD by the rules, but the scores list it as having fewer than 3
  different facts.
- For the time (Rishab, please look): this is the second batch in a row that stopped at half
  its size because of time and not money. Half a batch is planned at 75 minutes; it took 129
  in run1 and 147 here (58 for the starts, 89 for the steps), because each of the 15 proofs
  that ran out of time was tried again with a 15-minute limit. The second half then no
  longer fits before the 4-hour limit for new questions. Scoring took 64 minutes, most of
  them on one design, d1_003, with 39 facts. A change is set aside after two runs that gave
  nothing to judge it by, and this was one of them for `tell-common-reasons`. If the next try
  is cut in half too, the most promising change so far is dropped without being judged. The
  scripts are closed to the runs, so nothing was changed.

## 2026-12-31_run3
- Changed: `tell-common-reasons` again (its second batch): GPT is told the three most
  common reasons why earlier designs did not count, starting with needing fewer than 3
  facts.
- Before: the starting setup, both batches together (116 tries): 17.2% hard, 70.7% kept,
  variety 100%.
- After: 42 tries (21 starts, 21 steps): 16.7% hard (7), 50.0% kept (21), variety 100%.
  Of the starts 4 of 21 came out HARD, of the extender's steps 3 of 21. Both batches of
  the change together: 84 tries, 22.6% hard (19), 52.4% kept (44). That is the run's own
  sum, not a verdict of the script.
- Kept: no. The script set the change aside without judging it, because this is the second
  batch in a row with 42 tries, under the 60 that are needed. So it is not shown to be bad
  or good.
- Memory designs: 19 tried, 9 kept, 2 hard. By what the design really holds: with an array
  6 hard of 15 kept, without one 1 of 6.
- Why designs failed: of the 14 kept designs that are not HARD,
  - 8 were labeled "wrong" (before: 9 of 82 kept): 2 starts and 6 steps. The run read the
    label's reason for all 8 and the text of three (d1_003, d1_005, d1_006). In the 6 steps, the
    added queue changes what the parent did. d1_003 and d1_007 put a queue on a multiplier that
    always accepted, so it now refuses inputs. In d1_005 a full trace queue makes the reset
    generator skip a sample in which the clock is unstable. d1_006 changes what the output
    `outstanding` counts. d1_000 changes the recorded times, and d2_000 was grown from it
    and has the same fault. The parents of the first three have no way to say "wait".
  - 3 were solved by pdr, all starts, all opened. d0_008 has 41 bits of state and d0_009
    82, and in both the facts say that registers are copies or sums of others in the same
    cycle. d0_007 has 2457 bits and two arrays, but its property only compares two records
    of one command, one step apart.
  - 3 got no answer in their own proof when scored (d0_006, d0_010, d1_008). That proof
    took 355, 205 and 729 seconds when they were made, where the limit is 900. The scoring
    stops it at 120. So they were kept and paid for, but could hardly count.
  - None needed fewer than 3 of its facts, of the 10 that got as far as that check. In the
    first batch of the change it was none too, against 30 of 82 kept before.
  - The bigger loss is again among the 21 tries that were not kept: 17 of them (10 starts,
    7 steps) ran out of time in their own proof, 40% of the tries. In the first batch of
    the change it was 15 of 42, before it 17 of 116 by the same count. Two batches in a
    row make it likely that the change causes it, but nothing was tested to show that. Many of
    them say one fact of each of 16 or more places (a MISR bank, a thermometer decoder, a
    register file of 24, a QoS regulator with 58 facts), or a sum over every place of a
    queue. The others are mostly wide arithmetic (parity, distances, 128-bit metrics).
  - The last 4, all steps: two with an invalid input rule, one that gets stuck, one false
    fact.
  - By kind of step: a sub-unit 2 hard of 5 tried, a second lane 1 of 7, a memory 0 of 9
    (5 kept, 4 of them labeled "wrong", 1 out of time).
- Spent: $6.59, $0.16 per try, of the $14.15 it could spend. No call to GPT failed.
- Next: the next change in line. No new change was written, since four are waiting. Two
  ideas for when there is room. First, tell the extender that an added queue or memory must
  leave the parent's behaviour as it was: on a parent that can't say "wait", it may only
  watch and never hold anything up (aimed at the 6 of 10 kept steps labeled "wrong").
  Second, tell GPT that the proof must finish within 2 minutes: at most 4 places, a power
  of two, and no sum over all places (aimed at the 40% out of time and the 3 of 21 kept
  that ran out in scoring). The second could go together with `tell-common-reasons` if
  Rishab puts that back.
- For Rishab, please look:
  - This is the third batch in a row that stopped at half its size because of time and not
    money. The starts took 82 minutes and the steps 109, against 75 planned for both. 17
    proofs ran the full 15 minutes. `tell-common-reasons` was dropped for this reason
    alone, and any other change whose designs are slow to prove will be too. Either half
    batches should be judged together, or proofs should be stopped sooner.
  - A proof may take 900 seconds when a design is made but 120 when it is scored. One limit
    for both would save the time and money of designs that can't count.
  - d2_000 was grown from d1_000, which was labeled "wrong". The labels come after the
    steps, so a step taken in the same batch can still start from a wrong design.
  - d0_004 was labeled "wrong" because it stops after 2^58 batches, which no real use reaches.

## 2026-12-31_run4
- Changed: first try of `show-hard-designs`: 3 HARD starts take the place of the
  initiator's worked examples, and the extender sees 2 HARD grown designs.
- Before: the starting setup, both batches together (116 tries): 17.2% hard, 70.7% kept,
  variety 100%.
- After: 42 tries (21 starts, 21 steps): 14.3% hard (6), 78.6% kept (33), variety 100%.
  Of the starts 2 of 21 came out HARD (before: 5 of 58), of the extender's steps 4 of 21
  (before: 15 of 58).
- Kept: not judged. The batch has 42 tries, under the 60 that are needed to judge a change.
  The clock did that, not the change, so it needs another first try.
- Memory designs: 22 tried, 17 kept, 4 hard. By what the design really holds: with an array
  6 hard of 27 kept, without one 0 of 6.
- Why designs failed: of the 27 kept designs that are not HARD,
  - 12 needed fewer than 3 of their facts: 11 of the 17 kept starts and 1 step. In the
    starting setup it was 30 of 49 kept starts, so the examples did not help with what the
    change is aimed at. The run opened three. In d0_001 one count goes up while the other
    goes down, and "one is the limit minus the other" is nearly all there is to know. In
    d0_012 a threshold is stored twice, once inverted, and that one fact is enough. In
    d0_015 the 32 stored words matter, but one fact says the same of all of them at once.
    d0_001 came with 5 facts and d0_015 with 3, and each needs 1. The three examples have 6
    or 7 facts each, so GPT may copy how many facts there are and not that each is needed.
  - 9 were solved by pdr: 2 starts and 7 steps. The run opened three. d0_005 has 65-bit
    pointers, but its queue has 2 places, so there is little for them to do. d1_001 adds a
    queue of 128-bit words, but its property is still only the parent's bound on a small
    counter, and no fact is about the words. d1_006 has 33 facts, but those about its
    queue say the same thing of each place alone. None of the 7 steps grew from a HARD
    design: 3 grew from one that pdr had solved, 4 from one that needed too few facts.
  - 3 labeled "wrong": d0_011, a start, drops a result while it is paused. In d1_002 and
    d1_003 the added queue changes what the parent did (a pulse is lost, a write overtakes
    a search). run3 saw the same fault.
  - 1 stands still (d0_003, which takes 64 samples to fill a block), and 2 got no answer:
    d1_008 when one fact is left out, d2_001 in the search for a run that changes an output.
  - The 9 tries that were not kept: 6 ran out of time in their own proof (4 starts, 2
    steps), 14% of the tries, about as before the changes. The other 3 are steps: two that
    get stuck, both a second lane on d0_006, and one with an invalid input rule.
  - By kind of step: a sub-unit 3 hard of 8 tried, a memory 1 of 7, a second lane 0 of 6.
    Three of the 4 HARD steps grew from starts that needed fewer than 3 facts (d0_002,
    d0_009, d0_014), so such a start can still be worth a step.
- Spent: $5.60, $0.13 per try, of the $17.93 it could spend. No call to GPT failed.
- Next: `show-hard-designs` again, on a batch big enough to judge. What it is aimed at did
  not get better here, so it does not look strong, but 42 tries can't show that. No new
  change was written, since five are waiting. Two ideas for when there is room. First, fewer
  second lanes: over the five batches of the sprint they gave 3 HARD of 25 tried, against
  14 of 44 for a sub-unit and 10 of 46 for a memory. (Combining two designs gave 0 of 6.) Second,
  tell the extender that the new property must be about what is stored in the part it adds,
  so that the proof can't go on resting on the parent's small counter.
- For the time: the starts took 67 minutes and the steps 60, so a second part did not fit
  the old limit of 4 hours. The scripts that fit a batch to the run's time reached the
  branch at 07:27 UTC, 46 minutes after this run had planned its batch, so they were too
  late for it. Scoring took 24 minutes.

## 2026-12-31_run5
- Changed: nothing. The job was the first try of `tell-common-reasons`, but no batch was
  made: `make_batch.sh` stops with an error before its first question to GPT.
- What is broken: `synthlab/done/make_batch.py` gives the name `FIRST` two meanings. Line 52
  sets it to 32 (the starts of the first part), and line 192 sets it again to
  "each_fact_needed" (the reason told first). The second one wins, so `make_plan` (line 144)
  stops with "TypeError: slice indices must be integers". `seconds_for` (line 444) reads the
  same name and would go wrong too. It came with the scripts that fit a batch to the run's
  time (commit 11a3cf1), and main has it as well.
- It stops every run, whatever its job, until it is fixed.
- The tests did not see it because those that make a batch set `FIRST` to a number
  themselves. A test that reads it as the file leaves it would have.
- A fix that was tried on a copy outside the repository, and not put in, as the scripts are
  closed to the runs: another name for the second one, such as `SAID_FIRST`, in lines 192
  and 213. The plan is then made (32 and 10 starts) and the 68 tests of
  `tests/test_synthlab_make_batch.py` pass. No paid batch was made with it.
- Before: the starting setup, both batches together (116 tries): 17.2% hard, 70.7% kept,
  variety 100%.
- After: nothing to compare, as no batch was made.
- Kept: not judged, as no batch was made. The change is still in line.
- Memory designs: none tried, none kept, none hard.
- Why designs failed: no design was made, so there is nothing to study.
- Spent: $0. No call to GPT was made. So this run does not count against
  `tell-common-reasons`, and its job is free again.
- Next: fix the name, then the first try of `tell-common-reasons` as planned.

## 2026-12-31_run6
- Changed: first try of `common-reasons-and-quick-proofs`: GPT is told the most common
  reasons why earlier designs did not count, and is also asked for few facts whose proof
  finishes quickly.
- Before: the starting setup, both batches together (116 tries): 17.2% hard, 70.7% kept,
  variety 100%.
- After: 84 tries (42 starts, 42 steps): 38.1% hard (32), 71.4% kept (60), variety 100%.
  Of the starts 20 of 42 came out HARD (before: 5 of 58), of the extender's steps 12 of 42
  (before: 15 of 58). So the gain is in the starts; the steps did about as before.
- Kept: needs its second batch. It cleared the first of the two.
- Memory designs: `status` can't say the memory share, of the HARD or of the kept designs:
  "not known yet". The reworded question of `leans_on.py` agreed with 37 of the 47 designs
  read one by one, under the 9 in 10 it needs, so no run asks it. What is known: the HARD
  ones began as 25 kinds, the biggest family is storage blocks (41%), and at most 2 grew
  from one start; the kept ones began as 39 kinds, 37% of them storage blocks, at most 3
  from one start. Asked to be about a memory: 33 tried, 21 kept, 13 hard. By what the
  design really holds: with an array 24 hard of 43 kept, without one 8 of 17.
- Why designs failed: of the 28 kept designs that are not HARD,
  - 17 were solved by pdr (14 starts, 3 steps), now the biggest reason. The run opened
    three. In each the property is an upper limit on a small count, however wide the
    registers. In d0_001 the counts are 64 bits wide but never pass 12. In d0_016 (2068 bits)
    the property is about a 3-bit count that is copied from stage to stage, and the 128-bit
    words play no part. In d0_032 (20751 bits, the biggest one solved) it is a count of
    used lines that stays under 64, and no fact is about what the 64 lines hold. So size
    alone does not help. 9 of the 14 starts were already solved in under 6 seconds when they
    were made.
  - 5 were labeled "wrong": 1 start and 4 steps. The run read the reason for all 5 and the
    text of three. In those the added queue or lane holds up what the parent did: in d1_008 a
    full queue keeps the reset from ever being released, in d1_013 a full audit queue stops
    the sampling, in d1_014 steady traffic on the new lane shuts out the old input. In d1_003
    and in the start d0_036 something moves on while the design is paused. run3 and run4 saw
    the same fault in steps.
  - The other 6: 2 stand still (d0_024, d0_028), and 4 got no answer from a check (d0_020 and
    d0_026 in the search for a run that changes an output, d2_000 when one fact is left
    out, d1_019 because its parent's facts could not all be tried).
  - None needed fewer than 3 of its facts, of the 54 that got an answer to that. In the
    starting setup it was 30 of 82 kept.
  - Of the 24 tries that were not kept, 13 ran out of time in their own proof (3 starts, 10
    steps), 15% of the tries. With `tell-common-reasons` it was 32 of 84 (38%), in the
    starting setup 17 of 116 (15%). So the part about quick proofs did what it is meant to.
    The other 11 are all steps: 3 with facts that do not hold up in the proof, 4 whose new
    property read no register the old ones did not (3 of them grew from d0_012), 2 that
    needed no new kind of fact, and 2 that combined two designs.
  - By kind of step: a sub-unit 8 hard of 17 tried, a second lane 2 of 12, a memory 2 of 10,
    combining two designs 0 of 3. Of the 9 kept steps that grew from a design pdr had solved,
    5 came out HARD, so such a start is still worth a step.
- Spent: $12.47, $0.15 per try, of the $30.26 it could spend. All 147 calls to GPT were
  answered.
- Next: the second batch of `common-reasons-and-quick-proofs`, because it more than doubled
  the share of HARD designs, and one batch is still few tries. No new change was written,
  since six others are waiting. Two ideas for when there is room. First, tell GPT that a
  property which only limits a small count is solved by pdr at once, and that it should tie
  together values that range widely (aimed at the 17 solved by pdr). Second, tell the
  extender that what it adds may never hold up or shut out what the parent did (aimed at the
  4 steps labeled "wrong").
- Look at: d0_000 is HARD by the 60-second screening, but pdr proved it in 67 seconds when
  it was made, so it will likely fall at the final 10-minute bar. It is also the one HARD
  design that the scores list as having fewer than 3 different facts.
- For Rishab: the memory question needs another wording or another bar, or the mix can't be
  watched, and the keep rule can't use it when this change is judged on its two batches.
- For the time: the batch had its full size. Making it took 3 hours 53 minutes and scoring
  40 minutes.

## 2027-01-01_run1
- Changed: nothing. It is the day's batch of the best version, which is still the starting
  setup, to compare with.
- Before: the starting setup, its two batches together (116 tries): 17.2% hard, 70.7% kept,
  variety 100%.
- After: 60 tries (30 starts, 30 steps): 6.7% hard (4), 78.3% kept (47), variety 100%. Of
  the starts 0 of 30 came out HARD (before: 5 of 58), of the extender's steps 4 of 30
  (before: 15 of 58). The three batches together are now 176 tries: 13.6% hard (24), 73.3%
  kept.
- Kept: no, there was no change to keep. The same setup gave 15%, 21% and now 7% HARD in
  its three batches, so one batch can be far off by luck alone.
- Memory designs: `status` can't say the memory share, of the HARD or of the kept designs:
  "not known yet", as run6 explained. What is known: the 4 HARD ones began as 4 kinds, 2 of
  them storage blocks, each from another start; the kept ones began as 24 kinds, the biggest
  family is storage blocks (26%), at most 5 from one start. Asked to be about a memory: 26
  tried, 20 kept, 2 hard. By what the design really holds: with an array 4 hard of 31 kept,
  without one 0 of 16.
- Why designs failed: of the 43 kept designs that are not HARD,
  - 16 needed fewer than 3 of their facts, all of them starts: 16 of the 24 kept starts. 9
    needed one fact, 7 needed two. The run opened three. In each the property compares two
    records of the same event, and the fact that ties them is enough. In d0_002 a one-hot
    word is stored next to the word it was decoded from. In d0_011 a code is stored next to
    the measurement it came from; it came with 4 facts and needs 1. In d0_023 a 2-bit
    countdown repeats what two valid bits say, and nothing is said about the 16 stored
    128-bit samples; it also came with 4 facts and needs 1.
  - 15 were solved by pdr: 5 starts and 10 steps. The run opened three steps. In each a queue
    was added in front of or beside the parent, and the property is still about a few control
    bits or a simple limit. In d1_009 the property is the parent's, word for word: full and
    empty never both, 3 bits behind a five-entry queue of 64-bit words. In d1_011 it is the
    parent's too (a stored position does not move), and the facts are about one bit an entry.
    In d1_013 the new property is that a value just cut off at a limit is not over the limit.
    Of the 10 steps, 5 kept the parent's property and added none.
  - 8 were labeled "wrong": 2 starts and 6 steps. The run read the reason for all 8. Both
    starts (d0_010, d0_012) drop a result while they are paused. In the steps the added part
    holds up or changes what the parent did: a queue that traps the token (d1_002), a clock
    that no longer starts by itself (d1_000), a one-time signal that repeats (d1_007), one
    stalled channel that blocks the others (d1_015), a lost release pulse (d1_016). d2_001
    grew from d1_016 and has its fault.
  - The other 4 got no answer from a check: d0_018 and d1_017, grown from it, in their own
    proof, which has 120 seconds when it is scored, d2_002 with no facts, d2_000 in the
    search for a run that changes an output.
  - Of the 13 tries that were not kept, 9 ran out of time in their own proof (6 starts, 3
    steps), 15% of the tries, as in the first two batches. The other 4 are steps: one with no
    answer without its facts, one that gets stuck, one with an invalid stream rule, and one
    with a syntax error.
  - By kind of step: a sub-unit 4 hard of 17 tried, a memory 0 of 8, a second lane 0 of 5.
    Two of the 4 HARD steps grew from starts that needed too few facts (d0_007, d0_015), two
    from starts that pdr had solved (d0_008, d0_013).
- Spent: $7.82, $0.13 per try, of the $10.66 it could spend. All 109 calls to GPT were
  answered.
- Next: the second batch of `common-reasons-and-quick-proofs`. It is aimed at the biggest
  reason here, too few facts needed, which in run6 stopped no design at all. No new change
  was written, since more than 4 are waiting. Two ideas for when there is room, both seen in
  run4 or run6 too: tell the extender that the new property must be about what the added part
  stores (aimed at the 10 steps solved by pdr), and that the added part may never hold up,
  repeat or lose what the parent did (aimed at the 6 steps labeled "wrong").
- For the time: making the batch took 2 hours 46 minutes and scoring 14 minutes. The last
  steps were slow: 3 proofs ran out after 15 minutes or more.

## 2027-01-01_run2
- Changed: second try of `common-reasons-and-quick-proofs`: GPT is told the most common
  reasons why earlier designs did not count, and is also asked for few facts whose proof
  finishes quickly.
- Before: the starting setup, its three batches together (176 tries): 13.6% hard, 73.3%
  kept, variety 100%.
- After: 64 tries (32 starts, 32 steps): 34.4% hard (22), 62.5% kept (40), variety 100%. Of
  the starts 13 of 32 came out HARD (before: 5 of 88), of the extender's steps 9 of 32
  (before: 19 of 88). The change's two batches together are 148 tries: 36.5% hard (54),
  67.6% kept (100).
- Kept: no. The kept share is more than 5 points under the starting setup's (62.5% against
  73.3%). It would have passed with 44 kept designs, 4 more. HARD was far over its bar in
  both batches.
- Memory designs: `status` can't say the memory share, of the HARD or of the kept designs:
  "not known yet", as run6 of 2026-12-31 explained. What is known: the HARD ones began as 16
  kinds, the biggest family is storage blocks (41%), and at most 2 grew from one start; the
  kept ones began as 29 kinds, 42% of them storage blocks, at most 3 from one start. Asked to
  be about a memory: 31 tried, 20 kept, 11 hard. By what the design really holds: with an
  array 16 hard of 28 kept, without one 6 of 12.
- Why designs failed: 24 of the 64 tries were not kept, and of the 40 kept ones 18 are not
  HARD.
  - The kept share was lost in the steps: 29 of 32 starts were kept (before: 73 of 88), but
    only 11 of 32 steps (before: 56 of 88; in run6 21 of 42).
  - 13 tries ran out of time in their own proof, 20% of them: 3 starts and 10 steps. The
    first batch had 13 of 84, the starting setup 26 of 176 (both 15%). All 10 steps add
    something that stores words: a queue, a journal or a history. The run read the facts of
    all 10. In 9 of them the facts still go over every stored place, without a `forall`:
    either one fact is written out for each place, or one fact adds up all the stored words
    (4 words in the step on d0_014, 8 in the one on d0_020, 5 in the one on d1_001). Most had
    11 to 20 facts, but the one on d0_020 had only 5, so the number of facts alone does not
    keep a proof quick.
  - The other 11 tries are all steps: 3 in a row on d0_005 whose new property read no register
    the old ones did not, 2 whose facts do not hold up in the proof, 2 with an array as a
    port, which the tool does not read, and one each that could not be put into the parent's
    text, stands still, keeps a second copy of a register, or has an invalid stream rule.
  - 13 kept designs were solved by pdr: 12 starts and 1 step. The run opened three in full
    and read the property and facts of all 13. Mostly the property is about a small count,
    a few control bits or a state, and the stored words play no part. In d0_014 (3166 bits)
    it is about 3-bit countdowns, and the 128-bit words are not in the facts. In d0_023
    (66520 bits) it compares two counts of bundles, and no fact is about the 256 places for
    each input. In d0_022 (8653 bits) only one fixed address of 256 is watched. d1_005 grew
    from d0_012 and kept its property word for word. 7 of the 12 starts were already solved
    in under 15 seconds when they were made.
  - 4 kept designs were labeled "wrong": 3 starts and 1 step; the run read the reason for
    all 4. d0_010 and d0_011 lose a result while they are paused, the fault run1 saw in both
    of its wrong starts. d0_002 can shut out one requester forever. In the step d1_002 the
    added audit queue makes the design skip commands that its parent always took.
  - The last one, d0_021, got no answer in the search for a run that changes an output.
  - None needed fewer than 3 of its facts. That was the biggest reason in the starting setup
    (46 of 129 kept), so telling GPT about it works, as in the first batch.
  - By kind of step: a memory 5 hard of 14 tried, a sub-unit 2 of 13, a second lane 2 of 5.
- Spent: $9.39, $0.15 per try, of the $11.23 it could spend. All 107 calls to GPT were
  answered.
- Next: the change that is next in line. No new change was written, since more than 4 are
  waiting. The idea to write first when there is room: the same words for the starts only,
  with the extender as in the starting setup. In both batches together 33 of 74 starts came
  out HARD (before: 5 of 88) and 68 were kept, while of the steps 21 of 74 came out HARD
  (before: 19 of 88) and only 32 were kept, so nearly all of the gain is in the starts and
  all of the loss in the steps. It needs no change to the scripts: the words go into the
  `extra` of the initiator, in place of `common_reasons`, which speaks to both. Another idea,
  for the steps: no fact for each place of the added queue and no fact that adds up its
  words, written out or not (aimed at the 10 steps that ran out of time).
- For Rishab: this change gave 54 HARD designs in 148 tries, and the starting setup 24 in
  176. It was dropped for the kept share alone, 4 designs short in one batch of 64. With so
  few tries the kept share can be 6 points off by luck. The rule was followed as it
  stands, and the best version is still the starting setup. Whether a change that more than
  doubles HARD should fall for this is for you to say.
- For the time: making the batch took 2 hours 33 minutes and scoring 27 minutes.

## 2027-01-01_run3
- Changed: first try of `show-hard-designs`, now on a batch big enough to judge: 3 HARD
  starts take the place of the initiator's worked examples, and the extender sees 2 HARD
  grown designs.
- Before: the starting setup, its three batches together (176 tries): 13.6% hard, 73.3%
  kept, variety 100%.
- After: 64 tries (32 starts, 32 steps): 18.8% hard (12), 76.6% kept (49), variety 100%. Of
  the starts 4 of 32 came out HARD (before: 5 of 88), of the extender's steps 8 of 32
  (before: 19 of 88).
- Kept: needs its second batch. It cleared the first of the two, but only just: HARD is up
  by 5.1 points. At the old share 64 tries would have given about 9 HARD, so 12 can be luck.
- Memory designs: `status` can't say the memory share, of the HARD or of the kept designs:
  "not known yet", as run6 of 2026-12-31 explained. What is known: the HARD ones began as 10
  kinds, the biggest family is storage blocks (33%), and at most 2 grew from one start; the
  kept ones began as 30 kinds, 37% of them storage blocks, at most 3 from one start. Asked to
  be about a memory: 31 tried, 24 kept, 9 hard. By what the design really holds: with an
  array 11 hard of 39 kept, without one 1 of 10.
- Why designs failed: 15 of the 64 tries were not kept, and of the 49 kept ones 37 are not
  HARD.
  - 18 kept designs needed fewer than 3 of their facts, all of them starts: 18 of the 30 kept
    starts (before: 46 of 73). That is 60% against 63%, so the examples again did little for
    what the change is aimed at, as in run4 of 2026-12-31. The run opened three. Each keeps
    two records of the same thing, one fact ties them together, and most of what is stored
    plays no part. d0_001 (2241 bits) keeps its count of stored words twice, and the
    property is the upper limit on that count. In d0_018 (16754 bits, a table of 128 rules)
    the property says the key in the answer is the masked header, and no fact is about the
    table. In d0_024 (a cache) it says the tag in the answer is the address asked for. They
    came with 4 facts each, and need 1, 2 and 2.
  - 10 were solved by pdr: 3 starts and 7 steps. The run opened three. In each the property
    rests on a few values, however wide the data. d0_013 has 64-bit pointers, but its queue
    has 2 places. d1_011 adds a queue of 128-bit words, but the words that matter are copies
    of 8 constants. d1_013 adds a queue of 128-bit words, but its new property is about two
    owner bits beside them, and no fact is about the words. d1_015 (17698 bits) kept the
    property of its parent d0_018 word for word.
  - 6 were labeled "wrong", and the run read the reason for each. Two starts (d0_005, d0_021)
    always serve the same side first and can shut the other out forever. In d0_004, a
    start, a result is lost while the design is paused. In two steps (d1_003, d1_005) the
    added queue goes on working during a pause, and in d1_012 it holds back answers that the
    parent gave.
  - Of the last 3, two starts (d0_014, d0_023) stand still, and d2_000 got no answer in the
    search for a run that changes an output.
  - Of the 15 not kept 2 are starts and 13 are steps. 7 ran out of time in their own proof
    (2 starts, 5 steps), 11% of the tries (before: 15%). The other 8 are all steps: 3 second
    lanes in a row on d0_015 whose new property read no register the old ones did not, 2
    with an invalid stream rule, and one each that gets stuck, keeps a second copy of a
    register, or made the prover stop with an error.
  - By kind of step: a memory 6 hard of 15 tried, a sub-unit 2 of 13, a second lane 0 of 4
    (none was kept). Of the 8 HARD steps 5 grew from starts that needed too few facts, 1 from
    one that pdr had solved, and 2 from HARD starts.
- Spent: $9.81, $0.15 per try, of the $11.69 it could spend. All 124 calls to GPT were
  answered.
- Next: the second batch of `show-hard-designs`. No new change was written, since 4 or more
  are waiting. The idea to write first when there is room is for the starts, which still
  mostly need too few facts: the property must not compare two records of one event; it must
  tie what comes out to words that went in several steps earlier and were moved or changed
  on the way. Another, for the steps: the added part must stop when its parent is paused
  (aimed at d1_003 and d1_005).
- For the time: making the batch took 3 hours 55 minutes and scoring 24 minutes. The machine
  was restarted at about 04:21 UTC, in the middle of the steps. `make_batch.sh` went on where
  it had stopped. Only the proofs that were running had to start again, which is part of
  why this took longer than in run2.

## 2027-01-01_run4
- Changed: first try of `ask-for-bigger-designs`: every start is asked for at the biggest
  sizes on our list.
- Before: the starting setup, its three batches together (176 tries): 13.6% hard, 73.3%
  kept, variety 100%.
- After: 64 tries (32 starts, 32 steps): 15.6% hard (10), 73.4% kept (47), variety 100%. Of
  the starts 1 of 32 came out HARD (before: 5 of 88), of the extender's steps 9 of 32
  (before: 19 of 88).
- Kept: no. HARD is up by 2 points, under the 5 that are asked for. `status` leaves it
  waiting, because the mix is not known yet and only the mix could still keep it. The designs
  did get bigger: the median is 667 bits of state (before: 234, 246 and 360 in the three
  batches). The starts did not get harder by it: of the 15 kept starts with 300 bits or more
  1 is HARD, of the 12 smaller ones none.
- Memory designs: `status` can't say the memory share of this batch, of the HARD or of the
  kept designs: "not known yet". What is known: the HARD ones began as 7 kinds, the biggest
  family is interconnect (30%), and at most 2 grew from one start; the kept ones began as 27
  kinds, 28% of them storage blocks, at most 3 from one start. Asked to be about a memory: 25
  tried, 15 kept, 5 hard. By what the design really holds: with an array 10 hard of 33 kept,
  without one 0 of 14.
- Why designs failed: 17 of the 64 tries were not kept, and of the 47 kept ones 37 are not
  HARD.
  - 20 kept designs needed fewer than 3 of their facts: 17 of the 27 kept starts (63%, as in
    the starting setup) and 3 steps. The run opened three big ones. The size is in the stored
    words, and the property does not touch them. d0_008 (2145 bits, a queue of 64 places)
    says the count of words is not zero while the first place is taken, and needs 1 fact.
    d0_024 (8260 bits, a trace of 256 places) says a count stays at 256 or less, and needs 1:
    that it and a second count add up to 256. d0_011 (3364 bits, 96 outputs) compares two
    copies of the chosen source, and needs 2.
  - 13 were solved by pdr: 5 starts and 8 steps. The run opened three of the starts and read
    the property and facts of the steps. The starts rest on a few values: in d0_013 (394
    bits, 64-bit words) at most one request is under way, d0_006 is a sequence of 4 states,
    and d0_005 says two grants never meet. Of the 8 steps 4, all sub-units (d1_000, d1_003,
    d1_005, d1_008), kept the property of their parent word for word, with a queue put in
    front of it. Of the 9 HARD steps only 1 did.
  - The run counted that over all 10 scored batches, for the kept steps whose parent was not
    HARD. With a new property 30 of 69 came out HARD, with only the parent's 9 of 43. It holds
    for storage steps (15 of 26 against 3 of 15) and for sub-units (11 of 26 against 6 of
    26). On a HARD parent it makes no such difference (19 of 32 against 11 of 16). These are
    counts of what the extender chose to do, not a test.
  - 3 were labeled "wrong", all starts, and the run read the reason for each. d0_010 and
    d0_017 lose a response while the design is paused, the fault earlier runs saw too. In
    d0_015 an alert that comes while the history is empty blocks the design for good.
  - The last one, d0_026, ran out of time in its own proof when it was scored.
  - Of the 17 not kept 5 are starts and 12 are steps. 10 ran out of time in their own proof
    (all 5 starts, 5 steps), 16% of the tries (before: 15%). The other 7 are all steps: 3
    second lanes in a row on d0_023 whose new property read no register the old ones did not,
    2 on d0_007 with an invalid stream rule, and one each that gives up an item it should
    hold and that had too many facts (81).
  - By kind of step: a memory 5 hard of 11 tried, a sub-unit 2 of 13, a second lane 2 of 8.
- Spent: $8.80, $0.14 per try, of the $11.70 it could spend. All 114 calls to GPT were
  answered.
- Next: the change that is next in line. Size alone does not help the starts, so no more
  changes that only ask for size. `status` shows 2 untried changes waiting, so the run wrote
  one: `steps-with-an-assertion-of-their-own`. It tells the extender to give the new part
  its own assertion, about the values it holds, when the parent's property is a simple one.
  It is aimed at the 8 steps solved by pdr. It asks for no fewer memory designs: storage
  steps gain the most in the counts above.
- For Rishab: this batch was made with the starting setup, because it began before
  `common-reasons-and-quick-proofs` was put back as the best version. So it says nothing
  about bigger sizes on top of that version.
- For the time: making the batch took 2 hours 55 minutes and scoring 16 minutes.

## 2027-01-01_run5
- Changed: second try of `show-hard-designs`: 3 HARD starts take the place of the
  initiator's worked examples, and the extender sees 2 HARD grown designs. This time on top
  of `common-reasons-and-quick-proofs`, which is the best version since today.
- Before: the best version, its two batches together (148 tries): 36.5% hard, 67.6% kept,
  variety 100%.
- After: 64 tries (32 starts, 32 steps): 37.5% hard (24), 64.1% kept (41), variety 100%. Of
  the starts 16 of 32 came out HARD (before: 33 of 74), of the extender's steps 8 of 32
  (before: 21 of 74).
- Kept: no. HARD is up by 1 point, under the 5 that are asked for. The mix could not keep it
  either: the memory share of the HARD designs went from 15% to 17%, as `status` puts it. Its
  first batch (run3) was made on the starting setup and this one on the best version, so the
  two do not measure the same thing. What they say together: the examples add little, with or
  without the words about common reasons. This batch also settled `ask-for-bigger-designs`:
  not kept.
- Memory designs: 3 of the 24 HARD ones (12%) and 5 of the 41 kept ones (12%), far under 30
  to 40%. The HARD ones began as 20 kinds, the biggest family is storage blocks (33%), and at
  most 2 grew from one start; the kept ones began as 28 kinds, 32% of them storage blocks, at
  most 3 from one start. Asked to be about a memory: 27 tried, 16 kept, 8 hard.
- Why designs failed: 23 of the 64 tries were not kept, and of the 41 kept ones 17 are not
  HARD.
  - 17 tries ran out of time in their own proof, 27% of them: 4 starts and 13 steps. That is
    the biggest reason. The run read the last facts of all 13 steps. In 11 a fact is written
    out for each place of a queue or a trace, and the other 2 (on d0_007 and d0_015) add up
    many stored counts in one fact. 8 of the 13 add a memory: of the 13 storage steps only 1
    came out HARD, so this is also where memory designs are lost. The extender was told to
    aim for 16 facts or fewer, and the 13 lists have 9 to 24.
  - The run counted this over the three batches made with the words about quick proofs (run6
    of 2026-12-31, run2, this one). Steps with 10 facts or fewer: 31 tried, 3 out of time, 12
    HARD. With 11 to 15: 34 tried, 10 out of time, 10 HARD. With 16 or more: 41 tried, 20 out
    of time, 7 HARD. These are counts of what the extender chose to do, not a test.
  - 9 kept designs were solved by pdr: 8 starts and 1 step. The run read the property and
    facts of all 9, and looked at the text of three. They rest on a small range of values,
    however wide the data: d0_000 (43 bits) says that at most 8 bits are left to send, d0_006
    that at most 32 have arrived, d0_005 (582 bits) is about counts of up to 63 steps, and
    d0_010 (3506 bits) says hit and miss never come together. d0_012 and d0_018 are
    countdowns of a few steps.
  - The other 6 tries that were not kept are all steps: 3 second lanes that get stuck (2 on
    d0_008, 1 on d0_026), and one each that could not be put into the parent's text, keeps a
    second copy of a register, or has a fact that is a copy of a property.
  - 4 kept designs were labeled "wrong", and the run read the reason for each. The starts
    d0_001 and d0_011 drop a finished result when the receiver is ready during a pause, the
    fault earlier runs saw too. In the step d1_010 a full trace queue stops the sampler of
    its parent, and in d1_011 a result can wait forever for a receiver that answers late.
  - 4 kept designs got no answer: d0_026 and d1_003 ran out of time in a check of their
    facts, d2_000 in the 30-cycle run, and d0_013 in the search for a run that changes an
    output.
  - By kind of step: a memory 1 hard of 13 tried, a sub-unit 5 of 11, a second lane 2 of 8.
- Spent: $10.80, $0.17 per try, of the $14.08 it could spend. All 196 calls to GPT were
  answered.
- Next: the change that is next in line. 3 changes were waiting, so the run wrote one:
  `steps-with-ten-facts`. It asks the extender for 10 facts or fewer in all, and for running
  totals kept in registers in place of a fact for each stored place. It is aimed at the 13
  steps that ran out of time, and it asks for no fewer storages.
- For Rishab: the machine (16 GB) ran out of memory 4 times, and each time the system stopped
  one program of 12 to 14 GB. The last two, both in scoring, were yosys reading d0_013, a
  start with 64 copies of 64 words of 64 bits. The third stopped the search for a run that
  changes its output, so that design was not judged on what it is. It counts as not HARD, so
  nothing was counted by mistake. The first two came while the starts were finishing and
  during the steps (about 11:52 and 12:02 UTC), and the run could not tell which designs they
  were. They may have cost a try its proof.
- For the time: making the batch took 3 hours 45 minutes and scoring 34 minutes. The run
  asked for news of it every minute or less, more often than the 9 minutes the script waits
  by itself. That changed nothing in the batch.

## 2027-01-01_run6
- Changed: first try of `quick-proofs-for-the-starts-only`: the words about common reasons and
  quick proofs go to the initiator only, and the extender is asked as in the starting setup.
  It is tried in place of `common-reasons-and-quick-proofs`, where both get them.
- Before: the best version, its two batches together (148 tries): 36.5% hard, 67.6% kept,
  variety 100%.
- After: 64 tries (32 starts, 32 steps): 35.9% hard (23), 76.6% kept (49), variety 100%. Of
  the starts 13 of 32 came out HARD (before: 33 of 74) and 28 were kept (before: 68 of 74).
  Of the extender's steps 10 of 32 came out HARD (before: 21 of 74) and 21 were kept (before:
  32 of 74). It was 24 HARD at first: pdr solved the start d0_008 when it was asked again, so
  that claim is withdrawn.
- Kept: needs its second batch. It cleared the first: about as many HARD as the version it
  would replace (0.6 points fewer), and 9 points more designs kept. What the change is aimed at is what moved: the share of
  the steps that were kept went from 43% to 66%, about what the starting setup gives (56 of
  88). With 32 steps a part of that can be luck.
- Memory designs: 4 of the 23 HARD ones (17%) and 5 of the 49 kept ones (10%), far under 30
  to 40%. The HARD ones began as 16 kinds, the biggest family is storage blocks (65%), and at
  most 4 grew from one start; the kept ones began as 28 kinds, 47% of them storage blocks, at
  most 4 from one start. Asked to be about a memory: 27 tried, 22 kept, 14 hard.
  - So many HARD designs begin as a memory and then rest on something else. The run counted
    this over the four batches whose starts were made with the words about quick proofs (run6
    of 2026-12-31, run2, run5, this one). Of the 45 kept starts of memory kinds only 12 rest
    on the memory. In the others the property is about a phase, a countdown or items counted
    along a pipeline. The 12 came out HARD about as often (6) as the other 33 (18). These
    are small counts of what the initiator chose to do, not a test.
- Why designs failed: 15 of the 64 tries were not kept, and of the 49 kept ones 26 are not
  HARD.
  - 9 kept designs were solved by pdr: 8 starts and 1 step. That is the biggest reason among
    the kept ones. The run read the property and facts of all 9, and three in full. In those
    three only one thing is under way at a time. d0_013 (1735 bits) has a queue, but its
    property is about the request and busy bits of one transfer. d0_024 (563 bits, 64
    places) passes one pixel at a time and compares it with a copy. d0_009 compares one
    address with its copy from two steps before. d0_023 rests on counts that stop at a small
    limit, d0_014 on one table lookup. The step d1_008 kept the property of its parent d0_012,
    which pdr had solved too, word for word, with a second lane beside it. d0_008, the one found when it was asked again, compares
    tags that are copied from phase to phase.
  - 7 kept designs were labeled "wrong": 4 starts and 3 steps. The run read the reason for
    all 7, and the handshake lines of three. d0_006, d0_019 and d0_020 lose a finished result
    during a pause, and so does the step d1_003. All three starts have the same fault: the
    `ready` they give waits for the clock enable, but the `ready` they get clears the result
    even while the enable is low. In each a comment says that every register holds when
    the enable and that `ready` are both low. So GPT joins two of our rules, an enable that
    stops everything and a handshake that is idle when valid and ready are low, in a way that
    leaves a gap. Over all 12 scored batches 19 of the 26 starts labeled "wrong" have this
    fault. The others here: d0_010 can block for good when all its checkpoints are taken,
    the queue in d1_001 uses old settings, and d1_016 makes a setting of its parent do a
    second job.
  - 6 failed the rule about busy designs. d0_001, d0_025, d1_005 and d1_010 have no 30-cycle
    run that changes enough registers, and d0_027 and d1_017 got no answer in that search.
  - The last 4, all steps, ran out of time in their proof when they were scored: d1_002,
    d1_011 and d2_001 with all their facts, d2_002 with one fact left out.
  - Of the 15 not kept 4 are starts and 11 are steps. 8 ran out of time in their own proof (4
    starts, 4 steps), 12% of the tries. The other 7 are all steps: 4 second lanes, 3 of them in
    a row on d0_022, whose new property read no register the old ones did not, and one each
    whose facts do not hold up in the proof, whose new property needs no facts, or that the
    tool does not read.
  - By kind of step: a memory 1 hard of 6 tried, a sub-unit 3 of 13, a second lane 6 of 13. Of
    the 10 HARD steps 7 grew from a HARD start or step.
- Spent: $10.99, $0.17 per try, of the $14.09 it could spend. All 170 calls to GPT were
  answered.
- Next: the second batch of this change. 3 untried changes were waiting, so the run wrote one:
  `memories-whose-property-is-about-the-memory`. When the kind asked for is itself a memory,
  the property is to be about what is stored or about its pointers and counts. It is aimed
  at the mix: the memory share of the HARD designs was 25% or less in every batch, though
  enough memories are asked for. The idea to write after it, for the starts: a result counts as
  taken only while the enable is high, so the design shows `valid` only then, or has no enable
  beside a handshake. It is aimed at the 19 starts above.
- For the time: making the batch took 3 hours 29 minutes and scoring 43 minutes, longer than
  in the earlier runs. The machine was restarted at about 16:22 UTC, in the middle of the
  steps. `make_batch.sh` went on where it had stopped, with the 25 steps that were left. In
  the first minutes the run asked for news of the batch more often than the 9 minutes the
  script waits by itself. That changed nothing in the batch.

## 2027-01-02_run1
- Changed: nothing. This is the day's batch of the best version so far (the starting setup with
  `common-reasons-and-quick-proofs`), to compare with.
- Before: the same version, its two earlier batches together (148 tries): 36.5% hard, 67.6%
  kept, variety 100%.
- After: 60 tries (30 starts, 30 steps): 38.3% hard (23), 73.3% kept (44), variety 100%. Of
  the starts 11 of 30 came out HARD (before: 33 of 74) and 27 were kept. Of the extender's
  steps 12 of 30 came out HARD (before: 21 of 74) and 17 were kept (before: 32 of 74). So
  the version gives about the same again. Its three batches together: 208 tries, 37.0% hard,
  69.2% kept.
- Kept: nothing to judge.
- Memory designs: 3 of the 23 HARD ones (13%) and 4 of the 44 kept ones (9%), far under 30 to
  40%. The HARD ones began as 15 kinds, the biggest family is storage blocks (30%), and at
  most 3 grew from one start; the kept ones began as 27 kinds, 27% of them storage blocks, at
  most 3 from one start. Asked to be about a memory: 30 tried, 18 kept, 11 hard.
  - The 3 are all starts: d0_005, d0_019 and d0_022. None of the 12 HARD steps counts as a
    memory design, though 5 of them added a memory.
- Why designs failed: 16 of the 60 tries were not kept, and of the 44 kept ones 21 are not
  HARD. Two reasons are the biggest, with 12 each.
  - 12 kept designs were solved by pdr: 10 starts and 2 steps. The run looked at the property
    and facts of all 12, and read three in full. In those three little is under way at a time:
    d0_002 (59 bits) is one countdown of 8 steps, d0_024 (70 bits) one trip of 7 steps, and
    d0_011 (527 bits) a free list whose property is about two totals that change together,
    one command at a time, and not about the list. The two steps, d1_000 and d1_005, grew from
    d0_002 and d0_012, which pdr had solved too, and keep the property of their parent beside
    a new one.
  - All 10 of these starts were grown. Of the 11 steps on them 4 came out HARD (on d0_000,
    d0_004, d0_008 and d0_024). Of the 19 steps on a HARD start or step 8 did. So a start that
    pdr solves is not lost for growing. These are small counts, not a test.
  - 12 tries ran out of time in their own proof, 20% of them: 3 starts and 9 steps. The run
    read the last four facts of each. In 7 of the 9 steps (on d0_009, d0_011, d0_014, d0_016,
    d0_017, d0_025 and d1_009) those have a fact for each place of a queue, or a sum over
    all places, as earlier runs saw. The start about a queue that takes several words at once
    has the same.
  - Steps by the length of their list of facts: with 10 or fewer 7 tried, none out of time, 4
    HARD. With 11 to 15: 11 tried, 4 out of time, 5 HARD. With 16 or more: 12 tried, 5 out of
    time, 3 HARD. That is the same picture as in run5 of 2027-01-01, and again a count of
    what the extender chose, not a test.
  - The other 4 not kept are all steps: 2 that could not be put into the parent's text, one
    that needs no new kind of fact, and one that fails the check on its streams.
  - 6 kept designs were labeled "wrong", and the run read the reason for each. The starts
    d0_003 and d0_013 clear a finished result while the clock enable is low, the fault
    earlier runs saw. In the starts d0_006 and d0_020 one sender can keep another from ever
    being served. In the step d1_007 a warning can stay on after the queue is empty, and in
    d1_008 the new queue lets a control of the parent stop requests it did not stop before.
  - 2 failed the rule about busy designs. d0_023 works through 48 bits one by one before it
    stores anything, longer than the 30 cycles of the run. The other is the step d2_000.
  - The last one, d0_015 (7325 bits), ran out of time in the check without one of its facts.
  - By kind of step: a memory 5 hard of 10 tried, a sub-unit 4 of 15, a second lane 3 of 5.
- Spent: $9.60, $0.16 per try, of the $10.66 it could spend. All 153 calls to GPT were
  answered.
- Next: the second batch of `quick-proofs-for-the-starts-only`. Its first batch kept 21 of 32
  steps, and here, with the words, 17 of 30 were kept, against 32 of 74 before. So part of
  what it gained may be luck, and the second batch has to show it. 4 changes were waiting,
  so the run wrote none. Of those, `steps-with-ten-facts` is aimed at the 9 steps that ran
  out of time, and `memories-whose-property-is-about-the-memory` at the mix.
- For Rishab: two HARD designs, d0_005 and d0_019, have fewer than 3 different facts once
  names and numbers are hidden: each says the same thing for each of 4 banks, and one more
  about the total. They pass the definition as it is written.
- For the time: making the batch took 3 hours 2 minutes and scoring 32 minutes. The run looked
  at the progress of the batch about once a minute, more often than the 9 minutes the script
  waits by itself. It only read a few small files for that.

## 2027-01-02_run2
- Changed: second try of `quick-proofs-for-the-starts-only`: the words about common reasons and
  quick proofs go to the initiator only, and the extender is asked as in the starting setup.
- Before: the best version (`common-reasons-and-quick-proofs`), its three batches together (208
  tries): 37.0% hard, 69.2% kept, variety 100%.
- After: 68 tries (34 starts, 34 steps): 38.2% hard (26), 67.6% kept (46), variety 100%. Of the
  starts 16 of 34 came out HARD (before: 44 of 104) and 30 were kept (before: 95 of 104). Of the
  extender's steps 10 of 34 came out HARD (before: 33 of 104) and 16 were kept (before: 49 of
  104).
- Kept: no. It had to keep more designs than the best version, and this batch kept 1.6 points
  fewer. Both batches of the change together: 132 tries, 37.1% hard, 72.0% kept, which is 2.8
  points more kept, under the 5 that are asked for. Its first batch kept 21 of 32 steps, this one
  16 of 34, the same share as with the words (47%). So most of what the first batch gained looks
  like luck, as the entry of run1 feared. Whether the extender gets the words or not makes little
  difference that these batches can show.
- Memory designs: 3 of the 26 HARD ones (12%) and 5 of the 46 kept ones (11%), far under 30 to
  40%. The HARD ones began as 21 kinds, the biggest family is storage blocks (46%), and at most 2
  grew from one start; the kept ones began as 30 kinds, 37% of them storage blocks, at most 2 from
  one start. Asked to be about a memory: 30 tried, 19 kept, 14 hard. The 3 are the starts d0_008
  and d0_028 and the step d1_015, which grew from d0_028.
- Why designs failed: 22 of the 68 tries were not kept, and of the 46 kept ones 20 are not HARD.
  - 11 kept designs were solved by pdr: 10 starts and 1 step. That is the biggest reason. The run
    read the property and facts of all 11, and three in full. In those three one thing is under
    way at a time: d0_005 (646 bits) sends one block of 16 words and says it never offers input
    and output together, d0_026 (165 bits) is one multiplication with a countdown of 32 steps, and
    d0_009 (1157 bits) has a table of 32 masks, but its property follows from two masks that are
    cut apart when they are loaded, whatever the table holds. Of the others d0_006 only limits a
    credit, d0_024 a count of rounds, and d0_021 says that two flags are set. The step d1_000 kept
    the property of its parent d0_000, which pdr had solved too, word for word behind a queue.
  - The number of facts does not tell the solved starts from the HARD ones: 3 to 8 in both.
  - A start that pdr solves is again not lost for growing: of the 11 steps on them 5 came out HARD
    (on d0_005, d0_006, d0_020, d0_021 and d0_024). Of the 23 steps on a HARD start or step 5 did.
    These are small counts, not a test.
  - 10 tries ran out of time in their own proof, 15% of them: 4 starts and 6 steps. That is the
    second reason. The run read the facts of the 4 starts and the last five facts of each of the 6
    steps. In 5 of the 6 steps (on d0_008, d0_009, d0_015, d0_019 and d0_025) those have a fact
    for each place of a queue or table, and on d0_011 and d0_015 one fact adds up all stored
    places. On d0_019 each of them also works out a product from its parts. Of the starts, the
    register file has a fact for each of 8 places. The divider, the memory with two ports and the
    window generator have 5 to 7 short facts, so there it is not the length of the list. Two of
    the three tie a stored word or a sum to its copy, and the divider multiplies.
  - Steps by the length of their list of facts: with 10 or fewer 12 tried, 1 out of time, 4 HARD.
    With 11 to 15: 7 tried, 2 out of time, 3 HARD. With 16 or more: 15 tried, 3 out of time, 3
    HARD. That points the same way as in run5 of 2027-01-01 and run1, more weakly. It is a count
    of what the extender chose, not a test.
  - The other 12 not kept are all steps. 4 had a new property that reads no register the old one
    did not, all 4 on d0_002, a start whose own property limits a count to one. 4 described a
    stream in a way the tool does not take (3 of them because the offer reads an enable or another
    input). 2 could not be put into the parent's text, one keeps a second copy of a register, and
    one gets stuck.
  - All the steps on d0_002 failed for that one reason, and earlier batches show the same: in 7 of
    the 14 scored batches a start was tried 3 or 4 times and failed this way every time, 22 steps
    in all.
  - 6 kept designs were labeled "wrong", and the run read the reason for each. d0_018 drops a
    finished result while the clock enable is low, the fault earlier runs saw. d0_003 stops for
    good when a counter is full. d0_023 repeats its pulses when traffic stops. The steps d1_006
    and d1_011 change what their parent did, and in d1_009 a paused sender's request is taken
    more than once.
  - 3 failed the rule about busy designs: d1_014 has no 30-cycle run that changes enough
    registers, and d0_017 and d1_003 got no answer in a search.
  - By kind of step: a memory 4 hard of 11 tried, a sub-unit 4 of 15, a second lane 2 of 7, and
    the one that combines two designs was labeled "wrong".
- Spent: $10.00, $0.15 per try, of the $10.87 it could spend. All 163 calls to GPT were answered.
- Next: `memories-whose-property-is-about-the-memory`, aimed at the mix, which was at 25% or less
  in every batch. 4 changes were waiting, so the run wrote none. The idea to write after them: let
  a start wait once a step on it failed because the new property reads nothing new, or set
  `most_from_one_start` to 2. It is aimed at the 22 steps above.
- For Rishab: two HARD designs, d0_011 and d0_027, have fewer than 3 different facts once names
  and numbers are hidden: each says the same thing for each of its 4 sources or 2 banks. They pass
  the definition as it is written.
- For the time: making the batch took 3 hours 10 minutes and scoring 35 minutes. The run looked at
  the progress of the batch several times a minute, more often than the 9 minutes the script waits
  by itself. Those looks only read a few small files.

## 2027-01-02_run3
- Changed: first try of `memories-whose-property-is-about-the-memory`: when the kind asked for is
  itself a memory, the initiator is told to make the property about what is stored or about the
  storage's own pointers and counts.
- Before: the best version (`common-reasons-and-quick-proofs`), its three batches together (208
  tries): 37.0% hard, 69.2% kept, variety 100%.
- After: 60 tries (30 starts, 30 steps): 25.0% hard (15), 65.0% kept (39), variety 100%. Of the
  starts 10 of 30 came out HARD (before: 44 of 104) and 26 were kept (before: 95 of 104). Of the
  steps 5 of 30 came out HARD (before: 33 of 104) and 13 were kept (before: 49 of 104). It was 16 at
  first: pdr solved the step d1_003 when the gate asked it again, and that claim is withdrawn.
- Kept: no. HARD had to go up by 5 points and went down by 12.0. That is one batch of 60, so part
  of the drop can be luck, and 6 of its steps were lost to the fault below. Had all 6 come out
  HARD, it would be 21 of 60 (35.0%), still no gain.
- Memory designs: 3 of the 15 HARD ones (20%) and 4 of the 39 kept ones (10%), under 30 to 40%.
  The HARD ones began as 10 kinds, the biggest family is storage blocks (40%), and at most 3 grew
  from one start; the kept ones began as 26 kinds, 38% of them storage blocks, at most 4 from one
  start. Asked to be about a memory: 28 tried, 16 kept, 6 hard. The change did not do what it was
  for: of the 8 kept starts asked to be about a memory 2 rest on it (12 of 45 before). In three
  more (d0_001, d0_010, d0_015) the property is about stored words or a stack pointer, but it
  rests as much on masks, locks or a high-water mark. pdr solved 4 of these 5.
- FAULT, for Rishab: a check throws good steps away, in `extender/step_checks.py`, which is closed
  to the runs. `wrapper_regs` finds only registers declared with the word `reg`. In a design that
  declares them with `logic` it finds none, so most new assertions of steps there are refused with
  "the new property reads no register the existing ones do not already read" (P2_SAME_SUPPORT).
  - The run asked the check again for all 31 steps refused this way in the sprint: in 30 of them it
    sees no register in the whole design, and all 30 use `logic`. In 27 of the 30 the new assertion
    plainly reads a register the step added, such as `o_trace_accepted == o_trace_emitted`; the
    other 3 read wires, which the run did not trace.
  - Of the steps with an assertion of their own, 30 of 35 were refused this way where no register
    is found, and 1 of 240 where some are. 34 of the 380 kept starts are of the first sort.
  - It took 6 of the 30 steps here (d0_003 and d0_005, three times each) and 3 or 4 in each of the
    7 other batches that had any. So the 22 steps in the entry of run2 were not repeated mistakes of the extender.
    Its idea for a change (let such a start wait, or `most_from_one_start` 2) would only hide this.
  - It matters for the next job: `steps-with-an-assertion-of-their-own` asks for more of just these
    assertions, so the fault counts against it. It is best mended before that batch is judged.
  - The run changed nothing there and went on, as the batch could still be made and judged.
- Why designs failed: 21 of the 60 tries were not kept, and of the 39 kept ones 24 are not HARD.
  - 17 kept designs were solved by pdr: 10 starts and 7 steps. That is the biggest reason. The run
    read the property and facts of all but d1_003, and three starts in full. Those three handle one thing
    at a time: d0_001 (1678 bits) has one request under way, d0_010 (590 bits) one waiting write,
    and d0_017 (1646 bits) has a queue of 64 places, but its property only looks at the output word.
    Others limit a count (d0_000, d0_012) or say a flag is never set (d0_008).
  - All 6 kept steps on a start that pdr had solved were solved too. 5 of them have the old property
    word for word and no other. Of the 7 kept steps on a HARD design 5 came out HARD, one was
    labeled "wrong", and one is d1_003. Over all scored batches, kept steps on a design that pdr had solved came out
    HARD in 27 of 47 cases with a changed or added property and in 6 of 23 with the old one alone.
    That is what `steps-with-an-assertion-of-their-own` is aimed at.
  - 12 tries failed in their own proof, 4 starts and 8 steps. That is the second reason. 9 ran out of
    time with their facts, one (on d0_011) ran out of time without them, and in two (on d0_014 and
    d0_017) the facts do not hold together. The run read the facts of the 4 starts and the last five
    of each of the 8 steps. All 8 steps have a fact for each place of a queue or table, or one that
    adds up all its places. Of the starts, the interrupt stack has a fact for each of 8 levels;
    the other three have 6 to 9 facts.
  - Steps by the length of their list of facts: with 10 or fewer 7 tried, 1 failed in its proof, 1
    HARD. With 11 to 15: 9 tried, 1 failed, 2 HARD. With 16 or more: 14 tried, 6 failed, 2 HARD.
  - The other 9 not kept are steps: 6 by the fault above, one described a stream in a way the tool
    does not take, one could not be put into the parent's text, and one gets stuck.
  - 5 kept designs were labeled "wrong". Three starts (d0_004, d0_018, d0_020) drop a finished result
    while the clock enable is low. In a search by words, 53 of the 76 designs labeled "wrong" in the
    sprint have a reason that speaks of a pause or the clock enable. The run did not read them all.
  - One start (d0_011) got no answer without its facts, and d0_023 has an output that never changes.
- Spent: $9.66, $0.16 per try, of the $11.09 it could spend. All 143 calls to GPT were answered.
- Next: mend the fault, then `steps-with-an-assertion-of-their-own`, aimed at the biggest reason.
  3 changes were waiting, and they already cover the two biggest reasons, so the run wrote none. An
  idea for later: one plain rule about holding a finished result during a pause. By itself it is
  small: 9 such designs in the 208 tries of the best version, so about 4 points at the very most.
- For Rishab: two HARD designs, d0_019 and d0_022, have fewer than 3 different facts once names and
  numbers are hidden. They pass the definition as it is written.
- For the time: making the batch took 2 hours 16 minutes and scoring 16 minutes. The run looked at
  the progress of the batch several times a minute, more often than the 9 minutes the script waits by
  itself. Those looks only read a few small files.

## 2027-01-02_run4
- Changed: first try of `steps-with-an-assertion-of-their-own`: the extender is told to give the
  part it adds an assertion of its own whenever the design's existing property is a simple one.
- Before: the best version (`common-reasons-and-quick-proofs`), its three batches together (208
  tries): 37.0% hard, 69.2% kept, variety 100%.
- After: 64 tries (32 starts, 32 steps): 26.6% hard (17), 64.1% kept (41), variety 100%. Of the
  starts 11 of 32 came out HARD (before: 44 of 104) and 31 were kept (before: 95 of 104). Of the
  steps 6 of 32 came out HARD (before: 33 of 104) and 10 were kept (before: 49 of 104).
- Kept: no. HARD had to go up by 5 points and went down by 10.4. The change does not touch the
  starts, and they came out HARD less often too, so part of the drop is luck. But the steps, which
  it does touch, did not gain either.
  - The extender did what it was told. On starts that pdr had solved, 14 of 15 steps added an
    assertion (before: 28 of 41). Of those 15 steps 4 were kept and 3 came out HARD (d1_000, d1_002
    and d1_005), against 20 and 12 of 41 before. So the kept ones do come out HARD, as the change
    hoped, but far fewer are kept.
  - A likely reason: the new assertion brings more facts. 15 of the 32 steps had 16 facts or more
    (before: 36 of 104), and 9 of those 15 failed in their own proof.
- Memory designs: 3 of the 17 HARD ones (18%) and 6 of the 41 kept ones (15%), under 30 to 40%. The
  HARD ones began as 14 kinds, the biggest family is storage blocks (41%), and at most 3 grew from
  one start; the kept ones began as 31 kinds, 24% of them storage blocks, at most 4 from one start.
  Asked to be about a memory: 23 tried, 12 kept, 8 hard. The 3 are the starts d0_003, d0_004 and
  d0_024.
- Why designs failed: 23 of the 64 tries were not kept, and of the 41 kept ones 24 are not HARD. Two
  reasons are the biggest, with 13 each.
  - 13 kept designs were solved by pdr: 12 starts and the step d1_003. The run read the property of
    all 13, and three starts in full. d0_000 (88 bits) has one read under way at a time and only
    limits a count. d0_002 (738 bits) handles one sample at a time and says that two output bits are
    never both set. d0_013 (223 bits) has a queue of 16 places, but its property only compares the
    word at the head with a copy of it. Of the others, d0_025 says two flags are never both set,
    d0_027 limits two counts, and d0_011 says a flag is not set.
  - 13 tries failed in their own proof, all out of time: 1 start and 12 steps. The run read the last
    five facts of each of the 12 steps, and all facts of three of them (on d0_000, d0_006 and
    d0_024). All 12 have a fact for each place of a queue or table, or one that adds up all its
    places. The start, a branch predictor, has 3 short facts, but one adds up a table on the way.
  - Steps by the length of their list of facts: with 10 or fewer 6 tried, 1 failed in its proof, 3
    HARD. With 11 to 15: 11 tried, 2 failed, 1 HARD. With 16 or more: 15 tried, 9 failed, 2 HARD.
    That is the same picture as in earlier runs, and a count of what the extender chose, not a test.
  - The other 10 not kept are steps: 4 described a stream in a way the check does not take (on
    d0_000, d0_002 twice and d0_014), 2 could not be put into the parent's text, one does not read
    in yosys, one needs no new kind of fact, one keeps a copy of a register, and one was refused by
    the fault below.
  - 6 kept designs were labeled "wrong". The starts d0_001 and d0_022 drop a finished result during a
    pause, the fault earlier runs saw, and d0_015 ends a packet at a pause. In d0_023 a waiting frame
    may never be taken. The steps d1_008 and d2_000 change what their parent did.
  - 3 starts failed the rule about busy designs: d0_009, d0_017 and d0_018 have no 30-cycle run that
    changes enough registers. 2 more, d0_016 and d1_007, got no answer in time in the 1-step check.
  - By kind of step: a memory 2 hard of 12 tried, a sub-unit 3 of 14, a second lane 1 of 6.
- The fault of run3 (`wrapper_regs` in `extender/step_checks.py` sees no register declared with
  `logic`) is still there. It took 1 step here: the third on d0_002, whose new assertion reads
  `trace_replay`, a register the step added. 5 of the 31 kept starts are of that sort. Had that step
  come out HARD, it would be 18 of 64 (28.1%), so the fault did not decide the verdict.
- Spent: $9.94, $0.16 per try, of the $11.57 it could spend. All 148 calls to GPT were answered.
- Next: `steps-with-ten-facts`. It is aimed at the 12 steps that ran out of time, and it asks for
  running totals in place of a fact for each place, which is what all 12 had. 2 changes are waiting.
  The run wrote none: its one idea, below, overlaps with a change that is on hold.
- For Rishab: a count that may bear on `relations-for-kinds-without-a-memory`, which is on hold. In
  the 7 batches whose starts were asked with the words about quick proofs, a start with at least one
  fact that ties three or more registers together by adding or subtracting came out HARD 61 times
  and was solved by pdr 33 times. One without came out HARD 33 times and was solved 43 times.
  - It holds for designs of 300 bits or more (50 of 66 against 23 of 49), but not for smaller ones
    (11 of 28 against 10 of 27). Of the starts asked to be about a memory, 22 of 36 kept ones with
    such a fact came out HARD, and 15 of 35 without.
  - The facts were sorted by a search in their text, and it was one of 8 features the run looked at,
    so it is a hint and not a test.
- For the time: making the batch took 3 hours 26 minutes and scoring 26 minutes. The run looked at
  the progress of the batch about once a minute, more often than the 9 minutes the script waits by
  itself. Those looks only read a few small files. The second checks of the HARD designs were
  started before this entry was written, beside the study. All 17 came out the same.
