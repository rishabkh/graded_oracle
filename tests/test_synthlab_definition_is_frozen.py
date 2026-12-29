"""Rishab approved synthlab/done/DEFINITION.md on 29 Dec 2026, and from then
on it never changes. If this fails, put the file back; do not change the
number here."""
import hashlib
from pathlib import Path

FILE = Path(__file__).resolve().parent.parent / "synthlab/done/DEFINITION.md"
APPROVED = "a1370fe97b0e69880ee026da18d9ddcbdf75c6126307ca5fff57354b013ccdea"


def test_the_definition_is_the_approved_one():
    assert hashlib.sha256(FILE.read_bytes()).hexdigest() == APPROVED
