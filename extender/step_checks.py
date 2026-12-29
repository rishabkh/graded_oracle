"""The extender's checks: everything that judges a step after GPT has
answered. extend.py writes the question and sends it; nothing in this file
reads extend.py.

28 Dec 2026, Rishab: "move the extender's checks into their own file and
protect it, so runs can only touch the instructions". The text below was
moved here from extend.py as it was; only its place changed.

  dispositions   every parent fact is declared kept or superseded
  facts          compact facts written out; no system functions
  names          every name a fact uses exists in the design
  storage        no new array too deep to prove (MAX_NEW_DEPTH)
  inputs         no new input, except a PEER step's own lane
  reset          nothing the step adds reads an asynchronous reset
  grading        grade_step4, grade_replicate, grade_compose
"""
import ast
from collections import Counter
import itertools
import json
import math
import operator
import re
import sys
import tempfile
from dataclasses import asdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(HERE))

from build_corpus import (_mask_comments, assert_spans,      # noqa: E402
                          extract_asserts, state_bits,
                          yosys_read_error)
from distractor import (Spinner, grade_kwargs,               # noqa: E402
                        necessity_check)
from patch import PatchError, apply_patch                    # noqa: E402

from fact_format import SYSTEM_FUNCTION                      # noqa: E402
from reset_reads import step_reset_error                     # noqa: E402
import freeze_check                                          # noqa: E402
from oracle import PropertyInfo, grade, grade_triple_generated  # noqa: E402

# the moves that add a whole piece of design; their question says how big
BIG_MOVES = ("SUBUNIT", "STORAGE", "PEER")


_DECL_WORDS = {"input", "output", "inout", "wire", "reg", "logic", "signed",
               "unsigned"}


def port_summary(verilog, top):
    """(inputs, outputs) of a module as name[width] lists."""
    masked = _mask_comments(verilog)
    span = _port_list_span(masked, top)
    ins, outs = [], []
    if not span:
        return ins, outs
    direction, width = None, ""
    for item in _split_outside_brackets(masked[span[0]:span[1]]):
        d = re.match(r"\s*(input|output|inout)\b", item)
        if d:
            direction = d.group(1)
            w = re.search(r"\[[^\]]*\]", item)
            width = w.group(0).replace(" ", "") if w else ""
        names = [x for x in _ID.findall(re.sub(r"\[[^\]]*\]", " ", item))
                 if x not in _DECL_WORDS]
        if names and direction:
            (ins if direction == "input" else outs).append(names[-1] + width)
    return ins, outs


# --- pure checks (unit-tested) ---

def _norm(s):
    return " ".join(s.split())


def check_dispositions(parent_invs, new_invs, dispositions):
    """Every parent clause must be declared kept (and present verbatim) or
    superseded (absent, with a named present replacement and a reason).
    Returns an error string, or None if the audit passes."""
    new_normed = {_norm(x) for x in new_invs}
    parent_normed = {_norm(x): x for x in parent_invs}
    seen = set()
    for disp in dispositions:
        clause = _norm(disp.get("clause", ""))
        if clause not in parent_normed:
            return f"disposition names a non-parent clause: {disp.get('clause')!r}"
        if clause in seen:
            return f"duplicate disposition for clause: {disp.get('clause')!r}"
        seen.add(clause)
        status = disp.get("status")
        if status == "kept":
            if clause not in new_normed:
                return (f"clause declared kept but absent from the new "
                        f"list: {disp.get('clause')!r}")
        elif status == "superseded":
            if clause in new_normed:
                return (f"clause declared superseded but still present: "
                        f"{disp.get('clause')!r}")
            replacements = disp.get("replaced_by") or []
            if isinstance(replacements, str):   # tolerate the singular form
                replacements = [replacements]
            if not replacements:
                return (f"superseded with no replacing clause named: "
                        f"{disp.get('clause')!r}")
            missing = [r for r in replacements if _norm(r) not in new_normed]
            if missing:
                return (f"superseding clause not in the new list for: "
                        f"{disp.get('clause')!r} (missing: {missing})")
            if not disp.get("reason", "").strip():
                return f"superseded without a reason: {disp.get('clause')!r}"
        else:
            return f"unknown disposition status: {status!r}"
    missing = [orig for n, orig in parent_normed.items() if n not in seen]
    if missing:
        return ("silent deletion — no disposition for parent clause(s): "
                + "; ".join(repr(m) for m in missing))
    return None


def split_second_property_asserts(parent_props, child_asserts):
    """Child must carry the parent's asserts verbatim plus EXACTLY one new
    one. Returns (new_assert, None) or (None, error)."""
    p = [_norm(x) for x in parent_props]
    c = [_norm(x) for x in child_asserts]
    if len(c) != len(p) + 1:
        return None, (f"expected exactly one new assertion: parent has "
                      f"{len(p)}, child has {len(c)}")
    if c[:len(p)] != p:
        return None, (f"parent assertion(s) not preserved verbatim: "
                      f"{p} vs {c[:len(p)]}")
    return child_asserts[-1], None


# --- compact facts (21 Oct 2026) ---
# One fact for every entry of an array written once with an index
# ("forall k in 0..7: !v[k] || ..."), pairs of entries included, expanded
# into one fact per index value before anything is checked (Gary's
# suggestion). With storage now written as arrays (SYSTEM_PROMPT rule 10),
# per-entry facts written out one by one would soon pass the 64-fact limit.
# Rows keep both: "invariants" (expanded, what the checker proves) and
# "invariants_compact" (as written, shown in the next question).

_FORALL = re.compile(r"^\s*forall\s+(.+?)\s*:(.*)$", re.S)
_BINDER = re.compile(r"^\s*([A-Za-z_]\w*)\s+in\s+(\d+)\s*\.\.\s*(\d+)\s*$")
MAX_INDEX_VALUES = 64
MAX_EXPANDED = 256


def _index_condition(cond, names):
    """The `where` condition as Python, or None when it uses anything but
    its indexes, numbers and comparisons."""
    for tok in re.findall(r"[A-Za-z_]\w*|\d+|&&|\|\||[<>!=]=|\S", cond):
        if re.match(r"[A-Za-z_]", tok) and tok not in names:
            return None
        if not re.match(r"[A-Za-z_]|\d|&&|\|\||[<>!=]=|[<>()+\-*%!]$", tok):
            return None
    py = cond.replace("&&", " and ").replace("||", " or ")
    return re.sub(r"!(?!=)", " not ", py)


def expand_facts(facts):
    """(facts with every compact fact expanded, None), or (None, error)
    when a compact fact is malformed or expands too far."""
    out = []
    for fact in facts:
        m = _FORALL.match(fact)
        if not m:
            out.append(fact)
            continue
        binders, body = m.group(1), m.group(2).strip()
        if not body:
            return None, f"compact fact has no fact after the colon: {fact!r}"
        cond = None
        parts = re.split(r"\s+where\s+", binders, maxsplit=1)
        if len(parts) == 2:
            binders, cond = parts
        names, ranges = [], []
        for part in binders.split(","):
            b = _BINDER.match(part)
            if not b:
                return None, ("a compact fact's index must read "
                              f"'k in LO..HI': {fact!r}")
            lo, hi = int(b.group(2)), int(b.group(3))
            if hi < lo or hi - lo + 1 > MAX_INDEX_VALUES:
                return None, (f"index range {lo}..{hi} is empty or longer "
                              f"than {MAX_INDEX_VALUES}: {fact!r}")
            names.append(b.group(1))
            ranges.append(range(lo, hi + 1))
        test = None
        if cond is not None:
            test = _index_condition(cond, names)
            if test is None:
                return None, ("a compact fact's condition may compare only "
                              f"its indexes: {cond!r}")
        for values in itertools.product(*ranges):
            env = dict(zip(names, values))
            try:
                if test is not None and not eval(test, {"__builtins__": {}},
                                                 env):
                    continue
            except Exception as exc:
                return None, f"condition {cond!r} cannot be read: {exc}"
            text = body
            for name, value in env.items():
                text = re.sub(rf"(?<![\w'$]){re.escape(name)}(?!\w)",
                              str(value), text)
            out.append(text)
            if len(out) > MAX_EXPANDED:
                return None, (f"compact facts expand to more than "
                              f"{MAX_EXPANDED} facts")
    return out, None


def shown_facts(row):
    """The facts a question shows: as written when there is a compact
    form, else the plain list."""
    return row.get("invariants_compact") or row["invariants"]


# --- facts the benchmark's checker can read (21 Oct 2026) ---
# EBMC 6.0, the checker that scores the trained model's facts, cannot read
# a system function in a fact: a fact with $past gives "unknown identifier
# $past" (ERROR), and so do $countones, $onehot, $onehot0, $stable, $rose,
# $changed, $signed and $clog2 (each tried on EBMC 6.0 on 21 Oct 2026).
# The benchmark's question also forbids them in facts. So a fact with one
# is a format failure; a relation across cycles is written between the
# registers that carry values (INVARIANT_RULES). The design's own
# assertions are not facts and may still use them (Rishab: "make all 1-8
# changes"). A `$` inside a name (a$b) is part of the name.
# 22 Oct 2026: the pattern is fact_format's, so the extender, the fixer and
# the training builder share one definition of a system function.
_SYSTEM_FUNCTION = SYSTEM_FUNCTION


def system_function_facts(facts):
    """The facts that use a system function ($past, $countones, ...)."""
    return [f for f in facts if _SYSTEM_FUNCTION.search(f)]


