"""What a fact may contain: one rule for every checker (23 Dec 2026).

A fact is one expression that only reads the design. Each checker writes
it inside `assert (FACT);`, so anything more can rewrite the design, slip
in an assumption or hide code. Three facts did, and made the 1-step check
say PROVEN with nothing proven (21-22 Dec 2026): `$initstate` (true only
in the reset state; the step half of the check sets it to 0, so the facts
held in no state and anything followed), `(c = 0) == 0` (it set the
counter) and `x); assume(y` (it closed the assert and added an
assumption).

So the rule lists what a fact MAY contain, not the tricks seen so far:
signal names (a.b for a signal inside an instance, pkg::NAME), numbers
(4'd3, '0), the design's named constants (`NAME) and text values
("MINI"), operators, brackets that match, and the functions in
ALLOWED_FUNCTIONS. Anything else is refused, with the reason. Used by
oracle/inject.py (training/one_step.py, oracle/grading.py and the
model-tries scoring go through it), initiator/ebmc_eval.py (the
benchmark's own scoring and its repair loop), initiator/riscv_adapter.py
and real_blocks/solving_rounds.py.

Checked before it was switched on (23 Dec 2026): of 275,015 saved fact
uses it refuses 124, every one a fact the proof tool itself could not
read (brackets that do not match, `##1`, `forall`, `$min`, a comment, a
keyword as a name); of 23,694 saved benchmark answers, none scored PROVEN
with a fact it refuses; and it refuses none of the 22,418 covers.
"""
from __future__ import annotations

import re

ALLOWED_FUNCTIONS = ("$past", "$stable", "$rose", "$fell", "$changed", "$signed",
                     "$unsigned", "$clog2", "$bits", "$countones", "$onehot",
                     "$onehot0")

# compiler directives: a fact may use the design's named constants, not these
MACRO_COMMANDS = frozenset("""
    begin_keywords celldefine default_nettype define else elsif end_keywords
    endcelldefine endif ifdef ifndef include line nounconnected_drive pragma
    resetall timescale unconnected_drive undef undefineall __FILE__ __LINE__
""".split())

# Verilog words that start statements, declarations or events, never names
STATEMENT_WORDS = frozenset("""
    assert assume cover restrict property sequence assign deassign force
    release always initial begin end fork join if else case casex casez
    endcase default for forever repeat while disable wait posedge negedge edge
    module endmodule function endfunction task endtask generate endgenerate
    genvar wire reg integer input output inout parameter localparam defparam
""".split())

def description(inside_instances=True):
    """The rule in words, for a prompt. inside_instances=False leaves out
    a.b names: the rule lets them through (the benchmark's tool reads
    them), but sby cannot read them, so the real-block rounds do not offer
    them (24 Dec 2026)."""
    return ("one expression on one line that only reads the design: signal names"
            + (" (a.b for a signal inside an instance)" if inside_instances else "")
            + ", numbers such as 4'd3, the design's named constants (`NAME), "
            "operators, brackets and these functions: " + ", ".join(ALLOWED_FUNCTIONS)
            + ". Nothing else: no ';', no assignments (=, +=, ++), no comments, no "
            "macro commands such as `ifdef, no other functions such as $initstate")


DESCRIPTION = description()

_BASED = r"'[sS]?[bodhBODH]\s*[0-9a-fA-FxXzZ?_]+"
_TOKENS = [(kind, re.compile(pattern)) for kind, pattern in (
    ("space", r"[ \t]+"),
    ("text", r'"(?:[^"\\\n]|\\.)*"'),
    ("open_text", r'"'),
    ("comment", r"//|/\*|\*/"),
    ("attribute", r"\(\*|\*\)"),
    ("macro", r"`[A-Za-z_]\w*"),
    ("function", r"\$[A-Za-z_][\w$]*"),
    ("number", r"\d[\d_]*\s*" + _BASED + "|" + _BASED + r"|'[01xXzZ](?![\w'])"
               r"|\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d+)?"),
    ("cast", r"'(?=[({])"),
    ("name", r"[A-Za-z_][\w$]*"),
    ("assignment", r"<<<=|>>>=|<<=|>>=|\+=|-=|\*=|/=|%=|&=|\|=|\^=|\+\+|--|:=|:/"),
    ("operator", r"===|!==|==\?|!=\?|<->|<<<|>>>|==|!=|<=|>=|<<|>>|&&|\|\||\*\*"
                 r"|->|~&|~\||~\^|\^~|\+:|-:|::|[-+*/%&|^~!<>?:,.()\[\]{}]"),
    ("assignment", r"="),
)]
_PAIRS = {")": "(", "]": "[", "}": "{"}


def _refused(kind, tok):
    if kind == "open_text":
        return 'has a text value (") that is not closed'
    if kind == "comment":
        return f"may not contain comments ('{tok}')"
    if kind == "attribute":
        return f"may not contain '{tok}': attributes are not part of a fact"
    if kind == "macro" and tok[1:] in MACRO_COMMANDS:
        return (f"uses {tok}, a macro command; a fact may use the design's "
                f"named constants (`NAME) but no macro commands")
    if kind == "function" and tok not in ALLOWED_FUNCTIONS:
        return (f"uses {tok}, which a fact may not use"
                + (" (it is true only in the reset state, and a fact must hold "
                   "in every state)" if tok == "$initstate" else "")
                + "; the functions a fact may use: " + ", ".join(ALLOWED_FUNCTIONS))
    if kind == "name" and tok in STATEMENT_WORDS:
        return f"uses '{tok}', a Verilog word for statements, not a signal name"
    if kind == "assignment":
        return (f"may only read signals: '{tok}' would assign one (no =, +=, ++ "
                f"and the like)")
    return None


def _refused_character(c):
    if c == ";":
        return "may not contain ';': a fact is one expression, not a statement"
    if c == "`":
        return "may not contain '`' except in a named constant such as `WIDTH"
    return f"may not contain '{c}'"


def problem(text):
    """Why `text` may not be used as a fact, or None if it may: see the
    module's description."""
    if not isinstance(text, str):
        return "a fact must be text"
    if not text.strip():
        return "the fact is empty"
    if "\n" in text or "\r" in text:
        return "must be on one line"
    brackets, pos = [], 0
    while pos < len(text):
        for kind, pattern in _TOKENS:
            m = pattern.match(text, pos)
            if m:
                break
        else:
            return _refused_character(text[pos])
        tok = m.group()
        why = _refused(kind, tok)
        if why:
            return why
        if kind == "operator" and tok in ("(", "[", "{", ")", "]", "}"):
            brackets.append(tok)
        pos = m.end()
    opened = []
    for b in brackets:
        if b in _PAIRS:
            if not opened or opened.pop() != _PAIRS[b]:
                return "has brackets that do not match"
        else:
            opened.append(b)
    return "has brackets that do not match" if opened else None
