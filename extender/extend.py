"""Extender step 4: structural and second-property extensions — the two
types where the invariant list is allowed to change.

New machinery beyond the distractor:
  dispositions   every parent invariant clause must be declared kept or
                 superseded; a silent deletion rejects the extension
                 BEFORE grading.
  P2-unaided     a second property that proves by k-induction without any
                 invariants teaches nothing; checked by stripping the
                 first property and grading the second alone.
  coupling       a structural extension must produce at least one clause
                 mentioning both new and existing state; its absence is
                 reported (the human reads it), not auto-rejected - except
                 for a part with an assertion of its own, where it is the
                 only link to the old design and is required (18 Oct 2026).
  sideways       a big move may add a part beside the existing logic with
                 ONE assertion of its own, held to the second-property
                 rules (new state read, needs facts alone) (18 Oct 2026).
  small storage  an array the step adds may hold at most 16 entries, all
                 its dimensions counted together, or as many as the
                 parent's own biggest array (not one built by a generate
                 loop, 23 Oct 2026); a deeper one is sent back before
                 grading (21 Oct 2026; 22 Oct 2026).

Inputs stay fixed, except the new lane of a PEER step (26 Oct 2026); new
state may get new OUTPUT ports (18 Oct 2026). Big steps and combinations
declare the streams of items they carry, and the checker searches for a
lost item before the proof (nothing_lost.py, 26 Oct 2026).

  venv/bin/python extender/extend.py --plan                      # the 5-seed plan
  venv/bin/python extender/extend.py --parent g0_014 --type structural --move GUARD --dry
  venv/bin/python extender/extend.py --parent g0_014 --type structural --move GUARD
  venv/bin/python extender/extend.py --parent g0_014 --type second
"""
import argparse
import json
import sys
from datetime import datetime
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(HERE))

from build_corpus import honest_lines                         # noqa: E402
from distractor import (DIFF_FORMAT, MODEL, EFFORT,           # noqa: E402
                        Spinner, dump, load_parent)
import asking                                                 # noqa: E402
import llm_client                                             # noqa: E402
# The checks live in step_checks.py since 28 Dec 2026; the names stay here
# for the runner and the tests that read them through this file.
from step_checks import (                                     # noqa: E402,F401
    aggregate_clause, array_shapes, BIG_MOVES, check_dispositions,
    compose_hidden_signals, const_value, declared_arrays, declared_types,
    expand_facts, expose_for_wrapper, generated_registers, grade_compose,
    grade_replicate, grade_step4, has_coupling_clause, identifiers,
    instance_coverage_gaps, MAX_EXPANDED, MAX_NEW_DEPTH, module_arrays,
    module_parameters, new_array_limit, new_input_error, out_of_scope,
    p2_new_ids, parent_sizes, _port_list_span, port_summary, ports_of,
    property_copy, remove_asserts, shown_facts, _split_outside_brackets,
    split_second_property_asserts, state_carriers, step_reads_reset,
    storage_depths, storage_too_deep, strip_diff_decoration,
    _SYSTEM_FUNCTION, system_function_error, system_function_facts,
    too_deep, wrappable, wrapper_regs)

MAX_TOKENS = 64000       # was 32000: on 30 Sep 2026, 12 answers on deep parents
                         # stopped at exactly 32,000 and were thrown away

SYSTEM_PROMPT = """\
You are extending a formally verified SystemVerilog module.

The module has a property proven by k-induction with the strengthening
invariants listed in the user message. Your job is to grow the design so
that it remains provable, but is harder.

The result is training data for teaching a model to discover invariants.
So the logic you add should read as though it exists for its own functional
reason. A reader should not be able to guess the invariant by noticing which
part of the module looks like scaffolding. Write the extension the way a
hardware engineer would write the next feature, not the way a proof author
would write a hint.

HARD RULES

1. The existing property text survives verbatim. Do not modify, move, or
   delete the existing assertion. Do not add assume or cover statements.
2. Emit a PATCH in the diff format given below. Never a rewritten module.
3. Keep every existing port as it is: do not remove, rename or retype one,
   and add no inputs. The one exception is a PEER step: its new lane gets
   an input stream of its own (its valid, its data and the like).
   You may add OUTPUT ports for new state, and a ready or busy output that
   tells a sender to wait. New state must be observable through an output,
   directly or through existing logic.
4. Match the module's own reset: every new register resets the same way,
   in the same kind of block, as the module's existing registers, and
   gets an initial value, matching the style already in the module.
5. Same Verilog subset as the module: synthesizable clocked blocks
   written like the module's own (the same clock edge and the same
   reset) and always @(*) logic, immediate assertions only, no concurrent
   SVA, no system tasks.
6. Do not use the -> implication operator. Yosys rejects it. Write !a || b.
7. Match the widths already in the module for data: a new register that
   holds the module's data takes the module's data width. Counters, indexes
   and credit counts are sized to the range they hold, as an engineer would
   (six credits need 3 bits, not 64). Do not multiply or divide wide free
   inputs; that makes the proof intractable.
8. If a new register's declared width admits values outside its reachable
   range, add an invariant clause bounding it.
9. Do not add a register that only copies one the module already has: a
   fact saying `new == old` means the new register adds nothing, and the
   extension is rejected.
10. Write repeated slots, lanes or stages as an array with a for loop
   (reg [7:0] len [0:7]), never as the same block written once per slot
   (q0_len, q1_len, ... q7_len). Copied text is not growth: a patch whose
   new lines are mostly copies of each other is rejected.
11. Declare sizes as parameters, the way real designs do: how many entries
   a storage array holds, and how many channels, lanes or stages there
   are, as #(parameter DEPTH = 4) in the module header or as a localparam,
   with arrays, loops and pointer widths sized from them. The design is
   proved with these values, and engineers prove a design at small sizes,
   so keep them small: 4 to 8 entries, never more than 16. All the
   entries of one array count together: an array with two dimensions
   holds both sizes multiplied (4 channels of 8 entries are 32 entries),
   and a packed array of words (reg [3:0][7:0] w) holds one entry per
   word. A step that adds an array of more than 16 entries is rejected
   before it is checked, unless the module already has a bigger array,
   not counting registers built by a generate loop: a new array that
   holds one entry for each of the same things (one per slave or channel
   the module already has) may then hold as many entries as the module's
   biggest array. An existing array may not be made deeper than that
   either, or than it already is when it is bigger, and a register
   declared inside a generate loop counts once for each pass of the loop.
   Only counts are kept small: every entry keeps the module's own data
   width (rule 7).
12. Never read the reset in a new assertion, its guard or a fact, directly
   or through a wire that copies it: they describe the design in normal
   operation, not what holds while reset is held. Checkers disagree about
   what an asynchronous reset does within a cycle, so a step whose new
   assertion, guard or facts read one is rejected before it is checked.
   An assertion that must skip the cycles of a reset can be guarded by a
   register the reset clears."""

# 26 Oct 2026, Rishab approved (change 5): rule 3 allowed no inputs, so
# every PEER step of the 21 and 23 Oct trials split an existing input;
# nothing in code checked the rule. new_input_error now does, with PEER as
# the one exception.

# 23 Oct 2026, review finding F4: rule 12. The generator's prompt has said
# the same since 22 Oct (initiator/prompts.py); a step on a design with an
# asynchronous reset could read it, and step_reads_reset now turns such a
# step away.

# 22 Oct 2026, review finding F12: rules 4 and 5 said "a reset in the
# existing if (rst) branch" and "always @(posedge clk) or always @(*)
# logic", but since 21 Oct one new design in five resets at once
# (always @(posedge clk or negedge rst_n), if (!rst_n)); a question about
# such a design asked for a reset style it does not use. They now ask for
# the module's own reset, whichever it is (so do REPLICATE, COMPOSE and the
# distractor's question).
# 22 Oct 2026, review finding F8: rule 11 now says that all the entries of
# one array count together; a step with 4 channels of 8 entries was sent
# back as too deep while its depth was already 8. And, review finding F1,
# that an array may match the module's own biggest one (new_array_limit).
# 23 Oct 2026, review finding: rule 11 also says that an existing array may
# not be made deeper and that a register in a generate loop counts once per
# pass, as too_deep now judges them. And, Rishab chose the same day, that
# registers built by a generate loop do not raise the limit for a new
# array (new_array_limit).