def system_function_error(facts):
    """Why facts with a system function are turned away and how to write
    them instead, or None when there are none."""
    bad = system_function_facts(facts)
    if not bad:
        return None
    names = sorted({m.group(0) for f in bad
                    for m in _SYSTEM_FUNCTION.finditer(f)})
    shown = "; ".join(bad[:3]) + (f" (and {len(bad) - 3} more)"
                                  if len(bad) > 3 else "")
    return (f"facts may not use system functions ({', '.join(names)}): the "
            "checker that scores the facts cannot read them. Write each "
            "fact about one cycle of the design. For a relation across "
            "cycles, relate the registers that hold the earlier value "
            "instead: a pipeline stage and the stage before it, a delay "
            "line, a stored entry or a captured copy. Write a count of set "
            "bits as a sum (v[0] + v[1] + v[2]). Facts turned away: "
            + shown)


def one_new_assert(parent_props, child_asserts):
    """Like split_second_property_asserts, but the new assertion may sit
    anywhere in the file (a part beside the old logic, 18 Oct 2026): every
    parent assertion is still there, in its order, plus exactly one more.
    Returns (new_assert, None) or (None, error)."""
    p = [_norm(x) for x in parent_props]
    rest = list(child_asserts)
    for want in p:
        i = next((j for j, a in enumerate(rest) if _norm(a) == want), None)
        if i is None:
            return None, f"parent assertion not preserved verbatim: {want!r}"
        rest.pop(i)
    kept = [_norm(a) for a in child_asserts if _norm(a) in p]
    if kept != p:
        return None, f"parent assertions reordered: {p} vs {kept}"
    if len(rest) != 1:
        return None, (f"expected exactly one new assertion: parent has "
                      f"{len(p)}, child has {len(child_asserts)}")
    return rest[0], None


def remove_asserts(source, exprs):
    """Blank the assert(...) statements whose expression matches one of
    `exprs` (whitespace-normalized), leaving legal Verilog — used to
    isolate the second property for the proves-unaided check."""
    targets = {_norm(e) for e in exprs}
    out = source
    for start, i, j, concurrent in reversed(assert_spans(
            _mask_comments(source))):
        if _norm(source[i + 1:j]) in targets:
            end = j + 1
            if concurrent:
                # `assert property (e);` stands alone in the module: take
                # its semicolon too (19 Oct 2026)
                k = end
                while k < len(out) and out[k] in " \t":
                    k += 1
                if out.startswith(";", k):
                    end = k + 1
            out = out[:start] + out[end:]
    return out


_ID = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
# 4'b0101, 8'sd1, 'hff: numbers, not names. The signed and unsized forms
# were read as names ("sd1") until 17 Oct 2026, which made a fact like
# acc >= -8'sd1 look as if it needed a signal no design declares.
_BASED_LITERAL = r"\d*'[sS]?[bodhBODH][0-9a-fA-FxXzZ_?]+"
_VERILOG_NOISE = {"posedge", "negedge", "always", "assert", "module",
                  "endmodule", "begin", "end", "if", "else", "wire", "reg",
                  "input", "output", "initial", "assign",
                  "localparam", "parameter", "case", "casez", "casex",
                  "endcase", "default", "function", "endfunction",
                  "integer", "genvar", "generate", "endgenerate",
                  "signed", "unsigned", "logic", "assume", "cover"}


def identifiers(text):
    text = _mask_comments(text)   # comment words are not identifiers
    ids = set(_ID.findall(re.sub(_BASED_LITERAL, " ",
                                 text)))
    return ids - _VERILOG_NOISE


_TOP_MODULE_RE = r"\bmodule\s+%s\b(.*?)\bendmodule\b"


def out_of_scope(invariants, verilog, top_module):
    """Identifiers in the invariants that are not signals of the TOP
    module. Yosys fabricates a free wire for an unknown name, so such a
    clause grades as a fake FALSE; catch it as a naming error instead.
    Port names in instantiations (.name(...)) are masked - they belong
    to the sub-module."""
    m = re.search(_TOP_MODULE_RE % re.escape(top_module), verilog, re.S)
    text = m.group(1) if m else verilog
    # comments first (15 Dec 2026): the port-name mask reads ".name" across
    # a line break, so a comment ending in a full stop swallowed the next
    # line's first word, that line joined the comment, and its names were
    # masked with it (4 of the 254 sound pilot designs' own answers)
    text = re.sub(r"\.\s*[A-Za-z_]\w*", " ", _mask_comments(text))
    return identifiers("\n".join(invariants)) - identifiers(text)


def p2_new_ids(parent_props, new_assert, child_verilog):
    """REGISTERS the second property reads that no parent property does.
    Only declared regs count — a new localparam or wire name is a new
    label, not new state. Empty means P2 rides entirely on the first
    property's support — the same-invariants, no-new-clause pattern —
    and is rejected."""
    new = identifiers(new_assert) - identifiers("\n".join(parent_props))
    return new & wrapper_regs(child_verilog)


def state_carriers(parent, child):
    """The registers a step added and the wires that carry them: a wire on
    an output port of a module the step added, or one assigned from new
    state. 18 Oct 2026: a sub-unit is now a module of its own, so its
    state reaches an assertion in the top module through a wire, and
    counting registers only turned such a step away (found grading a
    hand-made step with the real checker). A wire made from old state
    alone is still not new state."""
    import gates                      # gates imports this module
    carried = wrapper_regs(child) - wrapper_regs(parent["verilog"])
    new_modules = set(gates._modules(child)) - \
        set(gates._modules(parent["verilog"]))
    for mod, _, body in gates.instances(child, child, parent["top_module"]):
        if mod in new_modules:
            outputs = {p for p, d in gates.port_directions(child, mod).items()
                       if d == "output"}
            for port, expr in gates._CONNECTION.findall(body):
                if port in outputs:
                    carried |= identifiers(expr)
    driven = gates._DRIVEN.findall(_mask_comments(child))
    while True:
        more = {lhs for lhs, rhs in driven
                if lhs not in carried and identifiers(rhs) & carried}
        if not more:
            return carried
        carried |= more


def own_property_new_ids(parent, new_assert, child):
    """p2_new_ids for a part's own assertion: wires that carry new state
    count as well as registers (state_carriers)."""
    new = identifiers(new_assert) - identifiers("\n".join(parent["property"]))
    return new & (wrapper_regs(child) | state_carriers(parent, child))


def property_copy(invariants, asserts):
    """An invariant clause syntactically identical to a property (after
    whitespace normalisation) is the cheapest cheat on the second-property
    type: sound, but it teaches 'copy the property into the invariant
    list'. Returns the offending clause, or None. All whitespace is
    stripped before comparing, so spacing differences cannot hide a copy."""
    squash = lambda x: "".join(x.split())  # noqa: E731
    assert_set = {squash(a) for a in asserts}
    for clause in invariants:
        if squash(clause) in assert_set:
            return clause
    return None


# --- REPLICATE checks ---

_BIT_SELECT = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)\s*\[\s*(\d+)\s*\]")
_IDX_NAME = re.compile(r"([A-Za-z_][A-Za-z0-9_]*?)_?(\d+)$")


def _instance_indices(expr):
    """Map base-name -> set of instance indices, read from suffixed
    identifiers (t0, credits_3) and constant bit-selects (gnt[2])."""
    masked = re.sub(_BASED_LITERAL, " ", expr)
    out = {}
    for m in _BIT_SELECT.finditer(masked):
        out.setdefault(m.group(1), set()).add(int(m.group(2)))
    for name in _ID.findall(masked):
        if name in _VERILOG_NOISE:
            continue
        m = _IDX_NAME.fullmatch(name)
        if m:
            out.setdefault(m.group(1), set()).add(int(m.group(2)))
    return out


def aggregate_clause(invariants, n_required):
    """The clause that makes a REPLICATE worth having: one clause that is
    a genuine sum/reduction across >= n_required instances. Per-instance
    copies never qualify (each touches one index); pairwise clauses never
    qualify (two). Returns the clause, or None."""
    for clause in invariants:
        for indices in _instance_indices(clause).values():
            if len(indices) >= n_required:
                return clause
    return None


def instance_coverage_gaps(parent_invs, new_invs, n_instances):
    """Each parent clause family must appear >= n_instances times in the
    new list (renamed per instance — template() already masks names, so
    family membership is template equality). Returns the parent clauses
    whose family is under-represented."""
    from build_corpus import template as _template
    counts = Counter(_template(x) for x in new_invs)
    return [p for p in parent_invs
            if counts[_template(p)] < n_instances]


_REG_DECL = re.compile(
    r"\breg\b(?:\s*\[[^\]]*\])?\s*"
    r"([A-Za-z_]\w*(?:\s*,\s*[A-Za-z_]\w*)*)")


def wrapper_regs(wrapper):
    """Names of registers DECLARED in the wrapper — the only things that
    count as glue state. Wires are not state: a renamed port wire passing
    a parent signal through is exactly the plain-wire trap."""
    names = set()
    for m in _REG_DECL.finditer(_mask_comments(wrapper)):
        for name in m.group(1).split(","):
            names.add(name.strip())
    return names - _VERILOG_NOISE


_PORT_HEADER = re.compile(r"module\s+(\w+)\s*\((.*?)\)\s*;", re.S)


