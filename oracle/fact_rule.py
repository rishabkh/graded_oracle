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

What a fact calls (27 Dec 2026). A fact that only reads can still use the
design's own functions and named constants, and those can do more: a
function that sets a register, or `define SAME ((b = a) == a), let a false
property through the 1-step check and the pipeline's 20-step check. So
given the design's text, problem() also reads what the fact uses:
  - a function must only compute: it writes nothing but its own result and
    its own variables, has no output arguments, runs no task, and calls
    only ALLOWED_FUNCTIONS and other functions that only compute;
  - a named constant must be a plain value, itself allowed as a fact.
When a name has several definitions (`ifdef) each one is read, and a
function that cannot be found or followed is refused. Every checker passes
the design; a function that writes is fine in a design no fact calls it in.
"""
from __future__ import annotations

import re
from functools import lru_cache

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


def problem(text, design=None):
    """Why `text` may not be used as a fact, or None if it may: see the
    module's description. `design`: the design's text, or the texts of its
    files; without it, what the fact calls is not looked at."""
    if not isinstance(text, str):
        return "a fact must be text"
    if not text.strip():
        return "the fact is empty"
    if "\n" in text or "\r" in text:
        return "must be on one line"
    brackets, tokens, pos = [], [], 0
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
        if kind != "space":
            tokens.append((kind, tok))
        pos = m.end()
    opened = []
    for b in brackets:
        if b in _PAIRS:
            if not opened or opened.pop() != _PAIRS[b]:
                return "has brackets that do not match"
        else:
            opened.append(b)
    if opened:
        return "has brackets that do not match"
    if design is None:
        return None
    texts = (design,) if isinstance(design, str) else tuple(design)
    return _what_it_uses(tokens, _read_design(texts), frozenset())


# ------------------------------------------------------ what a fact calls

# "(" after one of these is not a call: they join properties
PROPERTY_WORDS = frozenset("""
    and or not xor nand nor xnor inside dist within throughout intersect until
    s_until until_with s_until_with implies iff nexttime s_nexttime eventually
    s_eventually first_match strong weak signed unsigned
""".split())

_CONTROL_WORDS = frozenset("""
    begin end if else case casex casez endcase default for repeat while do
    return break continue unique unique0 priority disable
""".split())
_TYPES = frozenset("""
    input reg logic integer int bit byte shortint longint real realtime time
    var wire genvar localparam parameter
""".split())
_TYPE_EXTRAS = frozenset("signed unsigned automatic static const void".split())
_WRITES_ITS_ARGUMENT = frozenset("output inout ref".split())
_NOT_COMPUTING = frozenset("""
    assert assume cover restrict expect force release deassign assign wait
    fork posedge negedge always initial
""".split())
_ESCAPED_NAME = re.compile(r"\\(\S+)")


class _Design:
    """The functions, tasks and named constants of a design's text."""

    def __init__(self, texts):
        text = "\n".join(texts).replace("\r\n", "\n")
        # comments and what is inside quotes go first, so neither can hide
        # or fake a definition (a name such as \\p" may hold a quote mark
        # itself); a comment that ends in a backslash keeps it, as the line
        # after it may still belong to the constant
        text = re.sub(r'\\\S+|"(?:[^"\\\n]|\\.)*"|//[^\n]*|/\*.*?\*/',
                      lambda m: m.group() if m.group()[0] == "\\"
                      else '""' if m.group()[0] == '"'
                      else " \\" if m.group().endswith("\\") else " ",
                      text, flags=re.S)
        self.constants, self.functions, self.tasks = {}, {}, {}
        for m in re.finditer(r"`define[ \t]+([A-Za-z_]\w*)(?:\([^)\n]*\))?"
                             r"((?:\\\n|[^\n])*)", text):
            self.constants.setdefault(m.group(1), []).append(
                m.group(2).replace("\\\n", " ").strip())
        # functions built out of named constants cannot be followed
        self.disguised = next(
            (name for name, values in self.constants.items() for v in values
             if "``" in v or re.search(r"\b(?:end)?(?:function|task)\b", v)), None)
        for m in re.finditer(r"\b(function|task)\b(.*?)\bend\1\b", text, re.S):
            tokens = _code_tokens(m.group(2))
            at = _name_at(tokens)
            if at is None:
                continue
            found = self.tasks if m.group(1) == "task" else self.functions
            found.setdefault(tokens[at][1], []).append((tokens, at))


@lru_cache(maxsize=64)
def _read_design(texts):
    return _Design(texts)


def _what_it_uses(tokens, design, seen):
    """Why something these tokens use may not be used by a fact, or None.
    `seen`: the functions and constants already being read."""
    for k, (kind, tok) in enumerate(tokens):
        if kind == "macro":
            why = _constant_problem(tok[1:], design, seen)
        elif kind == "name" and tok in design.functions:
            why = _function_problem(tok, design, seen)
        elif (kind == "name" and tokens[k + 1:k + 2] == [("operator", "(")]
              and tok not in PROPERTY_WORDS | _CONTROL_WORDS):
            why = f"calls {tok}, but the design has no function {tok} to check"
        else:
            why = None
        if why:
            return why
    return None


