"""Stuck proofs from real blocks (20 Dec 2026, step 3 of the real-blocks
plan Rishab approved that day).

A real block ships with its author's proof: checks in the block's FORMAL
section, proven by k-induction with the author's settings. For one proof
setup per block this tool

  1. runs the author's proof as shipped; it must pass,
  2. finds the CLOSING DEPTH: the shallowest depth at which our check's
     settings (training/one_step.py: induction only, yices, the clock-edge
     fix) close the author's own proof,
  3. turns each of the block's own checks off in turn and reruns, both
     with the author's settings and with ours at the closing depth: a
     check whose removal breaks either proof is a HELPER (part of the
     author's answer),
  4. turns every helper off at once: the STUCK version, the task our
     models must close (the original when nothing is a helper: an author
     who leaned on a deep proof wrote no helpers, and our 1-step rule
     still needs them),
  5. runs our 1-step scoring check on the stuck version, which must fail,
     and on the original, the author's answer: a side test only, never
     training data (his rule, 20 Dec 2026),
  6. runs pdr on the stuck version: a stuck proof pdr closes alone is
     dropped.

Why two views (20 Dec 2026, measured on the 27 wb2axip blocks that pass as
shipped): the authors prove at depth 3 to 23, and a deep proof needs few
helpers (skidbuffer at its depth 12: none of 15 checks). Our check closes
the same proofs at depth 1 for 9 blocks and depth 2 to 24 for the rest; the
shallower the proof, the more checks it leans on, so more of the author's
helpers are found and taken out.

While the helpers are being found, turning a check off changes its
keyword "assert" to "cover": the line stays valid Verilog and a full proof
ignores covers (checked 20 Dec 2026 on a toy: sby ran both halves with no
complaint). The stuck version that is kept has every helper taken out for
good (take_out, 21 Dec 2026: a cover keeps the helper's words, so a model
could copy them back), with what that leaves empty and the comments of the
proof part gone; its last runs are made on exactly those files.

The held-out test asks only for new facts (21 Dec 2026): in a held-out
block, a helper inside code used before (a training block's file, or one
our open-source training designs were made from) stays in, given. A
held-out block that is no fair test that way goes to training.

A shortcut defined only as assert (wbm2axilite's `ASSERT) counts as a
check; one ever defined as assume (`ASSUME, the author's rule about the
inputs) never does.

Only the block's own design files are studied: the files outside the
proof setup's folder (wb2axip's rtl/). The bus rule-checker files next to
the setup (faxil_slave.v and the like) stay exactly as shipped.

sby says UNKNOWN, not FAIL, when the first half of a proof passes and
induction fails; FAIL means a real counterexample from the start.

Run (free, on the laptop, after hwtools):
  venv/bin/python real_blocks/stuck_proofs.py --only skidbuffer
  venv/bin/python real_blocks/stuck_proofs.py
      # writes extender/logs/stuck_proofs_from_wb2axip_helpers_off_2026-12-20.jsonl
      # a rerun skips the blocks already in that file
  venv/bin/python real_blocks/stuck_proofs.py --finish-and-split
      # rows made with covers finished again on clean files, the test
      # versions made, each block marked "train", "test" or not used
"""
from __future__ import annotations

import argparse
import bisect
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
for _p in (ROOT, ROOT / "initiator", ROOT / "training"):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))
from one_step import SAME_STEP, TIMEOUT_S as ONE_STEP_TIMEOUT_S   # noqa: E402

# the engine training/one_step.prove runs: the induction half only
ONE_STEP_ENGINE = "smtbmc --induction yices"
PDR_ENGINE = "abc pdr"
SETUNDEF = ("techmap", "setundef -anyseq")
# a removal that leaves the proof unable to close: induction failed
# (UNKNOWN), or the proof ran past a time limit
BROKE = {"UNKNOWN", "OUR_TIME_LIMIT", "TIMEOUT"}
# depths tried for the closing depth; all 27 blocks close by 24
DEPTHS = (1, 2, 3, 4, 5, 6, 8, 10, 12, 16, 20, 24, 32)

REPO = ROOT.parent / "open_source_rtl_2026-10-28" / "wb2axip"
PROOFS = ROOT / "extender" / "logs" / "author_proofs_wb2axip_as_shipped_2026-12-20.jsonl"
OUT = ROOT / "extender" / "logs" / "stuck_proofs_from_wb2axip_helpers_off_2026-12-20.jsonl"
WORK = ROOT / "runs" / "real_block_stuck_proofs_2026-12-20"
# the open-source designs our pipeline made from seeds (28 Oct 2026); each
# records the files it was made from: the files used before
USED_BEFORE = (ROOT / "extender"
               / "corpus_open_source_seeded_148_with_every_prover_reading_2026-12-14.jsonl")


# ---------------------------------------------------------------- checks

@dataclass
class Check:
    index: int
    start: int          # where the keyword starts in the file text
    keyword: str        # "assert", or a shortcut such as "`ASSERT"
    text: str           # from the keyword to the closing ";"
    line: int
    uses_past: bool     # looks back a step: $past, $stable, $rose, ...


def _spans(text):
    """(kind, start, end) of every comment ("comment") and string
    ("string") in the text, in order."""
    i, n = 0, len(text)
    while i < n:
        two = text[i:i + 2]
        if two == "//":
            j = text.find("\n", i)
            j, kind = (n if j < 0 else j), "comment"
        elif two == "/*":
            j = text.find("*/", i + 2)
            j, kind = (n if j < 0 else j + 2), "comment"
        elif text[i] == '"':
            j = i + 1
            while j < n and text[j] not in '"\n':
                j += 2 if text[j] == "\\" else 1
            j, kind = min(j + 1, n), "string"
        else:
            i += 1
            continue
        yield kind, i, j
        i = j


def _mask(text):
    """The text with comments and strings blanked to spaces, newlines
    kept, so every offset and line number stays the same."""
    out = list(text)
    for _, a, b in _spans(text):
        for k in range(a, b):
            if text[k] != "\n":
                out[k] = " "
    return "".join(out)


_DEFINE = re.compile(r"`define\b")
_SHORTCUT = re.compile(r"`define[ \t]+(\w+)[ \t]+(\w+)[ \t]*$", re.M)
_COND = re.compile(r"`(ifdef|ifndef|elsif|else|endif)\b[ \t]*(\w*)")
_PAST = re.compile(r"\$(past|stable|rose|fell|changed)\b")