def ports_of(verilog, top_module):
    """Names declared in the module's port header. Reads past a
    `#( parameter ... )` list (17 Oct 2026): the old one-line pattern
    found no header there, so every signal of a parameterised module,
    ports included, counted as hidden."""
    masked = _mask_comments(verilog)
    span = _port_list_span(masked, top_module)
    return identifiers(masked[span[0]:span[1]]) if span else set()


def _port_list_span(masked, top_module):
    """(start, end) of the text inside the top module's port parentheses,
    in comment-masked source, or None when it has no port list."""
    m = re.search(r"\bmodule\s+%s\b" % re.escape(top_module), masked)
    if not m:
        return None
    i = m.end()
    while i < len(masked) and masked[i].isspace():
        i += 1
    if masked.startswith("#", i):
        j = masked.find("(", i)
        k = _matching(masked, j) if j >= 0 else None
        if k is None:
            return None
        i = k + 1
        while i < len(masked) and masked[i].isspace():
            i += 1
    if not masked.startswith("(", i):
        return None
    close = _matching(masked, i)
    return (i + 1, close) if close is not None else None


def compose_hidden_signals(row):
    """Invariant identifiers a wrapper could never reach: mentioned in the
    parent's invariants but not exposed through its ports, directly or by
    a mirror port the port step added (`exposed`). Non-empty means the
    parent is ineligible for COMPOSE (and REPLICATE)."""
    ports = ports_of(row["verilog"], row["top_module"])
    used = set()
    for clause in row["invariants"]:
        used |= identifiers(clause)
    return used - ports - set(row.get("exposed", {}))


# --- the port step (17 Oct 2026) ---
# 243 of the 252 new designs could not be combined or copied: their facts
# name internal registers, and a wrapper may not reach inside an instance.
# Mirroring each such register on an output port changes no behaviour and
# makes 220 of them eligible; the other 23 need a memory or a function.

def _split_outside_brackets(text):
    """Split on commas that are outside (), [] and {}."""
    out, cur, depth = [], [], 0
    for ch in text:
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        if ch == "," and depth == 0:
            out.append("".join(cur))
            cur = []
        else:
            cur.append(ch)
    out.append("".join(cur))
    return out


_DECL_START = re.compile(r"(?:^|\n)[ \t]*(reg|logic|wire|bit)\b[ \t]*"
                         r"(signed\b)?\s*((?:\[[^\]]*\]\s*)*)", re.S)


def _declaration(body, name):
    """(signed, packed dimensions) of an internal reg/logic/wire/bit
    declared as `name` in a module body with comments masked, or None
    when it is not declared that way or is an array: a port cannot
    mirror a memory."""
    for stmt in body.split(";"):
        for m in _DECL_START.finditer(stmt):
            for part in _split_outside_brackets(stmt[m.end():]):
                d = re.match(r"\s*([A-Za-z_]\w*)\s*(\[)?", part)
                if d and d.group(1) == name:
                    if d.group(2):
                        return None
                    return bool(m.group(2)), " ".join(m.group(3).split())
    return None


def _matching(text, i):
    """Index of the bracket closing the one at text[i]."""
    pairs = {"(": ")", "[": "]", "{": "}"}
    stack = []
    for j in range(i, len(text)):
        if text[j] in pairs:
            stack.append(pairs[text[j]])
        elif stack and text[j] == stack[-1]:
            stack.pop()
            if not stack:
                return j
    return None


def expose_for_wrapper(row):
    """`row` with every internal register its facts mention mirrored on a
    new output port (`output wire [..] count_o` and `assign count_o =
    count;`), so a wrapper can state the facts per instance. The design's
    behaviour, property and facts are unchanged. Returns `row` itself when
    nothing is hidden, and None when a hidden name cannot be mirrored (an
    array, a function, a non-ANSI port list)."""
    hidden = compose_hidden_signals(row)
    if not hidden:
        return row
    src, top = row["verilog"], row["top_module"]
    masked = _mask_comments(src)
    m = re.search(_TOP_MODULE_RE % re.escape(top), masked, re.S)
    if not m:
        return None
    body = masked[m.start(1):m.end(1)]
    decls = {}
    for name in sorted(hidden):
        d = _declaration(body, name)
        if d is None:
            return None
        decls[name] = d
    span = _port_list_span(masked, top)
    if span is None:
        return None
    ports_text, close = masked[span[0]:span[1]], span[1]
    if not re.search(r"\b(input|output|inout)\b", ports_text):
        return None                       # names-only (non-ANSI) port list
    taken = identifiers(src)
    mapping, port_lines, assigns = {}, [], []
    for name in sorted(hidden):
        signed, dims = decls[name]
        port = next(p for p in [f"{name}_o", f"{name}_obs"]
                    + [f"{name}_obs{k}" for k in range(2, 99)]
                    if p not in taken)
        taken.add(port)
        mapping[name] = port
        kind = "output wire" + (" signed" if signed else "") \
            + (f" {dims}" if dims else "")
        port_lines.append(f"    {kind} {port}")
        assigns.append(f"    assign {port} = {name};\n")
    lead = ",\n" if ports_text.strip() else "\n"
    insert_ports = lead + ",\n".join(port_lines) + "\n"
    end = masked.rfind("endmodule", m.start(), m.end())
    line_start = src.rfind("\n", 0, end) + 1
    out = (src[:close] + insert_ports + src[close:line_start]
           + "".join(assigns) + src[line_start:])
    return dict(row, verilog=out, exposed=mapping)


_WRAPPABLE = {}


def wrappable(row):
    """Can a wrapper combine or copy this row, after the port step?
    Remembered per design: the sampler asks it of every row, every task."""
    key = (row.get("id"), hash(row["verilog"]), tuple(row["invariants"]))
    if key not in _WRAPPABLE:
        _WRAPPABLE[key] = expose_for_wrapper(row) is not None
    return _WRAPPABLE[key]


# 27 Oct 2026, Rishab approved ("start fixing the yosys errors"): GPT-6.1
# Sol also wraps a combination's wrapper in OpenAI's own patch layout
# (*** Begin Patch, *** Add File: name, + on every line, *** End Patch);
# both tries of task 1 in the GPT run came back that way and failed yosys
_PATCH_HEADER = (r"\*\*\* (Begin Patch|End Patch|Add File:|Update File:|"
                 r"Delete File:|Move to:|End of File)")
# git's own lines around a file's diff: two answers in the 27 Oct 2026 GPT
# run kept `diff --git`, `new file mode` and `index`, and yosys failed
_GIT_HEADER = (r"diff --git |index [0-9a-f]+\.\.[0-9a-f]+|new file mode |"
               r"deleted file mode |old mode |new mode |similarity index |"
               r"rename from |rename to ")
_DECORATION = rf"^(---\s|\+\+\+\s|@@|{_PATCH_HEADER}|{_GIT_HEADER})"
_DIFF_MARKER = re.compile(_DECORATION, re.M)


def unreadable(which, verilog, top):
    """A YOSYS_ERROR's message: which design failed, and for the model's
    own child, yosys's error itself (27 Oct 2026), so the retry says what
    to fix rather than only that it did not read."""
    msg = f"{which} does not read in yosys"
    why = yosys_read_error(verilog, top) if which == "child" else ""
    return f"{msg}: {why}" if why else msg


def strip_diff_decoration(text):
    """Recover a plain module from an answer wrapped in unified-diff
    syntax (---/+++/@@ headers, + line prefixes) or OpenAI's patch layout
    (*** Begin Patch / *** Add File: headers, + line prefixes). Applied
    only when diff markers are present, so plain Verilog passes through
    untouched — same philosophy as fence-stripping: a formatting tic must
    not waste the call."""
    if not _DIFF_MARKER.search(text):
        return text
    out = []
    for line in text.splitlines():
        if re.match(_DECORATION, line) or line == "@@":
            continue
        if line.startswith("+"):
            out.append(line[1:])
        elif line.startswith("-"):
            continue
        else:
            out.append(line)
    return "\n".join(out) + "\n"


def hierarchical_refs(out):
    """Dotted references in any expression field — named early with the
    correct fix, instead of surfacing later as a baffling coverage miss
    or a contract ERROR after grading started."""
    from oracle.contract import _HIER_REF
    bad = []
    for field in ("invariants", "antecedents", "sanity_covers"):
        for x in out.get(field, []):
            if _HIER_REF.search(x):
                bad.append(x)
    return bad


# 26 Oct 2026, Rishab approved (change 4): glue_clause, which required a
# fact about the wrapper's registers, is gone with the forced register (see
# grade_compose).


def has_coupling_clause(new_invs, parent_ids, new_ids):
    for clause in new_invs:
        ids = identifiers(clause)
        if ids & new_ids and ids & parent_ids:
            return True
    return False