# 21 Oct 2026: STAGE, PEER, SUBUNIT and STORAGE each say that their sizes
# are parameters with small values for the proof (SYSTEM_PROMPT rule 11;
# Rishab: "make all 1-8 changes"). Real designs declare sizes as
# parameters and are proved at small sizes (ZipCPU proves his FIFOs at
# small depths); in the 21 Oct trial 5 of 10 storage steps ran out of the
# checker's 300 s.
MOVES = {
    "SPLIT": ("Take a quantity that is currently held in one register and "
              "divide it, so part of it lives in a new register some of "
              "the time."),
    "STAGE": ("Insert a pipeline register between a producer and a "
              "consumer. An update that currently completes in one cycle "
              "now takes two, with the in-flight value held in new state. "
              "When there are several stages, declare how many as a "
              "parameter or localparam (localparam STAGES = 4) and size "
              "the stage array from it, never more than 16."),
    "GUARD": ("Add an enable register that gates an existing update. The "
              "existing transition fires only when the new enable is set."),
    # 22 Oct 2026, review finding F8: an array per channel counts every
    # channel's entries together, which this text did not say
    # 26 Oct 2026, Rishab approved (change 5): every PEER step of the 21 and
    # 23 Oct trials split the existing input (by a data bit, an ID range or
    # a command type), and "shares a resource" was met with a counter over
    # two separate queues. The new lane now has its own input stream (the
    # one exception to SYSTEM_PROMPT rule 3), shares one real thing through
    # an arbiter, and the lane that loses waits.
    # 16 Nov 2026 (Rishab: "alright let's do it"): the arbiter takes turns.
    # The text offered "round robin or fixed priority", and 8 grown designs
    # of the 15 Nov pilot let steady traffic on one lane starve the other.
    "PEER": ("Add a second lane beside the existing one: similar logic with "
             "an input stream of its OWN (new input ports for its valid, its "
             "data and the like; this is the one step that may add inputs) "
             "and its own ready output. Never feed the new lane by "
             "splitting an existing input (by a data bit, an ID range or a "
             "command type): every existing input keeps doing exactly what "
             "it did. The two lanes share ONE real thing: the same storage "
             "array, the same output port or the same data path (one adder, "
             "one memory port, one bus), and an arbiter written as real "
             "logic decides each cycle which lane uses it. The arbiter is "
             "round robin: the lane that waited goes next, so steady "
             "traffic on one lane cannot shut the other out; never fixed "
             "priority, with the one exception below. The lane that loses "
             "waits: it keeps its item, its sender is told to wait through "
             "a ready or busy output, and the item is never dropped or "
             "overwritten, counted or not. If the existing lane has no way "
             "to make its sender wait, it wins every conflict (the "
             "exception), or you give it a ready output; the new lane then "
             "takes an item only in a cycle it can be served, so nothing it "
             "has taken is left waiting inside. "
             "Two separate queues joined only by a counter or a credit "
             "count do not share a real thing. Declare how many lanes there "
             "are as a parameter or localparam (localparam CHANNELS = 2), "
             "and give any storage it adds a parameter depth with a small "
             "value for the proof: 4 to 8 entries, never more than 16. All "
             "the entries of one array count together: an array with one "
             "row per channel (reg [7:0] buf_q [0:CHANNELS-1][0:DEPTH-1]) "
             "holds CHANNELS times DEPTH entries, and that product is what "
             "may not pass 16 (or the size of the module's own biggest "
             "array, when the new one holds an entry for each of the same "
             "things)."),
    "BOUND": ("Replace a constant limit with a register that can change, "
              "so the existing comparison is against state rather than a "
              "literal."),
    "LEDGER": ("Add a PAIR of event counters that log the two sides of an "
               "existing transition: issued/returned, pushed/popped, "
               "acquired/released, on/off. The counters are free-running "
               "and wrap at their width (do NOT guard the increments). "
               "Their difference is not stored in any register - it is an "
               "emergent fact - yet it must exactly track an existing "
               "piece of state (an occupancy, a pointer difference, a "
               "level flag), modulo the counter width. The invariant list "
               "MUST contain that difference relation, e.g. "
               "(n_in - n_out) == occupancy. Do not add a register that "
               "holds the difference; the relation must live only in the "
               "invariant. EVERY new register you add - the counters and "
               "any flag - must be an output port: a future wrapper must "
               "be able to state every invariant from outside the module, "
               "and a hidden register makes the child a dead end."),
    # 17 Oct 2026: an accepted step added a median of 12 lines, so six
    # rounds took a 73-line design to about 200 against real blocks of
    # about 1,900. These two grow a design by half or more in one step.
    # 18 Oct 2026: real blocks are about 5 modules and ours were 1, so the
    # new unit is now a module of its own (Rishab: "do all 6 changes").
    # 26 Oct 2026, Rishab approved (change 1): five kept designs dropped
    # work and counted or flagged it; dropping is refused counted or not.
    "SUBUNIT": ("Add a complete new functional unit that works with the "
                "existing logic, the way the next feature of a real block "
                "is added: for example a request queue in front of an "
                "existing input, a second channel that shares an existing "
                "resource, a control and status register bank that "
                "configures an existing behaviour, or a retry or backoff "
                "controller around an existing operation. It holds real "
                "state of its own (several registers and the logic that "
                "drives them). Its sizes (how many entries, requests or "
                "channels it holds) are parameters of the new module with "
                "small values for the proof: 4 to 8 entries, never more "
                "than 16. Write it as its own module, with its own "
                "ports, and instantiate it once inside the existing "
                "module, the way real blocks are built from sub-modules; "
                "a patch may begin with + lines, before any anchor, to put "
                "the new module at the top of the file. Facts and "
                "assertions can only name signals of the existing (top) "
                "module: bring each register of the new module that a "
                "fact needs out on an output port, connect that port to a "
                "wire in the existing module, and name the wire. Never "
                "write instance.signal. If the design already has "
                "sub-modules, the new one may work with them directly "
                "(see the list below). If the unit can refuse work in "
                "some state (it is full, busy or out of credits, or it "
                "takes a request only when it is idle), it must tell the "
                "sender to wait, through a ready or busy output the sender "
                "reads or by holding only the path that feeds the unit "
                "(see WAITING below), and never drop or overwrite work, "
                "counted or not: counting, flagging or raising an error "
                "bit for lost work does not make losing it acceptable."),
    # 18 Oct 2026: "on the path the property depends on" piled every
    # storage step onto one path (five buffers in a row in front of a
    # fixed table in the 18 Oct trial, all weak)
    # 21 Oct 2026, Gary's suggestion taken as general rules: storage built
    # the way real storage is built, and facts about what it holds (6% of
    # the 1,277 facts of the three growth trials were about stored entries)
    # 26 Oct 2026, Rishab approved (change 1): five kept designs of the 25
    # Oct study dropped data and counted or flagged it; dropping or
    # overwriting is refused counted or not (WAITING_RULE)
    "STORAGE": ("Add storage the design needs: a register file, FIFO or "
                "lookup table (an array with a write side and a read "
                "side), sized with the module's own widths, that holds "
                "values on their way to existing state or serves a new "
                "part with an assertion of its own. Build it the way real "
                "storage is built. Its depth is a parameter "
                "(#(parameter DEPTH = 4) or localparam DEPTH = 8) with a "
                "small value for the proof, 4 to 8 entries and never more "
                "than 16, and its pointers are sized from it. A queue "
                "keeps read and write pointers "
                "that wrap around, with full and empty worked out from the "
                "pointers (one extra wrap bit), not only from a separate "
                "count. When it is full or busy it tells the sender to wait "
                "through a ready output, and it never drops or overwrites "
                "data, counted or not (see WAITING below). "
                "An output register stage is welcome. The invariant list "
                "must relate the stored entries, or how many of them are "
                "in use, to the state around them, and at least one fact "
                "(or the new part's own assertion) must be about the "
                "stored values themselves, not only counts and pointers: "
                "for example an entry does not change while it waits, "
                "every valid entry holds what was written into it, or the "
                "read pointer points at the oldest valid entry."),
}


# The size a big step gives the storage it adds, drawn for each step by the
# run (batch.sample_task) and written into its question (16 Nov 2026,
# Rishab: "alright let's do it"). The questions' example is `#(parameter
# DEPTH = 4)`, and 78 of the stores the 86 kept designs of the 15 Nov pilot
# declare hold exactly 4 entries. The range is the one rule 11 keeps the
# proofs to (4 to 8); two lanes of 8 still fit MAX_NEW_DEPTH.
NEW_DEPTHS = (4, 5, 6, 7, 8)

DEPTH_TEXT = """
        Size of what you add: {depth} entries. A storage array or queue
        this step adds holds that many entries (for each lane, when there
        is one per lane), declared as a parameter or localparam with that
        value, unless it holds one entry for each of the same things as an
        array the design already has. The 4 in the examples is only an
        example: each step is handed its own size, so that designs
        differ."""

SIZE_TEXT = """
        Size: this is a substantial addition. The module now has {n} lines;
        your patch should add roughly {lo} to {hi} new lines ({share}),
        written out as real logic, not padding, comments, copies of
        existing lines or one block repeated per slot. Lines are counted
        with copies counted once."""

# 22 Oct 2026, review finding F1: a structural question on a design that
# already has an array of more than MAX_NEW_DEPTH entries says how big a
# new one may be (new_array_limit), so a table with one entry per existing
# slave is not cut to 16 for a design with 24 slaves.
ARRAY_ALLOWANCE_TEXT = """
        This design already has an array of {n} entries ({array} in
        module {module}). An array the step adds may hold up to {n}
        entries, all its dimensions counted together, when it holds one
        entry for each of the same things (one per slave, channel or slot
        the design already has); any other new array keeps 4 to 8
        entries, never more than {cap}."""

# 18 Oct 2026, hand review of two trials: every good step grew its design
# 1.4 to 1.7 times, inside the +50-75% the question asked for, so the size
# of a good design was set by the question. The two moves that stayed good
# (a sub-unit 5 of 5, storage 5 of 7) now ask to double the design
# (Rishab: "do all 6 changes").
DOUBLING_MOVES = ("SUBUNIT", "STORAGE")

# 21 Oct 2026: answers were cut off. In the 21 Oct trial 2 storage answers
# stopped at the 64,000-token limit (TRUNCATED) after the question asked
# designs of 381 and 397 lines for about as many new lines again, and
# other big answers there used up to 62,500 tokens. Once a design is over
# BIG_STEP_CAP lines, every step asks for BIG_STEP_FEWEST to BIG_STEP_CAP
# new lines, whatever the move (Rishab: "make all 1-8 changes").
# 22 Oct 2026, review finding F7: a sub-unit or storage step on a design of
# 241 to 300 lines was still asked for up to 375 new lines, more than a
# design over 300 lines is asked for. The cap now also holds whenever the
# usual ask goes over BIG_STEP_CAP (size_capped).
BIG_STEP_CAP = 300
BIG_STEP_FEWEST = 200