def _blank_defines(masked):
    """`define lines (and their continuation lines) blanked, so the
    "assert" in "`define ASSUME assert" is never read as a check."""
    out = list(masked)
    for m in _DEFINE.finditer(masked):
        i = m.start()
        while True:
            j = masked.find("\n", i)
            j = len(masked) if j < 0 else j
            for k in range(i, j):
                out[k] = " "
            if j < len(masked) and masked[i:j].rstrip().endswith("\\"):
                i = j + 1
                continue
            break
    return "".join(out)


def _assert_shortcuts(masked):
    """Shortcut names whose every definition in the file is "assert"."""
    seen = {}
    for name, body in _SHORTCUT.findall(masked):
        seen.setdefault(name, set()).add(body)
    return sorted(n for n, bodies in seen.items() if bodies == {"assert"})


def _formal_marks(scan):
    """[(offset, inside FORMAL from here on)], one mark per `ifdef-family
    directive. Inside FORMAL: the then-branch of `ifdef FORMAL or the
    else-branch of `ifndef FORMAL; other conditions nested inside do not
    matter."""
    stack = []                      # [name, is_ifdef, in_then_branch]
    marks = [(0, False)]
    for m in _COND.finditer(scan):
        kind, name = m.group(1), m.group(2)
        if kind in ("ifdef", "ifndef"):
            stack.append([name, kind == "ifdef", True])
        elif kind == "elsif" and stack:
            stack[-1] = [name, True, True]
        elif kind == "else" and stack:
            stack[-1][2] = not stack[-1][2]
        elif kind == "endif" and stack:
            stack.pop()
        yes = any(n == "FORMAL" and pos == then for n, pos, then in stack)
        no = any(n == "FORMAL" and pos != then for n, pos, then in stack)
        marks.append((m.end(), yes and not no))
    return marks


def _close_paren(scan, i):
    depth = 0
    for j in range(i, len(scan)):
        if scan[j] == "(":
            depth += 1
        elif scan[j] == ")":
            depth -= 1
            if depth == 0:
                return j
    return -1


def find_checks(text):
    """The file's own checks inside its FORMAL section, in file order:
    assert(...), assert property (...), named or in a case default, and
    uses of a shortcut that always means assert. Comments, strings and
    `define lines are never read."""
    masked = _mask(text)
    scan = _blank_defines(masked)
    shortcuts = _assert_shortcuts(masked)
    marks = _formal_marks(scan)
    offsets = [m[0] for m in marks]
    pats = [r"(?<![\w`$])assert(?:\s+(?:property|final)\b)?\s*\("]
    if shortcuts:
        pats.append(r"`(?:%s)\b\s*\(" % "|".join(map(re.escape, shortcuts)))
    found = []
    for m in re.finditer("|".join(pats), scan):
        start = m.start()
        if not marks[bisect.bisect_right(offsets, start) - 1][1]:
            continue
        close = _close_paren(scan, m.end() - 1)
        if close < 0:
            continue
        end = close + 1
        semi = scan.find(";", close)
        if semi >= 0 and (not scan[close + 1:semi].strip()
                          or scan[close + 1:semi].split()[0] == "else"):
            end = semi + 1
        keyword = ("assert" if scan[start] == "a"
                   else re.match(r"`\w+", scan[start:]).group(0))
        body = text[start:end]
        found.append(Check(index=len(found), start=start, keyword=keyword,
                           text=body, line=text.count("\n", 0, start) + 1,
                           uses_past=bool(_PAST.search(body))))
    return found


def turn_off(text, checks):
    """The text with each given check's keyword changed to "cover"."""
    for c in sorted(checks, key=lambda c: c.start, reverse=True):
        if text[c.start:c.start + len(c.keyword)] != c.keyword:
            raise ValueError(f"check {c.index} is not at offset {c.start}")
        text = text[:c.start] + "cover" + text[c.start + len(c.keyword):]
    return text


# ---------------------------------------------------------------- take out
# A cover keeps the helper's words in the file, so a model reading a stuck
# version could copy them back; his rule (20 Dec 2026) is every helper taken
# out. take_out deletes each helper, then whatever that leaves empty: an
# "if" or a loop with nothing to do, an empty begin/end, an always block
# with no statement, the comment lines right above, so no trace of where a
# helper stood is left. GONE marks a statement that is gone while the code
# around it is tidied; EMPTY marks one that must stay as ";" (a case item:
# taking the item away would hand its value to the default item).

GONE, EMPTY = "\x01", "\x02"
_TOKEN_CHAR = re.compile(r"[\w$`']")
_DIRECTIVE_LINE = re.compile(r"^\s*`(ifdef|ifndef|elsif|else|endif)\b")
_ALWAYS = {"always", "always_ff", "always_comb", "always_latch", "initial",
           "final"}
_LOOPS = {"for", "while", "repeat", "foreach"}
_NULL_ITEM = r"\s*(?:default\s*:?|[^;:\x01\x02]+:)\s*(?:[\x01\x02;]|begin\s+end)"


def _prev(m, p):
    """(token, start) of the token ending before offset p; ("", 0) at the
    start. A token is a word (letters, digits, $, ', a leading `) or one
    other character."""
    i = p - 1
    while i >= 0 and m[i].isspace():
        i -= 1
    if i < 0:
        return "", 0
    j = i
    if _TOKEN_CHAR.match(m[i]):
        while j > 0 and _TOKEN_CHAR.match(m[j - 1]):
            j -= 1
    return m[j:i + 1], j


def _next(m, p):
    """(token, end) of the token starting at or after offset p."""
    i = p
    while i < len(m) and m[i].isspace():
        i += 1
    if i >= len(m):
        return "", len(m)
    j = i + 1
    if _TOKEN_CHAR.match(m[i]):
        while j < len(m) and _TOKEN_CHAR.match(m[j]):
            j += 1
    return m[i:j], j


def _open_paren(m, i):
    depth = 0
    for j in range(i, -1, -1):
        if m[j] == ")":
            depth += 1
        elif m[j] == "(":
            depth -= 1
            if depth == 0:
                return j
    return -1


def _on_directive_line(m, i):
    start = m.rfind("\n", 0, i) + 1
    return bool(_DIRECTIVE_LINE.match(m[start:]))