# --- storage small enough to prove (21 Oct 2026) ---
# Real designs declare sizes as parameters, and engineers prove them at
# small sizes (ZipCPU proves his FIFOs at small depths). In the 21 Oct
# trial 5 of 10 storage steps ran out of the checker's 300 s, and 6 steps
# added an array of 24 or 32 entries: 3 of them ran out of time. The
# question now asks for sizes as parameters with small values
# (SYSTEM_PROMPT rule 11), and a step that still adds a deeper array is
# sent back before anything is checked, as a format failure the run
# retries (Rishab: "make all 1-8 changes"). Only arrays the step adds are
# judged; a depth that cannot be worked out is let through.
# 22 Oct 2026, review finding F1: of the 6 steps of that trial the rule
# sends back, 5 held one entry for each of the 24 slaves of a design that
# already had a 24-entry queue (t008, t014, t026, t029, t035; t008 and
# t026 were kept as good designs); only t028's 32-byte replay memory was a
# free choice. A new array may now hold as many entries as the parent's
# own biggest array when that is more than MAX_NEW_DEPTH
# (new_array_limit). The parent's flat vectors (reg [23:0] mask, one bit
# per slave) are not counted: by its declaration such a vector cannot be
# told from a data word, and counting words would let any design with a
# 32-bit word add 32-entry arrays.
# 22 Oct 2026, review finding F5: a packed array of words
# (reg [255:0][7:0] dly) escaped the rule; its outer dimensions now count
# as entries. A flat vector (reg [24*8-1:0] dly) still cannot be told from
# a wide word and is left alone.
# 23 Oct 2026, review finding: storage written in other ways still escaped
# the rule, each at 256 or 1024 entries: an array of int, byte, shortint or
# longint; an array whose entries are a type the design declares (typedef,
# struct, enum), or a typedef that is itself an array; a depth set by a
# `define; registers declared inside a generate loop (c0_102 of 9 Oct
# builds 256 slots that way), each one counting once for each pass of the
# loop; and an old module given a deeper size by a new or changed instance,
# never judged because its array was "old". All of these now count, and
# an array the parent already has is judged too, by the size the step
# builds it at: it may not grow past the limit (which is never below the
# parent's own size for it). No trial step made an old array deeper.
MAX_NEW_DEPTH = 16      # most entries a new array may hold: 4 to 8 asked for

_MODULE_TEXT = re.compile(r"\bmodule\s+([A-Za-z_]\w*)(.*?)\bendmodule\b",
                          re.S)
_PARAM_WORD = re.compile(r"\b(parameter|localparam)\b")
# the type between `parameter` and its name: integer, logic [3:0], ...
_PARAM_TYPE = re.compile(r"\s*(?:(?:integer|int|logic|reg|bit|signed|"
                         r"unsigned)\b\s*|\[[^\]]*\]\s*)*")
# the words that declare state; int to longint since 23 Oct 2026
_STORAGE_WORDS = ("reg", "logic", "bit", "integer", "int", "byte",
                  "shortint", "longint")
_CONST_TOKEN = re.compile(
    r"\s*(?:(\d*\s*'[sS]?[bodhBODH]\s*[0-9a-fA-F_xXzZ?]+)|(\d[\d_]*)"
    r"|(\$clog2\b)|([A-Za-z_]\w*)|(\*\*|<<|>>|[-+*/%()]))")
_BASES = {"b": 2, "o": 8, "d": 10, "h": 16}
_CONST_OPS = {ast.Add: operator.add, ast.Sub: operator.sub,
              ast.Mult: operator.mul, ast.FloorDiv: operator.floordiv,
              ast.Mod: operator.mod, ast.LShift: operator.lshift,
              ast.RShift: operator.rshift, ast.Pow: operator.pow}
_CONST_LIMIT = 1 << 64  # no size is bigger; stops 2**2**99 from running on


def _const_node(node):
    """The value of a parsed constant expression; ValueError for
    anything that is not one."""
    if isinstance(node, ast.Constant) and type(node.value) is int:
        return node.value
    if isinstance(node, ast.UnaryOp) and isinstance(node.op,
                                                    (ast.UAdd, ast.USub)):
        value = _const_node(node.operand)
        return -value if isinstance(node.op, ast.USub) else value
    if isinstance(node, ast.BinOp) and type(node.op) in _CONST_OPS:
        a, b = _const_node(node.left), _const_node(node.right)
        if isinstance(node.op, (ast.Pow, ast.LShift)) and not 0 <= b <= 64:
            raise ValueError("power or shift out of range")
        value = _CONST_OPS[type(node.op)](a, b)
        if abs(value) > _CONST_LIMIT:
            raise ValueError("too big to be a size")
        return value
    if (isinstance(node, ast.Call) and isinstance(node.func, ast.Name)
            and node.func.id == "clog2" and len(node.args) == 1
            and not node.keywords):
        value = _const_node(node.args[0])
        return (value - 1).bit_length() if value > 1 else 0
    raise ValueError("not a constant")


def const_value(expr, env):
    """The value of a constant expression made of numbers (16, 6'd48,
    'h10), parameters whose values are known (`env`), $clog2, + - * / %
    << >> ** and brackets; None when it uses anything else or a parameter
    whose value is not known."""
    text, i, py = expr.strip(), 0, []
    while i < len(text):
        m = _CONST_TOKEN.match(text, i)
        if not m:
            return None
        based, number, clog2, name, op = m.groups()
        if based:
            b = re.fullmatch(r"\d*\s*'[sS]?([bodhBODH])\s*([0-9a-fA-F_]+)",
                             based)
            try:
                py.append(str(int(b.group(2).replace("_", ""),
                                  _BASES[b.group(1).lower()])))
            except (AttributeError, ValueError):
                return None           # x, z or ? digits, or a bad digit
        elif number:
            py.append(number.replace("_", ""))
        elif clog2:
            py.append("clog2")
        elif name:
            if name not in env:
                return None
            py.append(f"({env[name]})")
        else:
            py.append("//" if op == "/" else op)
        i = m.end()
    try:
        return _const_node(ast.parse(" ".join(py), mode="eval").body)
    except (SyntaxError, ValueError, ZeroDivisionError, RecursionError,
            OverflowError, TypeError):
        return None


def module_parameters(text):
    """[(name, value text, settable)] for the parameters and localparams
    of one module's text, in the order written; settable is True for a
    `parameter`, which an instance may set."""
    import gates                      # gates imports this module
    out = []
    for m in _PARAM_WORD.finditer(text):
        for item in _split_outside_brackets(
                gates._declaration_text(text, m.end())):
            if _PARAM_WORD.match(item.strip()):
                break                 # read under its own keyword
            rest = item[_PARAM_TYPE.match(item).end():]
            d = re.fullmatch(r"\s*([A-Za-z_]\w*)\s*=\s*(.+?)\s*", rest, re.S)
            if d:
                out.append((d.group(1), d.group(2),
                            m.group(1) == "parameter"))
    return out


# Declarations that hold no state: a constant table, a type, an input
# port, or what a function returns. The last three matter since a packed
# array counts (22 Oct 2026): `input logic [3:0][7:0] din` is four words
# arriving each cycle, not four entries the checker must follow. Nor does
# a declaration right after a bracket (23 Oct 2026): a function's argument,
# or the variable of a loop (`for (int i = 0; ...)`), which since int
# counts would otherwise be read as a register.
_NOT_STORAGE_BEFORE = re.compile(
    r"(?:\b(?:parameter|localparam|typedef|input|inout|"
    r"function(?:\s+(?:automatic|static))?)|\()\s*$")
_DIMS = re.compile(r"\[([^\]]*)\]")


def _typedefs(text):
    """[(start, end, type name, dimension texts)] for every typedef in
    comment-masked `text`. The dimensions are what one value of the type
    holds as entries, as for a variable: its unpacked dimensions and its
    outer packed ones (every packed one but the last, the word); a struct
    or an enum has none of its own (23 Oct 2026, review finding)."""
    out = []
    for m in re.finditer(r"\btypedef\b", text):
        depth, j = 0, m.end()
        while j < len(text):
            if text[j] in "([{":
                depth += 1
            elif text[j] in ")]}":
                depth -= 1
            elif text[j] == ";" and depth == 0:
                break
            j += 1
        body = text[m.end():j]
        d = re.search(r"([A-Za-z_]\w*)\s*((?:\[[^\]]*\]\s*)*)$", body)
        if not d:
            continue
        dims = _DIMS.findall(d.group(2))
        head = body[:d.start()]
        packed = re.search(r"((?:\[[^\]]*\]\s*)+)$", head)
        if packed and "{" not in head:     # not a struct or an enum
            dims = _DIMS.findall(packed.group(1))[:-1] + dims
        out.append((m.start(), j, d.group(1), dims))
    return out


def declared_types(text):
    """{type name: its dimension texts} for every typedef in comment-masked
    `text` (_typedefs)."""
    return {name: dims for _, _, name, dims in _typedefs(text)}


def _declarations(text, types=None, scalars=False):
    """[(name, [dimension text, ...])] for the state one text declares: a
    reg, logic, bit, integer, int, byte, shortint or longint, or a variable
    of a type in `types` (declared_types), the type's own dimensions first.
    Only arrays, unless `scalars`. Declarations that hold no state, and the
    members inside a typedef, are left out."""
    import gates                      # gates imports this module
    types = types or {}
    words = re.compile(r"\b(?:%s)\b" % "|".join(
        list(_STORAGE_WORDS) + [re.escape(t) for t in types]))
    inside = [(a, b) for a, b, _, _ in _typedefs(text)]
    out = []
    for m in words.finditer(text):
        if any(a <= m.start() < b for a, b in inside) or \
                _NOT_STORAGE_BEFORE.search(text, max(0, m.start() - 64),
                                           m.start()):
            continue
        rest = re.sub(r"^\s*(?:signed|unsigned)\b", "",
                      gates._declaration_text(text, m.end()))
        packed = re.match(r"\s*(?:\[[^\]]*\]\s*)*", rest).end()
        outer = types.get(m.group(0), []) + \
            _DIMS.findall(rest[:packed])[:-1]
        for item in _split_outside_brackets(rest[packed:]):
            s = item.strip()
            if re.match(r"(input|output|inout)\b", s):
                break
            d = re.match(r"([A-Za-z_]\w*)\s*((?:\[[^\]]*\]\s*)*)", s)
            if d and (scalars or outer or d.group(2)):
                out.append((d.group(1), outer + _DIMS.findall(d.group(2))))
    return out