def _usual_ask(move, n):
    """(fewest, most) new lines for a design of `n` lines before the cap:
    about as much again for a sub-unit or storage step, half to three
    quarters for any other."""
    if move in DOUBLING_MOVES:
        return n, round(n * 1.25)
    return round(n * 0.5), round(n * 0.75)


def size_capped(move, n):
    """Is the ask for a design of `n` lines held at BIG_STEP_FEWEST to
    BIG_STEP_CAP? Yes for a design over BIG_STEP_CAP lines, and whenever
    the usual ask would go over BIG_STEP_CAP (22 Oct 2026)."""
    return n > BIG_STEP_CAP or _usual_ask(move, n)[1] > BIG_STEP_CAP


def size_target(verilog, move=None):
    """(lines now, fewest, most) new lines: a sub-unit or storage step
    roughly doubles a design, other big steps grow it by half to three
    quarters (Rishab, 17 Oct 2026: "we want to see rapid growth"); a
    design over BIG_STEP_CAP lines (21 Oct 2026), or one whose usual ask
    would go over BIG_STEP_CAP (22 Oct 2026), is asked for BIG_STEP_FEWEST
    to BIG_STEP_CAP. Lines are counted with copies counted once
    (honest_lines, 19 Oct 2026), so a design swollen by copied slots is
    not asked for still more."""
    n = honest_lines(verilog)
    if size_capped(move, n):
        return n, BIG_STEP_FEWEST, BIG_STEP_CAP
    return (n,) + _usual_ask(move, n)


def size_share(move, n=0):
    """size_target's request in words, for a design of `n` lines."""
    if n > BIG_STEP_CAP:
        return (f"at most {BIG_STEP_CAP} for a design over {BIG_STEP_CAP} "
                "lines, so that the whole answer fits in one reply")
    if size_capped(move, n):
        return (f"at most {BIG_STEP_CAP} in one step, so that the whole "
                "answer fits in one reply")
    return ("about as much again as it has now, so the design roughly "
            "doubles" if move in DOUBLING_MOVES
            else "half to three quarters of its current size")

# Batch-runner sampling policy, from measured state-bit returns per call:
# STAGE +9, SPLIT +9, PEER +7, BOUND +4, GUARD +1. GUARD is dead weight;
# second-property rarely grows the invariant list (kept for the shared-
# clause coupling case only).
# LEDGER back on (Rishab, 2026-09-06): the bookkeeping family is where
# a single model call struggles but our oracle+fixer loop still wins -
# so these rows are exactly the ones worth making.
# 17 Oct 2026: the big moves (SUBUNIT, STORAGE, PEER) now take most
# draws, so a lineage grows several times its first size in a run.
# 18 Oct 2026, hand review of the 17 Oct trial: the big moves gave 5 real
# designs out of 5, the small ones (STAGE k=1, SPLIT, BOUND, LEDGER's forced
# gating) 4 contrived ones out of 4, so the big moves take 12 draws in 17.
# 18 Oct 2026, both trials read by hand: SPLIT gave 0 good designs in 5,
# LEDGER 0 in 4, BOUND 0 in 1, so they are no longer drawn and their turns
# go to SUBUNIT and STORAGE; LEDGER's weight of 2 (Rishab, 6 Sep) is
# dropped with his "do all 6 changes". STAGE stays, in runs of 4 or 8.
# The moves remain for runs by hand (extend.py --move).
# 27 Oct 2026, Rishab approved: STAGE 0 (was 1). It asks for a row of
# registers that pass a value along, which the reviewer must turn down as
# only a delayed copy (question 5): all 3 STAGE steps reviewed were (18 Oct
# t008, 21 Oct t002, 23 Oct t028).
MOVE_WEIGHTS = {"STAGE": 0, "SPLIT": 0, "PEER": 3, "BOUND": 0, "GUARD": 0,
                "LEDGER": 0, "SUBUNIT": 7, "STORAGE": 6}
# 19 Oct 2026: kept 0 times in 8 in the 18 Oct good-growth trial, and a big
# step can now carry an assertion of its own; the type stays for runs by
# hand (extend.py --type second)
SECOND_PROPERTY_RATE = 0

# 19 Oct 2026: it asked for each stage written out, which is copied text
# (rule 10 of SYSTEM_PROMPT); now an array shifted by a loop
STAGE_K_TEXT = """
        Magnitude K={k}: insert a pipeline of {k} registers, held in an
        array of {k} stages that a for loop shifts along. The update that
        completed in one cycle now takes {k}+1, with {k} in-flight values
        each held in its own stage, and the invariant list must pin every
        stage."""

# 26 Oct 2026, Rishab approved (Gary's suggestion, the hardware expert):
# IBEX_FACT_PATTERNS, the last bullet of INVARIANT_RULES and a paragraph of
# the combining question, gives the fact patterns of the Ibex core's own buffer
# proofs (lowRISC Ibex, formal/icache/formal_tb.sv, its "internal
# (induction) assertions": the older-than order of its fill buffers, the
# requests-in-flight count, oldest first, the oldest buffer's address,
# one-hot selects), written as our same-cycle facts. Ibex is real hardware
# and not in the benchmark.
# 27 Oct 2026, Rishab approved: the 256-fact limit of expand_facts is told
# (MAX_EXPANDED); the transitive order fact on 8 entries is 336 by itself.
IBEX_FACT_PATTERNS = """\
- When the design keeps several entries (buffers, queue slots, requests
  in flight), these are the facts real processor engineers write for
  their proofs (the Ibex core's own buffer proofs):
  (1) order among entries: when entries carry an age or an order (an
  older-than table, sequence numbers), no busy entry is older than
  itself, two busy entries are never each older than the other, the
  order is transitive (three indexes: on more than 5 entries leave this
  one out, as on 8 it alone makes 336 facts), and any two busy entries
  are ordered, for example
  `forall k in 0..3, m in 0..3 where k != m: !(busy[k] && busy[m]) || (older[k][m] != older[m][k])`;
  (2) work in flight: what was requested minus what came back, added up
  over the entries, equals the count of requests still outstanding, and
  no entry has more replies than requests;
  (3) oldest first: an entry has started its work only when every older
  busy entry has finished;
  (4) the oldest busy entry's address is the address being sent out, and
  the entry after it holds the next address;
  (5) a select that picks one entry has at most one bit set, written as a
  sum (sel[0] + sel[1] + sel[2] + sel[3] <= 1)."""

# 21 Oct 2026: facts are same-cycle expressions with no system functions,
# which the benchmark's checker cannot read (system_function_facts below);
# and with sizes now parameters (SYSTEM_PROMPT rule 11), a compact fact's
# range is still written in numbers, the only form expand_facts reads
INVARIANT_RULES = """\
- Emit the COMPLETE new invariant list, not just what changed.
  Inductiveness is a property of the whole conjunction, so satisfy
  yourself that the full list closes the proof.
- The list must be sufficient: the property must be provable by
  k-induction from the design plus these invariants.
- Keep clauses as strong as the parent's. Generalising a clause to cover
  new state is correct. Weakening it until it happens to still hold is not.
- Add no clause you cannot justify. A clause that could be deleted without
  breaking the proof is noise in the corpus.
- Never copy a property into the invariant list. An invariant clause
  syntactically identical to any assertion is rejected outright.
- Good facts relate whole words to each other (a pointer equals a count
  plus the entries in flight; the credits held add up to the budget) and
  relate values the design moves from one cycle to the next (a stage holds
  what the stage before it held; an entry holds what was written into it).
  These are what provers find hard bit by bit; prefer them to long case
  lists over single bits.
- Every fact is a same-cycle boolean expression over the design's
  signals: it reads them as they are in one cycle. A relation across
  cycles is written between the registers that carry a value from one
  cycle to the next (a pipeline stage and the stage before it, a delay
  line, a stored entry, a captured copy), never with a system function:
  no $past, $stable, $rose, $fell, $changed, $countones, $onehot,
  $onehot0, $isunknown or $clog2 in a fact. The checker that scores the
  facts cannot read them, so a fact that uses one is rejected. Write a
  count of set bits as a sum (v[0] + v[1] + v[2]), and supersede a parent
  fact that uses one with the same relation written without it. The
  design's own assertions are not facts and may still use $past.
- A fact about every entry or stage of an array can be written once with
  an index, `forall k in 0..7: !v[k] || (tag[k] != 4'd15)`, and a fact
  about pairs of entries with two indexes,
  `forall k in 0..7, m in 0..7 where k != m: !(v[k] && v[m]) || (age[k] != age[m])`.
  Use index names that are not signals of the module. Write the range in
  numbers, the value a size parameter has (0..3 when DEPTH = 4), never
  its name. Each such fact is checked once for every index value, and
  written out that way the whole list may come to at most 256 facts."""
INVARIANT_RULES += "\n" + IBEX_FACT_PATTERNS

DISPOSITION_BLOCK = """\
For every invariant clause in the parent list, record what happened to it:

  kept        the clause appears verbatim in your new list
  superseded  the clause is no longer true, or is subsumed by a stronger
              clause. Name the replacing clause and give a one-line reason.
              If several new clauses jointly replace it, list them all in
              replaced_by — do not paste them into one string.

A parent clause that is neither kept nor declared superseded is a silent
deletion, and the extension is rejected before it is graded. Deleting a
clause is allowed. Deleting it quietly is not.

Example: the parent has `fault == (timer == 4'd0)`. You add a register that
latches an external error signal, so the fault output now has a second
source and the parent clause is false whenever that latch is set. The
correct disposition is superseded by `fault == (timer == 4'd0 || err_latch)`,
reason "the fault condition now has a second source"."""

