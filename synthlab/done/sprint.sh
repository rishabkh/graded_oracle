#!/usr/bin/env bash
# The sprint's jobs, money and verdicts: see sprint.py for the commands.
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
exec "$python" synthlab/done/sprint.py "$@"