def module_arrays(text, types=None):
    """[(name, [dimension text, ...])] for every array one module's text
    declares: a reg, logic, bit, integer, int, byte, shortint or longint
    with an entry index, or a variable of a type the design declares
    (`types`, declared_types) with one, the type's own dimensions first
    (int to longint and types since 23 Oct 2026, review finding). A
    constant table (localparam logic [7:0] T [0:31] = ...) holds no state
    and is not one. A packed array of words counts its outer dimensions,
    every packed one but the last (the word): reg [3:0][7:0] w [0:7] gives
    ["3:0", "0:7"] (22 Oct 2026, review finding F5)."""
    return _declarations(text, types)


# --- registers made by a generate loop (23 Oct 2026, review finding) -------
_GENVAR = re.compile(r"\bgenvar\s+([^;]+);")
_FOR = re.compile(r"\bfor\s*\(")
_BEGIN_END = re.compile(r"\b(begin|end)\b")


def _loop_count(header, genvars):
    """How many passes a generate loop makes, as a constant expression over
    the module's parameters, read from its header (`g = A; g < B; g = g +
    S`, `g++`, counting down too); None for a loop not over a genvar (a
    loop inside an always block) or not of that shape."""
    parts = []
    depth, start = 0, 0
    for k, ch in enumerate(header + ";"):
        if ch in "([{":
            depth += 1
        elif ch in ")]}":
            depth -= 1
        elif ch == ";" and depth == 0:
            parts.append(header[start:k].strip())
            start = k + 1
    if len(parts) != 3:
        return None
    init = re.fullmatch(r"(genvar\s+)?([A-Za-z_]\w*)\s*=\s*(.+)", parts[0],
                        re.S)
    if not init or not (init.group(1) or init.group(2) in genvars):
        return None
    v = re.escape(init.group(2))
    cond = re.fullmatch(rf"{v}\s*(<=|<|>=|>|!=)\s*(.+)", parts[1], re.S)
    step = (re.fullmatch(rf"{v}\s*=\s*{v}\s*([+-])\s*(.+)", parts[2], re.S)
            or re.fullmatch(rf"{v}\s*([+-])=\s*(.+)", parts[2], re.S))
    if step:
        sign, size = step.group(1), step.group(2)
    elif re.fullmatch(rf"{v}\s*\+\+|\+\+\s*{v}", parts[2]):
        sign, size = "+", "1"
    elif re.fullmatch(rf"{v}\s*--|--\s*{v}", parts[2]):
        sign, size = "-", "1"
    else:
        return None
    if not cond:
        return None
    op, a, b, s = cond.group(1), f"({init.group(3)})", f"({cond.group(2)})", \
        f"({size})"
    return {("+", "<"): f"({b}-{a}+{s}-1)/{s}",
            ("+", "!="): f"({b}-{a}+{s}-1)/{s}",
            ("+", "<="): f"({b}-{a}+{s})/{s}",
            ("-", ">"): f"({a}-{b}+{s}-1)/{s}",
            ("-", "!="): f"({a}-{b}+{s}-1)/{s}",
            ("-", ">="): f"({a}-{b}+{s})/{s}"}.get((sign, op))


def _generate_loops(text, genvars):
    """[(pass count expression, body start, body end)] for the generate
    loops written directly in `text`, not inside another one, with a
    begin ... end body."""
    out, i = [], 0
    while True:
        m = _FOR.search(text, i)
        if not m:
            return out
        close = _matching(text, m.end() - 1)
        if close is None:
            return out
        count = _loop_count(text[m.end():close], genvars)
        opened = re.match(r"\s*begin\b(?:\s*:\s*[A-Za-z_]\w*)?",
                          text[close + 1:])
        if count is None or not opened:
            i = m.end()               # look inside: it may hold a loop
            continue
        start, depth = close + 1 + opened.end(), 1
        for word in _BEGIN_END.finditer(text, start):
            depth += 1 if word.group(1) == "begin" else -1
            if depth == 0:
                out.append((count, start, word.start()))
                i = word.end()
                break
        else:
            return out


def generate_arrays(text, types=None, genvars=None):
    """[(name, dimensions)] for every register declared inside a generate
    loop of one module's text, a single register included: it is built
    once for each pass of each loop it sits in, so each loop adds a
    ("loop", pass count) dimension in front of its own."""
    if genvars is None:
        genvars = {g.strip() for m in _GENVAR.finditer(text)
                   for g in m.group(1).split(",")}
    out = []
    for count, start, end in _generate_loops(text, genvars):
        body = text[start:end]
        own = body
        for _, s, e in reversed(_generate_loops(body, genvars)):
            own = own[:s] + " " * (e - s) + own[e:]      # inner loops apart
        here = [("loop", count)]
        out += [(name, here + dims) for name, dims in
                _declarations(own, types, scalars=True)]
        out += [(name, here + dims) for name, dims in
                generate_arrays(body, types, genvars)]
    return out


# --- a size set by a `define (23 Oct 2026, review finding) -----------------
_MACRO = re.compile(r"`define[ \t]+([A-Za-z_]\w*)[ \t]+([^\n]*)")


def _expand_macros(text):
    """`text` with each use of a `define that takes no arguments replaced
    by its value in brackets, a few rounds deep, so a size set by one can
    be worked out."""
    macros = {m.group(1): m.group(2).strip() for m in _MACRO.finditer(text)}
    if not macros:
        return text
    use = re.compile(r"`(%s)\b" % "|".join(map(re.escape, macros)))
    for _ in range(5):
        expanded = use.sub(lambda m: f"({macros[m.group(1)]})", text)
        if expanded == text:
            break
        text = expanded
    return text


def _dimension_sizes(dims, env):
    """How many entries each dimension holds ([0:15], [15:0] and [16] hold
    16 each; a ("loop", count) dimension, its loop's passes), or None when
    a bound cannot be worked out."""
    sizes = []
    for dim in dims:
        if isinstance(dim, tuple):              # a generate loop's passes
            n = const_value(dim[1], env)
            if n is None:
                return None
            sizes.append(max(n, 0))
            continue
        ends = [const_value(e, env) for e in dim.split(":")]
        if None in ends or len(ends) > 2:
            return None
        if len(ends) == 2:
            sizes.append(abs(ends[0] - ends[1]) + 1)
        elif ends[0] > 0:
            sizes.append(ends[0])
        else:
            return None
    return sizes


def _entries(dims, env):
    """How many entries the dimensions hold together, or None when a bound
    cannot be worked out."""
    sizes = _dimension_sizes(dims, env)
    return None if sizes is None else math.prod(sizes)


_PARAMS_OPEN = re.compile(r"\s*#\s*\(")
_INSTANCE_NAME = re.compile(r"\s*[A-Za-z_]\w*\s*(?:\[[^\]]*\]\s*)?\(")


def _instances_with_parameters(text, names):
    """(module, text inside its #( ), or None) for every instance, in one
    module's text, of a module named in `names`."""
    out = []
    for mod in names:
        for m in re.finditer(r"\b%s\b" % re.escape(mod), text):
            i, params = m.end(), None
            opened = _PARAMS_OPEN.match(text, i)
            if opened:
                close = _matching(text, opened.end() - 1)
                if close is None:
                    continue
                params, i = text[opened.end():close], close + 1
            if _INSTANCE_NAME.match(text, i):
                out.append((mod, params))
    return out


def instance_parameters(params, module_text, env):
    """{parameter: value} an instance sets, by name (#(.DEPTH(8))) or in
    order (#(8)), worked out with the instantiating module's parameters
    (`env`); a value that cannot be worked out is None."""
    if not params:
        return {}
    order = [p for p, _, settable in module_parameters(module_text)
             if settable]
    items = [x for x in _split_outside_brackets(params) if x.strip()]
    out = {}
    for pos, item in enumerate(items):
        named = re.fullmatch(r"\s*\.\s*([A-Za-z_]\w*)\s*\((.*)\)\s*", item,
                             re.S)
        if named:
            out[named.group(1)] = const_value(named.group(2), env)
        elif pos < len(order):
            out[order[pos]] = const_value(item, env)
    return out


def array_shapes(verilog, top):
    """{(module, array): (entries, [entries of each dimension])} for the
    arrays of the design the checker builds from `top`: a parameter takes
    its default, or the value an instance gives it. An array with several
    dimensions counts every entry; the most any instance gives is kept. An
    array whose size cannot be worked out, or in a module `top` never
    uses, is left out. Since 23 Oct 2026 (review finding) the arrays
    include those of int, byte, shortint and longint and of the types the
    design declares, a register built by a generate loop counts once for
    each pass (its first sizes are the loops' passes), and a `define is
    read for its value."""
    masked = _expand_macros(_mask_comments(verilog))
    types = declared_types(masked)
    texts = {}
    for m in _MODULE_TEXT.finditer(masked):
        texts.setdefault(m.group(1), m.group(2))
    out, seen = {}, set()

    def visit(name, given, depth):
        key = (name, tuple(sorted(given.items())))
        if name not in texts or key in seen or depth > 16:
            return
        seen.add(key)
        text, env = texts[name], {}
        for pname, expr, settable in module_parameters(text):
            value = given[pname] if settable and pname in given \
                else const_value(expr, env)
            if value is None:
                env.pop(pname, None)
            else:
                env[pname] = value
        for array, dims in (module_arrays(text, types)
                            + generate_arrays(text, types)):
            sizes = _dimension_sizes(dims, env)
            if sizes is not None and math.prod(sizes) > \
                    out.get((name, array), (0, []))[0]:
                out[(name, array)] = (math.prod(sizes), sizes)
        for mod, params in _instances_with_parameters(text,
                                                      set(texts) - {name}):
            visit(mod, instance_parameters(params, texts[mod], env),
                  depth + 1)

    visit(top, {}, 0)
    return out