def _delete(text, a, b):
    """text without text[a:b]. When that leaves its line(s) empty, the
    lines go, with the comment lines right above them."""
    m = _mask(text)
    ls = text.rfind("\n", 0, a) + 1
    le = text.find("\n", b)
    le = len(text) if le < 0 else le
    before, after = m[ls:a].strip(), m[b:le].strip()
    if not before and not after:
        a, b = ls, min(le + 1, len(text))
        while a > 0:
            ps = text.rfind("\n", 0, a - 1) + 1
            if text[ps:a - 1].strip() and not m[ps:a - 1].strip():
                a = ps
            else:
                break
        # the blank lines it shared with its neighbours: none right after
        # a "begin", none before an "end", at most one in a row
        while b < len(text):
            ne = text.find("\n", b)
            ne = len(text) if ne < 0 else ne
            prev_line = m[text.rfind("\n", 0, a - 1) + 1:a - 1] if a else "x"
            if m[b:ne].strip() or not (
                    not prev_line.strip()
                    or re.search(r"\bbegin(\s*:\s*\w+)?\s*$", prev_line)):
                break
            b = ne + 1
        while a > 0:
            ps = text.rfind("\n", 0, a - 1) + 1
            if m[ps:a - 1].strip() or _next(m, b)[0] not in ("end", "endcase",
                                                            "join"):
                break
            a = ps
    elif not after:                 # "end else <gone>": keep "end"
        while a > ls and text[a - 1] in " \t":
            a -= 1
        b = le
    else:                           # code follows on the line
        while b < le and text[b] in " \t":
            b += 1
    return text[:a] + text[b:]


def _enclosing_case(m, p):
    """(start, end) of the innermost case ... endcase around offset p."""
    depth = 0
    for k in reversed(list(re.finditer(r"\b(?:case[xz]?|endcase)\b", m[:p]))):
        if k.group(0) == "endcase":
            depth += 1
        elif depth:
            depth -= 1
        else:
            depth = 0
            for e in re.finditer(r"\b(?:case[xz]?|endcase)\b", m[k.end():]):
                if e.group(0) != "endcase":
                    depth += 1
                elif depth:
                    depth -= 1
                else:
                    return k.start(), k.end() + e.end()
            return None
    return None


def _tidy(text):
    """One step of tidying the first GONE mark."""
    m = _mask(text)
    p = m.index(GONE)
    prev, ps = _prev(m, p)
    nxt, ne = _next(m, p + 1)

    def becomes_gone(a, b):
        return text[:a] + GONE + text[b:]

    if prev == ")":
        q = _open_paren(m, ps)
        kw, ks = _prev(m, q)
        if kw == "if" and nxt == "else":
            cond = text[q + 1:ps]
            return text[:ks] + f"if (!({cond.strip()}))" + text[ne:]
        if kw == "if" or kw in _LOOPS:
            return becomes_gone(ks, p + 1)
        if kw == "@":
            kw2, ks2 = _prev(m, ks)
            return becomes_gone(ks2 if kw2 in _ALWAYS else ks, p + 1)
    if prev == "*":
        kw, ks = _prev(m, ps)
        if kw == "@":
            kw2, ks2 = _prev(m, ks)
            return becomes_gone(ks2 if kw2 in _ALWAYS else ks, p + 1)
    if prev in _ALWAYS:
        return becomes_gone(ps, p + 1)
    begin_at = ps if prev == "begin" else None
    if prev not in ("begin", "") and _TOKEN_CHAR.match(prev[0]):
        colon, cs = _prev(m, ps)            # "begin : name"
        kw, ks = _prev(m, cs) if colon == ":" else ("", 0)
        if kw == "begin":
            begin_at = ks
    if begin_at is not None and nxt == "end":
        end = ne
        colon, ce = _next(m, ne)            # "end : name"
        if colon == ":":
            name, nme = _next(m, ce)
            if name and _TOKEN_CHAR.match(name[0]):
                end = nme
        return becomes_gone(begin_at, end)
    if prev == "generate" and nxt == "endgenerate":
        return becomes_gone(ps, ne)
    if prev == "else":
        return _delete(text, ps, p + 1)
    if prev in (":", "default"):
        text = text[:p] + EMPTY + text[p + 1:]
        m = _mask(text)
        span = _enclosing_case(m, p)
        if span:
            head = m.find("(", span[0])
            body = m[_close_paren(m, head) + 1:span[1] - len("endcase")]
            if re.fullmatch(f"(?:{_NULL_ITEM})*\\s*", body):
                return becomes_gone(*span)
        return text
    if (begin_at is not None or prev in (";", "end", "endcase", "join",
                                         "endgenerate", "endfunction",
                                         "endtask", "", GONE, EMPTY)
            or _on_directive_line(m, ps)):
        return _delete(text, p, p + 1)
    return text[:p] + EMPTY + text[p + 1:]  # unknown place: leave ";"


def take_out(text, checks):
    """The text with each given check deleted for good, and whatever that
    leaves empty deleted too. Returns (text, left): left counts the empty
    statements (";") that had to stay."""
    for c in sorted(checks, key=lambda c: c.start, reverse=True):
        if text[c.start:c.start + len(c.text)] != c.text:
            raise ValueError(f"check {c.index} is not at offset {c.start}")
        text = text[:c.start] + GONE + text[c.start + len(c.text):]
    while GONE in text:
        text = _tidy(text)
    return text.replace(EMPTY, ";"), text.count(EMPTY)


def stuck_texts(texts, off_by_file):
    """({file: its stuck version}, empty statements left) for every own
    file: the given checks taken out, the proof part's comments gone."""
    out, left = {}, 0
    for n, t in texts.items():
        t, k = take_out(t, off_by_file.get(n, []))
        out[n] = strip_formal_comments(t)
        left += k
    return out, left


def _in_formal(text):
    """A function telling whether an offset of the text is inside FORMAL."""
    marks = _formal_marks(_blank_defines(_mask(text)))
    offsets = [m[0] for m in marks]
    return lambda i: marks[bisect.bisect_right(offsets, i) - 1][1]


def strip_formal_comments(text):
    """The text with every comment inside its FORMAL sections removed (a
    line left empty goes), and blank lines in a row there made one. The
    author's comments can say what a taken-out helper said; the design's
    own comments stay."""
    formal = _in_formal(text)
    cut = [(a, b) for kind, a, b in _spans(text)
           if kind == "comment" and formal(a)]
    for a, b in reversed(cut):
        ls = text.rfind("\n", 0, a) + 1
        le = text.find("\n", b)
        le = len(text) if le < 0 else le
        if not text[ls:a].strip() and not text[b:le].strip():
            text = text[:ls] + text[le + 1:]
        elif text[b:le].strip():        # code follows: keep the words apart
            apart = (a > ls and text[a - 1] in " \t") or text[b:b + 1] in " \t"
            text = text[:a] + ("" if apart else " ") + text[b:]
        else:                           # a comment ending the line
            while a > ls and text[a - 1] in " \t":
                a -= 1
            text = text[:a] + text[b:]
    formal = _in_formal(text)
    out, pos, prev_blank = [], 0, False
    for line in text.splitlines(keepends=True):
        blank = not line.strip()
        if not (blank and prev_blank and formal(pos)):
            out.append(line)
        prev_blank, pos = blank, pos + len(line)
    return "".join(out)


