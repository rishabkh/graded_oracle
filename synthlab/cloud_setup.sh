#!/bin/bash
# The cloud machine's setup for the synthlab (29 Dec 2026). It goes into the
# cloud environment's "Setup script" box as it is; it runs as root on Ubuntu
# 24.04 before the session starts, and its result is kept for about 2 days.
#
# It installs what the laptop has:
#   /opt/oss-cad-suite      the same release of the checking tools (10 Jul 2026:
#                           Yosys 0.67+4, SBY v0.67, Yices 2.7.0, Z3 4.15.5,
#                           Bitwuzla 0.9.1, Icarus 14.0 devel)
#   /opt/synthlab/venv      the same Python packages, each at the laptop's version
# The download is checked against the release's own fingerprint. Any other
# version of a tool stops the setup, so no design is judged by the wrong one.
# The parts we never use (chip layout programs, 60% of the bundle) are left
# out, to stay under the 5 minutes a setup may take.
set -euo pipefail
began=$SECONDS

RELEASE=https://github.com/YosysHQ/oss-cad-suite-build/releases/download/2026-07-10
case $(uname -m) in
x86_64)
    BUNDLE=oss-cad-suite-linux-x64-20260710.tgz
    SHA=7f412c8cc8353eebd12f3097f19561fc0270b5dd0e5e50e6403244036cbd329b ;;
aarch64)   # only for trying this script on an Apple laptop
    BUNDLE=oss-cad-suite-linux-arm64-20260710.tgz
    SHA=6cae2211d9b90f725a7859a7dbbd692ee3baf64f5f4e6196c00408be6a23c521 ;;
*) echo "no tools for $(uname -m)"; exit 1 ;;
esac

tools() {
    if [ -f /opt/oss-cad-suite/environment ]; then return; fi
    local dir=/opt/synthlab/download
    rm -rf "$dir" && mkdir -p "$dir"
    curl -fsSL --retry 4 --retry-delay 3 -o "$dir/$BUNDLE" "${BUNDLES_AT:-$RELEASE}/$BUNDLE" || {
        echo "THE TOOLS COULD NOT BE DOWNLOADED from ${BUNDLES_AT:-$RELEASE}"
        exit 1
    }
    # the fingerprint is worked out while the bundle is unpacked, and nothing
    # is moved into place unless it is right
    tar -xzf "$dir/$BUNDLE" -C "$dir" \
        --exclude='*nextpnr*' --exclude='*/share/icebox' --exclude='*/share/trellis' \
        --exclude='*/share/icons' --exclude='*ghdl*' --exclude='*surfer*' \
        --exclude='*prjoxide*' --exclude='*openFPGALoader*' --exclude='*/examples' &
    local unpack=$!
    echo "$SHA  $dir/$BUNDLE" | sha256sum -c --quiet
    wait "$unpack"
    mv "$dir/oss-cad-suite" /opt/oss-cad-suite
    rm -rf "$dir"
}

python_packages() {
    if [ -f /opt/synthlab/venv/ready ]; then return; fi
    local py
    py=$(command -v python3.12) || {
        apt-get update -qq && apt-get install -y -qq python3.12 python3.12-venv
        py=$(command -v python3.12)
    }
    rm -rf /opt/synthlab/venv && mkdir -p /opt/synthlab
    "$py" -m venv /opt/synthlab/venv 2>/dev/null || {
        apt-get update -qq && apt-get install -y -qq python3.12-venv
        "$py" -m venv --clear /opt/synthlab/venv
    }
    # --no-deps: exactly this list, and pip chooses no version itself
    /opt/synthlab/venv/bin/pip install -q --no-deps --disable-pip-version-check \
        --only-binary :all: --retries 5 \
        annotated-types==0.8.0 anthropic==0.122.0 anyio==4.14.2 \
        certifi==2026.7.22 distro==1.9.0 docstring_parser==0.18.0 h11==0.16.0 \
        httpcore==1.0.9 httpcore2==2.10.0 httpx==0.28.1 httpx2==2.10.0 \
        idna==3.18 iniconfig==2.3.0 jiter==0.16.0 openai==3.0.0 packaging==26.2 \
        pluggy==1.6.0 pydantic==2.13.4 pydantic_core==2.46.4 Pygments==2.20.0 \
        pytest==9.1.1 sniffio==1.3.1 tqdm==4.70.0 truststore==0.10.4 \
        typing_extensions==4.16.0 typing-inspection==0.4.4
    /opt/synthlab/venv/bin/pip check --disable-pip-version-check
    touch /opt/synthlab/venv/ready
}

mkdir -p /opt/synthlab
# the checks read each program's own running time with ps
command -v ps >/dev/null || { apt-get update -qq && apt-get install -y -qq procps; }
tools > /opt/synthlab/tools.txt 2>&1 &
t=$!
python_packages > /opt/synthlab/packages.txt 2>&1 &
p=$!
ok=0
wait "$t" || { ok=1; echo "the tools could not be installed:"; cat /opt/synthlab/tools.txt; }
wait "$p" || { ok=1; echo "the Python packages could not be installed:"; cat /opt/synthlab/packages.txt; }
[ $ok = 0 ] || exit 1

# On Linux yosys looks for this helper in lib/, and the bundle has it only in
# bin/. Without it the check of a design's input rules never gives an answer.
helper=/opt/oss-cad-suite/lib/yosys-smtbmc
[ -e "$helper" ] || ln -s ../bin/yosys-smtbmc "$helper"

# say what is here, and stop if a tool is not the laptop's
(
    set +eu
    . /opt/oss-cad-suite/environment
    set -eu
    is() {  # is WANTED COMMAND...: the command's answer must hold these words
        local want=$1 got
        shift
        got=$("$@" 2>&1 | head -n 1) || true
        echo "$got"
        case $got in *"$want"*) ;; *) echo "expected: $want"; exit 1 ;; esac
    }
    is "Yosys 0.67+4 (git sha1 b88b73a99" yosys -V
    is "SBY v0.67" sby --version
    is "Yices 2.7.0" yices-smt2 --version
    is "Z3 version 4.15.5" z3 --version
    is "0.9.1" bitwuzla --version
    is "Icarus Verilog version 14.0" iverilog -V
    command -v yosys-abc vvp yosys-smtbmc ps
    # is there an x that is 1 for every y? no: the helper must say so
    cd "$(mktemp -d)"
    echo 'module t(input y, output o); wire x; assign x = $anyconst; assign o = x & y; endmodule' > t.sv
    yosys -p 'read -formal t.sv; prep -top t; qbfsat -show-smtbmc -assume-outputs -solver z3 t' > said.txt 2>&1 || true
    grep -q 'No solution found! (unsat)' said.txt || { tail -n 8 said.txt; echo "yosys cannot use its helper yosys-smtbmc"; exit 1; }
)
/opt/synthlab/venv/bin/python -c 'import openai, pydantic, pytest, sys; print("Python", sys.version.split()[0], "openai", openai.__version__)'
echo "the synthlab's setup took $((SECONDS - began)) s"