def storage_depths(verilog, top):
    """{(module, array): entries} for the arrays of the design the checker
    builds from `top` (array_shapes)."""
    return {key: n for key, (n, _) in array_shapes(verilog, top).items()}


def declared_arrays(verilog):
    """{(module, array)} for every array declared anywhere in `verilog`,
    whatever its size (module_arrays; registers built by a generate loop
    are not arrays here)."""
    masked = _mask_comments(verilog)
    types = declared_types(masked)
    return {(m.group(1), name)
            for m in _MODULE_TEXT.finditer(masked)
            for name, _ in module_arrays(m.group(2), types)}


def generated_registers(verilog):
    """{(module, register)} for every register declared inside a generate
    loop in `verilog` (generate_arrays)."""
    masked = _expand_macros(_mask_comments(verilog))
    types = declared_types(masked)
    return {(m.group(1), name)
            for m in _MODULE_TEXT.finditer(masked)
            for name, _ in generate_arrays(m.group(2), types)}


def new_array_limit(parent_verilog, parent_tops):
    """(most entries an array a step adds may hold, the parent's biggest
    array as (module, array, entries) or None when it has none): the
    parent's biggest array when it holds more than MAX_NEW_DEPTH entries,
    else MAX_NEW_DEPTH (22 Oct 2026, review finding F1). Sizes are the
    parent design's own, each part built from its own top
    (`parent_tops`: two for a combination), so a step cannot raise its
    limit by making an old array deeper. Registers built by a generate
    loop do not raise it (23 Oct 2026, Rishab chose): c0_102's 256 slots,
    the only such storage among the stored designs, would have let any
    new array hold 256 entries."""
    biggest = None
    generated = generated_registers(parent_verilog)
    for top in parent_tops:
        for (mod, name), n in storage_depths(parent_verilog, top).items():
            if (mod, name) in generated:
                continue
            if biggest is None or n > biggest[2]:
                biggest = (mod, name, n)
    limit = max(MAX_NEW_DEPTH, biggest[2]) if biggest else MAX_NEW_DEPTH
    return limit, biggest


def parent_sizes(parent_verilog, parent_tops):
    """{(module, array): entries} for the parent design's arrays, each
    part built from its own top, the most any part gives kept."""
    sizes = {}
    for top in parent_tops:
        for key, n in storage_depths(parent_verilog, top).items():
            sizes[key] = max(n, sizes.get(key, 0))
    return sizes


def too_deep(parent_verilog, child_verilog, top, parent_tops=None):
    """[(module, array, entries)] for every array of the design built from
    `top` that holds more entries than new_array_limit allows, or than the
    parent already had in it when that is more. `parent_tops` are the
    tops the parent is built from (`top` itself when not given: a patch
    keeps its parent's top). Until 23 Oct 2026 an array the parent
    declares was never judged, so a new copy of an old module with a
    deeper size, or an old instance given one, escaped (review finding).
    Now every array is judged by the size the step builds it at, and what
    the parent already had is never blamed: its own size of an array is
    allowed, which matters since registers built by a generate loop no
    longer raise the limit (23 Oct 2026)."""
    tops = parent_tops or [top]
    limit, _ = new_array_limit(parent_verilog, tops)
    before = parent_sizes(parent_verilog, tops)
    return sorted((mod, name, n) for (mod, name), n in
                  storage_depths(child_verilog, top).items()
                  if n > max(limit, before.get((mod, name), 0)))


def _array_named(mod, name, n, sizes, before=None):
    """`buf_q in module m (32 entries: 4 x 8, every dimension counted)`,
    the dimensions shown when there are several (22 Oct 2026, review
    finding F8); for an array the parent already had, how big it was
    there (`before`, 23 Oct 2026)."""
    if sizes and len(sizes) > 1:
        text = (f"{name} in module {mod} ({n} entries: "
                + " x ".join(str(s) for s in sizes)
                + ", every dimension counted)")
    else:
        text = f"{name} in module {mod} ({n} entries)"
    if before:
        text += f", which held {before} entries before this step"
    return text


def storage_too_deep(record, parent_verilog, child_verilog, top,
                     parent_tops=None):
    """Mark the record STORAGE_TOO_DEEP, with the fix, when the step added
    an array of more entries than new_array_limit allows; True when it
    did. The error names each array's entries and dimensions, and the
    parent's array whose size a new one may match (22 Oct 2026)."""
    deep = too_deep(parent_verilog, child_verilog, top, parent_tops)
    if not deep:
        return False
    limit, biggest = new_array_limit(parent_verilog, parent_tops or [top])
    shapes = array_shapes(child_verilog, top)
    sizes = {(mod, name): shapes.get((mod, name), (0, []))[1]
             for mod, name, _ in deep}
    before = parent_sizes(parent_verilog, parent_tops or [top])
    record["verdict"] = "STORAGE_TOO_DEEP"
    record["too_deep"] = [{"module": mod, "array": name, "entries": n}
                          for mod, name, n in deep]
    error = (f"the step adds storage of more than {limit} entries: "
             + ", ".join(_array_named(mod, name, n, sizes[(mod, name)],
                                      before.get((mod, name)))
                         for mod, name, n in deep)
             + ". The checker has to follow every entry, and storage this "
             "deep can make the proof run out of time.")
    if any((mod, name) in before for mod, name, _ in deep):
        error += (" An array the design already has may not be made deeper "
                  "than that either, or than it already was when it was "
                  "bigger, by a new instance of its module or a changed "
                  "one.")
    if {(mod, name) for mod, name, _ in deep} & \
            generated_registers(child_verilog):
        error += (" A register declared inside a generate loop is built "
                  "once for each pass of the loop, so each pass counts as "
                  "one entry.")
    if any(len(s) > 1 for s in sizes.values()):
        error += (" All the entries of one array count together, so the "
                  "sizes of its dimensions multiply: 4 channels of 8 "
                  "entries are 32. Use fewer channels or a smaller depth.")
    if limit > MAX_NEW_DEPTH:
        bmod, bname, bn = biggest
        error += (" A new array may hold as many entries as the design's "
                  f"own biggest array ({bname} in module {bmod}, {bn} "
                  "entries) only when it holds one entry for each of the "
                  "same things; any other new array keeps 4 to 8 entries.")
    error += (" Declare the depth as a parameter with a small value for the "
              "proof (#(parameter DEPTH = 4) or localparam DEPTH = 8), 4 to "
              f"8 entries and never more than {limit} in the whole array, "
              "and size the pointers and loops from it; the design works "
              "the same way at any depth.")
    record["error"] = error
    return True


# 26 Oct 2026, Rishab approved (change 5): nothing checked SYSTEM_PROMPT
# rule 3 before (no step of the five trials added an input), but the rule
# now has one exception, and the stream rules trust a new input only as a
# PEER lane's own offer. Ports of a new sub-module do not count: only the
# top module's port list is compared.
def new_input_ports(parent_verilog, child, top):
    """Input ports of `top` in the child that the parent's `top` lacks."""
    import gates                      # gates imports this module

    def inputs(text):
        return {p for p, d in gates.port_directions(text, top).items()
                if d == "input"}
    return sorted(inputs(child) - inputs(parent_verilog))


def new_input_error(move, parent_verilog, child, top):
    """Why the step's new input ports break rule 3, or None."""
    new = new_input_ports(parent_verilog, child, top)
    if not new or move == "PEER":
        return None
    return (f"the step adds the input port(s) {', '.join(new)} to module "
            f"{top}. Only a PEER step may add inputs, for its new lane's own "
            "input stream. Keep the module's inputs as they are; to make a "
            "sender wait, add a ready or busy OUTPUT instead.")


# 23 Oct 2026, review finding F4, the extender's side: the generator turns
# away a design whose property, guard or facts read the reset (run.py
# reset_gate), but a step was never asked. With an asynchronous reset in
# 1 design in 5 since 21 Oct, a STORAGE step that added `assert ((rst_n ||
# a == 3'd0) && d <= 4'd8)` to such a design was NECESSARY for our checker
# and REFUTED by EBMC, in the 30-step search and in the 1-step check with
# the facts. Each grader now asks reset_reads.py about what the step adds
# (a new or changed assertion and its guard, the facts, new antecedents),
# before any check runs, as a format failure the run retries with the
# reason. Only asynchronous resets count: the 30 older designs whose
# property's guard reads a synchronous reset (`if (pv && !rst)`) are not
# touched, and their checkers agree. Measured 23 Oct 2026: of the 167
# steps of the five trials that grew a design, it turns away none (one
# stored design has an asynchronous reset, and nothing reads it).
def step_reads_reset(record, child, clock, facts, antecedents, parents):
    """Mark the record READS_RESET, with the rule, when the grown design
    reads an asynchronous reset where the designs it grew from did not
    (`parents`: their rows); True when it does."""
    error = step_reset_error(
        child, clock or "clk", facts, antecedents,
        [(p.get("verilog"), p.get("clock") or "clk",
          p.get("invariants") or [], p.get("antecedents") or [])
         for p in parents])
    if error is None:
        return False
    record["verdict"] = "READS_RESET"
    record["error"] = error
    return True