# ---------------------------------------------------------------- configs

_HEADER = re.compile(r"^\s*\[(.*)\]\s*$")


def parse_cfg(cfg):
    """[[section name, raw lines]] in file order."""
    out = []
    for line in cfg.splitlines():
        m = _HEADER.match(line)
        if m:
            out.append([m.group(1).strip(), []])
        elif out:
            out[-1][1].append(line)
    return out


def _plain(lines):
    return [s for s in (ln.strip() for ln in lines)
            if s and not s.startswith("#")]


def sections(cfg):
    """{section: its non-empty, non-comment lines, stripped}."""
    return {h: _plain(lines) for h, lines in parse_cfg(cfg)}


def file_entries(cfg, sby_dir):
    """The [files] section as [(name the script reads, absolute path)];
    relative paths are read from the proof setup's folder, as sby does."""
    for h, lines in parse_cfg(cfg):
        if h == "files":
            out = []
            for ln in _plain(lines):
                parts = ln.split()
                name, path = ((os.path.basename(parts[0]), parts[0])
                              if len(parts) == 1 else (parts[0], parts[1]))
                out.append((name, (Path(sby_dir) / path).resolve()))
            return out
    return []


def _sizes_apart(line):
    """A script line "hierarchy -top X -chparam A 1 -chparam B 2 ..." as
    "chparam -set A 1 -set B 2 X" then "hierarchy -top X ...": our yosys
    crashes on the first form for wb2axip's crossbars (wbxbar, axilxbar;
    "modules_.count(module->name) == 0"), and the second sets the same
    sizes (checked 21 Dec 2026 on wbxbar 1x8). Other lines stay."""
    words = line.split()
    if not words or words[0] != "hierarchy" or "-chparam" not in words or '"' in line:
        return [line]
    top, sets, rest, i = None, [], [], 1
    while i < len(words):
        if words[i] == "-top" and i + 1 < len(words):
            top, i = words[i + 1], i + 2
        elif words[i] == "-chparam" and i + 2 < len(words):
            sets.append(f"-set {words[i + 1]} {words[i + 2]}")
            i += 3
        else:
            rest.append(words[i])
            i += 1
    if top is None:
        return [line]
    return [f"chparam {' '.join(sets)} {top}",
            " ".join(["hierarchy", "-top", top] + rest)]


def variant_config(cfg, sby_dir, replace=None, depth=None, engines=None,
                   timeout=None, after_prep=(), local=False):
    """The flat config with every file given by absolute path (so it runs
    from any folder), `replace` {name: path} swapping files in, and
    optional depth, engines, sby time limit, and script lines right after
    `prep`. local=True lists the files by name only, for a folder that
    holds them all."""
    # full paths: sby reads a short one from its own run folder (24 Dec 2026)
    replace = {k: str(Path(v).resolve()) for k, v in (replace or {}).items()}
    entries = file_entries(cfg, sby_dir)
    missing = set(replace) - {n for n, _ in entries}
    if missing:
        raise ValueError(f"not in [files]: {sorted(missing)}")
    parts = []
    for h, lines in parse_cfg(cfg):
        if h == "files":
            body = [n if local else f"{n} {replace.get(n, str(p))}"
                    for n, p in entries]
        elif h.startswith("file "):
            body = lines                        # an inline file, verbatim
        else:
            body = _plain(lines)
            if h == "options":
                for key, val in (("depth", depth), ("timeout", timeout)):
                    if val is not None:
                        body = [ln for ln in body if ln.split()[0] != key]
                        body.append(f"{key} {val}")
            elif h == "engines" and engines is not None:
                body = list(engines)
            elif h == "script":
                body = [x for ln in body for x in _sizes_apart(ln)]
                if after_prep:
                    prep = [i for i, ln in enumerate(body) if ln.split()[0] == "prep"]
                    at = prep[-1] + 1 if prep else len(body)
                    body = body[:at] + list(after_prep) + body[at:]
        parts.append(f"[{h}]\n" + "".join(ln + "\n" for ln in body))
    return "\n".join(parts)


def our_check_config(cfg, sby_dir, replace=None, depth=1, local=False):
    """Our scoring check's settings on a real block (training/one_step.py:
    induction only, yices, the clock-edge fix after prep). At depth 1 it
    is that check exactly, its time limit included."""
    return variant_config(cfg, sby_dir, replace, depth=depth,
                          engines=[ONE_STEP_ENGINE],
                          timeout=ONE_STEP_TIMEOUT_S if depth == 1 else None,
                          after_prep=SAME_STEP.strip().splitlines(), local=local)


def closing_depth(judge, depths=DEPTHS):
    """The first depth whose induction word, judge(depth), is PASS. None
    when none is, or when a run neither passes nor fails (the search
    stops there)."""
    for d in depths:
        word = judge(d)
        if word == "PASS":
            return d
        if word != "FAIL":
            return None
    return None


def decide(base, stuck_one_step, pdr):
    """(keep, reasons). A usable stuck proof: the author's proof passes as
    shipped, our 1-step check fails on the stuck version, and pdr does
    not prove it alone."""
    if base["verdict"] != "PASS":
        return False, ["the author's proof does not pass as shipped"]
    reasons = []
    if stuck_one_step["induction"] == "PASS":
        reasons.append("our 1-step check passes it without the helpers")
    elif stuck_one_step["induction"] != "FAIL":
        reasons.append(f"our 1-step check gave {stuck_one_step['verdict']} on it")
    if pdr["verdict"] == "PASS":
        reasons.append("pdr proves it alone")
    return not reasons, reasons


def resolve(sby, task):
    """One task's flat config (sby --dumpcfg)."""
    sby = Path(sby)
    r = subprocess.run(["sby", "--dumpcfg", str(sby)] + ([task] if task else []),
                       capture_output=True, text=True, timeout=120, cwd=sby.parent)
    if r.returncode != 0 or "[options]" not in r.stdout:
        raise RuntimeError(f"sby --dumpcfg {sby.name} {task}: {r.stderr[-400:]}")
    return r.stdout


# ---------------------------------------------------------------- runs

_RETURNED = re.compile(r"returned (\w+) for (basecase|induction)")
# the name can hold a space ("top.\GEN.chk ._witness_..." for a check in a
# generate block), and a run from reset ends the line with " step 3" (both
# 21 Dec 2026): the place is the last " at file:line..." on the line
_FAILED_AT = re.compile(r"summary:\s+failed assertion .* at (\S+:\d+\S*)")


