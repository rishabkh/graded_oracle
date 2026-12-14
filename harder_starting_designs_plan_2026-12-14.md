# Harder starting designs: implementation plan (14 Dec 2026)

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the designs that the initiator and the extender produce harder for our best solving model. Measure hardness with readings we trust, and spend money only where the measurements say it pays.

**Architecture:** Every design gets two hardness readings:
- the automatic prover alone (abc pdr, 120 s, no facts): cheap, and comes out of the checker;
- our best model's own tries (8 per design): free GPU time.

Small new tools fill in missing readings, run the tries, and join everything into one table per design. The table applies decision rules written down before the data comes in. The initiator gets a fixed seed and settable pool files (rule types, worked examples). The training-set tools learn to weight hard designs. Paid runs (steps 6 and 7) come only after the free readings and tests.

**Tech Stack:**
- Python 3.12 in `venv/`, with pytest.
- yosys, sby, yices and abc from the oss-cad-suite bundle (`hwtools`); iverilog.
- Qwen2.5-Coder-32B fine-tunes, served with vLLM on the FASRC cluster.
- GPT-6.1 Sol through `llm_client.py` (`LLM_PROVIDER=openai`).

**Spec:** Part 1 of this file: the 13 Dec plan, as changed by the review Rishab pasted on 14 Dec. Background is in `README_SOFAR.md` Part XII, which is git-ignored and lives on the laptop only.

All paths are relative to `~/Desktop/HarvardResearch/graded_oracle` unless they start with `~`.

## Global Constraints

- **Do not commit.** Never run `git commit`, amend, rebase or merge. Never add a Co-Authored-By or any Claude/AI trailer. When code must reach the cluster, stop and give Rishab one `git add -A` plus a short, plain, past-tense message, bundling everything pending. Any "Commit" step a skill suggests is replaced by this rule.
- **Ask before you run.** Rishab says an explicit yes before any run, paid or free, other than the unit tests in this plan. A question from him ("can we ...?") is not a yes.
  - Paid runs go in Rishab's terminal, never yours.
  - Before you start or stop anything long, say in one line what starts or stops and who runs it.
- **Cost estimate before every paid command.** Price it from the call logs, never from guesses. There is no dollar limit in the terminal, and nothing cancels a run over spending.
  - This whole plan passes $100: about $104 batched, or about $151 direct.
  - Every paid command keeps a count limit (`--n`, `--max-calls`).
- **API keys stay out of files and commands.** Never write a key or a key placeholder into a file or a command. Rishab exports the key himself and checks it with `echo ${OPENAI_API_KEY:0:7}`. Paid commands set `export LLM_PROVIDER=openai`.
- **Commands for his Mac terminal** start with `cd ~/Desktop/HarvardResearch/graded_oracle`, then `hwtools` when sby, yosys or yices are needed. Then use `venv/bin/python ...`, never `python3`: the bundle's python3 has no openai package. Long runs get `caffeinate -i` in front.
  - Tell him: charger in, lid open. A closed lid or empty battery sleeps the laptop even under caffeinate.
  - Give the expected finish time with every long command.
- **Tests first, and in the plain shell.**
  - Full suite: `venv/bin/python -m pytest -q -p no:cacheprovider` in the plain shell, without `hwtools`. It takes about 4-5 minutes; it had 2,001 passed and 122 skipped on 16 Nov.
  - Tests that need sby or yices skip when the tool is not on PATH. Run those by name after `hwtools`.
  - Known: under `hwtools`, `test_the_second_property_check_keeps_its_whole_result` fails because of its own fake. Ignore it there.
- **Spinners.** Every script that runs more than a few seconds shows the shared spinner. Reuse `extender/distractor.py` `Spinner` (extender, training) or `initiator/run.py` `Spinner` (initiator); never write a new copy. Print lines with `say()`. The spinner is silent when stderr is not a terminal. In tests, set `Spinner.quiet` as the existing tests do.
- **Never edit the frozen copy** `~/Desktop/HarvardResearch/generator_as_of_2026-10-09` (commit 4ec215a).
- **Training designs come only from the initiator and the extender.**
  - Worked examples shown in the question are not training designs. Even so, nothing from the 100 held-out kinds (`initiator/logs/kinds_unseen_100_even_2026-10-12.txt`) may appear in kinds lists, examples or training files.
  - Never open the benchmark (`~/Desktop/HarvardResearch/large_lemma_miners`) while building data or examples.
  - Every weight in this plan is justified from our own pilot, never from the test.
- **Never write over a data file** (corpora, labels, training files, logs of runs). New tools refuse an existing output path. A resumable log is appended to, never rewritten.
- **Names describe the thing, plus a date.** Never use v2 or v5 in file, test or log names. Describe data by what it holds, who made it, how many, and its path. Name models by their training data and folder; never call them A or B. Say "the initiator" and "the extender".
- **Never `grep -r`** over `~/Desktop/HarvardResearch` as a whole.
- **Batching.** Batch only one-round jobs nobody is waiting on. For initiator starts, use `--batch --workers N` with N equal to the number of tries. The extender always runs direct, with `--workers` equal to cores - 2 (6 on the laptop).
- **Training.** Each new training set is trained twice (seeds 0 and 1) and scored 3 passes, using the GPU lines in `README_SOFAR.md` ("Getting GPUs").
  - Training: `--partition=seas_gpu,gpu,gpu_requeue --gres=gpu:nvidia_a100-sxm4-80gb:2 --requeue`.
  - Scoring: `--partition=seas_gpu,gpu --gres=gpu:nvidia_a100-sxm4-80gb:2`.
- **Labels after the 16 Nov hand check.** The 13 false alarms count as not wrong. The 14 borderline designs count as wrong (Task A6).
- **Don't edit `README_SOFAR.md`** unless Rishab asks. Write nothing for Prof. Amin.
- **Talking to Rishab:** plain words, short, no jargon.

## Review Focus

These are the failure modes most likely to bite, each pinned by a test in the task that owns it:

1. **A stopped long run started again.** It must not redo finished work or count a try twice. Tests: A2 `test_log_resume_skips_done_ids`, A3 `test_resume_skips_done_pairs`.
2. **A prover run that fails for a reason other than undefined bits** (a parse error, a crash). It must stay `error` (unmeasured). It must never become `timed_out`, because that would count it as hard. Test: A2 `test_other_errors_stay_errors`.
3. **A kept-out design leaking into a training arm** through its kind or its lineage. Grown designs share their parent's kind, and the pilot used each kind twice. Test: A5 `test_split_keeps_groups_apart`.
4. **The served model is not the judge.** Both the base model and every fine-tune are served under the alias `llm`. Test: A3 `test_refuses_other_served_model`.
5. **`--even-seeds` flattens a weighted pool file**, or a pool file is silently ignored. Test: A7 `test_patterns_file_weights_kept_with_even`.

---

# Part 1 - What this plan implements, and why

## 1.1 What "hard" means (settled 14 Dec)

Rishab: **hard means a design our best model can't solve.** The prover's reading is the free early sign.

- **The judge** is our best model: the seed-2 model trained on the 869-pair set `extender/sft_train_good_weak_open_source_unlabeled_not_wrong_remaining_good_weak_2026-11-05.jsonl`. That set scored 4.11 hard and 13.56 easy per pass. Its folder on the cluster is the seed-2 line of that set in `runs/cleaned_sets_2026-11-05.txt`.
  - The same judge makes every hardness reading in this plan.
  - A newly trained model never judges.