# What a structural move's new state must do. LEDGER's counters only watch
# a transition: asked to write or gate something as well, the 17 Oct trial's
# ledger child added a gate that was always true (hand review, 18 Oct 2026).
EFFECT_RULE = """\
The new state must write, or gate the write of, something the property or
the parent invariants read. If your new logic only reads existing state and
never affects it, that is a distractor, not a structural extension."""

LEDGER_EFFECT_RULE = """\
The new counters observe an existing transition.
They do not need to write or gate anything: their difference must equal
existing state, and that relation goes in your invariant list."""

# 18 Oct 2026: with only the rule above, every new part had to change what
# the first property reads, so on a long chain they piled up on one path
# (five buffers in a row in front of a fixed table, all weak). A big move
# may now grow the design sideways instead, the way real blocks gain
# features (Rishab: "do all 6 changes"). grade_step4 holds the new
# assertion to the second-property rules and requires the coupling fact.
SIDEWAYS_EFFECT_RULE = """\
The new state must write, or gate the write of, something the property or
the parent invariants read - OR it may sit beside the existing logic as a
feature of its own, the way real blocks grow: it reads state the existing
facts describe, and it comes with ONE new assertion about the new part.
For that second way:
- put the assertion in the existing (top) module, in its own always block
  in the same style as the existing one;
- it must not prove without facts;
- it must read at least one register no existing assertion reads;
- at least one fact must name both new state and state the existing facts
  describe;
- never change or remove an existing assertion;
- in new_state below, say which existing state the part reads and what its
  assertion says; the induction_gap may break that assertion instead of
  the existing property.
New logic that only reads existing state, with no assertion of its own and
no effect on what the property reads, is a distractor, not a structural
extension."""

# 26 Oct 2026, Rishab approved (changes 1 and 2): the root-cause study of
# 25 Oct found 8 of 14 combined and second-lane designs losing data, 5 of
# them kept because the loss was counted or flagged; and the advice to hold
# the sender's enable low froze whole designs (run c2_004, step t033, lost
# route-table writes). Big moves get this block; COMPOSE and the partner
# question say the same in their own words.
# 16 Nov 2026 (Rishab: "alright let's do it"): its last paragraph. In the 15
# Nov pilot 8 grown designs starved an added lane or queue (the new queue
# emptied only while the old input was idle, `start_peer = in_ready &&
# !in_valid && ...`) and 2 froze because an added side queue emptied only
# on another output's ready.
WAITING_RULE = """\
WAITING. Never drop work, counted or not. When a part is full or busy, or
takes an item only in some states, the item waits and its sender is made
to wait; nothing is dropped, overwritten or ignored. Counting, flagging or
raising an error bit for a lost item does not make losing it acceptable.
Make the sender wait on the stream's own path only:
- a sender outside the module waits on a ready or busy OUTPUT (one you add
  or one the module has), low exactly in the cycles its item would not be
  taken;
- logic inside the module waits by holding only the registers that carry
  the stream (its valid, its data, its pointers), never by gating the
  module's enable for everything: that also stops the settings, table
  writes and other inputs that arrive meanwhile;
- whatever pause you add shows on an output, so whoever drives an input
  that is not taken while paused knows to wait.
What a part has taken must also get out. When two streams share a part or
an output they take turns, and the one that waited goes next, so steady
traffic on one can never hold the other back for good. A queue you add
empties on its own turn and its own receiver's ready: never only while
another stream is idle, and never on another output's ready.

"""

# 26 Oct 2026, Rishab approved (change 5): with SIDEWAYS_EFFECT_RULE's "must
# write, or gate the write of, something the property reads", the PEER
# steps of the 21 and 23 Oct trials pulled the new lane into the existing
# path and the existing lane stopped working as before. A second lane
# affects the existing logic only through the thing it shares.
PEER_EFFECT_RULE = """\
The second lane affects the existing logic in one way only: through the
one thing the lanes share and the arbiter that decides who uses it. While
the arbiter gives the shared thing to the second lane, the existing lane
waits; that wait is how the new state gates what the property or the
parent invariants read. Beyond the shared thing, leave the existing lane
as it was: do not route the second lane's items through the existing
lane's input, counters or state machine, and do not change anything the
existing lane does while the second lane is idle.
The second lane may also come with ONE new assertion of its own about the
arbiter or the shared thing:
- put the assertion in the existing (top) module, in its own always block
  in the same style as the existing one;
- it must not prove without facts;
- it must read at least one register no existing assertion reads;
- at least one fact must name both new state and state the existing facts
  describe;
- never change or remove an existing assertion;
- in new_state below, say what the assertion says; the induction_gap may
  break that assertion instead of the existing property."""

# 26 Oct 2026, Rishab approved (change 3): the checker, not the model,
# counts what is lost; the model only says where the items go. It counts
# what the SENDER hands over: counting only the items the design chose to
# take missed every drop in the 25 Oct study.
# 26 Oct 2026, Rishab approved ("fix these things"): the limits and the
# flush rule of nothing_lost.declaration_error are stated here too. The
# first real answers (GPT-6.1 Sol, 3 of 3) were sent back for rules the
# question never gave: two named the reset as the flush, one combination
# declared 4 streams.
# 27 Oct 2026, Rishab approved: the design's enable goes in offer or ready
# only when the design waits for it (r0_062 takes items whatever its
# enable, and "ce && in_valid" was refused as counting wrong), and the
# question gives rule 14: GPT's journal and state-machine streams, sent by
# the step's own new logic, were refused by it.
STREAMS_TEXT = """\
STREAMS. The checker counts, by itself, every item handed over to the part
your step adds or changes (an item is one request, data word, command or
event), and searches every input sequence for many cycles from the start
for an item that is neither delivered nor still held. A step it finds
losing an item is sent back. In "streams", declare each stream of items
the step adds or changes, at most 3 streams (the ones it adds or changes
most):
- name: a few words, for example "requests into the new queue";
- inputs: one entry for each place items enter, at most 4 inputs (two
  lanes that share one thing are one stream with two inputs), each with:
  offer: true in a cycle when the sender has an item for the stream. For a
    sender outside the design (its items arrive on input ports): its valid
    input, only input ports, with the design's enable ("en && in_valid")
    only when the design takes items only while the enable is high; when
    its handshake ignores the enable, the valid alone ("in_valid"). For a
    sender inside the design (logic it already has, logic you add, or in a
    combination the sending design): that sender's own valid signal
    ("st_v", "a_out_valid"), which stays true while it waits. Never fold in
    whether the item will be taken (full, busy, a grant, your new state):
    that belongs in ready. The offer may not read state your step adds
    that delivered or held also read: when the sender is logic your step
    adds (a state machine that sends on what it took in), start the stream
    where items come into that logic, or leave that stream out.
  ready: what tells the sender its item is taken this cycle. For a sender
    outside the design: the ready or busy output it reads ("in_ready" or
    "!busy_o"). For a sender inside: the condition under which its item is
    taken ("!q_full"), with the design's enable ("en && !q_full") only
    when taking an item waits for the enable.
    Write "" when the sender cannot be made to wait: then every cycle its
    offer is true counts as one item handed over, so the offer must be
    true for exactly one cycle per item;
- delivered: how many items leave the stream this cycle, taken by the part
  they are sent to ("q_pop", "out_valid && out_ready"; a true/false
  condition counts one, a sum counts several). An item thrown away on
  purpose because of what it is (a bad checksum, an address a setting
  filters out) may be counted here; one lost because a part was full or
  busy never may;
- held: how many items the stream holds now, counting every place an item
  can wait (queue entries, holding registers, an output stage): the name
  of a count the design keeps, a sum of 1-bit flags ("q_count",
  "slot_v[0] + slot_v[1]") or "0";
- flush: an input port that empties the stream on purpose (a clear, abort
  or flush command), or "" when there is none. Never the reset: the
  checker holds the reset only in the first cycle, so a reset never
  empties a stream there. Never the enable, and never the stream's own
  offer or ready signals.
Write every value as a Verilog expression over the top module's signals:
no prose, no instance.signal, no $ functions, and no subtraction in
delivered or held (name a wire of the design that holds a difference of
pointers at their own width). Never name a signal that counts or flags
lost items. {rule}

"""

STREAMS_RULES = {
    "STORAGE": ("This step must declare at least one stream through its "
                "storage. For a register file or lookup table the stream "
                "is its writes: an item is delivered when it is written."),
    "PEER": ("This step must declare the stream through the thing its two "
             "lanes share, with at least two inputs: the new lane's, whose "
             "offer reads its own new inputs, and the existing lane's, "
             "whose offer reads the inputs it had before."),
    "SUBUNIT": ("When the new unit holds or queues work (a queue, a buffer, "
                "holding registers), declare at least one stream through "
                "it, and a unit that adds an array must. Write [] only when "
                "it carries no items and adds no array (a timer, a "
                "controller); a register bank declares its writes."),
    "compose": ("This combination must declare at least one stream from "
                "the sending design through the part between them into the "
                "receiving one: its offer reads the sender's output wires, "
                "its ready, if any, is what drives the sender's ready, busy, "
                "request or valid input, and delivered counts the receiver "
                "taking the item, judged from what the receiver does: if it "
                "takes an item only in some states (only when idle, not "
                "while busy), delivered includes that condition."),
}


