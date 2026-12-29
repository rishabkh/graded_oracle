# Read by the synthlab's scripts (source it): goes to the repo's root, finds
# the python and the pinned tools, on this laptop and on the cloud machines.
set -euo pipefail
cd "$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)"

python=venv/bin/python
[ -x "$python" ] || python=/opt/synthlab/venv/bin/python
if [ ! -x "$python" ]; then
    echo "there is no python for the synthlab here (venv/bin/python, or" \
         "/opt/synthlab/venv from cloud_setup.sh); nothing was run" >&2
    exit 1
fi

# the one build of yosys every design is judged with (cloud_setup.sh installs
# the same release); another yosys first on PATH is passed over
YOSYS_BUILD=b88b73a99
right_tools() { yosys -V 2>/dev/null | grep -q "$YOSYS_BUILD"; }
if ! right_tools; then
    here=$PWD
    while [ "$here" != / ] && [ ! -f "$here/oss-cad-suite/environment" ]; do
        here=$(dirname "$here")
    done
    for suite in "${OSS_CAD_SUITE:-}" /opt/oss-cad-suite "$here/oss-cad-suite"; do
        if [ -f "$suite/environment" ]; then
            set +eu
            # shellcheck disable=SC1091
            . "$suite/environment"
            set -eu
            ! right_tools || break
        fi
    done
fi
if ! right_tools; then
    echo "yosys build $YOSYS_BUILD is not here, and designs judged with" \
         "another one could come out differently; nothing was run" >&2
    exit 1
fi

awake=()
if command -v caffeinate >/dev/null; then awake=(caffeinate -i); fi

alive() {   # is it running? One that ended but was not cleared up is not
    case $(ps -o stat= -p "$(cat "$1" 2>/dev/null || echo 0)" 2>/dev/null) in
    '' | Z*) return 1 ;;
    esac
}

# in_pieces NAME COMMAND...: a long program runs by itself, and each call of
# this waits for it 9 minutes at most (a cloud session ends a longer
# command). Call again until it is over; its exit code is then passed on.
in_pieces() {
    local name=$1 dir=runs/synthlab/pieces waited=0
    shift
    mkdir -p "$dir"
    local out=$dir/$name.out code=$dir/$name.code pid=$dir/$name.pid
    if [ ! -f "$code" ] && ! { [ -f "$pid" ] && alive "$pid"; }; then
        (
            trap '' HUP
            set +e
            ${awake[@]+"${awake[@]}"} "$@" >"$out" 2>&1 </dev/null
            echo $? >"$code"
        ) >/dev/null 2>&1 </dev/null &   # else the caller waits for its end
        echo $! >"$pid"
    fi
    while [ ! -f "$code" ] && [ "$waited" -lt "${SYNTH_WAIT_S:-540}" ]; do
        alive "$pid" || { sleep 1; break; }
        sleep 3
        waited=$((waited + 3))
    done
    if [ -f "$code" ]; then
        local got
        got=$(cat "$code")
        tail -n 60 "$out"
        rm -f "$code" "$pid"
        return "$got"
    fi
    # a line or two is enough while it runs: a session calls this 40 times
    tail -n 2 "$out" | cut -c1-300
    if alive "$pid"; then
        echo "STILL GOING: run the same command again"
        return 3
    fi
    rm -f "$pid"
    echo "it was stopped from outside: run the same command again" >&2
    return 1
}
