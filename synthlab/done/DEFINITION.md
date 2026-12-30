# What counts as a HARD design

Once Rishab approves this file, it never changes.

A design is HARD only if a script confirms all of these, with no AI model
involved. The one exception is the labeler in rule 5d.

Spare facts are removed first: any fact the 1-step proof doesn't need is taken
out, one at a time, longest first, until none can go. The order is fixed so a
rerun gives the same facts. "Its facts" below means the facts that are left.
The evidence lists every fact that was removed.

1. **Proven with its facts.** The property and every fact pass our 1-step
   check, using the shared allowed-forms rule (`oracle/fact_rule.py`).

2. **Not provable without facts.** With no facts, k-induction fails at 24 steps
   back, shown by a real counterexample, not a tool error.

3. **Too hard for pdr.** pdr gives no answer within 60 seconds (screening) or
   10 minutes (final hard set). A crash, parse error or out-of-memory never
   counts as "no answer". Luck plays a part in what pdr solves, so it is then
   asked 3 more times with other starting numbers, each time for a third of the
   main try: 20 seconds in the screening, about 3 minutes for the final hard
   set. An answer in any of them means the design is not hard.

4. **Every fact needed.**
   - Dropping any single fact makes the 1-step proof fail with a real
     counterexample.
   - At least 3 facts.
   - A grown design must need at least one fact its parent didn't: with only its
     parent's facts, the 1-step proof fails with a real counterexample. If it
     was made from two designs, that means both parents' facts together.

5. **Not fake.**
   - a. Under its input rules, one 30-cycle run from reset changes at least 80%
     of registers. Every output changes too, in that run or in another run from
     reset of at most 300 cycles, because a "ready" may only fall once a buffer
     is full. The runs must use inputs that obey the design's own assumes, so an
     assume that quietly pins an input can't pass as busy. An output that the
     text sets to a plain number is not counted. An output is also not counted if
     the property names it, and the property and the facts together prove it never
     changes. More than half of the outputs must still be left.
   - b. At most 1,500 lines.
   - c. Less than 80% alike to every design already kept: its parent, the
     designs kept before this run, and those kept earlier in the same run. Two
     comparisons, both with names and numbers hidden, and it must pass both:
     - The whole text. Alike means the 5-word runs two designs share, out of all
       the 5-word runs in both together, with comments and license headers
       removed.
     - Only the logic each property depends on, so an unused block can't hide a
       copy. At least one property must rest on logic less than 80% alike to
       that of every property already kept. If its other properties are copies,
       the new ones must need facts too: on their own they fail rule 2's test.
   - d. Passes the existing labeler and held-out-kinds filter. A design labeled
     "wrong" fails.

6. **No tricks in the design's own text.**
   - No `$initstate`, and no values picked by the solver.
   - No function, task, named constant or assertion changes a signal outside
     itself.
   - With or without the facts, no signal is set from two places.
   - An `assume` may only limit the design's inputs. It may look at outputs and
     earlier values to decide when (such as "valid stays high until ready"), but
     in every state some input must still be allowed.

**Who makes the designs.** Every design comes from the initiator or the extender
using GPT. Claude never writes or fixes one. The evidence for each design
records which GPT model made it. No template programs, no benchmark structure:
this is a rule for how designs are made, not something the script confirms.

**Time limits.** They depend on how fast the machine is, so never run more
checks at once than the machine has cores. Otherwise a crowded night makes
designs look hard. pdr's seconds are its own working time, after the design has
been read.

**Weekly model test** (Rishab runs it on Cannon): our current trained model
fails the design in one try. It is reported separately, and the count of HARD
designs doesn't wait for it.

If few designs pass, lower the run target, never the definition.