def streams_text(kind):
    """The STREAMS block for a big move or "compose" (26 Oct 2026)."""
    return STREAMS_TEXT.format(rule=STREAMS_RULES[kind])

# 18 Oct 2026: on a long chain the model could not see what earlier steps
# had added, and added the same kind of part again (a third, fourth and
# fifth buffer in a row). batch.py passes the family's steps in.
# 19 Oct 2026: also what other designs grown from this one added (two
# siblings added the same length guard) and what was tried on this design
# and rejected (the reviewer turned down the same credit pool three times).
HISTORY_TEXT = """\
Earlier steps on this design, oldest first:
{lines}
"""
SIBLINGS_TEXT = """\
Other designs already grown from this one added (do not add the same
feature again):
{lines}
"""
REJECTED_TEXT = """\
Tried on this design before and rejected (do not try these again):
{lines}
"""
NO_REPEAT_TEXT = """\
Give the design something it does not have yet. Do not add a part that
does the job of one of these again: another buffer in a row in front of
the same output, or a second count of something already counted, adds
size and nothing else.

"""


def history_text(history, siblings=None, rejected=None):
    if not (history or siblings or rejected):
        return ""
    out = ""
    if history:
        out += HISTORY_TEXT.format(lines="\n".join(
            f"  {i}. {h}" for i, h in enumerate(history, 1)))
    if siblings:
        out += SIBLINGS_TEXT.format(lines="\n".join(f"  - {s}"
                                                    for s in siblings))
    if rejected:
        out += REJECTED_TEXT.format(lines="\n".join(f"  - {r}"
                                                    for r in rejected))
    return out + NO_REPEAT_TEXT


# 19 Oct 2026: a new sub-module talked only to the top module, so a design
# collected parts that never worked with each other. The question now lists
# the sub-modules already there, so a new one can connect to them.
MODULES_TEXT = """\
Sub-modules already in this design:
{lines}
A new unit may take inputs from these modules' outputs or drive their
inputs (through wires in the top module, by changing their port
connections), so the parts work together as one system rather than each
talking only to the top module.

"""


def module_map(verilog, top):
    """`instance (module): inputs ...; outputs ...` for every sub-module a
    design instantiates."""
    import gates                      # gates imports this module
    out = []
    for mod, inst, _ in gates.instances(verilog, verilog, top):
        dirs = gates.port_directions(verilog, mod)
        ins = ", ".join(p for p, d in dirs.items() if d == "input")
        outs = ", ".join(p for p, d in dirs.items() if d == "output")
        out.append(f"  {inst} ({mod}): inputs {ins}; outputs {outs}")
    return out


def modules_text(verilog, top):
    lines = module_map(verilog, top)
    return MODULES_TEXT.format(lines="\n".join(lines)) if lines else ""


# 26 Oct 2026, Rishab approved (changes 1-3): {waiting}, {streams},
# {streams_step} and {streams_reply} carry the waiting rule and the
# STREAMS block of the big moves (build_prompt); they are empty for the
# other moves, whose question reads exactly as before.
STRUCTURAL_TEMPLATE = """\
Extension type: STRUCTURAL.

Add new state that INTERACTS with the state the property depends on, so the
parent's invariants are no longer sufficient and the invariant list must
grow to describe the coupling.

The move you must make:
{move}

The module:

{verilog}

The property, which you must not touch:
{property}

The parent's strengthening invariants:
{invariants}

{modules}{history}REQUIREMENTS SPECIFIC TO THIS TYPE

{effect_rule}

{waiting}{streams}Your new invariant list must contain at least one clause mentioning both a
new identifier and an existing one. That coupling clause is the point of
the extension. A clause about only new state is a fact bolted on the side.

WORK IT OUT BEFORE YOU WRITE THE PATCH

Answer these in order. The patch comes last, after you know what breaks.

1. new_state: which register or registers you are adding, and which existing
   signal each one writes or gates.

2. coupling: in one sentence, the relation that must hold between the new
   state and the existing state for the design to be correct.

3. induction_gap: a concrete state of the extended design that an induction
   engine will treat as a legal starting point, that the design can never
   actually reach, and from which the property fails within a cycle. The
   design must be able to sit in this state indefinitely with its enables
   held low, so that a counterexample starting there survives the full
   twenty-step induction window.

4. why_parent_insufficient: which parent invariant clauses fail to exclude
   that state, and why.

5. Then write the patch, {streams_step}then the full new invariant list.

{invariant_rules}

{disposition_block}

Diff format:
{diff_format}

Reply with JSON:
{{"new_state": "...", "coupling": "...", "induction_gap": "...",
  "why_parent_insufficient": "...", "patch": "...",{streams_reply}
  "invariants": ["..."], "dispositions": [...]}}"""

# 21 Oct 2026: this said new state is observed "through existing outputs",
# left from when the port list was fixed; SYSTEM_PROMPT rule 3 has allowed
# new OUTPUT ports since 18 Oct 2026, and every move text agrees with it
# (Rishab: "make all 1-8 changes", item 8c)
SECOND_TEMPLATE = """\
Extension type: SECOND PROPERTY.

Add a SECOND assertion about this module, proven from the SAME invariant
list as the first.

The module:

{verilog}

The existing property, which you must not touch:
{property}

The parent's strengthening invariants:
{invariants}

{history}REQUIREMENTS SPECIFIC TO THIS TYPE

The second property must be true of the design and must NOT be provable by
k-induction on its own without any invariants. If it proves unaided it
teaches nothing and the extension is rejected.

The second property must depend on state the first property already
depends on, so that at least one invariant clause is required by both. Two
properties needing disjoint clauses is two problems in one file, not an
extension.

The second property must ALSO read at least one register the first
property never mentions, so the invariant list has to say something new.
A second property whose signals are a subset of the first's is rejected:
it rides on the existing invariants and teaches nothing.

You may add new state if the second property needs it, but you do not have
to. If you do, the rules above about resets, initial values, and making new
state observable through an output (an existing one or a new OUTPUT port)
still apply.

Add the assertion as its own block, in the same style as the existing one:

    always @(posedge clk)
        <optional guard> assert (<expression>);

WORK IT OUT BEFORE YOU WRITE THE PATCH

1. claim: what the second property asserts, in one sentence.

2. shared_state: which registers both properties depend on.

2b. new_state: which register the second property reads that the first
    does not (required — add state if the design has no candidate).

3. not_inductive_alone: a concrete state that satisfies the second property,
   violates the invariant list, and steps to a violation of the second
   property. The design must be able to hold this state indefinitely with
   enables low.

4. shared_clause: which invariant clause or clauses are needed by both
   properties, and why each is needed by each.

5. Then write the patch and the full invariant list.

{invariant_rules}

{disposition_block}

Diff format:
{diff_format}

Reply with JSON:
{{"claim": "...", "shared_state": "...", "new_state": "...",
  "not_inductive_alone": "...", "shared_clause": "...", "patch": "...",
  "invariants": ["..."], "dispositions": [...]}}"""

_DISPOSITION_ITEMS = {
    "type": "array",
    "items": {
        "type": "object",
        "properties": {
            "clause": {"type": "string"},
            "status": {"type": "string", "enum": ["kept", "superseded"]},
            "replaced_by": {"type": "array", "items": {"type": "string"}},
            "reason": {"type": "string"},
        },
        "required": ["clause", "status", "replaced_by", "reason"],
        "additionalProperties": False,
    },
}

# 26 Oct 2026, Rishab approved (change 3): the streams a step declares for
# the checker's own nothing-lost search (nothing_lost.py). Strict
# structured output needs fixed keys: a stream with no ready, or no flush,
# writes "", a step with no stream writes [].
_STREAM_ITEMS = {
    "type": "array",
    "items": {
        "type": "object",
        "properties": {
            "name": {"type": "string"},
            "inputs": {"type": "array", "items": {
                "type": "object",
                "properties": {"offer": {"type": "string"},
                               "ready": {"type": "string"}},
                "required": ["offer", "ready"],
                "additionalProperties": False}},
            "delivered": {"type": "string"},
            "held": {"type": "string"},
            "flush": {"type": "string"},
        },
        "required": ["name", "inputs", "delivered", "held", "flush"],
        "additionalProperties": False,
    },
}
# the moves that declare streams: the ones that add a whole piece of design
STREAM_MOVES = BIG_MOVES


def _schema(reasoning_fields, streams=False):
    """`streams`: the answer declares its streams right after the patch,
    before the facts, so the model names the signals of the code it has
    just written (26 Oct 2026, change 3)."""
    props = {f: {"type": "string"} for f in reasoning_fields}
    props["patch"] = {"type": "string"}
    if streams:
        props["streams"] = _STREAM_ITEMS
    props["invariants"] = {"type": "array", "items": {"type": "string"}}
    props["dispositions"] = _DISPOSITION_ITEMS
    return {"type": "object", "properties": props,
            "required": list(props), "additionalProperties": False}


