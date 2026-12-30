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

## 2026-12-30_run2
- Changed: nothing. This is the second of the two batches of the starting setup.
- Before: the first baseline batch (run1): hard 9.0% (6 of 67 tries), kept 83.6%, variety 100%.
- After: hard 0% (0 of 38 tries), kept 68.4% (26 of 38), variety 100%. Both baselines together: 105 tries, hard 5.7%, kept 78.1%, variety 100%. If the true share were run1's 9%, a batch of 38 would have none about 3 times in 100, so this may be bad luck, but the batch is also small and unusual (see Broken).
- Kept: nothing to judge, a baseline changes nothing.
- Memory designs: 19 tried, 11 kept, 0 hard.
- Why designs failed: (1) Fewer than 3 facts needed: 12 of the 26 kept (11 starts, 1 step; 7 need one fact, 5 need two). Opened `d0_001`, `d0_008` and `d0_011`: the design gives 3 to 7 facts, but the property compares two records of the same thing (a window flag and the selected source, a full and an empty count, a remaining count and an active flag), so one fact tying them together is enough. Same picture as run1. (2) pdr solves it: 12 (5 starts, 7 steps). Opened `d0_004`, `d0_014` and `d1_008`: `d0_004` is a fixed cycle of 6 phases with 20 bits of state; `d0_014` and its child `d1_008` say that a countdown of 4 never runs out, eight separate copies of one small argument, with 32-bit data the property does not need. pdr took under 2 s on all 5 starts, but 8, 6 and 32 s on the steps `d1_003`, `d1_008` and `d1_001`, and `d1_005` passed the 60 s and fell only to the third starting number (16 s). So a step does make a design harder, but one step on an easy start is mostly not enough. The other 2 were labeled "wrong".
- Not kept: 12 tries. Starts: 3 ran out of time in the proof with facts, 1 got no verdict (prove ended with 16). Steps: 4 added a property that reads no new register, 3 described a stream in a form the check refuses, 1 ran out of time.
- Broken: calls to OpenAI are cut off after 5 minutes. 13 of this run's 80 calls got no answer; wherever the same question was asked again, that was 305 to 361 s later (300 s and the script's wait of 5, 20 or 60 s). No answered call took over 295 s, here or in run1, though the script allows 1200 s. An unanswered call stays counted at its most, so these took $5.48 of the $9.82. That is why the batch stopped at 38 of 84 tries, before its second half. Run1 lost 5 calls and $2.14 the same way. What cuts them is not known: the error is not written down, and the machine's own network log shows no failure. It may also remove the longest answers, which could be the bigger designs; not checked. The scripts are closed to a run, so nothing was changed. For Rishab: asking with streaming, or in OpenAI's background mode, may get past a 5-minute limit, and writing the error into the spend log would show the cause.
- Spent: $9.82 as counted, or $0.26 per try. The answered calls cost $4.34, or $0.11 per try; whether the 13 others were billed only OpenAI's usage page can say.
- Next: `tell-common-reasons`, because fewer than 3 facts needed is the biggest reason in both baselines. But a batch under 60 tries is not judged, so while calls are cut off at 5 minutes a change's batch may come out too small to count. Best to fix that first.

## 2026-12-30_run3
- Changed: first try of `tell-common-reasons`: GPT is told the most common reasons designs failed to count, starting with needing fewer than 3 facts.
- Before: the starting setup, both baselines together: 105 tries, hard 5.7%, kept 78.1%, variety 100%.
- After: 10 tries, 2 hard (20%), 5 kept (50%), variety 100%. All 10 are starts; the money was gone before any step by the extender. Ten tries say almost nothing about these shares.
- Kept: no verdict. The batch is far under the 60 tries a judgement needs, so the change is still waiting for a real first try.
- Memory designs: 5 tried, 2 kept, 0 hard.
- Why designs failed: only 3 kept designs were not HARD, so all 3 were opened. (1) pdr solves it: 2, both in under 0.1 s. `d0_000` (a return stack; the property bounds its depth) and `d0_004` (a replacement unit with 2 ways; the property bounds the pending count by 2) state a small bound on one counter, and the wide data beside it does not matter. They need 5 and 3 facts, so needing enough facts does not by itself stop pdr. (2) Not busy: 1. `d0_002` splits a 64-bit cycle count and its copies into high and low halves; the high halves cannot change in 30 cycles. The aimed-at reason, fewer than 3 facts needed, did not occur: 0 of 5 kept, against 37 of 82 in the baselines. That is the right direction, but the batch is too small to trust.
- Not kept: 5 tries. 4 ran out of time in the proof with facts, also with the 900 s limit; the 4 opened have heavy arithmetic or wide compares in the facts (a 128-bit CAM with 24 entries, a multiplier, a sum over 64 ticket counts, `%` on 32-bit pointers). 1 got no answer from OpenAI.
- Broken, and worse than in run2: calls to OpenAI are cut off after 5 minutes. 22 of the 31 calls for designs got no answer. An unanswered call stays counted at its most, so they took $9.17 of the $10.25 and stopped the batch at 10 of 84 tries. New here: the error is `InternalServerError: upstream request failed`. The one start that used up its retries failed after 1207 s, which fits 4 tries of about 300 s. All 9 answered calls took 300 s or less. The calls do not stream, so nothing is sent until the whole answer is ready; something on the way seems to drop a request that is silent for 5 minutes, but what does so is not proven. The scripts are closed to a run, so nothing was changed.
- For Rishab: until this is fixed, each run is likely to spend its share on lost calls and give a batch too small to judge. It may be best to pause the schedule. Asking with streaming in `_call_openai` (`llm_client.py`), or in OpenAI's background mode, may get past the limit. OpenAI's usage page can say whether the lost calls were billed.
- Spent: $10.25 as counted, or $1.03 per try. The answered calls cost $1.08, or $0.11 per try.
- Next: fix the 5-minute cut-off, then `tell-common-reasons` again with a full batch, because its aimed-at reason was absent here. No new change was written: 5 are waiting already.
