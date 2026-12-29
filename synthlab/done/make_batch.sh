#!/usr/bin/env bash
# Makes, labels and scores this run's batch (make_batch.py). It takes hours:
# call it again and again until it prints BATCH DONE. It goes on where it
# stopped, and never asks for the same design twice.
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"
in_pieces make_batch "$python" synthlab/done/make_batch.py
