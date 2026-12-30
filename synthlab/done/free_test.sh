#!/usr/bin/env bash
# The free test of a new cloud machine, before any paid run: is everything a
# run needs really here? It asks GPT nothing and costs nothing. Call it again
# while it says STILL GOING; it ends with ALL GOOD, or a list of what is not.
. "$(dirname "${BASH_SOURCE[0]}")/env.sh"

checks() {
    bad=()
    no() { bad+=("$1"); echo "  NOT GOOD: $1"; }
    echo "== the settings"
    for want in SYNTH_LAB=1 LLM_PROVIDER=openai OPENAI_KEY_FROM_NETWORK=1 \
            OPENAI_MODEL=gpt-6.1-sol BASH_DEFAULT_TIMEOUT_MS=600000 \
            BASH_MAX_TIMEOUT_MS=600000; do
        [ "$(printenv "${want%%=*}" || true)" = "${want#*=}" ] || no "$want is not set"
    done
    [ -z "${OPENAI_API_KEY:-}" ] || no "an OpenAI key is in this machine's settings; it belongs in the network secret only"

    echo "== the tools"
    yosys -V; sby --version
    "$python" -c 'import sys, openai; print("Python", sys.version.split()[0])'
    cores=$("$python" -c 'import sys; sys.path.insert(0, "synthlab/done"); import score; print(score.cores())')
    echo "this machine: $(nproc 2>/dev/null || sysctl -n hw.ncpu) processors, $cores of them real cores"

    echo "== OpenAI, through the network secret (a free question: which models are there)"
    local list code
    list=$(mktemp)
    code=$(curl -sS -m 60 -o "$list" -w '%{http_code}' https://api.openai.com/v1/models || true)
    echo "curl: answer $code"
    if [ "$code" != 200 ]; then
        no "curl to https://api.openai.com/v1/models answered $code, not 200"
    elif ! grep -q '"gpt-6.1-sol"' "$list"; then
        no "the key works, but it may not use gpt-6.1-sol"
    fi
    rm -f "$list"
    "$python" -c 'import llm_client; n = len(list(llm_client._openai().models.list())); print("our own code:", n, "models")' \
        || no "our own code did not reach OpenAI"

    echo "== GitHub"
    if git push -q --dry-run origin HEAD:refs/heads/synthlab-sprint-free-test; then
        echo "this machine may push to our branch (nothing was pushed)"
    else
        no "this machine may not push to a branch named synthlab-sprint..."
    fi
    echo "a commit made here, and thrown away:"
    "$python" synthlab/done/sprint.py commit-test \
        || no "a commit made here shows more than our name and one line"

    echo "== 40 designs the laptop judged, judged again here"
    replay=$("$python" -u initiator/checker_calibrate.py --slots "$cores") \
        || no "this machine judged some designs differently"
    echo "$replay"
    # one batch is about 7.3 hours of checks on one of the laptop's cores (the
    # times of the November pilot), and half an hour of waiting for GPT
    sed -nE 's/.* took ([0-9]+) s here and ([0-9]+) s on the.*/\1 \2/p' <<<"$replay" |
        awk -v c="$cores" '{ printf "BATCH TIME: a batch would take roughly %.1f hours here; a run has 6\n",
                             0.5 + 7.3 * $1 / $2 / c }'

    echo "== the synthlab's own tests"
    "$python" -m pytest -q -p no:cacheprovider tests/test_synthlab_*.py tests/test_spend_guard.py \
        tests/test_asking.py tests/test_openai_key_from_network.py \
        tests/test_openai_in_background.py tests/test_extender_grows_only_sound_designs.py 2>&1 | tail -n 5
    [ "${PIPESTATUS[0]}" = 0 ] || no "some of the synthlab's own tests failed here"

    if [ ${#bad[@]} -eq 0 ]; then echo "ALL GOOD"; return 0; fi
    echo; echo "NOT READY:"; printf -- '- %s\n' "${bad[@]}"
    return 1
}
export -f checks
export python
in_pieces free_test bash -uo pipefail -c checks
