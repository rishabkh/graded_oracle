#!/usr/bin/env bash
# Which HARD designs also stand when pdr gets 10 minutes (see final_bar.py).
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
exec ${awake[@]+"${awake[@]}"} "$python" synthlab/done/final_bar.py "$@"