# 21 Oct 2026: in the 21 Oct trial 2 of 10 combinations were kept. The
# reviewer turned down a font bitmap row (8 one-bit pixels) fed in as a
# 32-bit brightness sample, and a source with no way to wait feeding a
# queue that can refuse; the two that failed UNUSED_COPIES at 69% padded a
# 64-bit word with zeros into a 128-bit input, which leaves 1,536 of the
# receiver's flip-flops holding zero for ever (measured with yosys: fed
# from a real source instead, the share is 101%). So requirement 1 and the
# partner question (PARTNER_TEMPLATE) now ask that the parts fit at the
# wires: widths that match or a conversion that keeps the meaning, and a
# sender that waits instead of losing data (Rishab: "make all 1-8
# changes", item 6).
# 26 Oct 2026, Rishab approved (changes 1, 2, 4 and 7): the forced register
# stage produced one-cycle-late copies (proven in 5 designs of the 25 Oct
# study) while the DECORATIVE guard it was for never fired (0 of 36
# combinations); the advice to hold A's enable low froze whole designs
# (t033 and c2_004 lost route-table writes); 8 of 12 partner answers called
# a receiver that refuses "never refuses". The part between the designs now
# does a real job, waiting holds back only the stream's own path, refusal
# is judged from what the receiver does, and either design may send.
# 27 Oct 2026, Rishab approved: mirror ports go to outputs of the wrapper.
# On a wire inside it, the registers only they read count as unused
# (r0_092 with r0_076 measured 67% that way, 100% on outputs), and 38 of
# the 213 starting pairs of the GPT-6.1 Sol run would fall under 70%.
COMPOSE_TEMPLATE = """\
Extension type: COMPOSE.

Wire the two verified modules below together into one system: one
design's results feed the other's inputs, in your plan's direction when
you have a plan (A to B, or B to A), through a part that does a real job
between them. You write ONLY the wrapper; both parent modules are
appended verbatim by the harness — do not repeat or modify them.

Module A:

{verilog_a}

A's property: {property_a}
A's invariants: {invariants_a}

Module B:

{verilog_b}

B's property: {property_b}
B's invariants: {invariants_b}

{plan}REQUIREMENTS

1. The wrapper instantiates A once and B once, and connects a value one of
   them produces to an input the other consumes. Below, the sender is the
   design that produces the value and the receiver the one that takes it.
   Connect them the way a real design would: what the sender sends must
   mean something to the receiver (data into a data input, an event into
   a start or trigger input, a request into a request input), never a
   value forced into an input that expects something else. The part
   between them must do a real job: a buffer that holds items and makes
   the sender wait when the receiver cannot take them, a conversion that
   keeps the meaning (a width, format or encoding change), or an arbiter
   that shares one input of the receiver between sources. A plain wire
   does no job, and neither does a register that only passes the value on
   one cycle later: never add a register just to have one. The two must
   also fit at the wires:
   - Widths: connect signals of the same width, or convert the value in a
     way that keeps its meaning and say how in glue_scheme. A number (a
     count, an address, a sample) may be zero- or sign-extended into a
     wider input, since it is still the same number, and a wider value
     may be cut down to the field the input expects. Eight 1-bit font
     pixels packed in a byte are not a 32-bit brightness sample. Do not
     pad a data word with zeros to fill a wider data input: the part of the
     receiver that stores the padding never changes and does no work.
   - Waiting: decide from what the receiver does whether it can refuse
     work, not from its signal names: it can when, in some state, it
     ignores or loses what arrives at an input (it takes a request only
     when it is idle, it is busy for several cycles after a start, it
     overwrites a value not yet used, or its full, busy or ready signal
     goes low). Then the part between them holds the item and makes the
     sender wait on the stream's own path: through the sender's ready or
     busy input, or by holding back the request, start or valid input that
     begins its next item; when the items come from outside the wrapper,
     show the wait on a ready output of the wrapper. Never drop data,
     counted or not: counting, flagging or raising an error bit for dropped
     data does not make dropping it acceptable.
   - Enables: connect each design's enable (the input that, when low,
     leaves all its state unchanged) straight to the wrapper's own enable
     input. Never hold it low to make the design wait, and never use it as
     the stream's valid, while that design's other control inputs come from
     outside: while it is low the design ignores them, so settings, table
     writes and requests that have nothing to do with the stream are lost.
2. Expose any per-parent signal your invariants mention as a named
   top-level wire. NEVER write inst.signal — hierarchical references are
   rejected (the toolchain silently turns them into dangling wires).
   Where a parent's facts need an internal register, the parent carries a
   mirror output port for it (for example `assign count_o = count;`):
   connect that port to an output of the wrapper and state the fact
   through it. Connected only to a wire inside the wrapper, the register
   behind it counts as unused, and too much unused state turns the
   combination down.
3. The wrapper contains exactly ONE new assertion about the composed
   behaviour, guarded by an antecedent where natural.
4. The invariant list must contain every parent clause renamed to the
   wrapper's wires (one copy each), plus the facts your new assertion
   needs that neither parent's list has: usually a fact linking the two
   designs across the connection (what the sender has produced and what
   the receiver or the part between them holds), or one about the part
   between them when it holds state.
5. Same clock and reset names as the parents. Every new register resets
   the way the parents' registers do, in the same kind of block, and gets
   an initial value. Registers that carry data match the parents' widths;
   counters are sized to their range. Do not add a register that
   only copies a register a parent already has, or one that only passes
   a value on one cycle later.
6. No assume, no cover, no -> implication, no system tasks. Each fact is
   a same-cycle expression with no system function ($past, $stable,
   $countones, $onehot, ...): the checker that scores the facts cannot
   read them.

{ibex_patterns}

{streams}WORK IT OUT BEFORE YOU WRITE THE WRAPPER

1. glue_scheme: which design sends what to which, the job of the part
   between them (a buffer that makes the sender wait, a conversion that
   keeps the meaning, or an arbiter), what it holds if anything, and when
   it moves; two sentences.
2. induction_gap: a state of the combined design that satisfies your
   property, can be held indefinitely with enables low, and steps to a
   property violation; it is unreachable only because of how the two
   designs are connected.
3. why_parents_insufficient: why neither parent's invariants exclude it.
4. Then the wrapper module, then streams (see STREAMS above), then the
   complete invariant list. The wrapper field is PLAIN Verilog module
   source — not a diff, no +/- line prefixes, no ---/+++/@@ headers.

FIELD NOTES for the JSON reply — antecedents and sanity_covers are
VERILOG BOOLEAN EXPRESSIONS over top-level signals, never descriptions:
- antecedents: the guard of your new assertion. If it is written
  `if (pool == 4'd0) assert (...)` the antecedent is "pool == 4'd0".
  If unconditional, use [].
- sanity_covers: one or two expressions you believe genuinely reachable
  from reset, e.g. "pool == 4'd6". Prose like "pool reaches zero
  after all credits are held" is rejected before grading.

Reply with JSON: {{"glue_scheme": "...", "induction_gap": "...",
 "why_parents_insufficient": "...", "top_module": "...", "wrapper": "...",
 "streams": [...], "antecedents": [...], "sanity_covers": [...],
 "invariants": ["..."]}}"""


# 26 Oct 2026, Rishab approved (change 7): the plan is made from ports and
# purposes alone, and 8 of 12 partner answers of the 25 Oct study said the
# receiver never refuses, at least twice falsely; the plan's direction is
# kept (9 of 21 plans send from B to A) and checked against the code.
PLAN_TEXT = """\
You picked B to work with A. The combined system: {system}
Planned connection: {connection}
The plan was made from the two designs' ports and purposes alone. Build
the wrapper the way you planned, in the plan's direction, but check it
against the code above first: decide from what the receiver does whether
it can refuse work (it ignores or loses an input in some state, for
example it takes a request only when it is idle), whatever the plan says.

"""


def compose_prompt(pa, pb, plan=None):
    """The COMPOSE question for A and B; `plan` is the model's own partner
    choice ({"system", "connection"}), when it chose B (19 Oct 2026). It
    asks for the stream from one design into the other (26 Oct 2026)."""
    return COMPOSE_TEMPLATE.format(
        verilog_a=pa["verilog"], verilog_b=pb["verilog"],
        property_a="; ".join(pa["property"]),
        property_b="; ".join(pb["property"]),
        invariants_a="; ".join(shown_facts(pa)) or "(none)",
        invariants_b="; ".join(shown_facts(pb)) or "(none)",
        plan=PLAN_TEXT.format(system=plan.get("system", ""),
                              connection=plan.get("connection", ""))
        if plan else "",
        streams=streams_text("compose"),
        ibex_patterns=IBEX_FACT_PATTERNS)


# --- the partner for a combination (19 Oct 2026) ---
# Partners drawn at random from a fitting hardware group gave 1 borderline
# design in about 20 tries: font pixels fed to an audio filter, power steps
# fed to an image transform. The model now sees a short list of small
# starting designs, with what each is for and its ports, and picks the one
# a real chip would wire to A, or says none fits. 21 Oct 2026: the pick must
# also fit at the wires, widths and waiting (see COMPOSE_TEMPLATE).

