"""PreToolUse hook on Edit and Write (29 Dec 2026): in the synthlab, a run
may write only its own files; everything a verdict depends on is closed.
Reads the tool call from stdin; exit 2 blocks it and tells the agent why.
Outside the synthlab (hook.sh decides) it is never asked."""
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
OPEN = ("synthlab/NOTES.md", "synthlab/changes/")


def why_not(path, root=ROOT):
    """None when the file may be written."""
    try:
        inside = Path(path).resolve().relative_to(Path(root).resolve())
    except ValueError:
        return None             # not in the repo: a scratch file
    name = inside.as_posix()
    if name.startswith("runs/") or name.startswith(OPEN):
        if name.endswith("/results.json"):
            return (f"{name} is written only by `bash synthlab/done/"
                    "sprint.sh settle`, by the rule")
        return None
    return (f"{name} is closed to the synthlab's runs. A run may write "
            "synthlab/NOTES.md and its own folder in synthlab/changes/; "
            "changes to how GPT is asked go in a change.json there (see "
            "synthlab/TASK.md)")


if __name__ == "__main__":
    call = json.load(sys.stdin)
    given = call.get("tool_input") or {}
    path = given.get("file_path") or given.get("notebook_path")
    why = why_not(Path(call.get("cwd") or ".") / path) if path else None
    if why:
        print(why, file=sys.stderr)
        sys.exit(2)