def parse_log(text):
    """What each half of the proof returned, and where checks failed."""
    out = {"basecase": None, "induction": None, "failed_at": []}
    for word, half in _RETURNED.findall(text):
        if out[half] != "PASS":                 # any engine's pass wins
            out[half] = word.upper()
    out["failed_at"] = list(dict.fromkeys(_FAILED_AT.findall(text)))
    return out


def run_config(cfg_text, run_dir, timeout, keep=False):
    """Run one config in `run_dir` under our time limit. The verdict is
    sby's status word, or OUR_TIME_LIMIT. keep=False deletes sby's own
    folder afterwards (its printout is kept in sby_output.txt)."""
    run_dir = Path(run_dir)
    run_dir.mkdir(parents=True, exist_ok=True)
    (run_dir / "job.sby").write_text(cfg_text)
    t0 = time.monotonic()
    p = subprocess.Popen(["sby", "-f", "job.sby"], cwd=run_dir,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                         text=True, start_new_session=True)
    try:
        out, _ = p.communicate(timeout=timeout)
        late = False
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        out, _ = p.communicate()
        late = True
    out = out or ""
    (run_dir / "sby_output.txt").write_text(out)
    status_file = run_dir / "job" / "status"
    status = status_file.read_text().strip() if status_file.exists() else ""
    verdict = ("OUR_TIME_LIMIT" if late else
               status.split()[0] if status else f"rc{p.returncode}")
    halves = parse_log(out)
    failed = ("induction" if halves["induction"] == "FAIL" else
              "basecase" if halves["basecase"] == "FAIL" else None)
    if not keep:
        shutil.rmtree(run_dir / "job", ignore_errors=True)
    return {"verdict": verdict, "rc": p.returncode, **halves,
            "failed_half": failed, "seconds": round(time.monotonic() - t0, 1),
            "time_limit_s": timeout,
            "tail": [] if verdict == "PASS" else out.strip().splitlines()[-8:]}


def role(base, variant):
    """helper: the author's passing proof breaks without the check;
    not_needed: it still passes; unclear: anything else."""
    if base != "PASS":
        return "unclear"
    if variant == "PASS":
        return "not_needed"
    return "helper" if variant in BROKE else "unclear"


def _slim(run):
    return {k: run.get(k) for k in
            ("verdict", "induction", "failed_half", "failed_at", "seconds")}


def _word(run, kind):
    """A run's word for role(). The author's settings: sby's own word.
    Ours run the induction half only, where sby always says UNKNOWN, so
    the word comes from that half: PASS, or UNKNOWN when it failed; a
    time limit keeps its word; anything else is ERROR."""
    if kind == "author":
        return run["verdict"]
    if run["induction"] == "PASS":
        return "PASS"
    if run["induction"] == "FAIL":
        return "UNKNOWN"
    return run["verdict"] if run["verdict"] in ("OUR_TIME_LIMIT", "TIMEOUT") else "ERROR"


def _merge(roles):
    """A helper in either view is a helper."""
    roles = [r for r in roles if r is not None]
    if "helper" in roles:
        return "helper"
    return "unclear" if "unclear" in roles else "not_needed"


def prover_alone(cfg, sby_dir, replace, run_dir, limit, keep=False):
    """pdr ("the prover alone") on the version with the `replace`d files.
    abc refuses undefined bits; making them free inputs keeps a proof
    sound. An out-of-range index read (axilgpio's own check) only turns
    into undefined bits when sby lowers the design, after our script, so a
    refused run is tried again with the design lowered first (the fix
    extender/prover_readings.py has used since 14 Dec)."""
    run = run_config(variant_config(cfg, sby_dir, replace, engines=[PDR_ENGINE]),
                     run_dir, limit, keep=keep)
    if run["verdict"] == "ERROR":
        text = variant_config(cfg, sby_dir, replace, engines=[PDR_ENGINE],
                              after_prep=list(SETUNDEF))
        run = dict(run_config(text, run_dir, limit, keep=keep),
                   first_try=_slim(run), setundef_anyseq=True)
    return run


def study_block(name, sby, task, work, timeout, pdr_timeout, workers=1,
                progress=None):
    """Steps 1-6 of the file's top note for one proof setup. Returns the
    row; "keep" says whether it is a usable stuck proof, "reasons" why
    not."""
    t_block = time.monotonic()
    s = _setup(sby, task)
    cfg, sby_dir, own, checker = s["cfg"], s["sby_dir"], s["own"], s["checker"]
    texts, checks = s["texts"], s["checks"]
    work = Path(work) / f"{name}__{task or 'default'}"

    def variant(label, off, kind, limit, depth=1, keep=False):
        """One run with the checks `off` turned off (into covers). kind:
        "author" (the author's settings) or "ours" (our check's settings at
        `depth`)."""
        run_dir = work / label
        run_dir.mkdir(parents=True, exist_ok=True)
        by_file = {}
        for i in off:
            n, c = checks[i]
            by_file.setdefault(n, []).append(c)
        replace = {}
        for n, cs in by_file.items():
            (run_dir / n).write_text(turn_off(texts[n], cs))
            replace[n] = run_dir / n
        text = (our_check_config(cfg, sby_dir, replace, depth=depth)
                if kind == "ours" else variant_config(cfg, sby_dir, replace))
        run = run_config(text, run_dir, limit, keep=keep)
        if progress:
            progress()
        return run

    row = {"block": name, "task": task, "sby": str(s["sby"]),
           "own_files": [n for n, _ in own],
           "checker_files": [n for n, _ in checker]}
    base = variant("as_shipped", [], "author", timeout)
    row["base"] = base
    if base["verdict"] != "PASS":
        return dict(row, checks=[], helpers=[], keep=False,
                    reasons=decide(base, None, None)[1],
                    seconds=round(time.monotonic() - t_block, 1))

    # the closing depth; our check at depth 1 on the original is also the
    # author's-answer side test, so its folder is kept
    ours_original = {}

    def judge(d):
        ours_original[d] = variant(f"ours_original_depth_{d:02d}", [], "ours",
                                   timeout, depth=d, keep=d == 1)
        return ours_original[d]["induction"]
    d = closing_depth(judge)
    row["closing_depth"] = d
    row["closing_search"] = {str(k): _slim(v) for k, v in ours_original.items()}

    # a removal that makes a proof run 10x longer than with the check (and
    # past a minute; past our check's own limit for ours) breaks it
    limit = min(timeout, max(60, round(10 * base["seconds"])))
    one_step_limit = ONE_STEP_TIMEOUT_S * 1.5 + 10
    ours_limit = (min(timeout, max(one_step_limit,
                                   round(10 * ours_original[d]["seconds"])))
                  if d else None)
    jobs = [("author", i) for i in range(len(checks))]
    if d:
        jobs += [("ours", i) for i in range(len(checks))]

    def one(job):
        kind, i = job
        return variant(f"{kind}_check_{i:03d}_off", [i], kind,
                       limit if kind == "author" else ours_limit, depth=d or 1)
    with ThreadPoolExecutor(max(1, workers)) as ex:
        results = dict(zip(jobs, ex.map(one, jobs)))
    rows = []
    for i, (n, c) in enumerate(checks):
        ra, ro = results[("author", i)], results.get(("ours", i))
        role_a = role("PASS", _word(ra, "author"))
        role_o = role("PASS", _word(ro, "ours")) if ro else None
        rows.append({"id": i, "file": n, "line": c.line, "text": c.text,
                     "uses_past": c.uses_past, "role": _merge([role_a, role_o]),
                     "role_author": role_a, "role_ours": role_o,
                     "removed_run_author": _slim(ra),
                     "removed_run_ours": _slim(ro) if ro else None})
    helpers = [r["id"] for r in rows if r["role"] == "helper"]
    counts = {k: sum(r["role"] == k for r in rows)
              for k in ("helper", "not_needed", "unclear")}
    row.update(checks=rows, helpers=helpers, counts=counts,
               time_limit_s=limit, ours_time_limit_s=ours_limit,
               own_checks_left=len(rows) - len(helpers))

    if not checker and len(rows) == len(helpers):
        return dict(row, keep=False,
                    reasons=["no checks left to prove once the helpers are off"],
                    seconds=round(time.monotonic() - t_block, 1))
    row["author_answer_one_step"] = ours_original[1]
    finish(row, s, work, pdr_timeout)
    row["seconds"] = round(time.monotonic() - t_block, 1)
    return row


