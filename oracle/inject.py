"""Inject oracle-owned blocks into a copy of the design source.

Blocks anchor on the *named* top module: first `endmodule` after
`module <top_module>` — never the file's last endmodule, so multi-module
files where the top is not last stay correct. Comments are masked before
searching so `endmodule` inside a comment cannot false-match.

Two block kinds:
- cover block (vacuity check): clocked covers on antecedent/sanity exprs
- invariant block (necessity/strengthening): combinational asserts,
  `always @(*)` so they constrain every state in the induction window
"""
from __future__ import annotations

import re
from dataclasses import dataclass

from .fact_rule import problem

HEADER = "// ORACLE-INJECTED VACUITY CHECK"
INVARIANT_HEADER = "// ORACLE-INJECTED INVARIANTS"


# a text value or a \name is matched too, so a comment mark in it is skipped
_COMMENT = re.compile(r'//[^\n]*|/\*.*?\*/|"(?:[^"\\\n]|\\.)*"|\\\S+', re.S)


class InjectionError(Exception):
    pass


@dataclass
class Injection:
    text: str
    line_map: dict[int, tuple[str, str]]  # 1-based line -> (kind, expr)


def _mask_comments(source: str) -> str:
    """Blank out comments with spaces, preserving every character offset."""
    def blank(m: re.Match) -> str:
        return "".join(c if c == "\n" else " " for c in m.group())

    # in one pass from left to right, as a tool reads it (28 Dec 2026): a
    # `/*` after `//` or inside a text value opens nothing
    return _COMMENT.sub(lambda m: m.group() if m.group()[0] in "\"\\"
                        else blank(m), source)


def _insert_point(source: str, top_module: str) -> int:
    """Char offset of the start of the named module's endmodule line."""
    masked = _mask_comments(source)
    mod = re.search(r"\bmodule\s+" + re.escape(top_module) + r"\b", masked)
    if mod is None:
        raise InjectionError(f"top module '{top_module}' not found in source")
    end = re.search(r"\bendmodule\b", masked[mod.end():])
    if end is None:
        raise InjectionError(f"no endmodule found after module '{top_module}'")
    end_pos = mod.end() + end.start()
    return source.rfind("\n", 0, end_pos) + 1


def _inject_block(source: str, top_module: str, header: str,
                  always_head: str, stmt: str,
                  tagged: list[tuple[str, str]]) -> Injection:
    if not tagged:
        return Injection(text=source, line_map={})
    insert_at = _insert_point(source, top_module)
    block = [header, always_head]
    block += [f"    {stmt} ({expr});  // {kind}" for kind, expr in tagged]
    block.append("end")

    header_line = source[:insert_at].count("\n") + 1
    line_map = {header_line + 2 + i: tagged[i] for i in range(len(tagged))}
    text = source[:insert_at] + "\n".join(block) + "\n" + source[insert_at:]
    return Injection(text=text, line_map=line_map)


def inject_covers(source: str, top_module: str, clock: str,
                  antecedents: list[str], sanity_covers: list[str]) -> Injection:
    tagged = [("antecedent", e) for e in antecedents]
    tagged += [("sanity", e) for e in sanity_covers]
    return _inject_block(source, top_module, HEADER,
                         f"always @(posedge {clock}) begin", "cover", tagged)


def inject_invariants(source: str, top_module: str,
                      invariants: list[str], check: bool = True) -> Injection:
    """Raises InjectionError for a fact that does more than read the design
    (oracle/fact_rule.py, 23 Dec 2026), itself or through a function or
    named constant of the design (27 Dec 2026). check=False only for the grader's
    own expressions (the negated covers of its reachability checks)."""
    if check:
        for e in invariants:
            why = problem(e, source)
            if why:
                raise InjectionError(f"invariant {e!r} {why}")
    tagged = [("invariant", e) for e in invariants]
    return _inject_block(source, top_module, INVARIANT_HEADER,
                         "always @(*) begin", "assert", tagged)


def split_invariants(text: str) -> tuple[str, list[str]] | None:
    """(the design as it was before inject_invariants put its block in,
    the block's facts as they stand there), or None when the text holds no
    such block (28 Dec 2026)."""
    lines = text.splitlines(keepends=True)
    head = next((i for i, l in enumerate(lines)
                 if l.rstrip("\n") == INVARIANT_HEADER), None)
    if head is None:
        return None
    end = next(i for i in range(head, len(lines))
               if lines[i].rstrip("\n") == "end")
    return "".join(lines[:head] + lines[end + 1:]), lines[head + 2:end]


def without_invariants(text: str) -> str | None:
    """The design as it was before inject_invariants, or None when the text
    holds no facts of ours."""
    split = split_invariants(text)
    return split and split[0]


def strip_assertions(source: str) -> str:
    """Remove every assert statement, preserving covers/assumes/design.

    Used before the PDR unreachability check (assert(!antecedent)): any
    other assertion left in the copy could fail and masquerade as a
    reachability result. Each `assert (...);` is replaced by an empty
    statement `;` so guarded positions (`if (x) assert(...);`) remain
    syntactically valid. Comments are masked during the scan, so asserts
    mentioned in comments are untouched.
    """
    masked = _mask_comments(source)
    spans: list[tuple[int, int]] = []
    for m in re.finditer(r"\bassert\b", masked):
        popen = masked.find("(", m.end())
        if popen == -1:
            continue
        depth = 0
        k = popen
        while k < len(masked):
            if masked[k] == "(":
                depth += 1
            elif masked[k] == ")":
                depth -= 1
                if depth == 0:
                    break
            k += 1
        if k >= len(masked):
            continue
        semi = masked.find(";", k)
        if semi == -1:
            continue
        spans.append((m.start(), semi + 1))

    out = []
    prev = 0
    for start, end in spans:
        out.append(source[prev:start])
        out.append(";")
        prev = end
    out.append(source[prev:])
    return "".join(out)
