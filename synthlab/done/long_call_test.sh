#!/usr/bin/env bash
# Paid questions whose answers take longer than 5 minutes: do they come back
# whole to a cloud machine? About $0.60, never more than $1.00. Call it again
# while it says STILL GOING (long_call_test.py).
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
in_pieces long_call_test_with_run_3_questions "$python" -u synthlab/done/long_call_test.py