def _setup(sby, task):
    """What every step needs about one proof setup: the flat config, the
    block's own files (outside the setup's folder) and the bus checker's
    files (inside it), the own files' texts and their checks in order."""
    sby = Path(sby).resolve()
    cfg = resolve(sby, task)
    entries = file_entries(cfg, sby.parent)
    own = [(n, p) for n, p in entries if p.parent != sby.parent]
    texts = {n: p.read_text() for n, p in own}
    return {"sby": sby, "sby_dir": sby.parent, "cfg": cfg, "own": own,
            "checker": [(n, p) for n, p in entries if p.parent == sby.parent],
            "texts": texts,
            "checks": [(n, c) for n, _ in own for c in find_checks(texts[n])]}


def finish(row, s, work, pdr_timeout):
    """Steps 4-6 for a studied block (the row holds base, helpers,
    closing_depth, the time limits, closing_search and the author's answer
    run): every helper taken out for good, the files kept in the row, and
    the last runs made on exactly those files. Fills keep and reasons."""
    cfg, sby_dir, checks = s["cfg"], s["sby_dir"], s["checks"]
    helpers, d = row["helpers"], row["closing_depth"]
    by_file = {}
    for i in helpers:
        by_file.setdefault(checks[i][0], []).append(checks[i][1])
    files, left = stuck_texts(s["texts"], by_file)

    def run(label, kind, limit, depth=1):
        run_dir = Path(work) / label
        run_dir.mkdir(parents=True, exist_ok=True)
        replace = {}
        for n, t in files.items():
            (run_dir / n).write_text(t)
            replace[n] = run_dir / n
        if kind == "pdr":
            return prover_alone(cfg, sby_dir, replace, run_dir, limit)
        text = (our_check_config(cfg, sby_dir, replace, depth=depth)
                if kind == "ours" else variant_config(cfg, sby_dir, replace))
        return run_config(text, run_dir, limit, keep=True)

    with ThreadPoolExecutor(4) as ex:
        f_pdr = ex.submit(run, "prover_alone_pdr", "pdr", pdr_timeout)
        if helpers:
            f_off = ex.submit(run, "all_helpers_off", "author", row["time_limit_s"])
            f_stuck = ex.submit(run, "stuck_one_step", "ours",
                                ONE_STEP_TIMEOUT_S * 1.5 + 10)
            f_at_d = (ex.submit(run, "stuck_at_closing_depth", "ours",
                                row["ours_time_limit_s"], d) if d else None)
            off, stuck = f_off.result(), f_stuck.result()
            at_d = f_at_d.result() if f_at_d else None
        else:                   # the stuck version is the original itself
            off, stuck = row["base"], row["author_answer_one_step"]
            at_d = row["closing_search"].get(str(d)) if d else None
        pdr = f_pdr.result()
    row.update(all_helpers_off=off, stuck_one_step=stuck,
               stuck_at_closing_depth=at_d, prover_alone=pdr,
               stuck_files=files, empty_statements_left=left)
    row["author_helpers_side_test_only"] = [
        {"id": i, "file": checks[i][0], "line": checks[i][1].line,
         "text": checks[i][1].text} for i in helpers]
    row["checker_texts"] = {n: p.read_text() for n, p in s["checker"]}
    row["config_local"] = variant_config(cfg, sby_dir, local=True)
    row["keep"], row["reasons"] = decide(row["base"], stuck, pdr)
    return row


def finish_again(row, work, pdr_timeout):
    """finish() for a row made before helpers were taken out for good (20
    Dec 2026: its stuck files had covers), in a fresh work folder."""
    s = _setup(row["sby"], row["task"])
    return finish(row, s, Path(work) / f"{row['block']}__{row['task'] or 'default'}",
                  pdr_timeout)


def used_files(rows, corpus):
    """The wb2axip file names used before: every file a training design
    was made from (the open-source designs seeded 28 Oct, as the corpus
    records them) and every own file of a training block."""
    used = set()
    for line in open(corpus):
        src = json.loads(line).get("open_source") or {}
        if src.get("repo") == "wb2axip":
            used |= {os.path.basename(f) for f in src.get("files", [])}
    return used | {f for r in rows if r.get("pool") == "train"
                   for f in r.get("own_files", [])}


