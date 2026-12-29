"""The extender's checks live in extender/step_checks.py, apart from the
instructions in extender/extend.py (28 Dec 2026, Rishab: "move the extender's
checks into their own file and protect it, so runs can only touch the
instructions")."""
import ast
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "extender"))

import extend                                                   # noqa: E402
import step_checks                                              # noqa: E402

# all that extend.py may still define: it writes the question, sends it,
# and prints what came back
ASKING = {"_usual_ask", "size_capped", "size_target", "size_share",
          "streams_text", "history_text", "module_map", "modules_text",
          "_schema", "compose_prompt", "design_card", "partner_prompt",
          "_compose_schema", "_replicate_schema", "structural_schema",
          "keep_reasoning", "build_prompt", "call_model", "report", "main"}


def _defined(path):
    return {n.name for n in ast.parse(path.read_text()).body
            if isinstance(n, (ast.FunctionDef, ast.ClassDef))}


def test_the_instructions_file_holds_no_check():
    assert _defined(ROOT / "extender/extend.py") == ASKING


def test_the_checks_do_not_read_the_instructions():
    text = (ROOT / "extender/step_checks.py").read_text()
    for node in ast.walk(ast.parse(text)):
        names = ([a.name for a in node.names]
                 if isinstance(node, ast.Import) else
                 [node.module] if isinstance(node, ast.ImportFrom) else [])
        assert "extend" not in names and "extender.extend" not in names


def test_no_checker_reads_the_instructions_file():
    for name in ("extender/gates.py", "extender/nothing_lost.py",
                 "extender/fix.py", "extender/hardness.py",
                 "extender/promote.py", "training/cti_check.py"):
        for node in ast.walk(ast.parse((ROOT / name).read_text())):
            names = ([a.name for a in node.names]
                     if isinstance(node, ast.Import) else
                     [node.module] if isinstance(node, ast.ImportFrom) else [])
            assert "extend" not in names, name


def test_the_old_names_still_work_and_are_the_same_checks():
    for name in ("grade_step4", "grade_compose", "grade_replicate",
                 "expand_facts", "identifiers", "out_of_scope",
                 "expose_for_wrapper", "wrappable", "too_deep",
                 "step_reads_reset", "BIG_MOVES", "MAX_NEW_DEPTH"):
        assert getattr(extend, name) is getattr(step_checks, name), name
