#!/usr/bin/env bash
# One paid question whose answer takes longer than 5 minutes: does it come
# back to a cloud machine? About $0.40, never more than $0.50. Call it again
# while it says STILL GOING (long_call_test.py).
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
in_pieces long_call_test "$python" -u synthlab/done/long_call_test.py