def _constant_problem(name, design, seen):
    if ("`", name) in seen:
        return None
    for value in design.constants.get(name, []):
        if not value:
            continue
        why = problem(value)
        if not why:
            why = _what_it_uses(_code_tokens(value), design,
                                seen | {("`", name)})
        if why:
            return (f"uses `{name}, which is not a plain value: "
                    f"`{name} {why}")
    return None


def _code_tokens(text):
    out, pos = [], 0
    while pos < len(text):
        m = _ESCAPED_NAME.match(text, pos)
        if m:
            out.append(("name", m.group(1)))
            pos = m.end()
            continue
        for kind, pattern in _TOKENS:
            m = pattern.match(text, pos)
            if m:
                break
        if not m:
            if not text[pos].isspace():
                out.append(("other", text[pos]))
            pos += 1
            continue
        if kind != "space":
            out.append((kind, m.group()))
        pos = m.end()
    return out


def _after_brackets(tokens, k):
    """Where the bracket opened at `k` has closed (the token after it)."""
    depth = 0
    while k < len(tokens):
        depth += tokens[k][1] in ("(", "[", "{")
        depth -= tokens[k][1] in (")", "]", "}")
        k += 1
        if not depth:
            break
    return k


def _before_brackets(tokens, k):
    """Where the bracket closed at `k` was opened."""
    depth = 0
    while k >= 0:
        depth += tokens[k][1] in (")", "]", "}")
        depth -= tokens[k][1] in ("(", "[", "{")
        if not depth:
            break
        k -= 1
    return k


def _name_at(tokens):
    """Where a function's or task's own name is: the last name before its
    arguments or its first `;`."""
    k, at = 0, None
    while k < len(tokens) and tokens[k][1] not in ("(", ";"):
        if tokens[k][1] == "[":
            k = _after_brackets(tokens, k)
            continue
        if tokens[k][0] == "name":
            at = k
        k += 1
    return at


def _own_names(tokens, at):
    """[(name, first, last)]: the names a function declares and between
    which tokens each is its own. One declared inside begin...end or a for
    loop is its own only there: outside, the same name is the design's."""
    whole = (0, len(tokens))
    own, blocks, loops = [(tokens[at][1], *whole)], [], []
    ends, opened = {}, []
    for k, (_, tok) in enumerate(tokens):
        if tok == "begin":
            opened.append(k)
        elif tok == "end" and opened:
            ends[opened.pop()] = k
    k = at + 1
    while k < len(tokens):
        kind, tok = tokens[k]
        blocks = [b for b in blocks if ends.get(b, len(tokens)) > k]
        loops = [l for l in loops if l[1] > k]
        if tok == "begin":
            blocks.append(k)
        elif tok == "for" and kind == "name":
            body = _after_brackets(tokens, k + 1)
            if tokens[body:body + 1] == [("name", "begin")]:
                last = ends.get(body, body)
            else:
                last = next((j for j in range(body, len(tokens))
                             if tokens[j][1] == ";"), body)
            loops.append((k, last))
        elif kind == "name" and (tok in _TYPES or _is_typed_variable(tokens, k)):
            last = (loops[-1][1] if loops and k < _after_brackets(tokens, loops[-1][0] + 1)
                    else ends.get(blocks[-1], k) if blocks else None)
            span = whole if last is None else (k, last + 1)
            names, k = _declared(tokens, k)
            own += [(n, *span) for n in names]
            continue
        k += 1
    return own


def _is_typed_variable(tokens, k):
    """`my_type x;` at the start of a statement."""
    if tokens[k - 1][1] not in (";", "begin") or tokens[k][1] in _CONTROL_WORDS:
        return False
    j = k + 1
    while tokens[j:j + 1] and tokens[j][1] == "[":
        j = _after_brackets(tokens, j)
    return bool(tokens[j:j + 1]) and tokens[j][0] == "name" \
        and tokens[j][1] not in _CONTROL_WORDS


def _declared(tokens, k):
    """The names declared from token `k` on, and where to read on: the first
    name of each part between commas is not enough (`input my_type x`), so
    the last one before any starting value counts."""
    names, last, valued = [], None, False
    while k < len(tokens):
        kind, tok = tokens[k]
        if tok in ("(", "[", "{"):
            k = _after_brackets(tokens, k)
            continue
        if tok in (";", ")", ","):
            if last:
                names.append(last)
            last, valued = None, False
            if tok != ",":
                break
        elif kind == "assignment":
            valued = True
        elif kind == "name" and not valued and tok not in _TYPES | _TYPE_EXTRAS:
            last = tok
        k += 1
    return names, k


