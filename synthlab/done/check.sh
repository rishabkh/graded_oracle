#!/usr/bin/env bash
# The gate: prints DONE and exits 0, or lists what is missing and exits 2
# (gate.py). Exit 3 means it is still running its checks: call it again.
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
in_pieces check "$python" synthlab/done/gate.py