# 26 Oct 2026, Rishab approved (changes 2 and 7): "can refuse" was defined
# by signal names, and 8 of 12 partner answers said the receiver never
# refuses, at least twice falsely; 9 of 21 plans send from B to A; an
# enable held low is not a way to wait.
PARTNER_TEMPLATE = """\
Design A, a formally verified SystemVerilog module:

{card_a}

Candidate partners, each a verified module of its own:

{cards}

Pick the ONE candidate that a real chip would wire to design A, so that
together they form one system that does something neither does alone.
Either may send to the other.
What one sends must mean something to the other: data into a data input,
an event into a trigger or enable, a request into a request input. Never
force a value into an input that expects something else: pixels are not
audio samples, and a status word is not random-number seed material.

The connection must also fit at the wires:
- Widths: an output drives an input of the same width, or the value is
  converted in a way that keeps its meaning, and you say how. A number (a
  count, an address, a sample) may be zero- or sign-extended into a wider
  input, since it is still the same number, and a wider value may be cut
  down to the field the input expects. Eight 1-bit font pixels packed in
  a byte are not a 32-bit brightness sample. A data word padded with
  zeros to fill a wider data input does not fit: the part of the receiver
  that stores the padding never changes and does no work.
- Waiting: decide from what the receiving design does whether it can
  refuse or stall, not from its signal names. It can when, in some state,
  it ignores or loses what arrives at an input: it takes a request only
  when it is idle, it is busy for several cycles after a start, it
  overwrites a value not yet used, or its full, busy or ready signal goes
  low. A design with no full, busy or ready signal can still refuse. If
  it can, the sending design must be able to wait on its own path,
  through a ready or busy input of its own, or a request, start or valid
  input that can be held back while the rest of it keeps running, so that
  no data is ever dropped, counted or not. Holding a design's enable low
  does not count as waiting: it also stops that design's settings, table
  writes and other inputs. A sender that cannot be made to wait cannot
  feed a receiver that can refuse.

If no candidate would really be wired to A this way, answer "none"; that
is a good answer when nothing fits.

Reply with JSON:
- choice: the candidate's id, or "none";
- system: one sentence on what the combined design does (or why none fits);
- connection: which output drives which input, in which direction (A to
  B or B to A), the width on each side and how a difference is
  converted, what the value means at that input, in which states the
  receiver ignores or loses what arrives, and how the sender waits when
  the receiver cannot take more (only if the receiver takes every input
  in every state, say so and why)."""

PARTNER_SCHEMA = {"type": "object",
                  "properties": {"choice": {"type": "string"},
                                 "system": {"type": "string"},
                                 "connection": {"type": "string"}},
                  "required": ["choice", "system", "connection"],
                  "additionalProperties": False}


def design_card(row, by_id=None, grown=None):
    """id, module, size, purpose and ports of one design."""
    root, by_id = row, by_id or {}
    while root.get("parent") and root["parent"] in by_id:
        root = by_id[root["parent"]]
    purpose = " ".join((root.get("construct") or "(not recorded)").split())
    ins, outs = port_summary(row["verilog"], row["top_module"])
    lines = [f"[{row['id']}] module {row['top_module']} "
             f"({honest_lines(row['verilog'])} lines)",
             f"  purpose: {purpose}"]
    if grown:
        lines.append("  grown since: " + "; ".join(grown))
    lines += [f"  inputs: {', '.join(ins)}", f"  outputs: {', '.join(outs)}"]
    return "\n".join(lines)


def partner_prompt(parent, candidates, by_id=None, history=None):
    return PARTNER_TEMPLATE.format(
        card_a=design_card(parent, by_id, history),
        cards="\n\n".join(design_card(c, by_id) for c in candidates))


def _compose_schema():
    props = {f: {"type": "string"} for f in
             ("glue_scheme", "induction_gap", "why_parents_insufficient",
              "top_module", "wrapper")}
    # the stream from one design into the other, right after the wrapper
    # (26 Oct 2026, Rishab approved, change 3)
    props["streams"] = _STREAM_ITEMS
    for f in ("antecedents", "sanity_covers", "invariants"):
        props[f] = {"type": "array", "items": {"type": "string"}}
    return {"type": "object", "properties": props,
            "required": list(props), "additionalProperties": False}


COMPOSE_SCHEMA = _compose_schema()

REPLICATE_TEMPLATE = """\
Extension type: REPLICATE.

Instantiate the verified module below N={n} times behind a SHARED CREDIT
POOL, and prove one property of the pool.

You write ONLY the wrapper module. The parent module is appended verbatim
by the harness — do not repeat it, do not modify it, do not rename it.

The parent module:

{verilog}

Its property (it lives inside every instance and must still prove):
{property}

Its strengthening invariants (true of each instance):
{invariants}

REQUIREMENTS

1. The wrapper instantiates the parent exactly {n} times and owns a credit
   pool: a shared budget register of TOTAL credits. An
   instance can only gain a unit of its resource when the pool has a free
   credit; a credit returns to the pool when the work it paid for
   finishes. The wrapper may rely only on signals the parent exposes
   through its ports. Every copy's results must be used: route each copy's
   outputs to the wrapper's outputs or into the wrapper's logic (for
   example a mux by grant), and never XOR copies' results together just to
   keep them alive.
2. Expose every per-instance signal your invariants mention as a named
   top-level wire with an instance-numbered name (t0..t{last}, h0..h{last}).
   NEVER write inst.signal — hierarchical references are rejected: the
   toolchain silently turns them into dangling wires. Where the parent's
   facts need an internal register, the parent carries a mirror output
   port for it (for example `assign count_o = count;`): connect that port
   to a wrapper wire per instance and state the fact through it.
3. The wrapper contains exactly ONE new assertion: a property of the pool,
   immediate assertion, guarded by an antecedent where natural.
4. The invariant list must contain, for EVERY parent clause, one renamed
   copy per instance ({n} copies each), PLUS at least one clause that is a
   genuine sum or reduction across all {n} instances (for example
   pool + t0 + ... + t{last} == TOTAL). Per-instance and pairwise clauses
   do not count as that aggregate.
5. Same clock and reset names as the parent, and the parent's own kind
   of reset: every new register resets the same way, in the same kind of
   block, as the parent's registers, and gets an initial value. New
   registers that carry data match the parent's widths; counters are
   sized to their range. Watch summation width:
   zero-extend operands so the sum
   cannot wrap.
6. No assume, no cover, no -> implication, no system tasks. Each fact is
   a same-cycle expression with no system function ($past, $stable,
   $countones, $onehot, ...): the checker that scores the facts cannot
   read them.

WORK IT OUT BEFORE YOU WRITE THE WRAPPER

1. pool_scheme: how credits move between pool and instances, two sentences.
2. induction_gap: a state of pool + instances that satisfies your property,
   violates the aggregate clause, can be held indefinitely with all enables
   low, and steps to a property violation.
3. why_aggregate_needed: why no collection of per-instance clauses excludes
   that state.
4. Then the wrapper module, then the complete invariant list. The wrapper
   field is PLAIN Verilog module source — not a diff, no +/- line
   prefixes, no ---/+++/@@ headers.

FIELD NOTES for the JSON reply — antecedents and sanity_covers are
VERILOG BOOLEAN EXPRESSIONS over top-level signals, never descriptions:
- antecedents: the guard of your new assertion. If it is written
  `if (pool == 4'd0) assert (...)` the antecedent is "pool == 4'd0".
  If unconditional, use [].
- sanity_covers: one or two expressions you believe genuinely reachable
  from reset, e.g. "pool == 4'd6". Prose like "pool reaches zero
  after all credits are held" is rejected before grading.

Reply with JSON: {{"pool_scheme": "...", "induction_gap": "...",
 "why_aggregate_needed": "...", "top_module": "...", "wrapper": "...",
 "antecedents": [...], "sanity_covers": [...], "invariants": ["..."]}}"""


def _replicate_schema():
    props = {f: {"type": "string"} for f in
             ("pool_scheme", "induction_gap", "why_aggregate_needed",
              "top_module", "wrapper")}
    for f in ("antecedents", "sanity_covers", "invariants"):
        props[f] = {"type": "array", "items": {"type": "string"}}
    return {"type": "object", "properties": props,
            "required": list(props), "additionalProperties": False}


REPLICATE_SCHEMA = _replicate_schema()

STRUCTURAL_SCHEMA = _schema(
    ["new_state", "coupling", "induction_gap", "why_parent_insufficient"])
# 26 Oct 2026, Rishab approved (change 3): the big moves declare their
# streams; STRUCTURAL_SCHEMA stays as it was for the other moves
STREAM_STRUCTURAL_SCHEMA = _schema(
    ["new_state", "coupling", "induction_gap", "why_parent_insufficient"],
    streams=True)


def structural_schema(move):
    """The structural schema for `move`: with streams for the big moves
    (26 Oct 2026), as before for the others."""
    return STREAM_STRUCTURAL_SCHEMA if move in STREAM_MOVES \
        else STRUCTURAL_SCHEMA


SECOND_SCHEMA = _schema(
    ["claim", "shared_state", "new_state", "not_inductive_alone",
     "shared_clause"])

# The model's account of each extension, above all the fake state that
# fools the proof (induction_gap, not_inductive_alone): the reasoning a
# second training run learns from. Both runners save it through
# keep_reasoning; until 4 Oct 2026 batch.py did not, and 372 rows lost it.
REASONING_FIELDS = ("new_state", "coupling", "induction_gap",
                    "why_parent_insufficient", "claim", "shared_state",
                    "not_inductive_alone", "shared_clause", "pool_scheme",
                    "why_aggregate_needed", "glue_scheme",
                    "why_parents_insufficient")


def keep_reasoning(out, record):
    for k in REASONING_FIELDS:
        if k in out:
            record[k] = out[k]
    return record

# a synthlab run may change the words above (asking.py); nothing otherwise
asking.words("extender", globals())

# One structural move per seed, five diverse seeds. Distractor and second
# property run on the same five, so the by-hand reading covers 15 results.
PLAN = [
    ("g0_014", "token_bucket", "GUARD"),
    ("g0_035", "pwm_dimmer", "STAGE"),
    ("g0_036", "watchdog", "BOUND"),
    ("g0_043", "stack_hwm", "SPLIT"),
    ("g0_046", "rr_arbiter_pri", "PEER"),
]


# --- prompt / call / grade ---