# --- grading a step ---

def grade_compose(pa, pb, out, record):
    """assemble (A verbatim + B verbatim + wrapper) -> storage depth ->
    property discipline -> coverage -> frozen enables and stream
    declaration -> yosys -> nothing-lost search -> oracle. A plain-wire
    wrapper is turned away by gates.IDLE_GLUE after the proof; DECORATIVE
    means the combined assertion needs no facts (26 Oct 2026)."""
    wrapper = strip_diff_decoration(out["wrapper"])
    top = out["top_module"]
    record["wrapper"] = wrapper
    # the stream the combination declares, for the nothing-lost search
    # (26 Oct 2026, Rishab approved, change 3)
    if "streams" in out:
        record["streams"] = out["streams"]
    out = _expanded(out, record)          # compact facts (21 Oct 2026)
    if out is None:
        return record
    record["antecedents"] = out.get("antecedents", [])
    record["sanity_covers"] = out.get("sanity_covers", [])
    if top in (pa["top_module"], pb["top_module"]) or not re.search(
            r"\bmodule\s+" + re.escape(top) + r"\b",
            _mask_comments(wrapper)):
        record["verdict"] = "WRAPPER_ERROR"
        record["error"] = f"wrapper must define a new top module, got {top!r}"
        return record
    bad = hierarchical_refs(out)
    if bad:
        record["verdict"] = "HIERARCHICAL_REF"
        record["error"] = (
            f"expression fields contain hierarchical references {bad} - "
            "the toolchain silently turns inst.signal into a dangling "
            "wire. State a wrapper invariant can mention must be exposed "
            "through the instance's PORTS onto a named wrapper wire; if "
            "the parent keeps that state internal, the parent is not "
            "eligible for this extension type.")
        return record
    child = (pa["verilog"].rstrip() + "\n\n" + pb["verilog"].rstrip()
             + "\n\n" + wrapper)
    record["child_verilog"] = child
    # the glue's own storage small enough to prove (21 Oct 2026), or as
    # big as either part's biggest array (22 Oct 2026)
    if storage_too_deep(record, pa["verilog"] + "\n" + pb["verilog"],
                        child, top,
                        parent_tops=[pa["top_module"], pb["top_module"]]):
        return record

    parent_props = pa["property"] + pb["property"]
    new_assert, err = split_second_property_asserts(
        parent_props, extract_asserts(child))
    if err:
        record["verdict"] = "PROPERTY_CHANGED"
        record["error"] = err
        return record
    record["compose_property"] = new_assert
    # the wrapper's assertion, its guard, facts and antecedents leave an
    # asynchronous reset alone (23 Oct 2026, review finding F4)
    if step_reads_reset(record, child, pa.get("clock"), out["invariants"],
                        out.get("antecedents", []), [pa, pb]):
        return record

    copied = property_copy(out["invariants"], extract_asserts(child))
    if copied:
        record["verdict"] = "PROPERTY_COPY"
        record["error"] = f"invariant copies a property verbatim: {copied!r}"
        return record

    gaps = instance_coverage_gaps(pa["invariants"] + pb["invariants"],
                                  out["invariants"], 1)
    if gaps:
        record["verdict"] = "COMPOSE_COVERAGE"
        record["error"] = f"parent clause family missing from the list: {gaps}"
        return record

    # 26 Oct 2026, Rishab approved (change 4): a wrapper with no register,
    # or with no fact about its registers, is no longer sent back. That
    # rule never caught a plain wire (DECORATIVE fired for 0 of 36
    # combinations) and it pushed the model into a register that passes a
    # value on one cycle later (proven in 5 kept designs). The part between
    # the designs must do a real job instead (COMPOSE_TEMPLATE); gates.
    # IDLE_GLUE turns away a plain wire, the reviewer a delayed copy.
    record["glue_identifiers"] = sorted(wrapper_regs(wrapper))
    import nothing_lost                  # it imports this module
    # a design's enable driven by logic while its other inputs come from
    # outside loses those inputs (26 Oct 2026, change 2; t033, c2_004)
    err = nothing_lost.frozen_enable_error(wrapper, child, top,
                                           pa.get("clock") or "clk")
    if err:
        record["verdict"] = "PAUSES_WHOLE_DESIGN"
        record["error"] = err
        record["reason"] = err.split(".")[0]
        return record
    if "streams" in out:
        err = nothing_lost.declaration_error(
            out["streams"], "compose", child, top,
            pa.get("clock") or "clk", wrapper=wrapper)
        if err:
            record["verdict"] = "STREAM_INVALID"
            record["error"] = err
            return record

    pa_bits = state_bits(pa["verilog"], pa["top_module"])
    pb_bits = state_bits(pb["verilog"], pb["top_module"])
    child_bits = state_bits(child, top)
    record["parent_state_bits"] = [pa_bits, pb_bits]
    record["child_state_bits"] = child_bits
    if child_bits is None:
        record["verdict"] = "YOSYS_ERROR"
        record["error"] = unreadable("child", child, top)
        return record

    # the checker's own nothing-is-lost search: seconds, before the proof
    # takes minutes (26 Oct 2026, Rishab approved, change 3)
    if record.get("streams") and nothing_lost.check(
            record, child, top, pa.get("clock") or "clk", [pa, pb],
            wrapper=wrapper):
        return record
    # a slow receiver must not freeze it (8 Nov 2026), when the run asks
    if freeze_check.gate(record, child, top, pa.get("clock") or "clk"):
        return record

    payload = {"verilog": child, "top_module": top, "clock": pa["clock"],
               "antecedents": out["antecedents"],
               "sanity_covers": out["sanity_covers"],
               "invariants": out["invariants"]}
    result = necessity_check(grade_triple_generated, payload, record,
                             f"oracle grading composed {top}")
    if result.verdict.name == "DECORATIVE":
        # 26 Oct 2026, Rishab approved (change 4): the part between the
        # designs no longer has to hold registers, so the old "glue not
        # stateful enough" said the wrong thing
        record["error"] = ("the combined assertion proves without any "
                           "facts, so the combination teaches nothing: make "
                           "the assertion about state that crosses the "
                           "connection between the two designs")
    return record


def grade_replicate(parent, out, record, n):
    """assemble (parent verbatim + wrapper) -> storage depth -> property
    discipline -> coverage + aggregate checks -> yosys -> oracle."""
    wrapper = strip_diff_decoration(out["wrapper"])
    top = out["top_module"]
    record["wrapper"] = wrapper
    out = _expanded(out, record)          # compact facts (21 Oct 2026)
    if out is None:
        return record
    record["antecedents"] = out.get("antecedents", [])
    record["sanity_covers"] = out.get("sanity_covers", [])
    if top == parent["top_module"] or not re.search(
            r"\bmodule\s+" + re.escape(top) + r"\b",
            _mask_comments(wrapper)):
        record["verdict"] = "WRAPPER_ERROR"
        record["error"] = (f"wrapper must define a new top module named "
                           f"{top!r} distinct from the parent")
        return record
    bad = hierarchical_refs(out)
    if bad:
        record["verdict"] = "HIERARCHICAL_REF"
        record["error"] = (
            f"expression fields contain hierarchical references {bad} - "
            "the toolchain silently turns inst.signal into a dangling "
            "wire. State a wrapper invariant can mention must be exposed "
            "through the instance's PORTS onto a named wrapper wire; if "
            "the parent keeps that state internal, the parent is not "
            "eligible for this extension type.")
        return record
    child = parent["verilog"].rstrip() + "\n\n" + wrapper
    record["child_verilog"] = child
    # the pool's own storage small enough to prove (21 Oct 2026), or as
    # big as the copied design's biggest array (22 Oct 2026)
    if storage_too_deep(record, parent["verilog"], child, top,
                        parent_tops=[parent["top_module"]]):
        return record

    new_assert, err = split_second_property_asserts(
        parent["property"], extract_asserts(child))
    if err:
        record["verdict"] = "PROPERTY_CHANGED"
        record["error"] = err
        return record
    record["pool_property"] = new_assert
    # the wrapper's assertion, its guard, facts and antecedents leave an
    # asynchronous reset alone (23 Oct 2026, review finding F4)
    if step_reads_reset(record, child, parent.get("clock"),
                        out["invariants"], out.get("antecedents", []),
                        [parent]):
        return record

    copied = property_copy(out["invariants"], extract_asserts(child))
    if copied:
        record["verdict"] = "PROPERTY_COPY"
        record["error"] = f"invariant copies a property verbatim: {copied!r}"
        return record

    gaps = instance_coverage_gaps(parent["invariants"], out["invariants"], n)
    if gaps:
        record["verdict"] = "REPLICATE_COVERAGE"
        record["error"] = ("parent clause family under-represented "
                           f"(need {n} renamed copies each): {gaps}")
        return record

    agg = aggregate_clause(out["invariants"], n)
    if agg is None:
        record["verdict"] = "NO_AGGREGATE"
        record["error"] = (f"no clause sums/reduces across all {n} "
                           "instances — per-instance copies alone teach "
                           "nothing new")
        return record
    record["aggregate_clause"] = agg

    parent_bits = state_bits(parent["verilog"], parent["top_module"])
    child_bits = state_bits(child, top)
    record["parent_state_bits"] = parent_bits
    record["child_state_bits"] = child_bits
    if parent_bits is None or child_bits is None:
        record["verdict"] = "YOSYS_ERROR"
        record["error"] = unreadable("parent", parent["verilog"], top) \
            if parent_bits is None else unreadable("child", child, top)
        return record

    payload = {"verilog": child, "top_module": top,
               "clock": parent["clock"],
               "antecedents": out["antecedents"],
               "sanity_covers": out["sanity_covers"],
               "invariants": out["invariants"]}
    necessity_check(grade_triple_generated, payload, record,
                    f"oracle grading {top} (N={n})")
    return record