def _written(tokens, k):
    """What the assignment at token `k` writes: ([names], where it starts),
    or (None, k) if that cannot be told."""
    kind, before = tokens[k - 1] if k else (None, None)
    if tokens[k][1] in ("++", "--") and not (before == "]" or (
            kind == "name" and before not in _CONTROL_WORDS)):
        nxt = tokens[k + 1:k + 2]
        return ([nxt[0][1]], k) if nxt and nxt[0][0] == "name" else (None, k)
    j = k - 1
    while j >= 0:
        kind, tok = tokens[j]
        if tok == "]":
            j = _before_brackets(tokens, j) - 1
        elif tok == "}":
            first = _before_brackets(tokens, j)
            names, i = [], first
            while i < j:
                if tokens[i][1] == "[":
                    i = _after_brackets(tokens, i)
                    continue
                if tokens[i][0] in ("name", "macro") and tokens[i - 1][1] != ".":
                    names.append(tokens[i][1])
                i += 1
            return names, first
        elif kind == "name" and j and tokens[j - 1][1] == ".":
            j -= 2
        elif kind == "name" and j and tokens[j - 1][1] == "::":
            return [f"{tokens[j - 2][1]}::{tok}"], j - 2
        elif kind in ("name", "macro"):
            return [tok], j
        else:
            break
    return None, k


def _is_late_write(tokens, k):
    """Is the `<=` at token `k` an assignment (it starts a statement) and
    not a comparison?"""
    names, start = _written(tokens, k)
    before = tokens[start - 1][1] if names and start else None
    if before in (";", "begin", "end", "else", "endcase", ")"):
        return True
    if before != ":":
        return False
    # `label: b <= a` writes, `c ? x : b <= a` compares: every `?` of the
    # statement takes one `:`, and a label has one more
    colons, j = 0, start - 1
    while j >= 0 and tokens[j][1] not in (";", "begin", "end", "else", "endcase"):
        if tokens[j][0] == "assignment":        # `f = c ? x : b <= a`
            return False
        if tokens[j][1] in ("]", ")"):
            j = _before_brackets(tokens, j)
        colons += (tokens[j][1] == ":") - (tokens[j][1] == "?")
        j -= 1
    return colons > 0


def _function_problem(name, design, seen):
    if name in seen:
        return None
    if design.disguised:
        return (f"calls {name}, but the design builds functions with the named "
                f"constant `{design.disguised}, so it cannot be checked")
    for tokens, at in design.functions[name]:
        why = _does_more_than_compute(tokens, at, design, seen | {name})
        if why:
            return f"calls {name}, a function of the design that {why}"
    return None


def writers(text):
    """What in a design's text could change a signal from inside something
    that looks like it only computes, in words: every function and task that
    writes more than its own variables, and every named constant that is not
    a plain value. Empty when there is none (28 Dec 2026, rule 6 of
    synthlab/done/DEFINITION.md, which holds even where no fact calls it)."""
    design = _read_design((text,))
    if design.disguised:
        return [f"builds functions with the named constant "
                f"`{design.disguised}, so they cannot be checked"]
    out = []
    for word, found in (("function", design.functions), ("task", design.tasks)):
        for name, bodies in found.items():
            for tokens, at in bodies:
                why = _does_more_than_compute(tokens, at, design,
                                              frozenset({name}))
                if why:
                    out.append(f"has a {word} {name} that {why}")
                    break
    for name in design.constants:
        why = _constant_problem(name, design, frozenset())
        if why:
            out.append(why)
    return out


def _does_more_than_compute(tokens, at, design, seen):
    own = _own_names(tokens, at)
    for k, (kind, tok) in enumerate(tokens):
        if kind == "name" and tok in _WRITES_ITS_ARGUMENT:
            return f"has an {tok} argument, so it writes the signal given to it"
        if kind == "name" and tok in _NOT_COMPUTING or tok in ("#", "@"):
            return f"does more than compute a value ('{tok}')"
        if kind == "macro" and tok[1:] in MACRO_COMMANDS:
            return f"holds {tok}, so which of its lines count cannot be told"
        if kind == "name" and k != at and (tok in design.tasks or (
                k > at and tokens[k - 1][1] in (";", "begin", "end", "else", ")")
                and tokens[k + 1:k + 2] == [("other", ";")]
                and tok not in _CONTROL_WORDS)):
            return f"runs the task {tok}"
        if kind == "function" and tok not in ALLOWED_FUNCTIONS:
            return _refused(kind, tok)
        if kind == "assignment" or (tok == "<=" and _is_late_write(tokens, k)):
            for target in _written(tokens, k)[0] or [f"what stands before '{tok}'"]:
                if not any(n == target and first <= k < last
                           for n, first, last in own):
                    return (f"writes '{target}', a signal outside it; a fact "
                            f"may only read the design")
    return _what_it_uses(tokens[at + 1:], design, seen)