def test_version(row, old_files, work, pdr_timeout):
    """A held-out block's version for the test: only the helpers in code
    never used before taken out. Real blocks reuse parts (axlite2wbsp holds
    axilrd2wbsp and axilwr2wbsp; three test blocks hold sfifo, a 28 Oct
    seed), and a helper inside a reused part is one training can teach, so
    those stay in, given: the test asks only for new facts. `old_files`:
    the file names used before. keep says whether it still makes a test
    (our 1-step check fails it, pdr can't do it alone)."""
    s = _setup(row["sby"], row["task"])
    cfg, sby_dir, texts, checks = s["cfg"], s["sby_dir"], s["texts"], s["checks"]
    new = [i for i in row["helpers"] if checks[i][0] not in old_files]
    given = [i for i in row["helpers"] if checks[i][0] in old_files]
    out = {"helpers_taken_out": new, "helpers_given": given}
    if not given:
        return dict(out, same_as_stuck=True, keep=row["keep"],
                    reasons=row["reasons"])
    by_file = {}
    for i in new:
        by_file.setdefault(checks[i][0], []).append(checks[i][1])
    files, left = stuck_texts(texts, by_file)
    run_dir = Path(work) / f"{row['block']}__{row['task'] or 'default'}" / "test_version"
    run_dir.mkdir(parents=True, exist_ok=True)
    replace = {}
    for n, t in files.items():
        (run_dir / n).write_text(t)
        replace[n] = run_dir / n
    stuck = run_config(our_check_config(cfg, sby_dir, replace, depth=1),
                       run_dir / "stuck_one_step", ONE_STEP_TIMEOUT_S * 1.5 + 10,
                       keep=True)
    pdr = prover_alone(cfg, sby_dir, replace, run_dir / "prover_alone_pdr",
                       pdr_timeout)
    keep, reasons = decide(row["base"], stuck, pdr)
    return dict(out, stuck_files=files, empty_statements_left=left,
                stuck_one_step=stuck, prover_alone=pdr, keep=keep,
                reasons=reasons,
                author_helpers_side_test_only=[
                    {"id": i, "file": checks[i][0], "line": checks[i][1].line,
                     "text": checks[i][1].text} for i in new])


def use_of(row):
    """"train", "test" or None (not used). A held-out block whose test
    version is no fair test any more goes to training, which may hold any
    real block (his rule, 20 Dec 2026), and so does one that holds a
    training block or a copy of one (his rule, 23 Dec 2026: axlite2wbsp
    holds axilrd2wbsp and axilwr2wbsp)."""
    if not row["keep"]:
        return None
    if row["pool"] == "train" or row.get("holds_training_blocks") \
            or row.get("shares_with_training"):
        return "train"
    return "test" if row["test_version"]["keep"] else "train"


def _code(text):
    """A file's code alone, comments dropped and spaces squeezed, so the
    same code under another name or in another project matches."""
    return " ".join(_mask(text).split())


def held_blocks(own_texts, block, training):
    """The training blocks that `block`'s own files ({name: text}) hold
    whole: a file named after one, or the same code under another name
    (ZipCPU copies files between projects). `training`: {block: the code
    of its main file, <block>.v}. Shared parts that are no training block
    themselves (skidbuffer, sfifo) do not count: every wb2axip bus block
    holds them, and their helpers stay in the test, given (test_version)."""
    held = set()
    for name, text in own_texts.items():
        stem, code = Path(name).stem, _code(text)
        held |= {b for b, b_code in training.items()
                 if b != block and (stem == b or code == b_code)}
    return sorted(held)


def mark_held(rows, texts_of=lambda r: _setup(r["sby"], r["task"])["texts"]):
    """Set holds_training_blocks on every kept held-out block that has a
    test version, again and again until nothing changes: a block moved to
    training can make another hold it."""
    cache = {}

    def own(r):
        key = (r["block"], r.get("task"))
        if key not in cache:
            cache[key] = texts_of(r)
        return cache[key]

    def ready(r):
        return r.get("keep") and (r.get("pool") == "train" or "test_version" in r)

    while True:
        training = {}
        for r in rows:
            if ready(r) and use_of(r) == "train":
                main = next((t for n, t in own(r).items()
                             if n in (f"{r['block']}.v", f"{r['block']}.sv")), None)
                if main is not None:
                    training[r["block"]] = _code(main)
        changed = False
        for r in rows:
            if ready(r) and r.get("pool") == "test":
                held = held_blocks(own(r), r["block"], training)
                if held != r.get("holds_training_blocks"):
                    r["holds_training_blocks"] = held
                    changed = True
        if not changed:
            return rows


def mark_shared(rows, texts_of=lambda r: _setup(r["sby"], r["task"])["texts"]):
    """Set shares_with_training on each kept held-out block that has a test
    version: what its own files share with the training blocks' under the
    strict test rule (kept_apart.apart; his decision 2, 24 Dec 2026: the bus
    checkers count as part of the question, and shared parts such as
    skidbuffer and sfifo now count). A block that shares anything goes to
    training, which can make another share with it, so this goes on until
    nothing moves; a block's reasons are those of the pass that moved it."""
    import kept_apart
    cache = {}

    def own(r):
        key = (r["block"], r.get("task"))
        if key not in cache:
            cache[key] = texts_of(r)
        return cache[key]

    def ready(r):
        return r.get("keep") and (r.get("pool") == "train" or "test_version" in r)

    held_out = [r for r in rows if ready(r) and r.get("pool") == "test"]
    for r in held_out:
        r["shares_with_training"] = None
    while True:
        training = kept_apart.index([(r["block"], own(r)) for r in rows
                                     if ready(r) and use_of(r) == "train"])
        found = {id(r): kept_apart.reasons(kept_apart.apart(own(r), training, skip=r["block"]))
                 for r in held_out if use_of(r) == "test"}
        moved = False
        for r in held_out:
            if id(r) in found:
                moved |= bool(found[id(r)])
                r["shares_with_training"] = found[id(r)]
        if not moved:
            return rows


# ---------------------------------------------------------------- driver

def _write_rows(path, rows):
    tmp = Path(str(path) + ".partial")
    with open(tmp, "w") as fh:
        for r in rows:
            fh.write(json.dumps(r) + "\n")
    os.replace(tmp, path)