def _expanded(out, record):
    """`out` with its compact facts expanded, the record holding both
    forms; None, with the record marked FACT_FORMAT, when one is
    malformed or, once expanded, a fact uses a system function (21 Oct
    2026)."""
    compact = list(out.get("invariants", []))
    expanded, err = expand_facts(compact)
    if err:
        record["invariants"] = compact
        record["verdict"] = "FACT_FORMAT"
        record["error"] = err
        return None
    record["invariants"] = expanded
    if expanded != compact:
        record["invariants_compact"] = compact
    err = system_function_error(expanded)
    if err:
        record["verdict"] = "FACT_FORMAT"
        record["error"] = err
        return None
    return dict(out, invariants=expanded)


def grade_step4(parent, ext_type, out, record):
    """apply -> storage depth -> new inputs -> stream declaration ->
    property discipline -> dispositions -> yosys -> nothing-lost search
    (26 Oct 2026) -> oracle (-> P2-unaided for second property). Fills
    record in place."""
    record["patch"] = out["patch"]
    record["dispositions"] = out["dispositions"]
    # the streams a big step declares, for the nothing-lost search (26 Oct
    # 2026, Rishab approved, change 3)
    if "streams" in out:
        record["streams"] = out["streams"]
    compact = list(out["invariants"])
    out = _expanded(out, record)
    if out is None:
        return record

    # a sub-unit is a module of its own since 18 Oct 2026, so a fact can
    # now reach for its registers by instance.signal; say so before grading
    bad = hierarchical_refs(out)
    if bad:
        record["verdict"] = "HIERARCHICAL_REF"
        record["error"] = (
            f"facts contain hierarchical references {bad} - the toolchain "
            "silently turns inst.signal into a dangling wire. Bring the "
            "register out on an output port of the new module, connect it "
            "to a wire in the top module and name that wire.")
        return record

    try:
        child = apply_patch(parent["verilog"], out["patch"])
    except PatchError as exc:
        record["verdict"] = "PATCH_ERROR"
        record["error"] = str(exc)
        return record
    record["child_verilog"] = child
    # storage small enough to prove, before any check runs (21 Oct 2026)
    if storage_too_deep(record, parent["verilog"], child,
                        parent.get("top_module", "")):
        return record
    # only a PEER step may add an input port, for its new lane (26 Oct
    # 2026, Rishab approved, change 5); second-property steps too, since
    # SYSTEM_PROMPT rule 3 covers them
    record["new_inputs"] = new_input_ports(parent["verilog"], child,
                                           parent.get("top_module", ""))
    err = new_input_error(record.get("move"), parent["verilog"], child,
                          parent.get("top_module", ""))
    if err:
        record["verdict"] = "NEW_INPUT"
        record["error"] = err
        return record
    # the streams the step declares, before any tool runs (26 Oct 2026,
    # Rishab approved, change 3); an answer written before the rule has none
    if "streams" in out:
        import nothing_lost              # it imports this module
        err = nothing_lost.declaration_error(
            out["streams"], record.get("move"), child,
            parent.get("top_module", ""), parent.get("clock") or "clk",
            parent=parent)
        if err:
            record["verdict"] = "STREAM_INVALID"
            record["error"] = err
            return record

    child_asserts = extract_asserts(child)
    sideways = False
    if ext_type == "structural":
        same = [_norm(a) for a in child_asserts] == \
            [_norm(a) for a in parent["property"]]
        # a big move may add a part beside the old logic with ONE assertion
        # of its own (18 Oct 2026); any other change of the asserts is not
        # allowed for a structural step
        sideways = (not same and record.get("move") in BIG_MOVES
                    and len(child_asserts) == len(parent["property"]) + 1)
        if not same and not sideways:
            record["verdict"] = "PROPERTY_CHANGED"
            record["error"] = (f"structural patches must not touch asserts: "
                               f"parent {parent['property']} vs child "
                               f"{child_asserts}")
            return record
        child_props = parent["property"]
    if ext_type == "second" or sideways:
        if sideways:
            new_assert, err = one_new_assert(parent["property"],
                                             child_asserts)
        else:
            new_assert, err = split_second_property_asserts(
                parent["property"], child_asserts)
        if err:
            record["verdict"] = "PROPERTY_CHANGED"
            record["error"] = err
            return record
        record["own_property" if sideways else "second_property"] = new_assert
        record["p2_new_ids"] = sorted(
            own_property_new_ids(parent, new_assert, child) if sideways
            else p2_new_ids(parent["property"], new_assert, child))
        if not record["p2_new_ids"]:
            record["verdict"] = "P2_SAME_SUPPORT"
            record["error"] = ("the new property reads no register the "
                               "existing ones do not already read — it "
                               "rides on the existing invariants and "
                               "forces no new clause; rejected")
            return record
        child_props = child_asserts

    # a new or changed assertion, its guard and the facts leave an
    # asynchronous reset alone (23 Oct 2026, review finding F4); the
    # antecedents are the parent's, judged only if the step made a signal
    # they read an asynchronous reset
    if step_reads_reset(record, child, parent.get("clock"),
                        out["invariants"], parent.get("antecedents") or [],
                        [parent]):
        return record

    # what was kept or replaced is read in the facts as written: the
    # parent's compact facts against this answer's (21 Oct 2026)
    err = check_dispositions(shown_facts(parent), compact,
                             out["dispositions"])
    if err:
        record["verdict"] = "DISPOSITION_ERROR"
        record["error"] = err
        return record

    copied = property_copy(out["invariants"], child_asserts)
    if copied:
        record["verdict"] = "PROPERTY_COPY"
        record["error"] = (f"invariant clause is a verbatim copy of a "
                           f"property: {copied!r} - sound but teaches the "
                           "wrong lesson; rejected")
        return record

    parent_bits = state_bits(parent["verilog"], parent["top_module"])
    child_bits = state_bits(child, parent["top_module"])
    record["parent_state_bits"] = parent_bits
    record["child_state_bits"] = child_bits
    if parent_bits is None or child_bits is None:
        record["verdict"] = "YOSYS_ERROR"
        top = parent["top_module"]
        record["error"] = unreadable("parent", parent["verilog"], top) \
            if parent_bits is None else unreadable("child", child, top)
        return record
    record["state_grew"] = child_bits > parent_bits

    parent_ids = identifiers(parent["verilog"])
    new_ids = identifiers(child) - parent_ids
    record["new_identifiers"] = sorted(new_ids)
    record["has_coupling_clause"] = has_coupling_clause(
        out["invariants"], parent_ids, new_ids)
    if sideways and not record["has_coupling_clause"]:
        record["verdict"] = "NO_COUPLING"
        record["error"] = ("a part with an assertion of its own needs at "
                           "least one fact naming both its new state and "
                           "existing state; without one it is a second "
                           "design bolted on the side")
        return record

    # the checker's own nothing-is-lost search: seconds, before the proofs
    # take minutes (26 Oct 2026, Rishab approved, change 3)
    if record.get("streams"):
        import nothing_lost
        if nothing_lost.check(record, child, parent["top_module"],
                              parent.get("clock") or "clk", [parent]):
            return record
    # a slow receiver must not freeze it (8 Nov 2026), when the run asks
    if freeze_check.gate(record, child, parent["top_module"],
                         parent.get("clock") or "clk"):
        return record

    if ext_type == "second" or sideways:
        # P2 alone, no invariants: PROVEN here means it teaches nothing.
        p2_only = remove_asserts(child, parent["property"])
        with tempfile.TemporaryDirectory() as td:
            f = Path(td) / f"{parent['top_module']}.sv"
            f.write_text(p2_only)
            with Spinner("checking the new property does not prove unaided"):
                solo = grade(f, PropertyInfo(top_module=parent["top_module"],
                                             clock=parent["clock"]),
                             **grade_kwargs(record, leg="p2_alone"))
        record["p2_unaided_tier"] = solo.tier.name
        record["p2_unaided_result"] = asdict(solo)   # keep everything
        if solo.tier.name == "PROVEN":
            record["verdict"] = "P2_PROVES_UNAIDED"
            record["error"] = ("the new property proves by k-induction with "
                               "no invariants — teaches nothing")
            return record

    payload = {"verilog": child, "top_module": parent["top_module"],
               "clock": parent["clock"], "antecedents": parent["antecedents"],
               "sanity_covers": parent["sanity_covers"],
               "invariants": out["invariants"]}
    necessity_check(grade_triple_generated, payload, record,
                    f"oracle grading extended {parent['top_module']}")
    return record
