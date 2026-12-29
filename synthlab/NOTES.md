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
