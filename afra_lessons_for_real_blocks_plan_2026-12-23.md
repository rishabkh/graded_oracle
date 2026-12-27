# Plan: using AFRA's lessons in the real-blocks work (23 Dec 2026, updated 24 Dec)

AFRA (NVIDIA + UCLA, Nov 2026) trained a 27B model to write helper facts for
big real designs. This plan takes its six lessons and fits each one into our
real-blocks work (wb2axip stuck proofs -> GPT rounds -> our model). It adds
to the benchmark work; it replaces nothing.

24 Dec: updated with the review he pasted and his "just start". The review
changed the order (new stuck proofs before the tools test, a test pool of
its own) and answered the 5 decisions (at the end).

## Where we are today

- 10 training stuck proofs (wb2axip, every expert helper removed); the 3
  test blocks move to training (decision 2), so 13.
- GPT trial (23 Dec): 7 of 10 proven, all in round 1, $2.31 in total.
- The 3 failures (axil2apb, axilupsz, wbm2axilite): every unreadable fact was
  a name with a dot reaching inside a bus checker. Found 24 Dec: our own
  instructions to GPT said such names work (true for the benchmark's tool,
  not for ours). With GPT's last readable facts the proofs close at 10, 16
  and 16 steps back; the expert's need 12, 16 and 20. Our rule needs 1.
- 13 of the 70 facts in the 7 proofs are word for word the expert's.
- 70 ZipCPU proof setups downloaded for the test pool, not yet run.

## Step 0: fixes first (done 24 Dec, free)

1. Each round is saved as soon as its answer is in, and again once checked
   (a file beside the records, `..._each_round.jsonl`). Stopping a run never
   loses paid work; a rerun goes on from the saved rounds.
2. A GPT call that waits 15 minutes is given up and tried once more (was:
   1 hour, tried 3 times). The 22 good calls on 23 Dec took 22 s to 3 min.
3. Dot names: GPT is now told that our tool cannot reach inside an instance
   (faxil.f_past_valid fails), while a name inside the module's own named
   generate block works (a proven 23 Dec answer used one); to use the
   checker values the module already has on wires, or to put a fact in the
   checker's own module. Such a name now gets a plain-words reply instead of
   the tool's message. Every round counts its names that reach inside an
   instance. Before the rule: 9 of 22 rounds (55 of 288 facts), exactly the
   9 rounds whose facts could not be read, all in the 3 failed blocks.
4. The steps-back bug is fixed (it found nothing unless the terminal had
   `LLM_PROVIDER=openai`).
