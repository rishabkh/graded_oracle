"""Which hardware kinds are about a memory (29 Dec 2026, Rishab: about a
third of new designs should use memory: RAMs and ROMs, register files, FIFO
and ring buffers, caches, CAMs, scoreboards and similar).

A kind counts when its area in our own catalog is one of memory, or its
name says so. Nothing here reads a test design or the held-out list.
"""
import json
import re
from functools import lru_cache
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
CATALOG = ROOT / "initiator" / "catalog" / "kind_categories_2026-10-09.json"
AREAS = {"A027": "FIFOs, queues and stacks", "A028": "RAM and ROM blocks",
         "A029": "register files", "A030": "CAMs and hash lookup",
         "A031": "memory banking", "A035": "caches", "A036": "TLBs"}
_WORDS = re.compile(
    r"\b(fifo|queue|(ring|circular|reorder|frame|line|store|write|ping-pong|"
    r"elastic|skid|replay|jitter|packet|trace) buffer|ram|rom|sram|"
    r"register file|regfile|cache|cam|tcam|scoreboard|tlb|lookaside|stack|"
    r"look-?up table|table|memory)s?\b", re.I)


@lru_cache(maxsize=1)
def _areas():
    return {k["name"].strip(): k["category"]
            for k in json.loads(CATALOG.read_text())["kinds"]}


def kind_is_memory(construct):
    """`construct`: the kind line a design was asked for."""
    if not construct:
        return False
    name = construct.split(":", 1)[0].strip()
    return _areas().get(name) in AREAS or \
        _areas().get(construct.strip()) in AREAS or bool(_WORDS.search(name))


def asked_for_memory(record, kinds=()):
    """Was this try asked to be about a memory? A start by its kind; a grown
    design when its step was told to add storage, or when a design it grew
    from (`kinds`) is about one."""
    if "extension_id" in record:
        return record.get("move") == "STORAGE" or \
            any(kind_is_memory(k) for k in kinds)
    return kind_is_memory(record.get("construct"))
