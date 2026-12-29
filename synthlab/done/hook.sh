#!/usr/bin/env bash
# The hooks of .claude/settings.json: `hook.sh stop`, `edit` and `push`.
# They do nothing unless this is the synthlab: SYNTH_LAB=1, or the branch
# synthlab-sprint. No other session is ever held up. `push`, the guard on
# commits, pushes and pull requests, is on only with SYNTH_LAB=1.
top=$(git rev-parse --show-toplevel 2>/dev/null) || exit 0
[ "${SYNTH_LAB:-}" = 1 ] ||
    [ "$(git branch --show-current 2>/dev/null)" = synthlab-sprint ] || exit 0
[ -f "$top/synthlab/done/check.sh" ] || exit 0

py="$top/venv/bin/python"
[ -x "$py" ] || py=/opt/synthlab/venv/bin/python
[ -x "$py" ] || py=python3
case ${1:-} in
edit)
    exec "$py" "$top/synthlab/done/hook_block_edits.py"
    ;;
push)
    [ "${SYNTH_LAB:-}" = 1 ] || exit 0
    exec "$py" "$top/synthlab/done/hook_block_pushes.py"
    ;;
stop)
    # a session that claimed no job, such as a free test of the machine, has
    # nothing to finish, and must not be pushed into a paid run
    [ -f "$top/runs/synthlab/job.json" ] || exit 0
    said=$(SYNTH_WAIT_S=${SYNTH_WAIT_S:-6600} bash "$top/synthlab/done/check.sh" 2>&1)
    code=$?
    if [ $code -eq 0 ]; then
        echo "$said"
        exit 0
    fi
    echo "$said" >&2
    exit 2
    ;;
esac
