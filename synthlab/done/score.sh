#!/usr/bin/env bash
# Scores a batch of designs against DEFINITION.md (see score.py for what to
# give it), or runs the checks of saved evidence again with --recheck.
# Works from any folder; the paths you give are read from the repo root.
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
exec ${awake[@]+"${awake[@]}"} "$python" synthlab/done/score.py "$@"