def finish_and_split(out, work, pdr_timeout, corpus, blocks_at_once=2,
                     say=print):
    """For the blocks already in `out`: finish again on clean files any row
    made with covers (20 Dec 2026), make the test version of each held-out
    block, and mark what each block is used for. The log is rewritten
    after every block, so a stopped run started again goes on."""
    rows = [json.loads(ln) for ln in open(out) if ln.strip()]
    redo = [k for k, r in enumerate(rows)
            if "prover_alone" in r and "empty_statements_left" not in r]

    def again(k):
        return k, finish_again(rows[k], work, pdr_timeout)
    with ThreadPoolExecutor(blocks_at_once) as ex:
        for k, r in ex.map(again, redo):
            rows[k] = r
            _write_rows(out, rows)
            say(f"{r['block']}: finished on clean files -> "
                + ("KEPT" if r["keep"] else "dropped: " + "; ".join(r["reasons"])))
    old = used_files(rows, corpus)
    todo = [k for k, r in enumerate(rows) if r.get("pool") == "test"
            and r["keep"] and "test_version" not in r]

    def make(k):
        return k, test_version(rows[k], old, work, pdr_timeout)
    with ThreadPoolExecutor(blocks_at_once) as ex:
        for k, tv in ex.map(make, todo):
            rows[k]["test_version"] = tv
            _write_rows(out, rows)
            say(f"{rows[k]['block']}: test version takes out "
                f"{len(tv['helpers_taken_out'])} helpers, gives "
                f"{len(tv['helpers_given'])} -> "
                + ("a test" if tv["keep"] else "no test: " + "; ".join(tv["reasons"])))
    mark_held(rows)
    mark_shared(rows)
    for r in rows:
        r["use"] = use_of(r)
        if r.get("holds_training_blocks"):
            say(f"{r['block']}: holds training block(s) "
                f"{', '.join(r['holds_training_blocks'])} -> training")
        elif r.get("shares_with_training"):
            say(f"{r['block']}: " + "; ".join(r["shares_with_training"]) + " -> training")
    _write_rows(out, rows)
    return rows


def _dumptasks(sby):
    return subprocess.run(["sby", "--dumptasks", str(sby)], capture_output=True,
                          text=True, timeout=120).stdout.split() or [""]


def _setups(proofs, repo, only, all_tasks=False, dumptasks=_dumptasks):
    """The proof setups that passed as shipped, in each block's own task
    order: the first per block, or every one (all_tasks). [(block, task,
    pool, sby path)]. The setup is where the runner saw it (its "sby",
    24 Dec 2026: the ZipCPU pool spans five repos), else wb2axip's place."""
    passed, pool, where = {}, {}, {}
    for line in open(proofs):
        r = json.loads(line)
        pool[r["block"]] = r["pool"]
        if r.get("sby"):
            where[r["block"]] = Path(r["sby"])
        if r["verdict"] == "PASS":
            passed.setdefault(r["block"], set()).add(r["task"])
    out = []
    for block in sorted(passed):
        if only and block not in only:
            continue
        sby = where.get(block) or Path(repo) / "bench" / "formal" / f"{block}.sby"
        tasks = dumptasks(sby)
        picked = [t for t in tasks if t in passed[block]]
        for task in picked if all_tasks else picked[:1]:
            out.append((block, task, pool[block], sby))
    return out


def _todo(setups, rows):
    """The setups not yet studied: a row is one block's one task."""
    done = {(r["block"], r.get("task")) for r in rows}
    return [s for s in setups if (s[0], s[1]) not in done]


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--repo", default=str(REPO))
    ap.add_argument("--proofs", default=str(PROOFS),
                    help="step 2's log of the author proofs run as shipped")
    ap.add_argument("--out", default=str(OUT))
    ap.add_argument("--work", default=str(WORK))
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--timeout", type=int, default=600,
                    help="most seconds any one author-settings run may take")
    ap.add_argument("--pdr-timeout", type=int, default=600)
    ap.add_argument("--only", default="", help="comma-separated block names")
    ap.add_argument("--all-tasks", action="store_true",
                    help="study every proof setup that passed as shipped, not "
                         "only each block's first")
    ap.add_argument("--finish-and-split", action="store_true",
                    help="for the blocks already studied: finish again on clean "
                         "files, make the test versions, mark each block's use")
    ap.add_argument("--used-before", default=str(USED_BEFORE),
                    help="the open-source training designs (the files used before)")
    ap.add_argument("--blocks-at-once", type=int, default=1,
                    help="--finish-and-split: blocks run side by side (each runs "
                         "up to 4 provers; one at a time keeps the time limits "
                         "as fair as in the study)")
    args = ap.parse_args(argv)
    if shutil.which("sby") is None:
        sys.exit("sby not found: run hwtools first")
    from run import Spinner                                     # noqa: E402

    if args.finish_and_split:
        with Spinner(lambda: "finishing and splitting the studied blocks") as spin:
            rows = finish_and_split(args.out, args.work, args.pdr_timeout,
                                    args.used_before, args.blocks_at_once,
                                    say=spin.say)
        uses = Counter(r["use"] for r in rows)
        print(f"training {uses['train']}, test {uses['test']}, not used "
              f"{uses[None]}; rows in {args.out}", flush=True)
        return

    only = {b for b in args.only.split(",") if b}
    done = []
    if os.path.exists(args.out):
        done = [json.loads(ln) for ln in open(args.out) if ln.strip()]
    todo = _todo(_setups(args.proofs, args.repo, only, args.all_tasks), done)
    sources = {r["block"]: f"{r['repo']}: {r['source']}" for r in map(json.loads, open(args.proofs))
               if r.get("source")}
    print(f"{len(todo)} proof setups to study ({len(done)} already in "
          f"{args.out})", flush=True)
    state = {"block": "", "k": 0, "runs": 0}
    lock = threading.Lock()

    def tick():
        with lock:
            state["runs"] += 1

    def label():
        return (f"block {state['k']}/{len(todo)} {state['block']}: "
                f"{state['runs']} prover runs done")

    kept = {"train": 0, "test": 0}
    with Spinner(label) as spin, open(args.out, "a") as fh:
        for k, (block, task, pool, sby) in enumerate(todo, 1):
            state.update(block=block, k=k, runs=0)
            try:
                row = study_block(block, sby, task, args.work, args.timeout,
                                  args.pdr_timeout, workers=args.workers,
                                  progress=tick)
            except Exception as e:              # one bad block never stops the rest
                row = {"block": block, "task": task, "keep": False,
                       "reasons": [f"tool error: {type(e).__name__}: {e}"]}
            row["pool"] = pool
            row["source"] = sources.get(block, "wb2axip at commit 2e8d3bc "
                                               "(open_source_rtl_2026-10-28)")
            fh.write(json.dumps(row) + "\n")
            fh.flush()
            kept[pool] = kept.get(pool, 0) + bool(row["keep"])
            c = row.get("counts", {})
            spin.say(f"[{k}/{len(todo)}] {block} {task} ({pool}): "
                     f"{len(row.get('checks', []))} checks, {c.get('helper', 0)} helpers"
                     f", {c.get('unclear', 0)} unclear -> "
                     + ("KEPT" if row["keep"] else "dropped: " + "; ".join(row["reasons"]))
                     + f" ({row.get('seconds', 0)} s)")
    print(f"kept: {kept.get('train', 0)} training blocks, {kept.get('test', 0)} "
          f"test blocks; rows in {args.out}", flush=True)


if __name__ == "__main__":
    main()
