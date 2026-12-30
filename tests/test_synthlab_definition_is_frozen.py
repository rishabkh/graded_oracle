"""Rishab approved synthlab/done/DEFINITION.md on 29 Dec 2026, and one change
on 30 Dec 2026, before the sprint was started again: rule 5a no longer counts
an output that the property names and, with the facts, proves to never
change. From then on the file never changes. If this fails, put the file
back; do not change the number here."""
import hashlib
from pathlib import Path

FILE = Path(__file__).resolve().parent.parent / "synthlab/done/DEFINITION.md"
APPROVED = "f38a95f5ae0259af3cc237be66bc2f35d1fb699885ec9aa21c5cbabb34dacb51"


def test_the_definition_is_the_approved_one():
    assert hashlib.sha256(FILE.read_bytes()).hexdigest() == APPROVED