5. Steps back now sets aside a fact that breaks and checks the rest again
   (the review's point 4, below in step 2).
6. The cheating holes in the main checker: closed 23 Dec by the shared fact
   rule (in every checker, the benchmark scoring included).
7. Sleep: `caffeinate -i` in front of every run command; for my runs, a
   spare tab running `caffeinate -i` (Ctrl-C ends it). Keep the lid open.

## Step 1: keep the test truly separate (lesson 5)

AFRA's rule: test designs share no modules with training problems, and no
test file is 80% or more alike to a training file, counting runs of 5 words.

- Build that check (module overlap by name or same code; 5-word likeness).
- Decision 2: the bus checkers count as part of the question, not as shared
  modules (46 of the 70 test setups use other versions of the same
  checkers). Everything else follows the strict rule.
- The 3 current test blocks (axildouble, axilsafety, axilsingle) move to
  training: they hold skidbuffer/sfifo, which sit in most training blocks.
- Run the check on the 70 ZipCPU setups and every new source. Only 6 of the
  70 use skidbuffer/sfifo.

Pass mark: a list of which test setups survive and why. Free. Small.

Done 24 Dec (`real_blocks/kept_apart.py`):
- wb2axip: axildouble, axilsafety and axilsingle moved to training (they hold
  skidbuffer and sfifo, which training blocks hold too). 13 training, 0 test.
- ZipCPU: 59 of the 70 setups kept apart. 9 out: they hold skidbuffer, sfifo
  or axilfetch, or a copy under another name (sdspi's sdfifo.v is 99% alike
  to wb2axip's sfifo.v, sdskid.v 99% alike to skidbuffer.v). 2 out: mutation
  setups, not proofs. Compared against all of wb2axip and verilog-axi, since
  step 4a may train on any of them. Log:
  `extender/logs/zipcpu_test_pool_kept_apart_from_wb2axip_and_verilog_axi_2026-12-24.jsonl`.

## Step 1b: build the test pool (new, from the review)

Step 5's pass mark (7 points better) needs about 100 test proofs to tell a
real gain from luck. So turning the ZipCPU setups into stuck proofs is its
own step, finished before step 5.

- Move the expert-proof runner from my scratch folder into `real_blocks/`,
  make it work beyond wb2axip, and run it on the setups step 1 keeps: which
  pass, how long, which become stuck once the expert's helpers are removed.
- Label the pool a same-author test (ZipCPU wrote wb2axip too).

Free (laptop). Medium.

Run 24 Dec: the runner is `real_blocks/author_proofs.py`. 52 of the 59 kept
setups pass as shipped (10 minutes in all). 6 stop at once because the zipcpu
repo does not include ZipCPU's AXI bus checkers (faxi_master.v,
faxil_master.v; the author keeps them in wb2axip): axidcache, axiicache,
axilops, axilpipe, axiops, axipipe, which could be rescued by copying the
checker in. pipefetch fails as shipped. Stuck versions: the 48 quick setups
are running (about 5 hours); the 4 big ones (sdspi 508 checks, zipcore 1028,
rxuartlite at 10 minutes a proof, zipdma_mm2s) need about 23 more hours on
the laptop, so they wait (cluster, or a free night).

24 Dec, afternoon: the first run of the 48 was wasted by my bug. It was
given a short work-folder path, and every run with a changed file failed in
0.1 s, so every check came out "unclear". Fixed, with a test; that log is
kept aside as
`stuck_proofs_from_zipcpu_test_pool_broken_by_a_short_work_path_every_check_unclear_2026-12-24.jsonl`.
The rerun started at 16:45 (about 5 hours with the laptop awake and the lid
open: the sleep log shows it slept 16:05-16:39 with the lid shut).

## Step 2: partial credit (lesson 2)

- Steps back with the Houdini method (built 24 Dec): at each number of steps,
  a fact that breaks is set aside and the rest are checked again. Adding a
  fact can then never make the count worse. A fact false from reset is out
  for good.
- After a round that does not prove, tell GPT: "with your facts the proof
  needs 10 steps back (goal: 1); set aside: fact 3 (false at step 4), fact 7
  (breaks one step later even at 10 steps back)".
- Not seconds, as first written: each set-aside is one more check. Capped at
  60 checks a block. Time it on the 3 failed blocks before feeding it to GPT
  every round.
- A score for each block: 1 if proven at 1 step back; otherwise the share of
  the gap closed between "no facts" and "1 step" ("more than 24" counts as
  25); false facts cost a penalty.
- Paid check: rerun only the 3 failed blocks with the dot-name rule and the
  progress numbers. About $2 (at most about $7). Your OK first.

Pass mark: at least 1 of the 3 reaches 1 step, or all three need fewer steps
than now (10, 16, 16). Small build.

Built 24 Dec (moved before 4a: small, and it leads to the nearest small win).
Timing first: the count on the 3 failed blocks took 39 seconds in all (10,
16 and 16 steps back, as on 23 Dec; the expert's 12, 16 and 20). So it now
runs inside the rounds: once with no facts, then after each round whose facts
were checked without a proof, and the next round is told the number and the
facts set aside. A fact the count finds false joins the "shown false" list.
Each block's record has its partial credit (false facts cost 0.1 each). The
paid check is priced: likely about $1.50 (about $2.50 if every round is
used), at most $6.70. Waiting for your OK.

## Step 4a: new stuck proofs, the free half (moved before step 3)

The tools test in step 3 needs 30-40 hard problems: with 30, a doubling shows
up 84 times in 100; with 40, 94 in 100; a smaller gain needs about 100.

- Count each block once toward the 120 (other sizes of the same block are
  nearly the same problem).
- verilog-axi blocks with ZipCPU's bus checkers attached: first a short run
  from reset on each pairing, to check the pairing makes sense.
- The other passing wb2axip setups, once each.
- Memory check (the 13 copied facts): before any big GPT run, try GPT on
  about 10 new verilog-axi pairings. If it solves those as well as wb2axip,
  it is solving, not remembering.

Free. Medium.

Run 24 Dec: none of the pairings is usable. The tool is
`real_blocks/bus_checker_pairings.py` (23 tests). It tried 13 pairings: 9
verilog-axi blocks, plus 4 like them from two other downloaded repos (Alex
Forencich's verilog-i2c, ultraembedded's cores), to reach the review's
"about 10". Log: `extender/logs/stuck_proofs_from_bus_checker_pairings_2026-12-24.jsonl`.
- 5 keep every bus rule, but pdr proves them alone in under 30 s, so they
  are not hard: axil_reg_if, the widening axil_adapter, the 2x2
  axil_interconnect, axil_cdc, i2c_slave_axil_master.
- 6 break ZipCPU's rule "no write answer unless a write is waiting" 4 to 7
  steps from reset: axil_ram, axil_dp_ram, i2c_master_axil, irq_ctrl,
  spi_lite, and the 2x2 axil_crossbar (only for an address no master
  has). The two authors read the bus rules differently: these blocks
  accept a write and answer it in the same clock cycle (axil_ram.v lines
  120-123), and ZipCPU counts a write as waiting only from the next cycle.
- 1 breaks "the read answer holds still while it waits" at step 7: the
  narrowing axil_adapter. This looks like a real bug in verilog-axi.
- 1 (axil_register, a pass-through) keeps the rules for 20 steps, but pdr
  finds them broken at step 32-35. ZipCPU's checkers can count only 14
  waiting requests and require the block to stop taking requests then; a
  pass-through never stops. It still breaks (step 31) when the far side
  must answer within 4 cycles, because write data can come before its
  address.
- My mistake, fixed with a test: the keep rule first counted "pdr finds a
  broken run" as hard, so the first log kept axil_register. That log is kept
  aside as `stuck_proofs_from_bus_checker_pairings_before_pdr_failures_were_dropped_2026-12-24.jsonl`.

The wb2axip blocks that never passed: wbxbar's author proof passes once
its size settings are split (the 21 Dec fix): its first size, 4 masters by
8 slaves, in 93 s. Its stuck-proof study is queued to start by itself when
the 48 ZipCPU blocks finish (so the two runs do not slow each other past
their time limits). axilxbar's proof now runs, but every one of its 6 sizes
fails at the first step (faxil_master.v:349-350), so it stays out. Log:
`extender/logs/author_proofs_wb2axip_crossbars_with_size_settings_split_2026-12-24.jsonl`.

So the hard training problems are still wb2axip's 13, perhaps 14 with
wbxbar: far short of the 30-40 step 3 needs. Where more come from is his
call.

## Step 3: tools in the solving loop (lesson 1)

AFRA's same GPT model finished about twice as many proofs with good tools as
with a general coding agent. Today our GPT gets one long prompt per round.

- Our GPT caller cannot let GPT call tools yet; that comes first.
- Five tools, each a small wrapper around checks we already run:
  1. Where it broke: the failing check, and the value of any signal GPT asks
     for at each step of the failing example.
  2. What drives this signal: the lines that set it and the signals they read.
  3. Can this happen from reset: a short run from reset (up to N steps).
  4. Try a fact: is it false from reset, and does it still hold one step later?
  5. The long failing chain: the failing example at N steps back.
- A limit on tool calls per round (about 20); the 5-round limit stays.
- Every tool call and answer is saved: these are the worked solutions we
  train on.
- A/B test on 30-40 hard problems from step 4a, rounds only vs rounds plus
  tools. Priced from a 2-problem dry run first.
- Decision 1: our own model is trained and run with the same tools, and we
  always also report its plain one-try benchmark score.

Pass mark: clearly more proofs with tools at a cost per solved block we
accept. About $10-20 (firmed up by the dry run). Medium build.

## Step 4b: enough worked solutions, the paid half (lesson 4)

AFRA trained on 346 worked solutions from 124 problems and that was enough.

- Target: about 120 stuck proofs, 2-3 solved runs each (about 300 solutions).
- Decision 3: a 10-problem pilot first; then you decide on the full run with
  real costs in hand.
- Keep only runs our check proves, plus the best partial runs to continue.
- Decision 5 (the copied facts): keep answers whose copied facts are short
  and obvious; leave out answers whose copied facts are long or oddly
  specific (the 28 Oct rule).

## Step 5: learn from worked solutions, then practise (lesson 3)

- Train our model on the whole worked solution (each round's question, its
  tool calls and answers, the checker's replies, the final facts). Only runs
  our check proved.
- Deciding comparison: best set alone vs best set plus worked solutions, two
  trainings each (seeds 0-1). Scored on the test pool (1-step score and
  partial credit) and on the benchmark.
- On test blocks, count how many of our model's facts are word for word the
  expert's, before and after training.
- Pass mark: at least 7 points better on the test pool; benchmark down by no
  more than 0.5. Before using the 0.5 bar, measure how much the benchmark
  score moves between seeds.
- Then practice: our model runs the same loop with the same tools on stuck
  proofs; we keep what the checker confirms, then train again.

Cluster GPUs. No GPT money.

## Step 6: a second opinion on design labels (lesson 6)

- Run Claude Opus 5.5 (already the labeler's default) on the 340 pilot
  designs I hand-checked (72 really wrong, 13 false alarms), and compare with
  GPT's labels.
- My hand-check leaned on a Claude model, so a person checks about 20 of the
  cases where the two labelers disagree.
- Decision 4: worth getting an Anthropic key. About $15-30.

Independent of everything else; runs whenever a key is ready. Small.

## What we do not copy

- Trackers that change the design: our fact rule forbids them on purpose.
- Jasper or any paid tool: staying open is what sets us apart.

## His answers (24 Dec, from the review, "just start")

1. Tools: yes, and always also report the plain one-try benchmark score.
2. Test rule: strict, with the bus checkers counted as part of the question;
   the 3 current test blocks move to training.
3. Money: the 10-problem pilot first, then the full run on real costs.
4. Anthropic key: worth getting ($15-30).
5. The 13 copied facts: sort them (short and obvious stays; long or oddly
   specific goes).

## Order and money

0 (done) -> 1 (done) -> 1b -> 4a -> 2 (plus a $2 run) -> 3 (2-problem dry
run, then $10-20) -> 4b pilot of 10 -> 4b full (your OK on real costs) -> 5.
Step 6 any time.

Free runs that can go now: the new steps-back measure on the 3 failed blocks
(how long it takes decides how step 2 feeds it to GPT), and the 59 kept
ZipCPU setups run as shipped (step 1b, `real_blocks/author_proofs.py`).
(Both done 24 Dec; step 2 built before 4a, see step 2.)