- **A sound design** passed our checker, and its label is good or weak (hand-check rules in A6).
- **Our model's tries:** 8 tries per sound design.
  - k is the number of tries solved. Solved means the model's facts plus the property are proven by our checker at the initiator's acceptance settings: k-induction depth 20, 300 s, pdr 120 s, cover depth "auto" (`initiator/run.py` `GRADE_KWARGS`).
  - The model gets the exact question it was trained on (`initiator/solver_baseline.py` `SOLVER_PROMPT`), at the server's default temperature, as in scoring.
  - Classes: **never** is k = 0; **almost** is k = 1-2 (STP's "at most a quarter of tries"); **easy** is k = 3 or more.
  - **Model-hard** means never or almost.
- **The prover reading** (`metrics.engine_alone`) is proved, timed_out, or unmeasured (not_tried, error or missing). **Prover-hard** means timed_out.

## 1.2 The facts this plan starts from (recounted 14 Dec, read-only)

The data:
- Pilot designs: `extender/corpus_initiator_pilot_300_and_grown_2026-11-14.jsonl`. It holds 340 rows: 254 starts (`p0_*`) and 86 grown designs.
- Labels: `extender/labels_initiator_pilot_300_and_grown_2026-11-14.jsonl`, plus the hand-check rule.
- Initiator log: `initiator/logs/initiator_pilot_300_before_big_run_2026-11-14.jsonl`, with 300 tries. "Even" draws: each rule type 50 tries, each example 75.

**Starts.** 201 are sound.
- The prover proved 143 alone and timed out on 26.
- **32 are unmeasured:** 27 not_tried, where k-induction without facts ran into its 300 s limit first, so pdr never ran; and 5 error, where abc refused undefined bits with "Design contains 'x' or 'z' bits. Use 'setundef'".
- The 13 Dec plan counted all 32 as hard. Until they are measured, the rate is somewhere between 26 and 58 per 300 tries (8.7-19.3 per 100).

Per try, counting sound designs:

| pick | tries | prover-hard (measured) | unmeasured | proved alone |
|---|---|---|---|---|
| Universality ("a relation between registers holds in every state") | 50 | 11 | 8 | 17 |
| Precedence | 50 | 5 | 6 | 21 |
| Bounded Response | 50 | 4 | 2 | 28 |
| Bounded Existence | 50 | 3 | 7 | 21 |
| Absence | 50 | 2 | 5 | 26 |
| Chain Precedence | 50 | 1 | 4 | 30 |
| array trait | 40 | 5 | 9 | 6 |
| no array trait | 260 | 21 | 23 | 137 |
| example B_onehot | 75 | 10 | 13 | 32 |
| example A_fifo | 75 | 8 | 4 | 33 |
| example C_kitest | 75 | 6 | 5 | 42 |
| example D_timer64 | 75 | 2 | 10 | 36 |

What the table says:
- **Universality's lead holds** on measured readings alone: 11 against 1-5 of 50.
- **The array lead and the one-hot lead come mostly from unmeasured designs.**
  - Arrays on measured readings: 5 of 40 against 21 of 260 per try. An array try also costs about 1.7 times as much ($0.124 against $0.072 a design, direct, 8 Nov trial). Per dollar, arrays are no better.
  - One-hot on measured readings: 10, against 8, 6 and 2 for the other examples.
  - So the review is right to wait. "What the example contains matters" is not shown yet either.
- **Grown designs.**
  - 53 grown designs are sound: 36 timed_out, 15 unmeasured, 2 proved.
  - From sound parents, 119 grow steps gave 35 measured-hard sound designs: 0.29 a step, or 0.42 if the 15 unmeasured are hard.
  - **All 150 steps grew from prover-hard parents,** so nobody knows yet whether growing makes an easy design hard.
- **i_ce** is in 152 of the 254 passing pilot starts. It is in 0 of the 148 open-source designs.
- **The open-source seeded designs** (`extender/corpus_open_source_seeded_2026-10-28.jsonl`): 148 designs, median 246 lines, median 1 fact. **None has a prover reading** (all not_tried).

Prices from the pilot:
- A start costs $0.043 a try batched, $0.086 direct.
- A grow step costs $0.123, direct.
- A label costs about $0.009.
- A sound, prover-hard start costs $0.22-0.49 batched or $0.45-0.99 direct. The range is the 32 unmeasured designs.
- A sound hard grown design costs $0.29-0.42.

## 1.3 What the review changed (all adopted)

1. **Readings first.** Step 3 (free) runs before decisions 2, 3 and 6 are locked and before the new examples are picked.
2. **New examples.**
   - Chosen for what they show: facts that relate two or more registers, as one-hot does. Not chosen for size.
   - None contains `i_ce`. Some come from the 148 open-source seeded designs (real modules).
   - Every generated design is checked for copying the 12 examples.
   - Mostly human-written code, as in Self-Instruct, where each prompt held 6 human-written examples and 2 of the model's own. Checked: arXiv 2212.10560, which also adds a new item only below 0.7 similarity.
3. **Step 6's win rule for the examples is written now** (Step 6): more hard designs, no more wrong ones, no near-copies. On a tie, keep today's. My suggestion for a tie is in 1.5.
4. **Step 4 is a check that the model learns from hard designs.** It blocks step 7 only if the hard set clearly loses. The same comparison runs again at step 7's scale and is part of the buy rule.
5. **The buy rule** uses about 1,000 tries per seed (2,000 pooled), with a bar of 1.25x. Both design writers are judged by the same judge, and the step-7 comparison is added.
   - Checked by simulation. With 4-8 hard designs per 300 tries:
     - a writer with no gain clears 1.25x on 2,000 pooled tries 13-21% of the time, and a writer that is really 1.5x better clears it 77-85% of the time;
     - the old 1.5x bar on 600 tries is cleared 14-24% and about 52% of the time.
6. **STP: favour "almost solved" designs, but keep some never-solved ones.**
   - Checked (arXiv 2502.00212): STP samples 32 proofs per conjecture and keeps conjectures with an empirical pass rate in (0, 1/4]. It never uses conjectures that were never proved.
   - Our planted facts make every sound design provable, so some never-solved designs are kept.
7. **Arrays (decision 3) wait for step 3.** The question is whether our model solves most of the array designs the prover can't.

## 1.4 Decisions

| # | decision | status | rule or answer |
|---|---|---|---|
| 1 | Hard means our best model can't solve it; the prover reading is the early sign | **yes** | After step 3, rule D1 (Task A5) decides whether pass marks and weights count prover-hard or model-hard designs. |
| 2 | Universality from 1 in 6 tries to 1 in 2 | **yes, if it still holds after the readings** | Rule D2: Universality's yield of sound hard designs per try is at least 1.5 times the average of the other five rule types. Measured today: 0.22 against 0.06 (3.7 times). |
| 3 | Arrays from 2 in 15 tries to 4 in 15 | **wait for step 3** | Rule D3: raise only if (i) per dollar, array tries give at least 1.25 times the non-array yield of sound hard designs, using a cost ratio of 1.72; and (ii) our model finds at least half of the sound array starts the prover can't do model-hard. Measured today, (i) fails: 0.9 times per dollar. |
| 4 | New examples for half of step 6 | **yes, with the fixes in 1.3** | Example rules in Task C3; the win rule in Step 6. |
| 5 | 50 grow steps in step 6 and 300 in step 7 | **yes** | |
| 6 | New pass marks | **yes; the hard-design mark is set after the readings, as a multiple of the measured pilot rate** | Rule D6: the mark is ceil(1.25 × r × 100) hard designs in 100 starts, where r is the pilot's per-try rate measured after step 3. Odds: if r is 0.087 the mark is 11, passed 26% of the time with no real change and 83% if the new mix works as the pilot suggests (1.6x). If r is 0.193 the mark is 25, passed 12% and 67% of the time. |
| 7 | Hard calls counted twice in the design-writing model's training | **yes** | Task A11; "hard" by the measure D1 picks. |

**Still open from 6 Dec.** These are my picks; Rishab has not answered them. Tasks that depend on them are marked **needs his yes**.
- Drop the kinds that hold no state, after he reads the list: **yes**.
- Drop the 31 old hand-written kinds that give away the hidden rule: **yes**.
- Keep a handshake on half the designs until 1,000 starts: **yes**. No change is needed; that is today's mix.
- Make the `i_ce` mention and the FIFO lines in the question neutral: **yes** (Task C4).
- Keep the 5 "when the rule applies" choices equally likely: **yes**. No change.
- What counts as a copy: **yes**.
  - 0.7 likeness to any kept design is a copy.
  - Above 0.4 likeness to the example shown is copying the example.
  - Likeness is the 6 Dec measure (Task A4). The pilot's highest pair was 0.575, and our own model's copies reached 0.868.
- Run the design-writer test on the frozen 9 Oct copy: **yes**.
- Spend $3-5 writing kinds for the 17 empty areas, only if the big run is bought: **yes**.
- The laptop batched or the cluster direct: **his call each time**.
- Where the cluster keeps proof folders (about 2.5 GB and 100,000 files per 1,000 tries): **open**.

## 1.5 Calls I made that Rishab may want different

1. Model-hard means solved in at most 2 of 8 tries, STP's quarter.
2. Tries are checked at the acceptance settings (300 s, pdr 120 s), not `solver_baseline.py`'s 120 s. A design whose planted facts needed 250 s would otherwise count as never solved even with the right answer.
3. Tries check only the with-facts proof. Solved means the oracle grade is PROVEN, so the useless no-facts leg does not run after every correct answer.
4. The thresholds in rules D1, D2, D3 and D6, and the step-4 and buy-rule details (Steps 4 and 7).
5. **On a tie in step 6's example comparison, I suggest splitting step 7's 1,000 starts 500 and 500** between the two example pools, instead of keeping today's. With 50 tries each, a real 1.5x gain looks like a tie most of the time. With 500 each, it shows: a 1.25x bar is passed about 85-95% of the time with a real 1.5x gain, and about 5-12% with none. The review said "on a tie, keep today's". Rishab picks.
6. The example pool is 9 open-source designs and 3 pilot designs, Self-Instruct's 75% share of human-written examples. If fewer than 9 open-source designs qualify, at least 6 do, and the rest come from the pilot.
7. In step 6, the two example arms run as two runs of 50 with the same seed, paired try by try. Each pick has its own random stream, so the same kinds, rule types and sizes meet both pools (Task A7).
8. Step 7 grows from easy parents (100 of 300 steps) only if step 6 shows that at least half of the easy parents' kept children are hard.
9. The writer bar per 2,000 pooled tries:
   - at least 100 sound designs (the old 15 per 300);
   - typical size 60 lines or more;
   - no single rule template above 15% of sound designs;
   - near-copies at most 1%, and copies of the shown example at most 5%;
   - at least a quarter of the sound designs model-hard.
10. The plan lives at the repo root, like the other planning notes. It is **not** in `.gitignore`. A `git add -A` would include it unless Rishab adds it there, as `README_SOFAR.md` is.

## 1.6 Not in this plan

These get their own plan if step 7's buy rule passes:
- the big run's machinery beyond step 7: a seeded plan file that carries on after a stop, and chunk merges;
- stage 2, where our own model writes designs;
- the tools for the ratchet (step 9).

---

# Part 2 - Steps, gates, and who does what

Each step waits for Rishab's yes. **Who:** "builder" is you, the implementing model; "Rishab" means his terminal.

### Step 0. Keep the judge (Rishab, cluster, free, before 4 Jan 2027)

From 7 Dec, the cluster's scratch space keeps files for 60 days. The judge was written on 5-6 Nov, so it may be deleted around 4-5 Jan 2027, and every comparison in this plan needs it.
- Copy its `merged` folder (about 65 GB) to lab storage. Where is his call; home is 100 GB.
- Note the new path, and serve the judge from there from now on.

### Step 1. Cluster test job (Rishab, free)

Built 16 Nov, never run. Follow `training/README.md`, section "Making designs on the cluster": get the Linux tool bundle, `git pull`, make the `runs/` folder once, submit the test job.
- **Pass:** "40 of 40 designs judged the same" and "the model answered: 'ready'".
- If the replay is more than 1.5 times slower than the laptop, use about 24 check places instead of 44.

### Step 2. Build Phase A (builder, free, tests first)

Tasks A1-A13 in Part 3. When all pass, run the full suite in the plain shell. Then give Rishab the commit command, because step 3 runs on the laptop and step 4 on the cluster.

### Step 3. Free readings (Rishab's yes; laptop, with the cluster serving the judge)

**3a. Fill in the missing prover readings.** About 25 minutes for the pilot and about 50 for the open-source designs, 6 at once.
```
cd ~/Desktop/HarvardResearch/graded_oracle
hwtools
caffeinate -i venv/bin/python extender/prover_readings.py \
  --corpus extender/corpus_initiator_pilot_300_and_grown_2026-11-14.jsonl \
  --out extender/corpus_initiator_pilot_300_and_grown_with_every_prover_reading_YYYY-MM-DD.jsonl \
  --log extender/logs/prover_readings_pilot_300_and_grown_YYYY-MM-DD.jsonl --workers 6
caffeinate -i venv/bin/python extender/prover_readings.py \
  --corpus extender/corpus_open_source_seeded_2026-10-28.jsonl \
  --out extender/corpus_open_source_seeded_148_with_every_prover_reading_YYYY-MM-DD.jsonl \
  --log extender/logs/prover_readings_open_source_148_YYYY-MM-DD.jsonl --workers 6
```
`YYYY-MM-DD` is the day the file is made.

**3b. The freeze check's new name pairs, on real designs** (Task A9). Under 30 minutes.
- **Pass:** p1_034 and p3_000 are turned away, and none of the 241 good or weak pilot designs is newly turned away.

**3c. The judge tries each of the 254 sound pilot designs 8 times** (201 starts and 53 grown; 2,032 tries). About 3-5 hours with 6 checks at once.
- Serve the judge with `training/serve.sbatch` (`MODEL=<the judge's merged folder>`).
- Open the tunnel the job prints (`ssh -N -L 8000:<node>:8000 ...`).
- Make the ids file first: run `extender/hardness.py` once with `--sound-ids-out`. It needs no tries.
```
QWEN_BASE_URL=http://localhost:8000/v1 QWEN_API_KEY=none QWEN_MODEL=llm \
caffeinate -i venv/bin/python initiator/model_tries.py \
  --corpus extender/corpus_initiator_pilot_300_and_grown_with_every_prover_reading_YYYY-MM-DD.jsonl \
  --ids-file extender/logs/sound_pilot_designs_254_YYYY-MM-DD.txt \
  --tries 8 --workers 6 --expect-model <the judge's path, as the server reports it> \
  --out extender/logs/judge_tries_8_on_sound_pilot_254_YYYY-MM-DD.jsonl \
  --summary extender/judge_tries_8_on_sound_pilot_254_summary_YYYY-MM-DD.jsonl
```
Remind Rishab to `scancel` the serve job afterwards.

**3d. Recount and lock the decisions** (builder, free). Run `extender/hardness.py` (Task A5) on the filled corpus, labels with corrections, the tries summary, and the pilot log. Report in chat, in plain words:
- the per-try table of 1.2, with real readings;
- rule D1: does the prover reading predict our model's failures? This picks the "hard" measure for marks and weights from here on;
- rule D2 (Universality), rule D3 (arrays), and rule D6 (the step 6 mark);
- the step-4 split (hard arm, easy arm, kept-out 30);
- the ranked example candidates (Task C3).

Rishab then says yes or no on each locked decision. **Then build Phase C** (C1-C4, as decided).

**Only if D1 keeps the prover reading** (needed for decision 7's weights): also fill readings for the designs of the design-writer's training calls. Their list comes from Task A11's `--designs-out`. That is up to about 1,400 designs, at most about 8 hours, in the background.
- If D1 picks our model's failures instead, decision 7 needs the judge's tries on those designs: about 5,000-6,600 tries and about 6-10 hours. Say so, and ask before starting.

### Step 4. Do hard designs help? A learning check (free, cluster)

**Arms.** From step 3's table, with `hardness.py --split-out` (Task A5):
- **kept-out:** 30 model-hard designs, whole groups. A group is the kind of the lineage's starting design, so siblings and both tries of a kind stay together.
- **hard arm:** up to 100 model-hard designs from the other groups. "Almost" designs (k = 1-2) come first, then "never" (k = 0).
- **easy arm:** the same number of the most-solved designs, k = 8 first, then 7, 6 and so on.
- Both arms must pass the 1-step check: `training/one_step.py --corpus <pilot corpus> --out extender/logs/one_step_training_cases_2026-10-28.jsonl`. That is the shared log, appended to; run it on the chosen ids only.

**Files** (Task A12): the best set's file, byte for byte, plus each arm:
- `extender/sft_train_best_set_plus_model_hard_pilot_designs_YYYY-MM-DD.jsonl`
- `extender/sft_train_best_set_plus_model_easy_pilot_designs_YYYY-MM-DD.jsonl`

**Training and scoring.** Train each file twice (seeds 0 and 1) with `training/train32b.sbatch` and the GPU lines above (`--export=ALL,MODEL=Qwen/Qwen2.5-Coder-32B-Instruct,PAIRS=<file>,OUT=<scratch path>,SEED=<s>`).
- Score 3 passes with `training/serve_and_score.sbatch` (`MODEL=<OUT>/merged,PASSES=3`).
- Also serve each of the 4 models in turn and run `model_tries.py --tries 3` on the 30 kept-out ids, with `--expect-model` set to that model.

**Reading, written now:**
- **Learning check passes** if the hard arm solves more of the 30 kept-out designs than the easy arm, pooled over both models and 3 tries.
- **The hard arm "clearly loses"** if both hard-arm models are below both easy-arm models on the benchmark's hard score (mean of 3 passes) **and** the learning check fails.
  - Only then is step 7 blocked.
  - First, rerun both arms with `COUNT_EACH=pair`, after Rishab confirms on the cluster that `--count-each pair` runs on its transformers version (built 8 Nov, never used). Hard designs carry more facts, so their answers may outweigh the rest, as the storage set's did (79% of the answer text).
- In every other case: report the numbers and go on.
- **If fewer than 40 designs per arm qualify:** run it anyway, read only the learning check, and leave the benchmark reading to step 7.

### Step 5. Our design-writing model, trained and tested (free, plus about $2 of labels)

**Training file** (Task A11):
```
venv/bin/python training/build_generator_set.py \
  --facts extender/sft_train_good_weak_open_source_unlabeled_not_wrong_remaining_good_weak_2026-11-05.jsonl \
  --calls initiator/logs/distill_*.jsonl extender/logs/*/distill_extensions.jsonl <the pilot's initiator distill log> \
  --labels <the 27 Oct and 5 Nov label files, as on 14 Nov> \
           extender/labels_initiator_pilot_300_and_grown_2026-11-14.jsonl=extender/corpus_initiator_pilot_300_and_grown_2026-11-14.jsonl \
           extender/labels_pilot_hand_check_corrections_2026-11-16.jsonl=extender/corpus_initiator_pilot_300_and_grown_2026-11-14.jsonl \
  --test-kinds initiator/logs/kinds_unseen_100_even_2026-10-12.txt \
  --hard-copies 2 --hardness <hardness.py --out file, hard by D1's measure> \
  --out extender/sft_train_design_writer_saved_calls_hard_twice_YYYY-MM-DD.jsonl
```
Train twice (seeds 0 and 1).

**Test.** Each model is served in turn. Run 1,000 tries per seed on the frozen copy, with the 100 test kinds and even draws, the same way as the 11 Nov test. The row `cmd` of `initiator/logs/generation_test_trained_on_good_weak_open_source_unlabeled_not_wrong_remaining_good_weak_seed2_2026-11-10.jsonl` was `pilot`, with constructs `kinds_unseen_100_even_2026-10-12.txt`, model `openrouter:llm` and seed weights even.
- Score on the 89 kinds that the judge's training designs never used, as before.
- Each 1,000-try run takes about 1.5 hours on the laptop.

**After each run:**
- `build_corpus.py`, with a new letter per run (Task A13);
- labels on the passing designs, in his terminal (about $1 for both seeds);
- the judge's 8 tries on every sound design;
- `likeness.py` on the sound designs.

**Bar** (pooled over 2 seeds × 1,000 tries):
- at least 100 sound designs;
- typical size 60 lines or more;
- no single rule template on more than 15% of sound designs;
- near-copies (0.7) at most 1%;
- copies of the shown example (0.4) at most 5%;
- **at least a quarter of the sound designs model-hard.**

Write down **H5** = model-hard sound designs per try. It is the baseline for the buy rule.

### Step 6. Paid test: about $11.50 batched or $15.80 direct

**Before it:** Phase C as decided (C1-C4), and the question frozen from here on.

**100 starts: two runs of 50, with the same `--seed`,** paired try by try:
- run A uses today's examples (`initiator/exemplars.json`);
- run B uses the new pool (C3).

Common options: `--repairs 2 --even-seeds --freeze-check --recheck-timeout-s 900 --scales initiator/scales_real_hardware.txt`, plus:
- the kinds: the 100-kind list drawn one per area (Task A8), from the cleaned list once its drops are approved;
- `--patterns` if D2 says yes; `--traits` if D3 says yes.
- Batched: `--batch --workers 50` each, $2.15 each. Direct: $4.30 each.
- Logs: `initiator/logs/initiator_hard_mix_test_50_today_examples_YYYY-MM-DD.jsonl` and `..._50_new_examples_...`.

**Then:**
- `build_corpus.py` with new letters;
- prover readings for any not_tried or error rows;
- labels, about $0.80;
- **50 grow steps, direct, about $6.15**, as two runs of `extender/batch.py --labels <labels> --freeze-check --recheck-timeout-s 900 --workers 6`:
  - 30 steps: `--start <30 sound hard ids> --max-calls 30`;
  - 20 steps: `--start <20 sound easy ids> --max-calls 20 --no-prefer-engine-hard`;
  - hard and easy by D1's measure;
- labels on the grown designs, about $0.25;
- readings;
- the judge's 8 tries on every sound design (about 100 designs, about 2 hours);
- `likeness.py`.

**Pass marks, starts (both runs together):**
- at least 70 of 100 pass;
- at most 25 time-outs;
- wrong on at most 25% of passing designs;
- at least the D6 mark of sound hard designs.

**Pass marks, grow steps:**
- at least 25 of 50 kept;
- wrong on at most 25% of kept designs;
- at least half of the easy parents' kept children hard.

**Examples: the new pool wins** if all of these hold:
- (a) it gives at least 1.5 times as many sound hard designs as today's pool, and at least 3 more;
- (b) its wrong share is not more than 5 points above today's;
- (c) no design is above 0.4 likeness to its shown example, and none is at 0.7 or more to another kept design.

It **loses** if it fails (b) or (c), or if today's pool wins (a) the mirror way. Otherwise it is a **tie**: keep today's (the review), or split step 7 (my call 5). Rishab picks.

### Step 7. Main run: about $89 batched or $132 direct, plus about $2 of labels for the writer test

**Before it:** Phase D (D1-D2).

**The run:**
- **1,000 starts** with the mix step 6 confirmed (on a tie with split: 500 and 500, same seed, paired).
  - Batched: $43, and a 1,000-question batch can take hours (the pilot's 300 took 188 minutes). Direct: $86.
- **300 grow steps,** direct, $36.90: all from hard parents, or 200 hard and 100 easy (my call 8).
- Labels: about $9.
- Readings, `likeness.py`, and the judge's 8 tries on every sound design: about 850 designs and 6,800 tries, about 10-17 hours on the laptop.
  - A cluster CPU job that reaches the served judge would be faster. It is untested; ask first.

**7a. Step 4 again, at this scale.** Up to 300 designs per arm and 60 kept out, chosen from step 7's sound designs by the same rules. Trained twice, scored 3 passes. The kept-out 60 are tried 3 times by each model.

**7b. The writer retrained** on the saved calls plus step 7's calls (hard twice). Tested exactly as in step 5: 1,000 tries per seed on the frozen copy, judged by **the same judge**. Write down **H7**.

**Buy rule.** Offer the big run (cost estimate first) only if all hold:
- (a) **H7 ≥ 1.25 × H5**;
- (b) the step-5 bar still holds for the new writer;
- (c) in 7a, the hard arm passes the learning check and does not clearly lose (step 4's definition).

Otherwise stop and look together.

### Step 8. The big run, only if bought

Chunks of 1,000 starts plus grow steps. Each chunk:
- run, report (D1), readings, copy check against everything kept;
- merge (D2), labels, grow, the judge's tries.

**Stop during a chunk if:**
- 5 or more tries are lost to errors;
- fewer than 70 of the first 100 pass;
- more than 25 of the first 100 run out of time;
- the cost passes 1.5 times the estimate.

**Don't pay for the next chunk if:**
- wrong is above 30%;
- there is any exact copy, or more than 1% near-copies;
- any held-out kind shows up;
- one rule template covers more than 15% of the chunk;
- fewer than half the grow steps are kept, or more than 1 in 3 kept grown designs are wrong;
- **sound hard designs per dollar fall below half of step 7's.**

### Step 9. Before our own model writes designs (a new plan then)

- From 6 Dec: a copy check before labels, a cap per kind, and a kinds list grown toward about 2,000.
- New, the ratchet: each round, the current judge tries the new designs 8 times. The writer's next training set is:
  - every "almost" design (k = 1-2);
  - "never" designs, at most as many as the almost ones;
  - easy designs, at most as many as the other two together.

  The copy check and the cap per kind stop "hard" from becoming one recipe.

### Money and expected yield

| step | what | batched | direct |
|---|---|---|---|
| 0-4 | cluster, readings, tries, trainings | $0 | $0 |
| 5 | writer test labels | about $1 | about $1 |
| 6 | 100 starts, 50 grow steps, labels | about $11.50 | about $15.80 |
| 7 | 1,000 starts, 300 grow steps, labels | about $89 | about $132 |
| 7b | writer test labels | about $2 | about $2 |
| **total** | | **about $104** | **about $151** |

Both totals pass $100. Rishab was told on 13 Dec, and the totals are given again here.

**Expected sound hard designs from step 7:** about 230-390, against 87-193 for the 6 Dec plan (starts only).
- The lower end uses measured readings only, with D2 applied: 0.14 per start try and 0.29 per grow step.
- The upper end counts the unmeasured designs as hard: 0.27 per try and 0.42 per step.
- Both are recomputed after step 3.

---

# Part 3 - Build tasks

Phase A is built in step 2. Phase C is built after step 3's decisions. Phase D is built before step 7.

## Phase A (before step 3)

### Task A1: extra script lines in a proof job

**Files:**
- Modify: `oracle/sby.py` (`make_sby_text`, `run_sby`)
- Test: `tests/test_sby_extra_script_lines.py`

**Interfaces:**
- Produces: `make_sby_text(sv_name, top_module, mode, depth, timeout_s, engine=DEFAULT_ENGINE, options=(), script_extra: tuple[str, ...] = ()) -> str` and `run_sby(..., options=(), script_extra=())`. The `script_extra` lines go right after `prep -top <top>` in `[script]`.

- [ ] **Step 1: Write the failing tests**
```python
def test_default_text_unchanged():
    # pin today's exact text for one call (copy it from the current function's output before editing)
    assert make_sby_text("d.sv", "top", "prove", 20, 120) == EXPECTED_TODAY

def test_extra_lines_follow_prep():
    text = make_sby_text("d.sv", "top", "prove", 20, 120, engine="abc pdr",
                         script_extra=("setundef -anyseq",))
    script = text.split("[script]\n")[1].split("\n\n")[0].splitlines()
    assert script == ["read -formal d.sv", "prep -top top", "setundef -anyseq"]
```
- [ ] **Step 2:** `venv/bin/python -m pytest -q -p no:cacheprovider tests/test_sby_extra_script_lines.py`. Expect FAIL (unexpected keyword).
- [ ] **Step 3:** Add the parameter to both functions. `run_sby` passes it on.
- [ ] **Step 4:** Rerun. Expect PASS. Then the full suite: no change in other tests.

### Task A2: a prover reading for every design

**Files:**
- Modify: `extender/build_corpus.py`. Add `engine_word(rc) -> str`, used by `engine_alone()`, so the mapping lives in one place.
- Create: `extender/prover_readings.py`
- Test: `tests/test_prover_readings.py`

**Interfaces:**
- Consumes: `oracle.sby.run_sby(..., engine=PDR_ENGINE, script_extra=...)` (A1); `build_corpus.engine_word`; `all_designs.key_of`; `distractor.Spinner`.
- Produces:
  - `needs_reading(row: dict) -> bool`
  - `read_alone(verilog: str, top_module: str, workdir: Path, timeout_s: int = 120) -> dict` returns `{"engine_alone", "rc", "wall_s", "setundef"}`
  - `fill(rows, workdir, workers, log_path) -> list[dict]`
  - CLI `--corpus IN --out OUT [--log LOG] [--workdir DIR] [--workers 6] [--timeout-s 120] [--ids-file F]`

**Behaviour:**
- Readings are needed for rows whose `metrics.engine_alone` is missing, `not_tried` or `error`. Other rows are copied unchanged.
- The design is proven as written (property inline, no facts): mode prove, abc pdr, 120 s. That is the same run the checker makes for its second opinion.
- If the run's text has `Design contains 'x' or 'z' bits`, run once more with `script_extra=("setundef -anyseq",)` and set `setundef: true`. Look in both `outcome.log_text` and `outcome.workdir.parent / "sby_stdout.txt"`, where it was found on 14 Dec.
- Filled rows get `metrics.engine_alone` and `metrics.engine_alone_filled = {"made": date, "timeout_s", "setundef", "wall_s", "rc"}`.
- The tool works on any jsonl with `verilog` and `top_module`. When there is no `id`, the key is used.
- `--out` refuses an existing file.
- `--log` is append-only (one line per design read). Ids already in it are not run again.
- Without `sby` on PATH: exit 2 with "activate hwtools first, nothing was run".
- The spinner shows "prover readings: N/M done".
- The end report gives before and after counts of proved, timed_out and unmeasured.

- [ ] **Step 1: Write the failing tests** (a fake `run_sby` via monkeypatch; no tools needed)
```python
def test_needs_reading_cases():
    assert needs_reading({"metrics": {}}) and needs_reading({"metrics": {"engine_alone": "not_tried"}})
    assert needs_reading({"metrics": {"engine_alone": "error"}}) and not needs_reading({"metrics": {"engine_alone": "timed_out"}})

def test_engine_word_matches_old_mapping():
    assert [engine_word(rc) for rc in (0, 8, None, 2, 16)] == ["proved", "timed_out", "timed_out", "error", "error"]

def test_xz_error_retries_with_setundef(fake_sby):   # first call rc 16 + the x/z text, second rc 0
    r = read_alone(V, "top", tmp)
    assert r["engine_alone"] == "proved" and r["setundef"] and fake_sby.calls[1]["script_extra"] == ("setundef -anyseq",)

def test_other_errors_stay_errors(fake_sby):          # rc 16 with a parse error text: one call, "error"
    assert read_alone(V, "top", tmp)["engine_alone"] == "error" and len(fake_sby.calls) == 1

def test_out_refuses_existing_file(): ...             # exit code 2, file unchanged
def test_rows_with_readings_copied_unchanged(): ...   # json.dumps(row) identical
def test_log_resume_skips_done_ids(): ...             # ids in --log are not read again
```
- [ ] **Step 2:** Run them. Expect FAIL (module missing).
- [ ] **Step 3:** Implement. One worker pool (threads); each worker runs `read_alone` in its own temp folder under `--workdir`, by default a `proofs` folder next to `--log`.
- [ ] **Step 4:** Run. Expect PASS. Add one real-tool test, skipped without sby: a tiny module with a `2'bx` constant and a true assertion. Its reading must not be `error`. Run it after `hwtools`.

### Task A3: our model tries each design N times

**Files:**
- Create: `initiator/model_tries.py`
- Test: `tests/test_model_tries.py`

**Interfaces:**
- Consumes: from `initiator/solver_baseline.py`: `SOLVER_PROMPT`, `strip_comments`, `solve_qwen`, `out_of_scope`, `Spinner`. From `initiator/riscv_score.py`: `served_model`. From `oracle`: `parse_generator_output`, `grade`. From `oracle.inject`: `inject_invariants`.
- Produces:
  - `TRIES = 8`
  - `GRADE = dict(timeout_s=300, pdr_timeout_s=120, cover_depth="auto")`
  - `model_class(solved: int, tries: int) -> str`, returning never, almost or easy; almost is 1 ≤ k ≤ tries // 4
  - `plan_jobs(ids, tries, done) -> list[tuple[str, int]]`
  - `grade_answer(row, invariants, workdir_root) -> dict` with `{"tier", "solved", "reason", "grade_wall_s"}`
  - `summarize(try_rows, tries) -> list[dict]` with `{"id", "key", "tries", "solved", "malformed", "class"}`
  - CLI `--corpus --ids-file --tries --workers --out --summary --expect-model [--dry]`

**Behaviour:**
- The question is `SOLVER_PROMPT.format(verilog=strip_comments(row["verilog"]))`, exactly what `build_sft.py` trains on. No temperature is set.
- An answer is MALFORMED when there is no parse, it was truncated, it names signals outside the top module (`out_of_scope`), or the contract is violated. MALFORMED counts as not solved.
- Grading: build the payload as `solver_baseline` does, `parse_generator_output`, `inject_invariants`, write it out, then `grade(...)` with `GRADE`. **Solved means tier PROVEN.** Only the with-facts leg runs.
- `--expect-model`: before anything else, read the served model with `served_model(OpenAI(...).models.list())`. Exit 2 with nothing asked if it differs. Every row records `served_model`.
- `--out` is append-only, one row per try: id, key, try, served_model, tier, solved, reason, solver_invariants, solve_wall_s, grade_wall_s, timestamp. Pairs (id, try) already in it are skipped.
- `--workers W`: W tries at once, the answer and its check in the same worker.
- The spinner shows "judge tries: done D/T, solved S".

- [ ] **Step 1: Write the failing tests** (fake solve, grade and model list)
```python
def test_grade_settings_match_acceptance():
    import run; assert GRADE == run.GRADE_KWARGS

def test_classes():
    assert [model_class(k, 8) for k in (0, 1, 2, 3, 8)] == ["never", "almost", "almost", "easy", "easy"]

def test_plan_order_and_resume():
    assert plan_jobs(["a", "b"], 2, {("a", 0)}) == [("a", 1), ("b", 0), ("b", 1)]

def test_refuses_other_served_model(fake_models):     # server reports ".../other/merged"
    assert main([... , "--expect-model", "/x/judge/merged"]) == 2 and fake_solve.calls == 0

def test_malformed_counts_as_not_solved(): ...
def test_every_row_records_served_model(): ...
def test_workers_run_at_once(): ...                   # 6 fake checks sleeping 0.2 s finish in under 0.6 s with --workers 6
def test_resume_skips_done_pairs(): ...
```
- [ ] **Step 2:** Run them. Expect FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run. Expect PASS. Add one real-tool test, skipped without sby: `grade_answer` on exemplar `B_onehot` with its own facts gives PROVEN, and with `["state == 4'b0000"]` it does not.

### Task A4: the copy measure

**Files:**
- Create: `initiator/likeness.py`
- Test: `tests/test_likeness.py`

**Interfaces:**
- Produces:
  - `COPY = 0.7`, `COPIES_EXAMPLE = 0.4`, `WINDOW = 5`
  - `masked_tokens(verilog) -> list[str]`
  - `likeness(a, b) -> float`
  - `closest(verilog, pool: dict[str, str], skip=None) -> tuple[str | None, float]`
  - CLI `--designs CORPUS [--ids-file F] [--exemplars FILE ...] [--against CORPUS ...]`

**The measure** is the one the 6 Dec check used:
- Remove comments (`solver_baseline.strip_comments`).
- Split into tokens. A Verilog keyword stays as it is. Every other name becomes `ID`. Every number or sized constant becomes `NUM`. Operators and punctuation stay.
- Take the set of 5-token windows. Likeness is the Jaccard of the two sets, and 0.0 when either set is empty.

**The CLI prints:**
- pairs at 0.7 or more;
- designs above 0.4 likeness to the example their row was shown (`exemplar_id`, looked up in the example files);
- the median, 99th percentile and highest value.

- [ ] **Step 1: Write the failing tests**
```python
def test_masking():
    assert masked_tokens("always @(posedge clk) q <= d + 4'd1; // x") == \
        ["always", "@", "(", "posedge", "ID", ")", "ID", "<=", "ID", "+", "NUM", ";"]

def test_renamed_copy_is_a_copy():          # same design, every name changed, widths changed
    assert likeness(D, renamed(D)) >= 0.95

def test_examples_are_far_apart():          # the four exemplars, pairwise
    assert all(likeness(a, b) < 0.4 for a, b in combinations(EXEMPLAR_VERILOG, 2))

def test_pilot_starts_match_6_dec():        # real data; skipped if the corpus is missing
    vals = pairwise likeness of the 254 p0_* designs
    assert max(vals) < 0.7 and 0.12 <= median(vals) <= 0.28   # 6 Dec: median 0.191, highest 0.575
```
- [ ] **Steps 2-4:** fail, implement, pass.

### Task A5: one table per design, and the decision rules

**Files:**
- Create: `extender/hardness.py`
- Test: `tests/test_hardness_table_and_rules.py`

**Interfaces:**
- Consumes: `training/build_generator_set.load_labels(specs)` (a later file wins; the `LABELS=CORPUS` form for id-keyed files); `all_designs.key_of`; `model_tries.model_class`; the initiator log rows (attempt → pattern, trait, exemplar_id), joined to corpus rows by `source_attempt`.
- Produces:
  - `prover_word(row) -> str` (proved, timed_out or unmeasured)
  - `design_table(rows, labels, tries_summary, log_rows) -> list[dict]`, with fields id, key, generation, group (the construct of the lineage's starting design), sound, prover, tries, solved, model_class, pattern_type (the text before the first ":"), array (bool), exemplar_id, lines, facts
  - `pick_table(table, log_rows, field) -> list[dict]`, giving per pick value: tries, passed, sound, sound_prover_hard, sound_unmeasured, sound_model_hard
  - `prover_predicts(table) -> dict` (D1)
  - `universality_rule(table, log_rows, hard_by) -> dict` (D2)
  - `array_rule(table, log_rows, hard_by, cost_ratio=0.124 / 0.072) -> dict` (D3)
  - `hard_mark(table, log_rows, hard_by, multiple=1.25, tries=100) -> int` (D6)
  - `split_for_training(table, n_max=100, kept_out=30, seed=20261214) -> dict` with lists `hard_arm`, `easy_arm`, `kept_out`
  - `example_candidates(table, rows) -> list[dict]` (C3)
  - CLI `--corpus F... --labels SPEC... [--tries-summary F...] [--log F...] [--hard-by prover|model] --out F [--split-out DIR] [--sound-ids-out F] [--examples]`

**The rules.** The thresholds are module constants, named in the tests.
- **D1 `prover_predicts`.** Look at sound designs that have both readings. Let A be the prover-hard designs and B the designs the prover proved alone. The rule holds when the model-hard share in A is at least 0.6 **and** at least 1.5 times the share in B. If A or B is empty, it does not hold.
  - Result `hard_by`: "prover" if the rule holds, "model" otherwise.
- **D2.** Universality's per-try yield of sound hard designs is at least 1.5 times the mean per-try yield of the other five rule types. Tries are counted from the log, failed ones included.
- **D3.** Both must hold:
  - (i) array per-try yield / non-array per-try yield ≥ 1.25 × `cost_ratio`;
  - (ii) at least half of the sound array starts the prover can't do alone are model-hard. When `hard_by` is "model", (ii) is skipped as already covered.
- **D6.** ceil(`multiple` × r × `tries`), where r is the starts' per-try yield of sound hard designs.

**The split** (step 4).
- Groups are lineage-root constructs.
- Kept-out: whole groups, drawn at random (seeded) from groups made only of model-hard designs, until there are 30 designs.
- Hard arm: model-hard designs outside kept-out groups, almost first, then never, up to `n_max`.
- Easy arm: easy designs outside kept-out groups, by k descending, the same size as the hard arm.
- No group is ever on two sides.

**`--hard-by`** sets each output row's `hard` field: `prover` gives prover == timed_out; `model` gives model_class in {never, almost}; unmeasured gives null.

- [ ] **Step 1: Write the failing tests**
```python
def test_sound_rules(): ...                       # good/weak True, wrong False; corrections file (A6) wins
def test_prover_word_unmeasured(): ...            # not_tried, error, missing -> "unmeasured"
def test_pick_table_counts_toy(): ...             # a 6-try toy log
def test_d1_holds_and_fails(): ...                # 0.7 vs 0.3 holds; 0.7 vs 0.6 fails; empty B fails
def test_d2(): ...                                # 3x holds, 1.2x fails
def test_d3_per_dollar(): ...                     # per-try ratio 1.55 fails at cost 1.72; 2.4 with (ii) holds
def test_split_keeps_groups_apart(): ...          # parent and child, and two tries of one kind, never split
def test_split_order(): ...                       # almost before never; easy by k descending; equal sizes
def test_real_pilot_recount():                    # skipped if the files are missing
    t = table from the pilot corpus, labels + A6 corrections, the pilot log (no tries)
    starts = [d for d in t if d["generation"] == 0 and d["sound"]]
    assert len(starts) == 201
    assert Counter(d["prover"] for d in starts) == {"proved": 143, "timed_out": 26, "unmeasured": 32}
    u = row of pick_table(t, log, "pattern_type") for "Universality"
    assert (u["tries"], u["sound_prover_hard"], u["sound_unmeasured"]) == (50, 11, 8)
```
- [ ] **Steps 2-4:** fail, implement, pass. The real-data test must reproduce 1.2 exactly.

### Task A6: the hand-check corrections as a label file (data)

**Files:**
- Create: `extender/labels_pilot_hand_check_corrections_2026-11-16.jsonl`
- Test: in `tests/test_hardness_table_and_rules.py`

One line per design, keyed by corpus id (it is used as `FILE=extender/corpus_initiator_pilot_300_and_grown_2026-11-14.jsonl`):
- **Label `weak`**, with reason "false alarm in the 16 Nov hand check; good or weak not decided", for p0_252 p0_120 p0_045 p0_072 p0_104 p0_090 p0_006 p0_162 p1_057 p0_111 p0_039 p0_242 p1_059.
- **Label `wrong`**, with reason "borderline in the 16 Nov hand check; wrong until Rishab decides", for p0_001 p0_148 p0_037 p0_109 p0_128 p0_183 p0_222 p1_028 p2_015 p0_189 p0_100 p1_020 p0_080 p0_213.

- [ ] Test `test_corrections_file`: 27 lines; the two id sets exactly as above.

### Task A7: the initiator gets a seed, settable pool files, and a fingerprint

**Files:**
- Modify: `initiator/run.py`: `load_pools`, `make_samplers`, `plan_attempts`, the `pilot` and `check-exemplars` arguments, and the row record.
- Test: `tests/test_initiator_seed_and_pool_files.py`

**Interfaces:**
- Produces:
  - `load_pools(constructs_path=None, even=False, patterns_path=None, exemplars_path=None)`
  - `pilot --seed S --patterns FILE --exemplars FILE`
  - `check-exemplars --exemplars FILE`
  - every row gains `seed`, `patterns_file`, `exemplars_file`, `traits_file`, `scales_file`, and `question_sha`: sha1[:12] of the system prompt plus the user template exactly as sent.

**Behaviour:**
- `--even-seeds` still flattens the default `styles.txt`, `patterns.txt` and `scopes.txt`, whose weights came from counting the test sets. **A file given with `--patterns` keeps its repeated lines**, because its weights come from our own pilot.
- With `--seed`, each pool's sampler gets its own `random.Random(f"{S}:{pool}")`. The same seed then deals the same kinds, rule types, scopes, styles, traits, sizes and themes even when the example pool differs, so step 6's two runs are paired try by try.
- Without `--seed`, behaviour is as today.

- [ ] **Step 1: Write the failing tests** (no network: plan only)
```python
def test_same_seed_same_plan(): ...                         # two plans with --seed 7 are identical
def test_other_example_pool_keeps_other_picks(): ...        # --seed 7 with 4 vs 12 examples: kinds/patterns/scopes/styles/traits/scales equal per try
def test_patterns_file_weights_kept_with_even(): ...        # Universality x5 + 5 others x1: 2,000 draws give 1,000 +- 60 Universality
def test_default_pools_unchanged_with_even(): ...           # 6 distinct patterns, each once, as before
def test_rows_record_files_seed_and_question_sha(): ...
def test_check_exemplars_reads_given_file(): ...            # grader monkeypatched
```
- [ ] **Steps 2-4:** fail, implement, pass. The existing initiator tests must still pass.

### Task A8: the cleaned kinds list and the 100-kind test list

**Files:**
- Modify: `initiator/catalog_kinds.py`
- Test: `tests/test_catalog_kinds_leave_out.py`

**Interfaces:**
- Produces:
  - `--draw-reusable N --leave-out FILE`: names one per line; an unknown name stops the run.
  - `--stateless-candidates`: writes `initiator/catalog/kinds_stateless_candidates_YYYY-MM-DD.txt` with each kind and the words that flagged it.
  - `--one-per-area N --seed S --name NAME`: one kind from each of N areas, from the cleaned pool, never a held-out kind.
- The old kinds are the catalog entries with `source == "original_32"` in `initiator/catalog/kind_categories_2026-10-09.json`. 31 of them are in the reusable 911 list: these are the 31 the 6 Dec check found giving away the hidden rule. They go in `initiator/catalog/kinds_leave_out_original_31_YYYY-MM-DD.txt`. They already have 220 designs.

**Needs his yes:** the real cleaned list and the drops. Rishab reads the stateless candidates first; the 6 Dec count was at least 36.

- [ ] **Step 1: Write the failing tests**: leave-out removes exactly the named kinds; an unknown name errors; the one-per-area list has at most 1 kind per area and 0 held-out kinds; the candidates include a known stateless kind and leave out a known stateful one.
- [ ] **Steps 2-4:** fail, implement, pass.

### Task A9: the freeze check pairs differently named valid and ready

**Files:**
- Modify: `freeze_check.py` (`_ready_names`, plus a small `main` with `--corpus F [--ids-file F] --out F`)
- Test: `tests/test_freeze_check_names_apart.py`

**Behaviour:** an output `o_valid` also pairs with an input `i_out_ready` (or `_rdy`), and an input `i_valid` also pairs with an output `o_in_ready`. Today's pairs are unchanged.

- [ ] **Step 1: Write the failing tests**
```python
def test_o_valid_pairs_with_i_out_ready():
    assert channels({"clk": ("input", 1), "o_valid": ("output", 1), "i_out_ready": ("input", 1)}) == \
        [{"name": "main", "valid": "o_valid", "ready": "i_out_ready", "side": "out"}]
def test_i_valid_pairs_with_o_in_ready(): ...
def test_old_pairs_unchanged(): ...        # the cases already in the freeze-check tests
```
- [ ] **Steps 2-4:** fail, implement, pass.
- [ ] **Step 5 (real data, step 3b, after his yes):** run the CLI on the 340 pilot designs.
  - **Pass:** p1_034 and p3_000 are turned away; none of the 241 good or weak designs is newly turned away.

### Task A10: the cluster job prints as it goes

**Files:**
- Modify: `training/make_designs.sbatch` (`"$PY" -u "${args[@]}"`); `training/README.md` (one line: make `runs/` once before the first `sbatch`, because Slurm opens the output file there before the job starts)
- Test: `tests/test_make_designs_job.py`, add `test_python_runs_unbuffered`

- [ ] Write the test, see it fail, change the line, see it pass.

### Task A11: hard calls counted twice in the design-writer's file

**Files:**
- Modify: `training/build_generator_set.py`
- Test: `tests/test_build_generator_set.py` (add)

**Interfaces:**
- Consumes: the `hardness.py --out` file (A5); rows keyed by `key`, with `hard` true, false or null.
- Produces:
  - `--hard-copies K` (default 1) and `--hardness FILE`;
  - `--designs-out FILE`, which writes `{key, id: key, verilog, top_module}` for every kept call's design, so readings or tries can run on exactly those.

**Behaviour:**
- A kept call whose design key is `hard: true` is written K times. Held-back records never repeat.
- With K > 1, every line carries a holdout mark, as `build_sft.py --engine-hard-copies` does.
- The facts lines stay first and byte-identical.
- K > 1 without `--hardness` stops the run with nothing written.

- [ ] **Step 1:** Write the failing tests: `test_hard_calls_repeated`, `test_held_back_never_repeated`, `test_facts_lines_unchanged`, `test_hard_copies_needs_hardness_file`, `test_designs_out_lists_kept_designs`.
- [ ] **Steps 2-4:** fail, implement, pass.

### Task A12: add chosen designs to a training file

**Files:**
- Create: `training/add_designs_to_set.py`
- Test: `tests/test_add_designs_to_set.py`

**Interfaces:**
- Consumes: `build_sft` pair building (`build_pairs`) and the same 1-step rule `build_sft.py --clean` applies.
- Produces: CLI `--base FILE --corpus FILE --ids-file FILE --one-step LOG --out FILE`.

**Behaviour:**
- Base lines are copied byte for byte. New pairs are appended, all trained (`holdout: false`).
- A design without 1-step results stops the run and says to run `training/one_step.py` on it.
- A design whose question is already in the base stops the run.
- `--out` refuses an existing file.
- The report gives the pairs added, and the answer characters added against the base's (the storage-set lesson).

- [ ] Write the failing tests (base lines identical; appended pairs not held back; duplicate refused; missing 1-step refused; existing out refused), implement, pass.

### Task A13: a new first letter for every new design file

**Files:**
- Modify: `extender/build_corpus.py` (`--id-prefix`)
- Test: `tests/test_build_corpus_letters.py`

**Behaviour:** refuse an `--id-prefix` whose first letter already starts ids in any `extender/corpus_*.jsonl`. Grown designs take only their parent's first letter (`extender/promote.py` around lines 304-311), so two files sharing a letter would collide. The message lists the free letters.

- [ ] Write the failing tests, implement, pass.

## Phase C (after step 3's decisions)

### Task C1: the rule-type file, only if D2 says yes

- Create `initiator/patterns_universality_half_YYYY-MM-DD.txt`.
  - A header (`#` lines) says the weights come from our own pilot's per-try yields in step 3, never from the test.
  - The Universality line appears 5 times, and each other rule type's line once (today's text).
- Test: 2,000 draws with `--even-seeds --patterns` give Universality 1,000 ± 60.

### Task C2: the traits file, only if D3 says yes

- Create `initiator/design_traits_arrays_4_in_15_YYYY-MM-DD.txt` from `initiator/design_traits.txt`.
  - "valid/ready handshake and data held in an array" goes from 2 lines to 4, taking 2 from "valid/ready handshake".
  - "data held in an array" goes from 2 lines to 4, taking 2 from "plain synchronous style".
  - That makes 8 of 30 array lines, with the handshake still at 15 of 30.
- Test: those counts.

### Task C3: the new example pool (Rishab reads all 12 before use)

- Create `initiator/exemplars_relational_12_YYYY-MM-DD.json`, in the same shape as `initiator/exemplars.json`: the 8 schema fields, with `invariants`, `antecedents` and `sanity_covers` as JSON strings as there.

**Choosing** (`hardness.py --examples` ranks the candidates):
- **Sources:** 9 from the open-source designs (human-written code) and 3 from sound pilot designs. At least 6 must be open-source (my call 6).
- **Each example:**
  - has no `i_ce`;
  - has at least one fact that names two or more different registers (one-hot, sums, pointer relations, mirror copies);
  - is sound (open-source designs passed the checker);
  - is prover-hard after 3a where possible;
  - has 30-250 lines without comments;
  - is not one of the 100 test kinds;
  - comes from a different area than every other example.
- **The pool:** pairwise likeness (A4) below 0.4.
- `cti_state` and `cti_explanation` come from GPT's own answer for pilot designs (`raw_json` in the pilot log). For open-source designs, write them by reading the design, as the four old examples were written: the property true, at least one fact false.

**Pass:** `venv/bin/python initiator/run.py check-exemplars --exemplars <file>` prints NECESSARY for all 12 (under `hwtools`).

### Task C4: neutral wording for the idle input and the FIFO lines (needs his yes)

- In `initiator/prompts.py` `SYSTEM_PROMPT`:
  - replace "(e.g. `i_ce`, `step`, or push and pop both low)" with wording that names no signal, for example "(an enable input, or no request on any input)";
  - replace the FIFO example lines (`wptr == rptr`, the count/wptr/rptr fake state) with an example that is not a FIFO.
- Add a stamp to `prompt_version` (for example `neutral-idle-input`).
- Update the pinned prompt tests. Add `test_no_signal_name_for_idle_input` ("i_ce" not in `SYSTEM_PROMPT`).
- The old examples file stays as it is: it is step 6's control. The question is frozen after this task.

## Phase D (before step 7)

### Task D1: a chunk report

- Create `initiator/chunk_report.py`, with a spinner.
- It reports:
  - progress and money;
  - prover readings;
  - labels by trait and area;
  - copies (A4);
  - model-hard counts once the tries are in;
  - a list of designs that take a request with no ready, busy or full output, for hand reading only, never a label;
  - GO or STOP against step 7 and 8's marks.
- Checked by reproducing the pilot's numbers from its files.

### Task D2: safe design files

- `extender/build_corpus.py` refuses to write over an existing corpus.
- A merge script refuses repeated ids, exact copies (the same key as any kept design) and held-out kinds.
- Tests for each refusal.

---

# Part 4 - Paths and where the numbers come from

- **Pilot:**
  - log `initiator/logs/initiator_pilot_300_before_big_run_2026-11-14.jsonl`;
  - designs `extender/corpus_initiator_pilot_300_and_grown_2026-11-14.jsonl`;
  - labels `extender/labels_initiator_pilot_300_and_grown_2026-11-14.jsonl`;
  - grow log `extender/logs/grow_initiator_pilot_300_direct_calls_2026-11-15/` (`batch_queue.jsonl`: 150 steps; parents all prover-hard).
- **Open-source designs:** `extender/corpus_open_source_seeded_2026-10-28.jsonl` (148).
- **The best set:**
  - training file `extender/sft_train_good_weak_open_source_unlabeled_not_wrong_remaining_good_weak_2026-11-05.jsonl` (966 lines, 869 trained);
  - corpus `extender/corpus_good_weak_open_source_unlabeled_not_wrong_remaining_good_weak_2026-11-05.jsonl` (973 designs; 825 without a prover reading).
- **Kinds:**
  - test kinds `initiator/logs/kinds_unseen_100_even_2026-10-12.txt`;
  - reusable `initiator/catalog/kinds_reusable_911_even_2026-11-16.txt`.
- **Pools:** `initiator/exemplars.json`, `initiator/patterns.txt` (Universality 5 of 20 lines, flattened by `--even-seeds`), `initiator/design_traits.txt` (arrays 4 of 30 lines).
- **Checker settings:**
  - `initiator/run.py` `GRADE_KWARGS = dict(timeout_s=300, pdr_timeout_s=120, cover_depth="auto")`;
  - the pdr second opinion runs only when k-induction returns rc 4 (`oracle/grading.py` `_grade`). A design whose no-facts k-induction hits 300 s therefore has no pdr reading, which is why so many readings are `not_tried`.
- **Prices:**
  - pilot starts: $12.90 for 300, batched;
  - grow steps: $18.39 for 150, direct;
  - labels: $2.95 for 340;
  - 8 Nov trial: array designs $0.124, others $0.072, direct.
- **Speed:**
  - 150 grow steps took about 4.5 hours on the laptop;
  - a 300-question GPT batch took 188 minutes;
  - 300 design-writer tries took about 25 minutes, with the model on 2 GPUs.
- **Outside work (checked 14 Dec):**
  - STP, https://arxiv.org/abs/2502.00212: 32 proofs per conjecture; keeps pass rate in (0, 1/4].
  - Self-Instruct, https://arxiv.org/abs/2212.10560: 6 human-written plus 2 model-written examples per prompt; ROUGE-L below 0.7 to add.
  - Absolute Zero, https://arxiv.org/abs/2505.03335: reward of 1 minus the solve rate, and zero for tasks that are always or never solved.
