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

## 2026-12-30_run1
- Changed: nothing. This is the first of the two batches of the starting setup.
- Before: no batch of the sprint to compare with. The mid-November tries, as a guide only: hard 8.7%, kept 76%, variety 93%.
- After: hard 9.0% (6 of 67 tries), kept 83.6% (56 of 67), variety 100%. The starts gave 2 HARD of 42 tried (5%), the extender's steps 4 of 25 (16%): adding a sub-unit 2 of 10, adding a memory 2 of 11, adding a second lane none of 4. These shares are close to November's.
- Kept: nothing to judge, a baseline changes nothing.
- Memory designs: 28 tried, 20 kept, 3 hard.
- Why designs failed: (1) Fewer than 3 facts needed: 25 of the 50 kept designs that are not HARD, all of them starts (14 need one fact, 11 need two). No kept step by the extender failed this way. Opened `d0_004`, `d0_010` and `d0_022`: in each the property compares two records of the same event (a duplicate state machine, a shadow of the decoded word, a timer beside its valid bit), so one fact saying that the two records agree is enough. `d0_004` gives 10 facts and needs one. The wide data words do not touch the property. (2) pdr solves it: 13 (8 starts, 5 steps). Opened `d0_007`, `d0_016` and `d0_029`: the property rests on a little control state (a deadline of at most 3 steps, a sweep of 32 steps, 8-bit masks), whatever the width of the data beside it. Also: 7 failed "busy". Four of them come from `d0_003` or its children, which failed "busy" itself, so steps on such a parent mostly inherit the failure. The other 3 are `d0_003` and two steps whose 30-cycle run gave no answer (`d1_003`, `d1_014`: sby ended with 8). 5 were labeled "wrong".
- Size: none of the 13 kept designs with 1000 or more bits of state was HARD, none of the 13 under 100 bits, but 6 of the 30 in between. Few designs, but bits in data that the property never reads do not seem to help.
- Spent: $9.81, or $0.15 per try. The money ran out after 25 of the 42 steps, so this batch has more starts than steps, and starts come out HARD less often. Compare batches with that in mind.
- Next: the second baseline batch, then `tell-common-reasons`, because it is aimed at the biggest reason (fewer than 3 facts needed). No new change was written: 5 are waiting already.