def build_prompt(parent, ext_type, move=None, n=6, k=1, history=None,
                 siblings=None, rejected=None, depth=None):
    """`history`: the family's earlier steps, oldest first, as
    promote.history gives them; `siblings`: what other designs grown from
    this one added (promote.children); `rejected`: what was tried on this
    design and rejected (structural and second property only); `depth`:
    the size drawn for a big step's new storage (NEW_DEPTHS), or None for
    the question as it read before 16 Nov 2026."""
    if ext_type == "replicate":
        return REPLICATE_TEMPLATE.format(
            n=n, last=n - 1, verilog=parent["verilog"],
            property="\n".join(parent["property"]),
            invariants="\n".join(shown_facts(parent)))
    tmpl = STRUCTURAL_TEMPLATE if ext_type == "structural" else SECOND_TEMPLATE
    fields = dict(
        verilog=parent["verilog"],
        property="\n".join(parent["property"]),
        invariants="\n".join(shown_facts(parent)),
        invariant_rules=INVARIANT_RULES,
        disposition_block=DISPOSITION_BLOCK,
        diff_format=DIFF_FORMAT,
        history=history_text(history, siblings, rejected))
    if ext_type == "structural":
        fields["modules"] = modules_text(parent["verilog"],
                                         parent.get("top_module", ""))
        # a second lane affects the old logic only through what it shares
        # (26 Oct 2026, Rishab approved, change 5)
        fields["effect_rule"] = (LEDGER_EFFECT_RULE if move == "LEDGER"
                                 else PEER_EFFECT_RULE if move == "PEER"
                                 else SIDEWAYS_EFFECT_RULE if move in BIG_MOVES
                                 else EFFECT_RULE)
        # 26 Oct 2026, Rishab approved (changes 1-3): big moves get the
        # waiting rule and declare their streams; the others read as before
        stream_move = move in STREAM_MOVES
        fields["waiting"] = WAITING_RULE if stream_move else ""
        fields["streams"] = streams_text(move) if stream_move else ""
        fields["streams_step"] = ("then streams (see STREAMS above), "
                                  if stream_move else "")
        fields["streams_reply"] = ' "streams": [...],' if stream_move else ""
        fields["move"] = f"{move}   {MOVES[move]}"
        if move == "STAGE" and k > 1:
            fields["move"] += STAGE_K_TEXT.format(k=k)
        if move in BIG_MOVES:
            n, lo, hi = size_target(parent["verilog"], move)
            fields["move"] += SIZE_TEXT.format(n=n, lo=lo, hi=hi,
                                               share=size_share(move, n))
            if depth:
                fields["move"] += DEPTH_TEXT.format(depth=depth)
        limit, biggest = new_array_limit(parent["verilog"],
                                         [parent.get("top_module", "")])
        if limit > MAX_NEW_DEPTH:
            fields["move"] += ARRAY_ALLOWANCE_TEXT.format(
                n=limit, array=biggest[1], module=biggest[0],
                cap=MAX_NEW_DEPTH)
    return tmpl.format(**fields)


def call_model(prompt_text, schema):
    text, usage, stop = llm_client.call_claude(
        model=MODEL, max_tokens=MAX_TOKENS, system=SYSTEM_PROMPT,
        user=prompt_text, schema=schema, effort=EFFORT)
    return (None if text is None else json.loads(text)), usage, stop


def report(record, ext_type):
    if ext_type in ("replicate", "compose"):
        print(f"\nwrapper:\n{record.get('wrapper', '<none>')}\n")
        if "aggregate_clause" in record:
            print("aggregate:", record["aggregate_clause"])
        if "child_state_bits" in record:
            print(f"state bits: {record.get('parent_state_bits')} -> "
                  f"{record.get('child_state_bits')}")
    else:
        print(f"\npatch:\n{record.get('patch', '<none>')}\n")
    print("invariants:", json.dumps(record.get("invariants", []), indent=1))
    print("dispositions:", json.dumps(record.get("dispositions", []), indent=1))
    if "state_grew" in record:
        print(f"state: {record['parent_state_bits']} -> "
              f"{record['child_state_bits']} bits "
              f"(new ids: {', '.join(record['new_identifiers']) or 'none'})")
    if ext_type == "structural":
        print(f"coupling clause present: {record.get('has_coupling_clause')}")
        if record.get("own_property"):
            print(f"its own assertion: {record['own_property']}")
    if ext_type == "second":
        print(f"second property: {record.get('second_property')}")
        print(f"P2 unaided tier: {record.get('p2_unaided_tier')}")
    # what the checker's own nothing-is-lost search found (26 Oct 2026,
    # Rishab approved, change 3); the glue clause it replaced is gone
    if "nothing_lost" in record:
        nl = record["nothing_lost"]
        print(f"nothing lost: {nl['result']} (depth {nl['depth']}, "
              f"{nl['seconds']} s)")
    print(f"verdict: {record['verdict']} - "
          f"{record.get('reason', record.get('error'))}")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--parent")
    p.add_argument("--type",
                   choices=["structural", "second", "replicate", "compose"])
    p.add_argument("--parent2", help="second parent for compose")
    p.add_argument("--move", choices=sorted(MOVES))
    p.add_argument("--instances", type=int, default=6,
                   help="N for replicate (default 6)")
    p.add_argument("--k", type=int, default=1,
                   help="magnitude for STAGE (default 1)")
    p.add_argument("--dry", action="store_true")
    p.add_argument("--plan", action="store_true")
    p.add_argument("--list-compose", action="store_true",
                   help="list corpus rows whose invariants are fully "
                        "port-visible (compose/replicate eligible)")
    args = p.parse_args()

    if args.list_compose:
        from distractor import CORPUS
        for line in CORPUS.read_text().splitlines():
            row = json.loads(line)
            hidden = compose_hidden_signals(row)
            ready = expose_for_wrapper(row)
            mark = "OK " if ready is not None else "no "
            extra = ("" if not hidden else
                     f"  mirrored: {sorted(hidden)}" if ready is not None
                     else f"  cannot mirror: {sorted(hidden)}")
            print(f"{mark} {row['id']} {row['top_module']}{extra}")
        return

    if args.plan:
        print("five seeds, one structural move each; distractor and second "
              "property run on the same five (15 reads total):\n")
        for pid, name, move in PLAN:
            print(f"  venv/bin/python extender/distractor.py --parent {pid}"
                  f"            # distractor ({name})")
            print(f"  venv/bin/python extender/extend.py --parent {pid} "
                  f"--type structural --move {move}")
            print(f"  venv/bin/python extender/extend.py --parent {pid} "
                  f"--type second")
        return

    if not args.parent or not args.type:
        p.error("--parent and --type required (or use --plan)")
    if args.type == "structural" and not args.move:
        p.error("--move required for structural extensions")

    parent = load_parent(args.parent)
    print(f"parent {parent['id']} {parent['top_module']} "
          f"invariants={parent['invariants']}")
    parent2 = None
    if args.type == "replicate":
        ready = expose_for_wrapper(parent)
        if ready is None:
            p.error(
                f"{parent['id']} ({parent['top_module']}) is not "
                f"replicate-eligible: invariants mention signal(s) "
                f"{sorted(compose_hidden_signals(parent))} that no port can "
                "mirror (a memory or a function). Pick another parent "
                "(see --list-compose).")
        parent = ready
    if args.type == "compose":
        if not args.parent2:
            p.error("--parent2 required for compose")
        parent2 = load_parent(args.parent2)
        if parent2["top_module"] == parent["top_module"]:
            p.error("compose parents must have distinct module names")
        ready = []
        for row in (parent, parent2):
            r = expose_for_wrapper(row)
            if r is None:
                p.error(
                    f"{row['id']} ({row['top_module']}) is not compose-"
                    f"eligible: invariants mention signal(s) "
                    f"{sorted(compose_hidden_signals(row))} that no port can "
                    "mirror (a memory or a function). Pick another parent "
                    "(see --list-compose).")
            ready.append(r)
        parent, parent2 = ready
        print(f"parent2 {parent2['id']} {parent2['top_module']} "
              f"invariants={parent2['invariants']}")
        prompt = compose_prompt(parent, parent2)
    else:
        prompt = build_prompt(parent, args.type, args.move,
                              n=args.instances, k=args.k)
    if args.dry:
        print("\n=== SYSTEM ===\n" + SYSTEM_PROMPT)
        print("\n=== USER ===\n" + prompt)
        return

    # a big move's schema asks for its streams (26 Oct 2026, Rishab
    # approved, change 3)
    schema = (structural_schema(args.move) if args.type == "structural"
              else {"second": SECOND_SCHEMA, "replicate": REPLICATE_SCHEMA,
                    "compose": COMPOSE_SCHEMA}[args.type])
    record = {"extension_id": datetime.now().strftime("%Y-%m-%d_%Hh%Mm%Ss"),
              "ext_type": args.type, "move": args.move, "k": args.k,
              "parent_id": parent["id"],
              "parent2_id": parent2["id"] if parent2 else None,
              "model": llm_client.model_label(MODEL), "effort": EFFORT}
    with Spinner(f"{llm_client.model_label(MODEL)} writing a {args.type} extension"):
        out, usage, stop = call_model(prompt, schema)
    record["usage"] = usage
    if out is None:
        record["verdict"] = {"refusal": "REFUSED",
                             "length": "TRUNCATED"}.get(stop, "UNPARSEABLE")
        record["raw_text"] = llm_client.LAST_RAW
        dump(record)
        print(f"{record['verdict'].lower()} - logged (raw text kept)")
        return
    keep_reasoning(out, record)
    if args.type == "compose":
        grade_compose(parent, parent2, out, record)
    elif args.type == "replicate":
        record["n_instances"] = args.instances
        grade_replicate(parent, out, record, args.instances)
    else:
        grade_step4(parent, args.type, out, record)
    dump(record)
    report(record, args.type)


if __name__ == "__main__":
    main()
